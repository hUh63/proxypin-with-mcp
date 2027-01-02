/*
 * resources/read 的 result 体编码 + flows 时间参数口径的回归测试。
 *
 * 1) resources/read 的 `contents[0].text` 是「资源内容自己的 JSON 文本」，
 *    在协议里又是一个 JSON 字符串 —— 与 tools/call 的 content[0].text 同一种
 *    双层编码。旧实现 `'text': jsonEncode(content)` 之后整棵树再 jsonEncode
 *    一次（proxypin://requests/latest 是 50 条完整请求，几百 KB，等于全量扫
 *    两遍 + 多留一份 N 字符临时串）。现在 `McpServer.resourceContentsBytes`
 *    用 `writeEscapedJson` 一次写出。这里盯住**转义正确性**：结果必须与
 *    「jsonEncode 两遍」逐值等价，且外层仍然是一份合法 JSON-RPC 响应。
 *
 * 2) flows 的 since_time / end_time 在 schema 里写着「ISO 或 epoch ms」，
 *    但旧实现只有 DateTime.tryParse：纯数字串解析失败返回 null，过滤条件被
 *    **静默忽略**（调用方以为筛掉了旧流量，其实拿到全量）。since_ms 更只
 *    在 history_id 分支被读，实时缓冲传了等于没传。这里钉住 epoch 两种写法
 *    与 schema 的声明。
 *
 * 不依赖 Flutter binding / 原生库，因此不打 integration 标签。
 */
import 'dart:convert';
import 'dart:io' as io;

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/mcp/protocol/mcp_tool.dart';
import 'package:proxypin/network/mcp/mcp_server.dart';

Future<io.HttpServer> _startRouteServer() async {
  final srv = await io.HttpServer.bind(io.InternetAddress.loopbackIPv4, 0);
  srv.listen(McpServer().handleRequest);
  return srv;
}

Future<({int statusCode, io.HttpHeaders headers, String text})> _post(
    io.HttpServer srv, String path, String body) async {
  final client = io.HttpClient();
  final req =
      await client.openUrl('POST', Uri.parse('http://127.0.0.1:${srv.port}$path'));
  req.headers.contentType = io.ContentType.json;
  req.write(body);
  final res = await req.close();
  final text = await res.transform(utf8.decoder).join();
  client.close();
  return (statusCode: res.statusCode, headers: res.headers, text: text);
}

/// 一条足够刁难转义的内容：引号、反斜杠、控制字符、Unicode、嵌套。
Map<String, dynamic> _trickyContent() => <String, dynamic>{
      'quote': 'he said "hi"',
      'backslash': 'C:\\temp\\new\\',
      'ctrl': 'a\nb\r\nc\td\u0008\u000ce\u0001f\u001fg',
      'unicode': '中文 ✅ 🚀 é',
      'nested': <String, dynamic>{
        'list': [1, 2.5, true, false, null, 'x"y\\z'],
        'empty': <String, dynamic>{},
      },
      'key-with-"quote"-and-\\backslash': 'value',
    };

void main() {
  group('resources/read：内容 JSON 与外层字符串转义合成一遍', () {
    test('与「jsonEncode 两遍」逐值等价', () {
      final content = _trickyContent();
      final bytes = McpServer.resourceContentsBytes(
          'proxypin://requests/latest', content);
      final decoded = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      final block = (decoded['contents'] as List).first as Map<String, dynamic>;
      expect(block['uri'], 'proxypin://requests/latest');
      expect(block['mimeType'], 'application/json');
      // 关键断言：text 解码后必须等于资源内容本身
      expect(jsonDecode(block['text'] as String), equals(content));

      final legacy = jsonDecode(jsonEncode({
        'contents': [
          {
            'uri': 'proxypin://requests/latest',
            'mimeType': 'application/json',
            'text': jsonEncode(content),
          }
        ],
      }));
      expect(decoded, equals(legacy));
    });

    test('列表型资源（请求列表）也等价', () {
      final content = <dynamic>[
        {'id': '1', 'url': 'https://a.example/x?q="1"', 'status': 200},
        {'id': '2', 'body': 'line1\nline2\t\\', 'ok': true},
      ];
      final bytes =
          McpServer.resourceContentsBytes('proxypin://requests/latest', content);
      final decoded = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      final block = (decoded['contents'] as List).first as Map;
      expect(jsonDecode(block['text'] as String), equals(content));
    });

    test('URI 里的引号与反斜杠不会破坏信封', () {
      const uri = 'proxypin://a"b\\c';
      final bytes = McpServer.resourceContentsBytes(uri, {'ok': true});
      final decoded = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      final block = (decoded['contents'] as List).first as Map;
      expect(block['uri'], uri);
      expect(jsonDecode(block['text'] as String), equals({'ok': true}));
    });

    test('标量与空内容都能编码', () {
      for (final value in <Object?>[
        null,
        0,
        -42,
        3.5,
        true,
        'a"b\\c\nd',
        <dynamic>[],
        <String, dynamic>{},
      ]) {
        final bytes = McpServer.resourceContentsBytes('proxypin://x', value);
        final decoded = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
        final text = ((decoded['contents'] as List).first as Map)['text'] as String;
        expect(jsonDecode(text), equals(value), reason: 'value=$value');
      }
    });

    test('经 HTTP 的 resources/read 仍是一份合法 JSON-RPC 响应', () async {
      final srv = await _startRouteServer();
      try {
        final res = await _post(
          srv,
          '/mcp',
          jsonEncode({
            'jsonrpc': '2.0',
            'id': 9,
            'method': 'resources/read',
            'params': {'uri': 'proxypin://requests/latest'},
          }),
        );
        expect(res.statusCode, 200);
        final envelope = jsonDecode(res.text) as Map<String, dynamic>;
        expect(envelope['jsonrpc'], '2.0');
        expect(envelope['id'], 9);
        final result = envelope['result'] as Map<String, dynamic>;
        final block = (result['contents'] as List).first as Map;
        expect(block['uri'], 'proxypin://requests/latest');
        // _PreEncodedJson 快路径经过 _encodeJsonCached 拼信封后，text 仍然
        // 是一段能解开的 JSON 文本（测试里抓包容器为空 → 列表）
        expect(jsonDecode(block['text'] as String), isA<List>());
      } finally {
        await srv.close();
      }
    });
  });

  group('flows 时间参数：ISO 与 epoch 同一口径', () {
    test('parseTimeArg 认 ISO、epoch 毫秒与 epoch 秒', () {
      // ISO（本地时间，与 DateTime.tryParse 同口径）
      expect(McpServer.parseTimeArg('2024-05-01T10:00:00'),
          equals(DateTime(2024, 5, 1, 10)));
      // 带空格的写法也认（旧行为保留）
      expect(McpServer.parseTimeArg('2024-05-01 10:00:00'),
          equals(DateTime(2024, 5, 1, 10)));

      // 13 位 epoch 毫秒
      expect(
        McpServer.parseTimeArg('1700000000000')?.millisecondsSinceEpoch,
        1700000000000,
      );
      // 两端空白不影响
      expect(
        McpServer.parseTimeArg('  1700000000000  ')?.millisecondsSinceEpoch,
        1700000000000,
      );
      // 10 位 epoch 秒：乘 1000 后与毫秒同瞬间
      expect(
        McpServer.parseTimeArg('1700000000')?.millisecondsSinceEpoch,
        1700000000000,
      );
    });

    test('非法/空输入返回 null（不抛异常、不猜成 0）', () {
      expect(McpServer.parseTimeArg(null), isNull);
      expect(McpServer.parseTimeArg(''), isNull);
      expect(McpServer.parseTimeArg('   '), isNull);
      expect(McpServer.parseTimeArg('not-a-time'), isNull);
      expect(McpServer.parseTimeArg('x2024'), isNull);
    });

    test('flows 的 schema 声明了 since_ms，且 since_time 写明支持 epoch', () {
      final tools = McpServer().getTools();
      final flows = tools.firstWhere((t) => t['name'] == 'flows',
          orElse: () => throw StateError('flows 不在 tools/list 里'));
      final props = ((flows['inputSchema'] as Map)['properties']) as Map;
      expect(props.containsKey('since_ms'), isTrue,
          reason: 'since_ms 的实现一直被读，schema 里却没声明');
      expect(props.containsKey('since_time'), isTrue);
      expect((props['since_time'] as Map)['description'], contains('epoch'));
      expect((props['since_ms'] as Map)['type'], 'integer');
    });

    test('flows 带 since_ms / since_time 调用不会被参数校验拒掉', () async {
      final srv = await _startRouteServer();
      try {
        for (final args in <Map<String, dynamic>>[
          {'since_time': '1700000000000', 'limit': 5},
          {'since_time': 1700000000000, 'limit': 5},
          {'since_ms': 1700000000000, 'limit': 5},
        ]) {
          final res = await _post(
            srv,
            '/mcp',
            jsonEncode({
              'jsonrpc': '2.0',
              'id': 11,
              'method': 'tools/call',
              'params': {'name': 'flows', 'arguments': args},
            }),
          );
          expect(res.statusCode, 200, reason: '$args');
          final envelope = jsonDecode(res.text) as Map<String, dynamic>;
          final result = envelope['result'] as Map;
          expect(result['isError'], isNot(true), reason: '$args');
          final inner =
              ((result['content'] as List).first as Map)['text'] as String;
          final payload = jsonDecode(inner) as Map;
          expect(payload['error'], isNull, reason: '$args -> $payload');
          expect(payload['requests'], isA<List>(), reason: '$args');
        }
      } finally {
        await srv.close();
      }
    });
  });

  group('mcpRequireInt：漏传坐标不再静默变成 0', () {
    test('合法值返回整数（字符串写法也认）', () {
      expect(mcpRequireInt(720, 'x'), 720);
      expect(mcpRequireInt('720', 'x'), 720);
      expect(mcpRequireInt(3.9, 'x'), 3);
    });

    test('缺失 / 非法一律抛 ToolException，而不是返回 0', () {
      for (final bad in <Object?>[null, '', 'abc', <int>[], {'a': 1}]) {
        expect(() => mcpRequireInt(bad, 'x'), throwsA(isA<ToolException>()),
            reason: 'value=$bad');
      }
    });
  });
}
