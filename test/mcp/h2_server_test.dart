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
}
