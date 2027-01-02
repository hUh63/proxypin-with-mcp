/*
 * tools/call 结果体的单遍转义编码回归测试。
 *
 * 背景：MCP 要求 `tools/call` 的 `content[0].text` 是「工具结果自己的 JSON 文本」，
 * 于是旧实现先 `jsonEncode(result)` 得到 N 个字符，再让外层响应的 `jsonEncode`
 * 把这段文本逐字符转义第二遍（JSON 里引号密度约 1/3，输出还要再涨三成多）。
 * 现在 `McpServer.toolCallResultBytes` 把「内层 JSON 编码」和「外层字符串转义」
 * 合成一遍写出，外层 `_encodeJsonCached` 直接按字节拼信封。
 *
 * 这里要盯住的就是**转义正确性**：一旦 `"` / `\` / 控制字符的合成规则写错，
 * 客户端解出来的就是错的 JSON（上一次的教训是双层转义写成单层）。
 *
 * 另外覆盖三处 POST 分派合并后的行为差异（原来是三份逐行拷贝）：
 *   - 非对象/非数组 body 在 /mcp 与 /messages 都回 400 + -32600（Streamable 曾回 200）；
 *   - /messages 也带完整 CORS 头（Allow-Methods / Expose-Headers）；
 *   - JSON-RPC 批量里的 tools/call 仍能还原。
 *
 * 不依赖 Flutter binding / 原生库，因此不打 integration 标签。
 */
import 'dart:convert';
import 'dart:io' as io;

import 'package:flutter_test/flutter_test.dart';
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

/// 一条足够刁难转义的结果：引号、反斜杠、各种控制字符、Unicode、嵌套、数字。
Map<String, dynamic> _trickyResult() => <String, dynamic>{
      'plain': 'hello',
      'quote': 'he said "hi"',
      'backslash': 'C:\\temp\\new\\',
      'ctrl': 'a\nb\r\nc\td\u0008\u000ce\u0001f\u001fg',
      'unicode': '中文 ✅ 🚀 é',
      'nested': <String, dynamic>{
        'list': [1, 2.5, true, false, null, 'x"y\\z'],
        'empty_map': <String, dynamic>{},
        'deep': <String, dynamic>{
          'k': 'v\\',
        },
      },
      'key-with-"quote"-and-\backslash': 'value',
      'numbers': [0, -1, 3.14, 1000000],
    };

void main() {
  group('toolCallResultBytes：内层 JSON + 外层转义合成一遍', () {
    test('与「两次 jsonEncode」的结果逐值等价', () {
      final result = _trickyResult();
      final text = utf8.decode(McpServer.toolCallResultBytes(result, isError: false));

      final decoded = jsonDecode(text) as Map<String, dynamic>;
      final content = decoded['content'] as List;
      expect(content, hasLength(1), reason: 'content 只能有一段 text');
      final block = content.first as Map<String, dynamic>;
      expect(block['type'], 'text');
      final inner = block['text'] as String;

      // 关键断言：内层文本解码后必须与原始结果完全一致
      expect(jsonDecode(inner), equals(result));

      // 与旧实现的语义做交叉验证（旧实现是 jsonEncode 两遍）
      final legacy = jsonEncode({
        'content': [
          {
            'type': 'text',
            'text': jsonEncode(result),
          }
        ],
      });
      expect(decoded, equals(jsonDecode(legacy)));
      expect(decoded.containsKey('isError'), isFalse);
    });

    test('isError 写在信封外层，形状与旧实现一致', () {
      final text = utf8.decode(
          McpServer.toolCallResultBytes({'error': 'boom'}, isError: true));
      final decoded = jsonDecode(text) as Map<String, dynamic>;
      expect(decoded['isError'], isTrue);
      final block = (decoded['content'] as List).first as Map<String, dynamic>;
      expect(jsonDecode(block['text'] as String), equals({'error': 'boom'}));
    });

    test('标量与空结果都能编码（null / 数字 / 字符串 / 空容器）', () {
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
        final text =
            utf8.decode(McpServer.toolCallResultBytes(value, isError: false));
        final decoded = jsonDecode(text) as Map<String, dynamic>;
        final inner =
            ((decoded['content'] as List).first as Map)['text'] as String;
        expect(jsonDecode(inner), equals(value), reason: 'value=$value');
      }
    });

    test('控制字符走 \\u00XX 合成转义，不会被写成裸字符', () {
      final text = utf8.decode(
          McpServer.toolCallResultBytes('a\u0001b', isError: false));
      // 外层字符串里应该是 \\u0001（反斜杠被外层再转义一次）
      expect(text.contains(r'\\u0001'), isTrue, reason: text);
      final inner = (((jsonDecode(text) as Map)['content'] as List).first
          as Map)['text'] as String;
      expect(jsonDecode(inner), equals('a\u0001b'));
    });
  });

  group('统一后的 POST 分派（/mcp 与 /messages）', () {
    late io.HttpServer srv;
    setUp(() async => srv = await _startRouteServer());
    tearDown(() async => await srv.close());

    test('tools/call 经 HTTP 回来仍能还原成结果对象', () async {
      final res = await _post(
        srv,
        '/mcp',
        jsonEncode({
          'jsonrpc': '2.0',
          'id': 7,
          'method': 'tools/call',
          'params': {
            'name': 'calculator',
            'arguments': {'op': 'add', 'a': 2, 'b': 3},
          },
        }),
      );
      expect(res.statusCode, 200);
      final envelope = jsonDecode(res.text) as Map<String, dynamic>;
      expect(envelope['jsonrpc'], '2.0');
      expect(envelope['id'], 7);
      final result = envelope['result'] as Map<String, dynamic>;
      expect(result['content'], isA<List>());
      final inner = ((result['content'] as List).first as Map)['text'] as String;
      expect(jsonDecode(inner), isA<Map>());
      expect((jsonDecode(inner) as Map)['result'], '5');
    });

    test('批量里的 tools/call 与普通请求都能正确编码', () async {
      final res = await _post(
        srv,
        '/mcp',
        jsonEncode([
          {
            'jsonrpc': '2.0',
            'id': 1,
            'method': 'tools/call',
            'params': {
              'name': 'calculator',
              'arguments': {'op': 'add', 'a': 1, 'b': 1},
            },
          },
          {'jsonrpc': '2.0', 'id': 2, 'method': 'ping'},
        ]),
      );
      expect(res.statusCode, 200);
      final list = jsonDecode(res.text) as List;
      expect(list, hasLength(2));
      final first = list.first as Map<String, dynamic>;
      expect(first['id'], 1);
      final inner = (((first['result'] as Map)['content'] as List).first
          as Map)['text'] as String;
      expect((jsonDecode(inner) as Map)['result'], '2');
      final second = list[1] as Map<String, dynamic>;
      expect(second['id'], 2);
      expect(second['result'], isNotNull);
    });

    test('body 既不是对象也不是数组 → 两条入口都 400 + -32600', () async {
      for (final path in ['/mcp', '/messages']) {
        final res = await _post(srv, path, '123');
        expect(res.statusCode, 400, reason: path);
        final map = jsonDecode(res.text) as Map<String, dynamic>;
        expect((map['error'] as Map)['code'], -32600, reason: path);
      }
    });

    test('/messages 也带完整 CORS 头（原来只有 Allow-Origin）', () async {
      final res = await _post(
        srv,
        '/messages',
        jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}),
      );
      expect(res.statusCode, 200);
      expect(res.headers.value('access-control-allow-origin'), '*');
      expect(res.headers.value('access-control-allow-methods'), contains('POST'));
      expect(res.headers.value('access-control-expose-headers'),
          contains('Mcp-Session-Id'));
    });

    test('非 POST 方法回 405（两条入口一致）', () async {
      final client = io.HttpClient();
      for (final path in ['/mcp', '/messages']) {
        final req = await client.openUrl(
            'DELETE', Uri.parse('http://127.0.0.1:${srv.port}$path'));
        final res = await req.close();
        await res.drain<void>();
        expect(res.statusCode, 405, reason: path);
      }
      client.close();
    });
  });
}
