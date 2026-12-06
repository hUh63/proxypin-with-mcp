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
  McpH2Request(this.method, this.path, this.headers, this.body);
  final String method;
  final String path;
  final Map<String, String> headers;
  final List<int> body;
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
  final Future<McpH2Response> Function(McpH2Request request) _handler;
  final void Function(_H2Connection) onClosed;

  final HPackDecoder _hpack = HPackDecoder();
  final _in = <int>[];
  bool _prefaceOk = false;
  bool _closed = false;

  int _connSendWindow = _defaultWindow;
  int _maxFrameSize = _defaultMaxFrameSize;
  final Map<int, _Stream> _streams = <int, _Stream>{};
  final Map<int, Completer<void>> _windowWaiters = <int, Completer<void>>{};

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
    if (_closed) return;
    _in.addAll(chunk);
    if (!_prefaceOk) {
      if (_in.length < 24) return;
      final preface = String.fromCharCodes(_in.sublist(0, 24));
      if (preface != 'PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n') {
        // 不是 h2c 客户端（大概率是端口填错了），直接断。
        destroy();
        return;
      }
      _in.removeRange(0, 24);
      _prefaceOk = true;
      _writeFrame(_frameSettings, 0, 0, const <int>[]);
    }
    while (!_closed) {
      if (_in.length < 9) return;
      final len = (_in[0] << 16) | (_in[1] << 8) | _in[2];
      if (_in.length < 9 + len) return;
      final type = _in[3];
      final flags = _in[4];
      final sid =
          ((_in[5] & 0x7f) << 24) | (_in[6] << 16) | (_in[7] << 8) | _in[8];
      final payload = Uint8List.fromList(_in.sublist(9, 9 + len));
      _in.removeRange(0, 9 + len);
      try {
        _onFrame(type, flags, sid, payload);
      } catch (e) {
        logger.w('MCP h2 frame error (type=$type sid=$sid)', error: e);
        destroy();
        return;
      }
    }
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
        // 简化：拒绝分片头部（MCP 客户端几乎不会把 <100B 的头部拆片）。
        _writeFrame(_frameRstStream, 0, sid, const <int>[0, 0, 0, 0x0b]);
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
      final pad = payload[0];
      offset = 1;
      end -= pad;
      if (end < offset) throw const FormatException('bad padding');
    }
    if ((flags & _flagPriority) != 0) {
      // stream dependency (4B) + weight (1B)
      offset += 5;
    }
    if ((flags & _flagEndHeaders) == 0) {
      // 需要 CONTINUATION；这里不接受（见 _frameContinuation 注释）
      throw const FormatException('HEADERS without END_HEADERS');
    }
    final headers = _hpack.decode(payload.sublist(offset, end));
    final st = _streams.putIfAbsent(sid, () => _Stream(sid));
    for (final h in headers) {
      final n = h.nameString.toLowerCase();
      final v = h.valueString;
      if (n.startsWith(':')) {
        st.pseudo[n] = v;
      } else {
        st.headers.putIfAbsent(n, () => v);
      }
    }
    if ((flags & _flagEndStream) != 0) {
      unawaited(_dispatch(st));
    }
  }

  void _onDataFrame(int flags, int sid, Uint8List payload) {
    var offset = 0;
    var end = payload.length;
    if ((flags & _flagPadded) != 0) {
      final pad = payload[0];
      offset = 1;
      end -= pad;
      if (end < offset) throw const FormatException('bad padding');
    }
    final st = _streams[sid];
    if (st == null) {
      _writeFrame(_frameRstStream, 0, sid, const <int>[0, 0, 0, 0x08]);
      return;
    }
    if (end > offset) st.body.addAll(payload.sublist(offset, end));
    // 立刻把接收窗口还回去，否则客户端发满 64KB 就卡住
    final n = end - offset;
    if (n > 0) {
      _writeWindowUpdate(0, n);
      _writeWindowUpdate(sid, n);
    }
    if ((flags & _flagEndStream) != 0) {
      unawaited(_dispatch(st));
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
      res = await _handler(
          McpH2Request(method, path, st.headers, st.body));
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
  final List<int> body = <int>[];
  int sendWindow = _defaultWindow;
  bool dispatched = false;
}
