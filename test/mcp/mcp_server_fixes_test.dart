/*
 * MCP 服务端与工具层修复的回归测试（CORS / 取消 / 会话 / 批处理 / wait_for_flow）。
 *
 * 用独立 io.HttpServer + McpServer().handleRequest 驱动真实 HTTP 路由，
 * 不调用 McpServer.start()（避免 SharedPreferences / Flutter binding 依赖）。
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/channel/channel_context.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/mcp/mcp_bridge.dart';
import 'package:proxypin/network/mcp/mcp_runtime.dart';
import 'package:proxypin/network/mcp/mcp_server.dart';
import 'package:proxypin/utils/listenable_list.dart';

Future<io.HttpServer> _startRouteServer() async {
  final srv = await io.HttpServer.bind(io.InternetAddress.loopbackIPv4, 0);
  srv.listen(McpServer().handleRequest);
  return srv;
}

Future<({int statusCode, io.HttpHeaders headers, String text})> _send(io.HttpServer srv, String path,
    {String method = 'POST',
    String body = '',
    Map<String, String> headers = const {}}) async {
  final client = io.HttpClient();
  final req = await client.openUrl(
      method, Uri.parse('http://127.0.0.1:${srv.port}$path'));
  headers.forEach((k, v) => req.headers.set(k, v));
  if (body.isNotEmpty) req.write(body);
  final res = await req.close();
  final text = await res.transform(utf8.decoder).join();
  client.close();
  return (statusCode: res.statusCode, headers: res.headers, text: text);
}

HttpRequest _flow(
    {String url = 'https://api.example.com/v1/login',
    int status = 200,
    String body = '{"data":{"token":"tok-42"}}'}) {
  final req = HttpRequest(HttpMethod.get, url);
  req.response = HttpResponse(HttpStatus.newStatus(status, 'OK'))
    ..request = req
    ..body = utf8.encode(body);
  return req;
}

void main() {
  final server = McpServer();

  group('CORS 预检与会话协议', () {
    late io.HttpServer srv;
    setUp(() async => srv = await _startRouteServer());
    tearDown(() async => await srv.close());

    test('OPTIONS 放行全部 MCP 头（含 Authorization / Mcp-Session-Id）', () async {
      final res = await _send(srv, '/mcp', method: 'OPTIONS');
      expect(res.statusCode, 200);
      final allow = res.headers.value('Access-Control-Allow-Headers') ?? '';
      expect(
        allow.split(',').map((s) => s.trim().toLowerCase()).toList(),
        containsAll(<String>[
          'content-type',
          'accept',
          'mcp-session-id',
          'mcp-protocol-version',
          'mcp-method',
          'mcp-name',
          'authorization',
        ]),
      );
      expect(res.headers.value('Access-Control-Allow-Methods'), contains('OPTIONS'));
      expect(res.headers.value('Access-Control-Expose-Headers'), contains('Mcp-Session-Id'));
    });

    test('未知 Mcp-Session-Id 返回 404（POST 与 GET）', () async {
      final post = await _send(srv, '/mcp',
          body: jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}),
          headers: {'Mcp-Session-Id': 'nonexistent-session'});
      expect(post.statusCode, 404);
      expect(jsonDecode(post.text)['error'], contains('Unknown MCP session'));

      final get = await _send(srv, '/mcp',
          method: 'GET', headers: {'Mcp-Session-Id': 'nonexistent-session'});
      expect(get.statusCode, 404);
    });

    test('空值 Mcp-Session-Id 的 GET /mcp 不崩（按无会话 SSE 流处理）', () async {
      // 旧实现只判 `sessionId != null`，空串会走进「关联到会话」分支并
      // `_streamSessions['']!` —— 空值断言错误抛出后 response 永不 close，
      // 客户端只能干等到超时（而且异常是未捕获异步错误）。
      final client = io.HttpClient();
      try {
        final req =
            await client.openUrl('GET', Uri.parse('http://127.0.0.1:${srv.port}/mcp'));
        req.headers.set('Mcp-Session-Id', '');
        final res = await req.close();
        expect(res.statusCode, 200, reason: '空会话头应等同于没带会话，正常建立 SSE 流');
        final first = await res
            .transform(utf8.decoder)
            .first
            .timeout(const Duration(seconds: 3));
        expect(first, contains('event: endpoint'));
      } finally {
        client.close(force: true);
      }
    });

    test('initialize 返回会话 ID，后续携带该会话可用且窗口被续期', () async {
      final init = await _send(srv, '/mcp',
          body: jsonEncode({
            'jsonrpc': '2.0',
            'id': 1,
            'method': 'initialize',
            'params': {'protocolVersion': '2024-11-05'},
          }));
      expect(init.statusCode, 200);
      final sid = init.headers.value('Mcp-Session-Id');
      expect(sid, isNotNull);
      expect(sid, isNotEmpty);

      final ping = await _send(srv, '/mcp',
          body: jsonEncode({'jsonrpc': '2.0', 'id': 2, 'method': 'ping'}),
          headers: {'Mcp-Session-Id': sid!});
      expect(ping.statusCode, 200);
      expect(jsonDecode(ping.text)['result'], isA<Map>());
      expect(ping.headers.value('Mcp-Session-Id'), sid);
    });

    test('畸形批量项返回 -32600 而非 500（/mcp 与 /messages）', () async {
      const payload = '[{"jsonrpc":"2.0","id":1,"method":"ping"}, 42, "bad"]';
      for (final path in ['/mcp', '/messages']) {
        final res = await _send(srv, path, body: payload);
        expect(res.statusCode, 200, reason: '$path 不应抛 500');
        final list = jsonDecode(res.text) as List;
        expect(list.where((e) => e is Map && e['error']?['code'] == -32600).length, 2);
        expect(list.first['result'], isA<Map>());
      }
    });
  });

  group('notifications/cancelled 与并发闸释放', () {
    test('取消信号立即中止调用并释放 McpGate 名额（running 归零）', () async {
      final before = McpToolRuntime.gate.running;
      final reg = McpToolRuntime.registerCancellation('cancel-unit-1');
      final never = Completer<void>();
      final call = McpToolRuntime.run(
        'blocking_probe',
        const {},
        () => never.future,
        cancelSignal: reg.signal,
        cancelToken: reg.token,
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(McpToolRuntime.gate.running, before + 1);
      expect(McpToolRuntime.cancel('cancel-unit-1'), isTrue);
      final result = await call;
      expect(result['cancelled'], isTrue);
      expect(McpToolRuntime.gate.running, before);
      McpToolRuntime.clearCancellation(reg.key);
      if (!never.isCompleted) never.complete();
    });

    test('notifications/cancelled 按 requestId 取消正在执行的 tools/call', () async {
      final call = server.sendRequest('tools/call', {
        'name': 'wait_for_flow',
        'arguments': {'timeout_ms': 5000, 'url_contains': 'never-arrives'},
      });
      await Future<void>.delayed(const Duration(milliseconds: 60));
      // sendRequest 固定 id=1
      expect(await server.sendRequest('notifications/cancelled', {'requestId': 1}), isNull);
      final result = await call;
      expect(result, isNotNull);
      final content = jsonDecode((result!['content'] as List).first['text']) as Map;
      expect(content['cancelled'], isTrue);
      expect(McpToolRuntime.gate.running, 0);
    });
  });

  group('审计参数体积与 \$step 显式错误', () {
    test('estimateUtf8Bytes 按 UTF-8 字节估算，不构造 args.toString()', () {
      expect(McpToolRuntime.estimateUtf8Bytes('中文'), 6);
      expect(McpToolRuntime.estimateUtf8Bytes('😀'), 4);
      expect(
        McpToolRuntime.estimateUtf8Bytes({'k': '中文', 'n': 12, 'b': [1, 2]}),
        greaterThan(10),
      );
    });

    test('batch 的 \$step 解析失败中止该步并明确回报，不把 error 当 args', () async {
      final res = await server.executeTool('batch', {
        'steps': [
          {'tool': 'get_tool_catalog', 'args': {}},
          {
            'tool': 'text_stats',
            'args': {'text': {'\$step': 99, 'field': 'missing'}},
          },
        ],
      }) as Map;
      expect(res['steps_run'], 2);
      final results = res['results'] as List;
      expect(results[0]['ok'], isTrue);
      expect(results[1]['ok'], isFalse);
      expect(results[1]['error'], contains('invalid \$step reference'));
    });
  });

  group('wait_for_flow 事件驱动组合工具', () {
    setUp(() {
      McpBridge().setRequestContainer(ListenableList<HttpRequest>());
    });

    test('工具清单中可见且 schema 声明 URL/状态/JSONPath/超时', () {
      final tools = server.getTools();
      final tool = tools.firstWhere((t) => t['name'] == 'wait_for_flow');
      expect((tool['description'] as String), contains('McpBridge'));
      final props = (tool['inputSchema'] as Map)['properties'] as Map;
      expect(props.keys,
          containsAll(['url_contains', 'status', 'json_path', 'since_id', 'timeout_ms']));
    });

    test('订阅 McpBridge 事件，命中 URL + 状态 + JSONPath 即返回 flow', () async {
      final call = server.executeTool('wait_for_flow', {
        'url_contains': '/v1/login',
        'status': '2xx',
        'json_path': r'$.data.token',
        'timeout_ms': 3000,
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));
      // 先发一条不匹配的流量，再发匹配流量
      McpBridge().onResponse(ChannelContext(), _flow(url: 'https://other.example/x').response!);
      McpBridge().onResponse(ChannelContext(), _flow().response!);
      final res = await call as Map;
      expect(res['matched'], isTrue);
      expect(res['json_path'], r'$.data.token');
      expect((res['flow'] as Map)['url'], contains('/v1/login'));
    });

    test('超时未命中返回 matched:false，不抛异常', () async {
      final res = await server.executeTool('wait_for_flow', {
        'url_contains': 'no-such-url',
        'timeout_ms': 100,
      }) as Map;
      expect(res['matched'], isFalse);
      expect(res['waited_ms'], greaterThanOrEqualTo(50));
    });
  });
}
