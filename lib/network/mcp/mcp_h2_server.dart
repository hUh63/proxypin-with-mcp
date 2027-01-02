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
const int _settingMaxHeaderListSize = 0x6;

/// GOAWAY / RST_STREAM 错误码（RFC 9113 §7）
const int _errProtocol = 0x1;
const int _errFlowControl = 0x3;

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

  /// 对端在 SETTINGS 里声明的 `SETTINGS_INITIAL_WINDOW_SIZE`（默认 65535）。
  ///
  /// 它是**流级**发送窗口的初始值：所有新开的流都以它为初值，对端后来改动这个
  /// 值时，差值要按 RFC 9113 §6.9.2 作用到每一条已经存在的流上（见 [_onFrame]
  /// 的 SETTINGS 分支）。连接级窗口 `_connSendWindow` 只受 WINDOW_UPDATE 影响。
  int _peerInitialWindowSize = _defaultWindow;
  final Map<int, _Stream> _streams = <int, _Stream>{};
  final Map<int, Completer<void>> _windowWaiters = <int, Completer<void>>{};

  /// 等待窗口更新的兜底定时器，与 [_windowWaiters] 一一对应。
  ///
  /// 旧实现 `Timer(30s, ...)` 从不 cancel：对端正常回 WINDOW_UPDATE 之后这个
  /// 定时器仍然挂着，最坏情况每个被流控卡住的流都留一个 30 秒的悬挂 Timer
  /// （闭包还钉住连接对象）。现在 waiter 一结束就取消对应定时器。
  final Map<int, Timer> _windowTimers = <int, Timer>{};

  /// 已经回了 RST_STREAM/GOAWAY、正在等 flush 结束再断连接：期间不再处理任何帧
  bool _closing = false;

  /// 单流头部块（HEADERS + CONTINUATION 累计）上限。
  ///
  /// RFC 9113 没有硬上限，服务端必须自己设：否则「发一个不带头 END_HEADERS 的
  /// HEADERS，然后无限续 CONTINUATION」可以把整条连接变成一个无底洞
  /// （CONTINUATION flood），内存只涨不落。
  static const int _maxHeaderBlockBytes = 64 * 1024;

  /// 单请求体上限。MCP 的 JSON-RPC body 是 KB 级，16MB 已经非常宽松；
  /// 超过就 RST_STREAM，不再往 `_Stream.body` 里堆字节。
  static const int _maxBodyBytes = 16 * 1024 * 1024;

  /// 单连接并发流上限（含还没 dispatch 的半成品流）。
  static const int _maxConcurrentStreams = 128;

  /// ENHANCE_YOUR_CALM = 0x0b：资源耗尽类拒绝统一用它。
  static const List<int> _calmRst = <int>[0, 0, 0, 0x0b];

  /// 我们发出的 SETTINGS 载荷：把本地硬限制（[_maxHeaderBlockBytes]）作为
  /// `SETTINGS_MAX_HEADER_LIST_SIZE(0x6)` 提前告诉对端 —— RFC 9113 §6.5.2 里
  /// 它只是「建议值」，但通告了对方就不会先轰轰烈烈发 1MB 头部再吃一发
  /// RST_STREAM。用常量拼字节，保证通告值与本地判定上限永远同步。
  static const List<int> _ourSettings = <int>[
    (_settingMaxHeaderListSize >> 8) & 0xff,
    _settingMaxHeaderListSize & 0xff,
    (_maxHeaderBlockBytes >> 24) & 0xff,
    (_maxHeaderBlockBytes >> 16) & 0xff,
    (_maxHeaderBlockBytes >> 8) & 0xff,
    _maxHeaderBlockBytes & 0xff,
  ];

  void start() {
    _socket.listen(_onData, onError: (Object e) => destroy(), onDone: destroy);
  }

  void destroy() {
    if (_closed) return;
    _closed = true;
    try {
      _socket.destroy();
    } catch (_) {}
    for (final t in _windowTimers.values) {
      t.cancel();
    }
    _windowTimers.clear();
    for (final c in _windowWaiters.values) {
      if (!c.isCompleted) c.complete();
    }
    _windowWaiters.clear();
    onClosed(this);
  }

  /// 结束某个流的窗口等待：完成 waiter 并取消兜底定时器。
  /// 所有完成路径（WINDOW_UPDATE / RST_STREAM / 定时器自己）都必须走这里，
  /// 否则 30 秒的兜底 Timer 会空挂到超时点。
  void _releaseWaiter(int sid, {bool complete = true}) {
    _windowTimers.remove(sid)?.cancel();
    final w = _windowWaiters.remove(sid);
    if (complete && w != null && !w.isCompleted) w.complete();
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
        // 首帧 SETTINGS 带着 MAX_HEADER_LIST_SIZE（见 [_ourSettings]）
        _writeFrame(_frameSettings, 0, 0, _ourSettings);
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
  void _failConnection(int sid, {int code = _errProtocol}) {
    if (_closed || _closing) return;
    _closing = true;
    try {
      if (sid != 0) {
        // 流级错误先回 RST_STREAM（连接错误码传 code 时同样带上）
        _writeFrame(
            _frameRstStream, 0, sid, <int>[0, 0, 0, code & 0xff]);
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
        code & 0xff,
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
        // RFC 9113 §6.5：SETTINGS 必须挂在 stream 0 上，且长度是 6 的倍数
        if (sid != 0 || payload.length % 6 != 0) {
          _failConnection(0, code: _errProtocol);
          return;
        }
        // 对端声明它愿意收到的最大帧与初始窗口
        for (var i = 0; i + 6 <= payload.length; i += 6) {
          final id = (payload[i] << 8) | payload[i + 1];
          final value = (payload[i + 2] << 24) |
              (payload[i + 3] << 16) |
              (payload[i + 4] << 8) |
              payload[i + 5];
          if (id == _settingInitialWindowSize) {
            // RFC 9113 §6.9.2：超过 2^31-1 的值必须按连接错误 FLOW_CONTROL_ERROR 处理
            if (value > 0x7fffffff) {
              _failConnection(0, code: _errFlowControl);
              return;
            }
            // 关键：SETTINGS_INITIAL_WINDOW_SIZE 改的是**每一条流的发送窗口**，
            // 差值 = 新值 - 旧值，并按 RFC 9113 §6.9.2 作用到所有已存在的流
            // （新流的初值见 _onHeaders 里的 `sendWindow = _peerInitialWindowSize`）。
            //
            // 旧实现把 delta 加到了**连接级** `_connSendWindow` 上：既改错了对象
            // （连接窗口只由 WINDOW_UPDATE 调整），又把流级窗口留在常量 65535
            // 不动 —— 对端把初始窗口调小（很常见，比如 64KB→16KB）时我们照样按
            // 65535 往里灌，直接违反流控；调大时又白白少发。
            final delta = value - _peerInitialWindowSize;
            _peerInitialWindowSize = value;
            if (delta != 0) {
              for (final st in _streams.values) {
                // 允许变成负数：RFC 要求发送方**跟踪负窗口**并在收到
                // WINDOW_UPDATE 补回正值之前不得发送流控帧（clamp 到 0 反而会让
                // 我们多发对方装不下的数据）。`_sendResponse` 用 `sendWindow <= 0`
                // 判定禁发，负值天然被挡住。
                st.sendWindow += delta;
              }
            }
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
        _releaseWaiter(sid);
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
        _releaseWaiter(sid);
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
    var st = _streams[sid];
    if (st == null) {
      // 并发流上限：客户端可以开无限多个半成品流（只发 HEADERS 不发 END_STREAM
      // 也不发 DATA），每个都占着 Buffer，没有上限就是内存放大器。
      if (_streams.length >= _maxConcurrentStreams) {
        _writeFrame(_frameRstStream, 0, sid, _calmRst);
        return;
      }
      st = _streams[sid] = _Stream(sid)..sendWindow = _peerInitialWindowSize;
    }
    final chunk = Uint8List.sublistView(payload, offset, end);
    if (st.headerBlock.length + chunk.length > _maxHeaderBlockBytes) {
      // 头部块超限：丢掉这个流，不再累加 CONTINUATION
      _streams.remove(sid);
      _writeFrame(_frameRstStream, 0, sid, _calmRst);
      return;
    }
    st.headerBlock.add(chunk);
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
    if (st.headerBlock.length + payload.length > _maxHeaderBlockBytes) {
      // CONTINUATION flood：只发续片不给 END_HEADERS 就能无限涨内存
      _streams.remove(sid);
      _writeFrame(_frameRstStream, 0, sid, _calmRst);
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
      // 请求体上限：窗口机制只限制「速度」，不限制「总量」——对端只要一边发
      // 一边读 WINDOW_UPDATE 就能把 body 堆到内存耗尽。
      if (st.received + n > _maxBodyBytes) {
        _streams.remove(sid);
        _writeFrame(_frameRstStream, 0, sid, _calmRst);
        return;
      }
      st.received += n;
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

  /// HPACK 整数字面量编码（RFC 7541 §5.1）。
  ///
  /// 旧实现把长度直接写成 `len & 0x7f`：小于 127 时凑巧正确，一旦超过 127 就被
  /// 截断（而且最高位是 Huffman 标志位，不能当长度位用）→ 对端按声明的长度读
  /// 走的字节数和实际写进去的对不上，从此整块 HPACK 解码错位、整条连接报废。
  /// 这里按规范写「前缀全 1 + 续字节」的多字节形式。
  static List<int> _hpackInt(int value, int prefixBits) {
    final maxPrefix = (1 << prefixBits) - 1;
    if (value < maxPrefix) return <int>[value];
    final out = <int>[maxPrefix];
    var v = value - maxPrefix;
    while (v >= 128) {
      out.add((v & 0x7f) | 0x80);
      v >>= 7;
    }
    out.add(v);
    return out;
  }

  /// HPACK: literal header field without indexing, new name
  static List<int> _literal(String name, String value) {
    final n = ascii.encode(name.toLowerCase());
    final v = utf8.encode(value);
    return <int>[
      0x00,
      ..._hpackInt(n.length, 7),
      ...n,
      ..._hpackInt(v.length, 7),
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
    _windowTimers[sid] = Timer(const Duration(seconds: 30), () {
      _windowTimers.remove(sid);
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
  /// 该流累计收到的 DATA 字节（用于 [_maxBodyBytes] 判定）
  int received = 0;
  int recvWindow = _defaultWindow;
  int sendWindow = _defaultWindow;
  bool headersDone = false;
  bool endStream = false;
  bool dispatched = false;
}
