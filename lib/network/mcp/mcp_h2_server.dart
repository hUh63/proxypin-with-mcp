import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:proxypin/network/http/h2/hpack/hpack.dart';
import 'package:proxypin/network/util/logger.dart';

/// MCP 的极简 HTTP/2（h2c，prior knowledge）服务端。
///
/// 为什么要有：回环上一次 HTTP/1.1 往返的构成是
/// 「连接（已建好则 0）→ 请求头 ~250B → 请求体 → 响应头 → 响应体」，
/// h2c 把连接建立彻底去掉（一条连接永久多路复用），并且头部用 HPACK
/// 索引压缩（`POST /mcp` 这类固定头从 ~250B 降到十几个字节）。
/// 收益确实是零点几毫秒量级 —— 但它是「一次 HTTP 往返」里最后一块
/// 还能被压掉的东西，所以做掉。
///
/// **它不会替代 HTTP/1.1 端口**：绝大多数 MCP 客户端只支持 1.1，
/// 所以这是一个可选的额外监听（默认关闭、独立端口）。
///
/// 支持的子集（够 MCP 用）：
///   - prior-knowledge 明文 h2（不发 Upgrade，不做 TLS/ALPN）
///   - HEADERS / CONTINUATION、DATA、SETTINGS、PING、WINDOW_UPDATE、
///     RST_STREAM、GOAWAY
///   - 请求与响应都做流控（响应可能 >64KB，例如 tools/list 全量）
///   - 响应头一律用「literal without indexing, new name」（几字节开销，
///     换掉整张动态编码表的状态管理，不会因为索引错位把整条连接搞死）
///
/// 不支持（明确拒绝而不是悄悄出错）：PUSH_PROMISE、优先级树（忽略权重）。
class McpH2Server {
  McpH2Server({required this.handler});

  /// 请求处理器：返回状态码 + 响应体。
  final Future<McpH2Response> Function(McpH2Request request) handler;

  io.ServerSocket? _server;
  int? _port;
  final Set<_H2Connection> _connections = <_H2Connection>{};

  int get port => _port ?? 0;
  bool get isRunning => _server != null;
  int get connectionCount => _connections.length;

  Future<void> start(io.InternetAddress address, int port) async {
    await stop();
    final srv = await io.ServerSocket.bind(address, port);
    _server = srv;
    _port = srv.port;
    srv.listen((socket) {
      final conn = _H2Connection(socket, handler, onClosed: (c) {
        _connections.remove(c);
      });
      _connections.add(conn);
      conn.start();
    });
  }

  Future<void> stop() async {
    await _server?.close();
    _server = null;
    _port = null;
    for (final c in _connections.toList()) {
      c.destroy();
    }
    _connections.clear();
  }
}

class McpH2Request {
  McpH2Request(this.method, this.path, this.headers, this.body, {this.peer});
  final String method;
  final String path;
  final Map<String, String> headers;
  final List<int> body;

  /// 对端地址。所有 h2 连接共用同一份 handler，
  /// 取消令牌与资源订阅必须按「谁发的」隔离，所以要把对端带上来。
  ///
  /// 只带 IP（不带源端口）：取消通知与被取消的调用不可能在同一条流上，
  /// 带端口会让 `notifications/cancelled` 永远匹配不上（见 McpRpcScope.cancelScope）。
  final String? peer;
}

class McpH2Response {
  McpH2Response(this.status, this.body,
      {this.contentType = 'application/json', this.headers = const {}});
  final int status;
  final List<int> body;
  final String contentType;
  final Map<String, String> headers;

  factory McpH2Response.json(int status, String text) =>
      McpH2Response(status, utf8.encode(text));
}

// ---------------------------------------------------------------- 帧常量
const int _frameData = 0x0;
const int _frameHeaders = 0x1;
const int _framePriority = 0x2;
const int _frameRstStream = 0x3;
const int _frameSettings = 0x4;
const int _framePushPromise = 0x5;
const int _framePing = 0x6;
const int _frameGoAway = 0x7;
const int _frameWindowUpdate = 0x8;
const int _frameContinuation = 0x9;

const int _flagEndStream = 0x1;
const int _flagAck = 0x1;
const int _flagEndHeaders = 0x4;
const int _flagPadded = 0x8;
const int _flagPriority = 0x20;

const int _settingInitialWindowSize = 0x4;
const int _settingMaxFrameSize = 0x5;

const int _defaultWindow = 65535;
const int _defaultMaxFrameSize = 16384;

/// 单条连接：读帧 → 分派 → 写帧。
class _H2Connection {
  _H2Connection(this._socket, this._handler, {required this.onClosed});

  final io.Socket _socket;

  /// 对端地址（仅 IP，见 [McpH2Request.peer]）。
  String? get _peer {
    try {
      return _socket.remoteAddress.address;
    } catch (_) {
      return null;
    }
  }

  final Future<McpH2Response> Function(McpH2Request request) _handler;
  final void Function(_H2Connection) onClosed;

  final HPackDecoder _hpack = HPackDecoder();
  /// 帧字节缓冲：BytesBuilder + 单次 takeBytes + 游标消费，
  /// 不再反复 addAll/removeRange（半包大 body 时旧实现是 O(n²) 多次拷贝）。
  final BytesBuilder _in = BytesBuilder(copy: false);
  /// 接收窗口：按「已交付给 handler 的字节」回 WINDOW_UPDATE
  int _connRecvWindow = _defaultWindow;
  bool _prefaceOk = false;
  bool _closed = false;

  int _connSendWindow = _defaultWindow;
  int _maxFrameSize = _defaultMaxFrameSize;
  final Map<int, _Stream> _streams = <int, _Stream>{};
  final Map<int, Completer<void>> _windowWaiters = <int, Completer<void>>{};
  /// 已经回了 RST_STREAM/GOAWAY、正在等 flush 结束再断连接：期间不再处理任何帧
  bool _closing = false;

  void start() {
    _socket.listen(_onData, onError: (Object e) => destroy(), onDone: destroy);
  }

  void destroy() {
    if (_closed) return;
    _closed = true;
    try {
      _socket.destroy();
    } catch (_) {}
    for (final c in _windowWaiters.values) {
      if (!c.isCompleted) c.complete();
    }
    _windowWaiters.clear();
    onClosed(this);
  }

  // ------------------------------------------------------------ 读
  void _onData(Uint8List chunk) {
    if (_closed || _closing) return;
    _in.add(chunk);
    final bytes = _in.takeBytes();
    var pos = 0;
    try {
      if (!_prefaceOk) {
        if (bytes.length - pos < 24) return;
        final preface = String.fromCharCodes(bytes.sublist(pos, pos + 24));
        if (preface != 'PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n') {
          // 不是 h2c 客户端（大概率是端口填错了），直接断。
          destroy();
          return;
        }
        pos += 24;
        _prefaceOk = true;
        _writeFrame(_frameSettings, 0, 0, const <int>[]);
      }
      while (!_closed && !_closing) {
        if (bytes.length - pos < 9) return;
        final len = (bytes[pos] << 16) | (bytes[pos + 1] << 8) | bytes[pos + 2];
        if (bytes.length - pos < 9 + len) return;
        final type = bytes[pos + 3];
        final flags = bytes[pos + 4];
        final sid = ((bytes[pos + 5] & 0x7f) << 24) |
            (bytes[pos + 6] << 16) |
            (bytes[pos + 7] << 8) |
            bytes[pos + 8];
        // 视图零拷贝：帧载荷直接指向已取出的缓冲，不额外复制
        final payload = Uint8List.sublistView(bytes, pos + 9, pos + 9 + len);
        pos += 9 + len;
        try {
          _onFrame(type, flags, sid, payload);
        } catch (e) {
          logger.w('MCP h2 frame error (type=$type sid=$sid)', error: e);
          _failConnection(sid);
          return;
        }
      }
    } finally {
      // 未消费的尾巴用视图交回 BytesBuilder（无拷贝、O(1)）
      if (!_closed && !_closing && pos < bytes.length) {
        _in.add(Uint8List.sublistView(bytes, pos));
      }
    }
  }

  /// 畸形帧的处理：先按 RFC 9113 回 `RST_STREAM(PROTOCOL_ERROR)`（流级）与
  /// `GOAWAY(PROTOCOL_ERROR, last-stream-id)`，flush 完再关连接。
  ///
  /// 旧实现只 `destroy()`：对端只能看到「连接被重置」，分不清是自己发了坏帧
  /// 还是服务端崩了（也没有任何帧级线索）。现在对端至少能拿到错误码。
  void _failConnection(int sid) {
    if (_closed || _closing) return;
    _closing = true;
    try {
      if (sid != 0) {
        // PROTOCOL_ERROR = 0x1
        _writeFrame(_frameRstStream, 0, sid, const <int>[0, 0, 0, 0x01]);
      }
      // GOAWAY: last-stream-id(4B) + error code(4B)
      _writeFrame(_frameGoAway, 0, 0, <int>[
        (sid >> 24) & 0x7f,
        (sid >> 16) & 0xff,
        (sid >> 8) & 0xff,
        sid & 0xff,
        0,
        0,
        0,
        0x01,
      ]);
    } catch (_) {
      // 写不出去就直接断
      destroy();
      return;
    }
    // 必须先 flush：destroy() 会立刻丢掉还没写出去的字节，对端就看不到上面两帧。
    unawaited(_socket.flush().then<void>((_) {
      destroy();
    }).catchError((Object _) {
      destroy();
    }));
  }

  void _onFrame(int type, int flags, int sid, Uint8List payload) {
    switch (type) {
      case _frameSettings:
        if ((flags & _flagAck) != 0) return;
        // 对端声明它愿意收到的最大帧与初始窗口
        for (var i = 0; i + 6 <= payload.length; i += 6) {
          final id = (payload[i] << 8) | payload[i + 1];
          final value = (payload[i + 2] << 24) |
              (payload[i + 3] << 16) |
              (payload[i + 4] << 8) |
              payload[i + 5];
          if (id == _settingInitialWindowSize && value >= 0) {
            final delta = value - _defaultWindow;
            _connSendWindow += delta;
          } else if (id == _settingMaxFrameSize &&
              value >= 16384 &&
              value <= 16777215) {
            _maxFrameSize = value;
          }
        }
        _writeFrame(_frameSettings, _flagAck, 0, const <int>[]);
        return;

      case _framePing:
        if ((flags & _flagAck) == 0) {
          _writeFrame(_framePing, _flagAck, 0, payload);
        }
        return;

      case _frameWindowUpdate:
        if (payload.length < 4) return;
        final inc = ((payload[0] & 0x7f) << 24) |
            (payload[1] << 16) |
            (payload[2] << 8) |
            payload[3];
        if (inc <= 0) return;
        if (sid == 0) {
          _connSendWindow += inc;
        } else {
          final st = _streams[sid];
          if (st != null) st.sendWindow += inc;
        }
        final waiter = _windowWaiters.remove(sid);
        if (waiter != null && !waiter.isCompleted) waiter.complete();
        return;

      case _frameHeaders:
        _onHeaders(flags, sid, payload);
        return;

      case _frameContinuation:
        // RFC 9113 §6.10：HEADERS 未带 END_HEADERS 时，后续分片用 CONTINUATION 拼接
        _onContinuation(flags, sid, payload);
        return;

      case _frameData:
        _onDataFrame(flags, sid, payload);
        return;

      case _frameRstStream:
        _streams.remove(sid);
        final w = _windowWaiters.remove(sid);
        if (w != null && !w.isCompleted) w.complete();
        return;

      case _frameGoAway:
        destroy();
        return;

      case _framePriority:
      case _framePushPromise:
      default:
        // 忽略未知类型（RFC 9113 §4.1：未知帧必须被忽略）
        return;
    }
  }

  void _onHeaders(int flags, int sid, Uint8List payload) {
    var offset = 0;
    var end = payload.length;
    if ((flags & _flagPadded) != 0) {
      if (payload.isEmpty) throw const FormatException('bad padding');
      final pad = payload[0];
      offset = 1;
      end -= pad;
      if (end < offset) throw const FormatException('bad padding');
    }
    if ((flags & _flagPriority) != 0) {
      // stream dependency (4B) + weight (1B)
      offset += 5;
    }
    // 畸形帧（优先级字段越界 / 载荷为空）要在改状态之前就判掉：否则
    // `sublistView(payload, offset, end)` 直接 RangeError，既没回 RST_STREAM
    // 也留下了一个刚 putIfAbsent 出来的半成品流。
    if (offset > end) throw const FormatException('bad headers frame');
    final st = _streams.putIfAbsent(sid, () => _Stream(sid));
    st.headerBlock.add(Uint8List.sublistView(payload, offset, end));
    if ((flags & _flagEndStream) != 0) st.endStream = true;
    if ((flags & _flagEndHeaders) != 0) {
      _applyHeaders(st, st.headerBlock.takeBytes());
    }
    _pumpDelivery();
  }

  void _onContinuation(int flags, int sid, Uint8List payload) {
    final st = _streams[sid];
    if (st == null || st.headersDone) {
      // PROTOCOL_ERROR（0x0b 是 ENHANCE_YOUR_CALM，那是资源耗尽用的码）
      _writeFrame(_frameRstStream, 0, sid, const <int>[0, 0, 0, 0x01]);
      return;
    }
    st.headerBlock.add(payload);
    if ((flags & _flagEndHeaders) != 0) {
      _applyHeaders(st, st.headerBlock.takeBytes());
    }
    _pumpDelivery();
  }

  void _applyHeaders(_Stream st, Uint8List block) {
    final headers = _hpack.decode(block);
    for (final h in headers) {
      final n = h.nameString.toLowerCase();
      final v = h.valueString;
      if (n.startsWith(':')) {
        st.pseudo[n] = v;
      } else {
        st.headers.putIfAbsent(n, () => v);
      }
    }
    st.headersDone = true;
  }

  void _onDataFrame(int flags, int sid, Uint8List payload) {
    var offset = 0;
    var end = payload.length;
    if ((flags & _flagPadded) != 0) {
      if (payload.isEmpty) throw const FormatException('bad padding');
      final pad = payload[0];
      offset = 1;
      end -= pad;
      if (end < offset) throw const FormatException('bad padding');
    }
    final st = _streams[sid];
    if (st == null || (!st.headersDone && !st.endStream)) {
      _writeFrame(_frameRstStream, 0, sid, const <int>[0, 0, 0, 0x08]);
      return;
    }
    final n = end - offset;
    if (n > 0) {
      // 先受接收窗口约束：超窗数据不接收、不回 WINDOW_UPDATE
      if (n > _connRecvWindow || n > st.recvWindow) {
        _writeFrame(_frameRstStream, 0, sid, const <int>[0, 0, 0, 0x07]);
        return;
      }
      st.incoming.add(Uint8List.sublistView(payload, offset, end));
      st.buffered += n;
      _connRecvWindow -= n;
      st.recvWindow -= n;
    }
    if ((flags & _flagEndStream) != 0) st.endStream = true;
    // 按窗口把缓冲字节交付给流，并对「已交付」字节回 WINDOW_UPDATE；
    // 头部完整 + END_STREAM + 缓冲清空后才派发 handler（窗口驱动）。
    _pumpDelivery();
  }

  /// 窗口驱动的字节交付与派发：一次交付一段，只按已交付字节回窗口更新。
  void _pumpDelivery() {
    if (_closed) return;
    for (final st in _streams.values) {
      if (st.buffered <= 0) continue;
      final capacity = _connRecvWindow < st.recvWindow
          ? _connRecvWindow
          : st.recvWindow;
      if (capacity <= 0) continue; // 等待其他流交付释出连接窗口
      final take = st.buffered < capacity ? st.buffered : capacity;
      final all = st.incoming.takeBytes();
      st.body.add(Uint8List.sublistView(all, 0, take));
      st.buffered -= take;
      if (take < all.length) {
        st.incoming.add(Uint8List.sublistView(all, take));
      }
      _connRecvWindow += take;
      st.recvWindow += take;
      _writeWindowUpdate(0, take);
      _writeWindowUpdate(st.id, take);
    }
    for (final st in _streams.values.toList()) {
      if (!st.dispatched && st.headersDone && st.endStream && st.buffered == 0) {
        unawaited(_dispatch(st));
      }
    }
  }

  Future<void> _dispatch(_Stream st) async {
    // 同一个流只处理一次
    if (st.dispatched) return;
    st.dispatched = true;
    final method = st.pseudo[':method'] ?? '';
    final path = st.pseudo[':path'] ?? '/';
    McpH2Response res;
    try {
      res = await _handler(McpH2Request(
          method, path, st.headers, st.body.takeBytes(),
          peer: _peer));
    } catch (e) {
      res = McpH2Response.json(500, jsonEncode({'error': '$e'}));
    }
    if (_closed) return;
    await _sendResponse(st.id, res);
  }

  // ------------------------------------------------------------ 写
  void _writeFrame(int type, int flags, int sid, List<int> payload) {
    if (_closed) return;
    final len = payload.length;
    final header = Uint8List(9);
    header[0] = (len >> 16) & 0xff;
    header[1] = (len >> 8) & 0xff;
    header[2] = len & 0xff;
    header[3] = type;
    header[4] = flags;
    header[5] = (sid >> 24) & 0x7f;
    header[6] = (sid >> 16) & 0xff;
    header[7] = (sid >> 8) & 0xff;
    header[8] = sid & 0xff;
    try {
      // 一次写完整个帧：分两次 add 会被拆成两个小包（额外的 TCP 段 + 系统调用）。
      final packet = Uint8List(9 + len);
      packet.setRange(0, 9, header);
      packet.setRange(9, 9 + len, payload);
      _socket.add(packet);
    } catch (e) {
      destroy();
    }
  }

  void _writeWindowUpdate(int sid, int inc) {
    final p = Uint8List(4);
    p[0] = (inc >> 24) & 0x7f;
    p[1] = (inc >> 16) & 0xff;
    p[2] = (inc >> 8) & 0xff;
    p[3] = inc & 0xff;
    _writeFrame(_frameWindowUpdate, 0, sid, p);
  }

  /// HPACK: literal header field without indexing, new name
  static List<int> _literal(String name, String value) {
    final n = ascii.encode(name.toLowerCase());
    final v = utf8.encode(value);
    return <int>[
      0x00,
      n.length & 0x7f,
      ...n,
      v.length & 0x7f,
      ...v,
    ];
  }

  Future<void> _sendResponse(int sid, McpH2Response res) async {
    final headerBlock = <int>[
      if (res.status == 200)
        0x88 // 静态表 index 8 = :status 200
      else
        ..._literal(':status', '${res.status}'),
      ..._literal('content-type', res.contentType),
      ..._literal('content-length', '${res.body.length}'),
      for (final e in res.headers.entries) ..._literal(e.key, e.value),
    ];
    // 头部不分片（我们的响应头 <200B，远小于 maxFrameSize）
    _writeFrame(_frameHeaders, _flagEndHeaders, sid, headerBlock);

    final body = res.body;
    if (body.isEmpty) {
      _writeFrame(_frameData, _flagEndStream, sid, const <int>[]);
      return;
    }
    var offset = 0;
    while (offset < body.length) {
      if (_closed) return;
      // 连接窗口是共享的，必须先有额度
      if (_connSendWindow <= 0) {
        await _awaitWindow(0);
        continue;
      }
      final st = _streams[sid];
      if (st != null && st.sendWindow <= 0) {
        await _awaitWindow(sid);
        continue;
      }
      var n = _maxFrameSize;
      if (n > _connSendWindow) n = _connSendWindow;
      if (st != null && n > st.sendWindow) n = st.sendWindow;
      final end = offset + n > body.length ? body.length : offset + n;
      final chunk = body.sublist(offset, end);
      final last = end >= body.length;
      _writeFrame(_frameData, last ? _flagEndStream : 0, sid, chunk);
      _connSendWindow -= chunk.length;
      if (st != null) st.sendWindow -= chunk.length;
      offset = end;
      if (last) {
        _streams.remove(sid);
        return;
      }
    }
  }

  Future<void> _awaitWindow(int sid) {
    final existing = _windowWaiters[sid];
    if (existing != null) return existing.future;
    final c = Completer<void>();
    _windowWaiters[sid] = c;
    // 兜底：对端不发 WINDOW_UPDATE 时也不能永远挂住
    Timer(const Duration(seconds: 30), () {
      // 先摘掉登记项再 complete：`_sendResponse` 的循环是
      // `if (窗口<=0) { await _awaitWindow(sid); continue; }`，
      // 若把「已完成」的 completer 留在表里，后续 `_awaitWindow` 会立刻返回，
      // 这里就变成 100% CPU 的空转死循环（对端只是不读，不是一个可接受的代价）。
      if (identical(_windowWaiters[sid], c)) _windowWaiters.remove(sid);
      if (!c.isCompleted) c.complete();
    });
    return c.future;
  }
}

class _Stream {
  _Stream(this.id);
  // ignore: unused_field
  final int id;
  final Map<String, String> pseudo = <String, String>{};
  final Map<String, String> headers = <String, String>{};
  /// 尚未交付给 handler 的入站字节（BytesBuilder 游标缓冲）
  final BytesBuilder incoming = BytesBuilder(copy: false);
  /// 已通过窗口校验、准备交给 handler 的字节
  final BytesBuilder body = BytesBuilder(copy: false);
  /// 正在拼接的 HEADERS / CONTINUATION 分片
  final BytesBuilder headerBlock = BytesBuilder(copy: false);
  int buffered = 0;
  int recvWindow = _defaultWindow;
  int sendWindow = _defaultWindow;
  bool headersDone = false;
  bool endStream = false;
  bool dispatched = false;
}
