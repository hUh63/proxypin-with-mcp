/**
 * h2c（明文 HTTP/2 prior knowledge）服务端的帧级对打测试。
 *
 * 用最小手写客户端（preface + SETTINGS + HEADERS + DATA）验证：
 *   1) 正常请求能拿到 :status 200 与正确 body（HPACK 静态表 :status 200 = 0x88）；
 *   2) 非 h2 客户端（preface 不对）会被直接断开；
 *   3) 空 body 的响应也能正常收尾（DATA + END_STREAM）；
 *   4) PING 会回 ACK。
 *
 * 不依赖 McpServer（用假 handler），所以不需要 ServicesBinding。
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/http/h2/hpack/hpack.dart';
import 'package:proxypin/network/mcp/mcp_h2_server.dart';

const _preface = 'PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n';

Uint8List _frame(int type, int flags, int sid, List<int> payload) {
  final len = payload.length;
  final header = <int>[
    (len >> 16) & 0xff,
    (len >> 8) & 0xff,
    len & 0xff,
    type,
    flags,
    (sid >> 24) & 0x7f,
    (sid >> 16) & 0xff,
    (sid >> 8) & 0xff,
    sid & 0xff,
  ];
  return Uint8List.fromList([...header, ...payload]);
}

List<int> _literal(String name, String value) {
  final n = utf8.encode(name);
  final v = utf8.encode(value);
  return <int>[0x00, n.length, ...n, v.length, ...v];
}

class _FrameSink {
  _FrameSink(this.socket);
  final Socket socket;
  final _buf = <int>[];

  final List<({int type, int flags, int sid, Uint8List payload})> frames = [];

  void feed(Uint8List chunk) {
    _buf.addAll(chunk);
    while (true) {
      if (_buf.length < 9) return;
      final len = (_buf[0] << 16) | (_buf[1] << 8) | _buf[2];
      if (_buf.length < 9 + len) return;
      frames.add((
        type: _buf[3],
        flags: _buf[4],
        sid: ((_buf[5] & 0x7f) << 24) |
            (_buf[6] << 16) |
            (_buf[7] << 8) |
            _buf[8],
        payload: Uint8List.fromList(_buf.sublist(9, 9 + len)),
      ));
      _buf.removeRange(0, 9 + len);
    }
  }
}

Future<({McpH2Server server, _FrameSink sink, Socket socket})> _connect(
    Future<McpH2Response> Function(McpH2Request) handler) async {
  final server = McpH2Server(handler: handler);
  await server.start(InternetAddress.loopbackIPv4, 0);
  final socket = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
  final sink = _FrameSink(socket);
  socket.listen(sink.feed, onError: (_) {}, onDone: () {});
  socket.add(utf8.encode(_preface));
  socket.add(_frame(0x4, 0, 0, const <int>[])); // SETTINGS (空)
  await socket.flush();
  return (server: server, sink: sink, socket: socket);
}

Future<void> _waitFor(bool Function() cond, {int ms = 3000}) async {
  final deadline = DateTime.now().add(Duration(milliseconds: ms));
  while (DateTime.now().isBefore(deadline)) {
    if (cond()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('timeout waiting for condition');
}

void main() {
  test('POST /mcp 走完整帧流程，返回 200 + JSON body', () async {
    final ctx = await _connect((req) async {
      return McpH2Response.json(
          200, jsonEncode({'method': req.method, 'path': req.path, 'ok': true}));
    });
    const sid = 1;
    final headers = <int>[
      ..._literal(':method', 'POST'),
      ..._literal(':path', '/mcp'),
      ..._literal(':scheme', 'http'),
      ..._literal(':authority', 'localhost'),
      ..._literal('content-type', 'application/json'),
    ];
    ctx.socket.add(_frame(0x1, 0x4, sid, headers)); // HEADERS + END_HEADERS
    ctx.socket.add(_frame(0x0, 0x1, sid, utf8.encode('{"jsonrpc":"2.0"}'))); // DATA + END_STREAM
    await ctx.socket.flush();

    await _waitFor(() => ctx.sink.frames.any((f) => f.type == 0x0 && f.sid == sid));
    final data = ctx.sink.frames.lastWhere((f) => f.type == 0x0 && f.sid == sid);
    expect((data.flags & 0x1), 0x1, reason: 'END_STREAM 必须置位');
    final body = utf8.decode(data.payload);
    expect(body, contains('"method":"POST"'));
    expect(body, contains('"path":"/mcp"'));

    // 响应头里必须能解出 :status 200
    final hdr = ctx.sink.frames.firstWhere((f) => f.type == 0x1 && f.sid == sid);
    final decoded = HPackDecoder().decode(hdr.payload);
    final status = decoded.firstWhere((h) => h.nameString == ':status');
    expect(status.valueString, '200');

    ctx.socket.destroy();
    await ctx.server.stop();
  });

  test('PING 回 ACK 且 payload 原样带回', () async {
    final ctx = await _connect((req) async => McpH2Response.json(200, '{}'));
    ctx.socket.add(_frame(0x6, 0, 0, const [1, 2, 3, 4, 5, 6, 7, 8]));
    await ctx.socket.flush();
    await _waitFor(() => ctx.sink.frames.any((f) => f.type == 0x6 && (f.flags & 0x1) != 0));
    final ack = ctx.sink.frames.firstWhere((f) => f.type == 0x6 && (f.flags & 0x1) != 0);
    expect(ack.payload, [1, 2, 3, 4, 5, 6, 7, 8]);
    ctx.socket.destroy();
    await ctx.server.stop();
  });

  test('非 h2 客户端（preface 不对）会被断开', () async {
    final server = McpH2Server(handler: (req) async => McpH2Response.json(200, '{}'));
    await server.start(InternetAddress.loopbackIPv4, 0);
    final socket = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
    var closed = false;
    socket.listen((_) {}, onError: (_) {}, onDone: () => closed = true);
    socket.add(utf8.encode('GET / HTTP/1.1\r\nHost: x\r\n\r\n'));
    await socket.flush();
    await _waitFor(() => closed, ms: 3000);
    socket.destroy();
    await server.stop();
  });

  test('空 body 响应用一个空 DATA + END_STREAM 收尾', () async {
    final ctx = await _connect((req) async => McpH2Response(202, const <int>[]));
    const sid = 3;
    ctx.socket.add(_frame(0x1, 0x5, sid, [_literal(':method', 'POST'), _literal(':path', '/mcp')].expand((e) => e).toList()));
    await ctx.socket.flush();
    await _waitFor(() => ctx.sink.frames.any((f) => f.type == 0x0 && f.sid == sid));
    final data = ctx.sink.frames.firstWhere((f) => f.type == 0x0 && f.sid == sid);
    expect(data.payload, isEmpty);
    expect((data.flags & 0x1), 0x1);
    ctx.socket.destroy();
    await ctx.server.stop();
  });

  test('HEADERS + CONTINUATION 分片拼接后正常派发，不直接 RST', () async {
    final ctx = await _connect((req) async {
      return McpH2Response.json(200, jsonEncode({'ok': req.path, 'len': req.body.length}));
    });
    const sid = 5;
    final headers = <int>[
      ..._literal(':method', 'POST'),
      ..._literal(':path', '/mcp'),
      ..._literal('content-type', 'application/json'),
    ];
    final cut = headers.length ~/ 2;
    ctx.socket.add(_frame(0x1, 0x0, sid, headers.sublist(0, cut))); // HEADERS, 无 END_HEADERS / 无 END_STREAM
    ctx.socket.add(_frame(0x9, 0x4, sid, headers.sublist(cut))); // CONTINUATION + END_HEADERS
    ctx.socket.add(_frame(0x0, 0x1, sid, utf8.encode('{"jsonrpc":"2.0"}')));
    await ctx.socket.flush();

    await _waitFor(() => ctx.sink.frames.any((f) => f.type == 0x0 && f.sid == sid));
    expect(ctx.sink.frames.where((f) => f.type == 0x3 && f.sid == sid), isEmpty,
        reason: '分片头部不应导致 RST_STREAM');
    final data = ctx.sink.frames.lastWhere((f) => f.type == 0x0 && f.sid == sid);
    expect(jsonDecode(utf8.decode(data.payload))['ok'], '/mcp');
    expect(jsonDecode(utf8.decode(data.payload))['len'], '{"jsonrpc":"2.0"}'.length);
    ctx.socket.destroy();
    await ctx.server.stop();
  });

  test('WINDOW_UPDATE 按已交付字节回送，与请求 body 长度一致', () async {
    final ctx = await _connect((req) async => McpH2Response.json(200, '{}'));
    const sid = 7;
    final body = utf8.encode('{"data":"' + ('x' * 4096) + '"}');
    ctx.socket.add(_frame(0x1, 0x4, sid, [..._literal(':method', 'POST'), ..._literal(':path', '/mcp')]));
    ctx.socket.add(_frame(0x0, 0x1, sid, body));
    await ctx.socket.flush();

    await _waitFor(() => ctx.sink.frames.any((f) => f.type == 0x0 && f.sid == sid));
    int inc(int sidFilter) => ctx.sink.frames
        .where((f) => f.type == 0x8 && f.sid == sidFilter)
        .fold<int>(0, (sum, f) => sum + (((f.payload[0] & 0x7f) << 24) |
            (f.payload[1] << 16) | (f.payload[2] << 8) | f.payload[3]));
    expect(inc(0), body.length);
    expect(inc(sid), body.length);
    ctx.socket.destroy();
    await ctx.server.stop();
  });

  test('响应头长度 >127 字节时 HPACK 整数仍能正确解码', () async {
    // 回归：旧实现把字符串长度写成 `len & 0x7f`，长度一旦 ≥128 就被截断
    // （最高位还是 Huffman 标志位），对端按声明的长度读走的字节数和实际写入的
    // 对不上 —— 整块 HPACK 从这里开始错位，连接上的后续响应全部解不出来。
    final longValue = 'v' * 300;
    final ctx = await _connect((req) async => McpH2Response(
          200,
          utf8.encode('{}'),
          headers: <String, String>{'x-long': longValue},
        ));
    const sid = 9;
    ctx.socket.add(_frame(0x1, 0x4, sid, [..._literal(':method', 'POST'), ..._literal(':path', '/mcp')]));
    ctx.socket.add(_frame(0x0, 0x1, sid, utf8.encode('{"jsonrpc":"2.0"}')));
    await ctx.socket.flush();

    await _waitFor(() => ctx.sink.frames.any((f) => f.type == 0x0 && f.sid == sid));
    final hdr = ctx.sink.frames.firstWhere((f) => f.type == 0x1 && f.sid == sid);
    final decoded = HPackDecoder().decode(hdr.payload);
    expect(decoded.firstWhere((h) => h.nameString == 'x-long').valueString, longValue,
        reason: '300 字节的头值必须完整解出，不能因为长度字段被截断而错位');
    expect(decoded.firstWhere((h) => h.nameString == 'content-length').valueString, '2');
    ctx.socket.destroy();
    await ctx.server.stop();
  });

  test('CONTINUATION 洪水（头部块超限）会被 RST_STREAM(ENHANCE_YOUR_CALM)', () async {
    // 回归：头部块此前没有上限，「不给 END_HEADERS 一直续片」可以把整条连接
    // 变成内存无底洞（CONTINUATION flood）。
    final ctx = await _connect((req) async => McpH2Response.json(200, '{}'));
    const sid = 11;
    ctx.socket.add(_frame(0x1, 0x0, sid, _literal(':method', 'POST'))); // 无 END_HEADERS
    final chunk = List<int>.filled(16384, 0);
    for (var i = 0; i < 5; i++) {
      ctx.socket.add(_frame(0x9, 0x0, sid, chunk)); // CONTINUATION，累计 80KB > 64KB
    }
    ctx.socket.add(_frame(0x9, 0x4, sid, const <int>[])); // 最后一片带 END_HEADERS
    await ctx.socket.flush();

    await _waitFor(() => ctx.sink.frames.any((f) => f.type == 0x3 && f.sid == sid));
    final rst = ctx.sink.frames.firstWhere((f) => f.type == 0x3 && f.sid == sid);
    expect(rst.payload.sublist(0, 4), [0, 0, 0, 0x0b],
        reason: '超限应回 ENHANCE_YOUR_CALM');
    ctx.socket.destroy();
    await ctx.server.stop();
  });

  test('服务端首个 SETTINGS 通告 SETTINGS_MAX_HEADER_LIST_SIZE = 65536', () async {
    final ctx = await _connect((req) async => McpH2Response.json(200, '{}'));
    await _waitFor(() => ctx.sink.frames.any((f) => f.type == 0x4 && (f.flags & 0x1) == 0));
    final srv = ctx.sink.frames.firstWhere((f) => f.type == 0x4 && (f.flags & 0x1) == 0);
    expect(srv.sid, 0);
    // id(2B)=0x0006 SETTINGS_MAX_HEADER_LIST_SIZE, value(4B)=0x00010000=65536
    expect(srv.payload, [0x00, 0x06, 0x00, 0x01, 0x00, 0x00],
        reason: '本地头部块上限是 64KB，应提前通告给对端');
    ctx.socket.destroy();
    await ctx.server.stop();
  });

  test('对端 SETTINGS_INITIAL_WINDOW_SIZE 作用到每条流的发送窗口（不是连接窗口）', () async {
    // 回归：旧实现把 delta 加到连接级 _connSendWindow 上，流级窗口恒为 65535。
    // 这里对端只给每条流 1000 字节额度：正确实现下两条流各能发 1000（共 2000，
    // 因为连接窗口仍是 65535）；旧实现下连接窗口被改成 1000，两条流一共只能
    // 发 1000 —— 差值正好把 bug 暴露出来。
    final ctx = await _connect((req) async {
      // 每条流回 8KB（远大于 1000 的流级额度）
      return McpH2Response(200, List<int>.filled(8192, 0x61));
    });
    final settings = <int>[
      0x00, 0x04, // SETTINGS_INITIAL_WINDOW_SIZE
      0x00, 0x00, 0x03, 0xE8, // 1000
    ];
    ctx.socket.add(_frame(0x4, 0x0, 0, settings));
    for (final sid in [1, 3]) {
      ctx.socket.add(_frame(0x1, 0x4, sid, [..._literal(':method', 'POST'), ..._literal(':path', '/mcp')]));
      ctx.socket.add(_frame(0x0, 0x1, sid, utf8.encode('{"jsonrpc":"2.0"}')));
    }
    await ctx.socket.flush();

    // 两条流都能发出第一段 DATA（各 1000 字节）
    await _waitFor(() =>
        ctx.sink.frames.any((f) => f.type == 0x0 && f.sid == 1) &&
        ctx.sink.frames.any((f) => f.type == 0x0 && f.sid == 3));
    int sent(int sid) => ctx.sink.frames
        .where((f) => f.type == 0x0 && f.sid == sid)
        .fold<int>(0, (sum, f) => sum + f.payload.length);
    expect(sent(1), 1000, reason: '流 1 的额度应是 SETTINGS 声明的 1000');
    expect(sent(3), 1000, reason: '流 3 也应独立拥有 1000（不是和流 1 共享连接窗口）');
    expect(sent(1) + sent(3), 2000, reason: '旧实现会把连接窗口压到 1000，两流合计只能 1000');

    // 连接窗口没被这次 SETTINGS 动过：再给流 1 一次 WINDOW_UPDATE 应能继续发
    ctx.socket.add(_frame(0x8, 0, 1, const [0x00, 0x00, 0x03, 0xE8])); // +1000
    await ctx.socket.flush();
    await _waitFor(() => sent(1) >= 2000);
    expect(sent(1), 2000);
    ctx.socket.destroy();
    await ctx.server.stop();
  });

  test('SETTINGS_INITIAL_WINDOW_SIZE 超过 2^31-1 → GOAWAY(FLOW_CONTROL_ERROR)', () async {
    // RFC 9113 §6.9.2：该值大于 2^31-1 必须按连接错误 FLOW_CONTROL_ERROR(0x3) 处理
    final ctx = await _connect((req) async => McpH2Response.json(200, '{}'));
    ctx.socket.add(_frame(0x4, 0x0, 0, const [
      0x00, 0x04,
      0x80, 0x00, 0x00, 0x00, // 0x80000000 = 2^31
    ]));
    await ctx.socket.flush();
    await _waitFor(() => ctx.sink.frames.any((f) => f.type == 0x7));
    final goaway = ctx.sink.frames.firstWhere((f) => f.type == 0x7);
    expect(goaway.payload.sublist(4, 8), [0, 0, 0, 0x03],
        reason: 'GOAWAY 的 error code 必须是 FLOW_CONTROL_ERROR');
    ctx.socket.destroy();
    await ctx.server.stop();
  });
}
