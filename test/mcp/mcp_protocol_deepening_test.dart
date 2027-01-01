/*
 * MCP 协议深化（P0~P2）回归测试。
 *
 * 覆盖：
 *   - 畸形 JSON / 非法 UTF-8 → 400 + JSON-RPC -32700（/mcp、/messages）
 *   - strictValidation 的宽容归一（"50" → 50、"true" → true）与区间/enum 校验
 *   - 取消令牌的组合键（sessionId + remoteAddress），跨客户端不互相取消
 *   - /health 与 /healthz 免鉴权口径一致 + 新增水位字段
 *   - /metrics?format=prometheus 文本输出
 *   - resources/subscribe（capabilities.subscribe=true）
 *   - config_transaction / replay_matrix 的纯逻辑（planConfigOps / pickBaseline）
 *
 * 用独立 io.HttpServer + McpServer().handleRequest 驱动真实 HTTP 路由，
 * 不调用 McpServer.start()（避免 SharedPreferences / Flutter binding 依赖）。
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/mcp/mcp_runtime.dart';
import 'package:proxypin/network/mcp/mcp_server.dart';

Future<io.HttpServer> _startRouteServer() async {
  final srv = await io.HttpServer.bind(io.InternetAddress.loopbackIPv4, 0);
  srv.listen(McpServer().handleRequest);
  return srv;
}

Future<({int statusCode, io.HttpHeaders headers, String text})> _send(
  io.HttpServer srv,
  String path, {
  String method = 'POST',
  String body = '',
  Map<String, String> headers = const {},
  List<int>? rawBytes,
}) async {
  final client = io.HttpClient();
  final req =
      await client.openUrl(method, Uri.parse('http://127.0.0.1:${srv.port}$path'));
  headers.forEach((k, v) => req.headers.set(k, v));
  if (rawBytes != null) {
    req.add(rawBytes);
  } else if (body.isNotEmpty) {
    req.write(body);
  }
  final res = await req.close();
  final text = await res.transform(utf8.decoder).join();
  client.close();
  return (statusCode: res.statusCode, headers: res.headers, text: text);
}

void main() {
  final server = McpServer();

  group('畸形请求体 → 400 + -32700', () {
    late io.HttpServer srv;
    setUp(() async => srv = await _startRouteServer());
    tearDown(() async => await srv.close());

    test('畸形 JSON 在 /mcp 与 /messages 都返回 400 + -32700（不再 500）', () async {
      for (final path in ['/mcp', '/messages']) {
        final res = await _send(srv, path, body: '{"jsonrpc": "2.0", "id":');
        expect(res.statusCode, 400, reason: '$path 应回 400 而不是 500');
        final map = jsonDecode(res.text) as Map;
        expect(map['jsonrpc'], '2.0');
        expect(map['id'], isNull);
        expect((map['error'] as Map)['code'], -32700);
      }
    });

    test('非法 UTF-8 字节序列同样 400 + -32700', () async {
      // 0x7b '{' + 非法字节 + 0x7d '}' —— 不是合法 UTF-8
      for (final path in ['/mcp', '/messages']) {
        final res = await _send(srv, path, rawBytes: <int>[0x7b, 0xff, 0xfe, 0x7d]);
        expect(res.statusCode, 400, reason: '$path: 非法 UTF-8 不该变 500');
        expect(((jsonDecode(res.text) as Map)['error'] as Map)['code'], -32700);
      }
    });

    test('合法 JSON 仍是 200（回归）', () async {
      final res = await _send(srv, '/mcp',
          body: jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}));
      expect(res.statusCode, 200);
      expect((jsonDecode(res.text) as Map)['result'], isA<Map>());
    });
  });

  group('strictValidation 与宽容解析同一口径', () {
    Map<String, dynamic> schema() => {
          'type': 'object',
          'properties': {
            'limit': {'type': 'integer', 'minimum': 1, 'maximum': 100},
            'ratio': {'type': 'number'},
            'flag': {'type': 'boolean'},
            'mode': {
              'type': 'string',
              'enum': ['a', 'b'],
            },
          },
        };

    test('"50" 这种字符串整数通过校验（与 mcpAsInt 同规则）', () {
      expect(McpToolRuntime.validateArguments('t', {'limit': '50'}, schema()), isNull);
      expect(McpToolRuntime.normalizeInt('50'), 50);
    });

    test('"true"/"1"/"on" 通过 boolean 校验（与 mcpAsBool 同规则）', () {
      for (final v in ['true', '1', 'yes', 'on', true, 1]) {
        expect(McpToolRuntime.validateArguments('t', {'flag': v}, schema()), isNull,
            reason: '$v 应被归一为 true');
      }
      expect(McpToolRuntime.normalizeBool('off'), isFalse);
    });

    test('归一后再查区间：字符串 "500" 仍会被 maximum 拒绝', () {
      final problem =
          McpToolRuntime.validateArguments('t', {'limit': '500'}, schema());
      expect(problem, contains('<= 100'));
      expect(
        McpToolRuntime.validateArguments('t', {'limit': '0'}, schema()),
        contains('>= 1'),
      );
    });

    test('3.5 不是整数（不会被 toInt 悄悄截断）', () {
      expect(
        McpToolRuntime.validateArguments('t', {'limit': 3.5}, schema()),
        contains('must be an integer'),
      );
      expect(
        McpToolRuntime.validateArguments('t', {'limit': 'abc'}, schema()),
        contains('must be an integer'),
      );
    });

    test('number 接受 "0.5"；boolean 拒绝无法归一的串', () {
      expect(McpToolRuntime.validateArguments('t', {'ratio': '0.5'}, schema()),
          isNull);
      expect(
        McpToolRuntime.validateArguments('t', {'flag': 'maybe'}, schema()),
        contains('must be a boolean'),
      );
    });

    test('enum 校验同时接受归一值与字符串形式', () {
      expect(McpToolRuntime.validateArguments('t', {'mode': 'a'}, schema()), isNull);
      expect(
        McpToolRuntime.validateArguments('t', {'mode': 'c'}, schema()),
        contains('must be one of'),
      );
      // 枚举里写 1、调用方传 "1" 也算命中
      final numericEnum = {
        'type': 'object',
        'properties': {
          'n': {
            'type': 'integer',
            'enum': [1, 2],
          },
        },
      };
      expect(McpToolRuntime.validateArguments('t', {'n': '1'}, numericEnum), isNull);
    });
  });

  group('取消令牌组合键（跨客户端不互相取消）', () {
    test('同 id 不同作用域互不影响', () {
      const scopeA = 't:http|s:sess-a|p:10.0.0.1:5000';
      const scopeB = 't:http|s:sess-b|p:10.0.0.2:5001';
      final a = McpToolRuntime.registerCancellation('1', scope: scopeA);
      final b = McpToolRuntime.registerCancellation('1', scope: scopeB);
      expect(a.key, isNot(b.key));
      expect(McpToolRuntime.cancelKey(scopeA, '1'), a.key);

      // A 客户端取消，只影响 A
      expect(McpToolRuntime.cancel('1', scope: scopeA), isTrue);
      expect(a.token.isCancelled, isTrue);
      expect(b.token.isCancelled, isFalse);

      // 裸 id（无作用域）查不到带作用域的登记项
      expect(McpToolRuntime.cancel('1'), isFalse);
      expect(McpToolRuntime.cancel('1', scope: scopeB), isTrue);
      expect(b.token.isCancelled, isTrue);
      McpToolRuntime.clearCancellation(a.key);
      McpToolRuntime.clearCancellation(b.key);
      expect(McpToolRuntime.pendingCancellations, 0);
    });

    test('进程内直调（无作用域）键仍是裸 id —— 与既有行为一致', () {
      final reg = McpToolRuntime.registerCancellation('plain-id');
      expect(reg.key, 'plain-id');
      expect(McpToolRuntime.cancel('plain-id'), isTrue);
      expect(reg.token.isCancelled, isTrue);
    });

    test('McpRpcScope.cancelScope：session + peer / 无 session / stdio / local', () {
      expect(
        const McpRpcScope(sessionId: 's1', peer: '1.2.3.4:5').cancelScope,
        't:http|s:s1|p:1.2.3.4:5',
      );
      expect(
        const McpRpcScope(peer: '1.2.3.4:5').cancelScope,
        't:http|s:-|p:1.2.3.4:5',
      );
      // stdio 用固定前缀（本机端口每次重启都变，不能拿 peer 当键）
      expect(
        const McpRpcScope(transport: 'stdio', peer: '127.0.0.1:9127').cancelScope,
        't:stdio',
      );
      expect(McpRpcScope.local.cancelScope, '');
      expect(const McpRpcScope(sessionId: 's1').subscriberId, 's1');
      expect(McpRpcScope.local.subscriberId, McpServer.sseSubscriberWildcard);
    });
  });

  group('/health 与 /healthz 同口径 + 水位字段', () {
    late io.HttpServer srv;
    setUp(() async => srv = await _startRouteServer());
    tearDown(() async => await srv.close());

    test('免鉴权白名单只覆盖 /health 与 /healthz', () {
      expect(McpServer.isPublicEndpoint('/health'), isTrue);
      expect(McpServer.isPublicEndpoint('/healthz'), isTrue);
      expect(McpServer.isPublicEndpoint('/mcp'), isFalse);
      expect(McpServer.isPublicEndpoint('/health/'), isFalse);
      expect(McpServer.isPublicEndpoint('/metrics'), isFalse);
    });

    test('两个端点都 200 且带 sse_connections / sessions / gate.saturated', () async {
      for (final path in ['/health', '/healthz']) {
        final res = await _send(srv, path, method: 'GET');
        expect(res.statusCode, 200, reason: path);
        final map = jsonDecode(res.text) as Map;
        expect(map['status'], 'ok');
        expect(map.containsKey('sse_connections'), isTrue);
        expect(map.containsKey('sessions'), isTrue);
        expect(map.containsKey('inflight'), isTrue);
        expect(map['gate.saturated'], isA<bool>());
        expect((map['gate'] as Map).containsKey('saturated'), isTrue);
      }
    });
  });

  group('/metrics?format=prometheus', () {
    late io.HttpServer srv;
    setUp(() async => srv = await _startRouteServer());
    tearDown(() async => await srv.close());

    test('返回 Prometheus 文本而不是 JSON', () async {
      final res = await _send(srv, '/metrics?format=prometheus', method: 'GET');
      expect(res.statusCode, 200);
      expect(res.headers.contentType?.mimeType, 'text/plain');
      expect(res.text, contains('proxypin_mcp_calls_total'));
      expect(res.text, contains('# TYPE proxypin_mcp_calls_total counter'));
      expect(res.text, contains('proxypin_mcp_sessions'));
      expect(res.text, contains('proxypin_mcp_gate_saturated'));
      expect(res.text, contains('proxypin_mcp_call_duration_ms{quantile="0.95"}'));
    });

    test('不带 format 时仍是 JSON（回归）', () async {
      final res = await _send(srv, '/metrics', method: 'GET');
      expect(res.statusCode, 200);
      final map = jsonDecode(res.text) as Map;
      expect(map['server'], 'ProxyPin MCP');
      expect(map['metrics'], isA<Map>());
    });
  });

  group('resources/subscribe', () {
    late io.HttpServer srv;
    setUp(() async => srv = await _startRouteServer());
    tearDown(() async => await srv.close());

    test('initialize 声明 capabilities.resources.subscribe = true', () async {
      final init =
          await server.sendRequest('initialize', {'protocolVersion': '2026-07-28'});
      expect(init, isNotNull);
      final caps = (init!['capabilities'] as Map)['resources'] as Map;
      expect(caps['subscribe'], isTrue);
    });

    test('resources/list 与 /server/discover 用同一份 5 条 URI', () async {
      final list = await server.sendRequest('resources/list');
      final uris = (list!['resources'] as List)
          .map((e) => (e as Map)['uri'].toString())
          .toList();
      expect(uris, McpServer.resourceUris);
      expect(uris.length, 5);
      final discover = await server.sendRequest('server/discover');
      expect(discover!['resourceUris'], McpServer.resourceUris);
      final caps = (discover['capabilities'] as Map)['resources'] as Map;
      expect(caps['subscribe'], isTrue);
    });

    test('订阅 → 可查订阅者数 → 取消订阅；未知 uri 回 -32602', () async {
      const uri = 'proxypin://requests/latest';
      final sub = await server.sendRequest('resources/subscribe', {'uri': uri});
      expect(sub, isNotNull);
      expect(sub!['subscribed'], isTrue);
      expect(sub['uri'], uri);
      expect(sub['subscribers'], greaterThanOrEqualTo(1));

      final unsub = await server.sendRequest('resources/unsubscribe', {'uri': uri});
      expect(unsub!['subscribed'], isFalse);

      // 走 HTTP 才能拿到错误码
      final bad = await _send(srv, '/mcp',
          body: jsonEncode({
            'jsonrpc': '2.0',
            'id': 9,
            'method': 'resources/subscribe',
            'params': {'uri': 'proxypin://nope'},
          }));
      expect(bad.statusCode, 200);
      expect(((jsonDecode(bad.text) as Map)['error'] as Map)['code'], -32602);

      // 缺 uri 同样是 -32602
      final missing = await _send(srv, '/mcp',
          body: jsonEncode({
            'jsonrpc': '2.0',
            'id': 10,
            'method': 'resources/subscribe',
            'params': {},
          }));
      expect(((jsonDecode(missing.text) as Map)['error'] as Map)['code'], -32602);
    });

    test('带会话订阅时按 sessionId 记账（不落到通配）', () async {
      final init = await _send(srv, '/mcp',
          body: jsonEncode({
            'jsonrpc': '2.0',
            'id': 1,
            'method': 'initialize',
            'params': {'protocolVersion': '2024-11-05'},
          }));
      final sid = init.headers.value('Mcp-Session-Id');
      expect(sid, isNotNull);

      final sub = await _send(srv, '/mcp',
          body: jsonEncode({
            'jsonrpc': '2.0',
            'id': 2,
            'method': 'resources/subscribe',
            'params': {'uri': 'proxypin://config/current'},
          }),
          headers: {'Mcp-Session-Id': sid!});
      expect(sub.statusCode, 200);
      final result = (jsonDecode(sub.text) as Map)['result'] as Map;
      expect(result['subscribed'], isTrue);
      expect(result['subscribers'], greaterThanOrEqualTo(1));

      // 推一次：没有活着的 SSE 流时不抛异常（回退到旧广播）
      server.notifyResourceUpdated('proxypin://config/current');
    });
  });

  group('config_transaction / replay_matrix', () {
    test('两个工具都在工具表里，描述带能力分组前缀', () {
      final tools = server.getTools();
      final byName = {for (final t in tools) t['name'] as String: t};
      expect(byName.keys, containsAll(['config_transaction', 'replay_matrix']));
      expect(byName['config_transaction']!['description'], startsWith('[server] '));
      expect(byName['replay_matrix']!['description'], startsWith('[capture] '));
      final ctProps = (byName['config_transaction']!['inputSchema'] as Map)['properties']
          as Map;
      expect(ctProps.keys, containsAll(['ops', 'dry_run']));
      final rmProps =
          (byName['replay_matrix']!['inputSchema'] as Map)['properties'] as Map;
      expect(rmProps.keys,
          containsAll(['request_id', 'variants', 'baseline', 'diff', 'concurrency']));
      expect((byName['replay_matrix']!['inputSchema'] as Map)['required'],
          containsAll(['request_id', 'variants']));
    });

    test('planConfigOps：归一 + 类型/键名校验', () {
      final snapshot = <String, dynamic>{
        'enableSsl': true,
        'mcpPort': 9010,
        'captureBodyLimitKB': 0,
        'mcpToolsEnabled': <String, bool>{'flows': true},
      };

      // "true" → true、"8080" → 8080
      final ok = McpServer.planConfigOps(snapshot, [
        {'key': 'enableSsl', 'value': 'false'},
        {'key': 'mcpPort', 'value': '8080'},
      ]);
      expect(ok.error, isNull);
      expect(ok.ops.length, 2);
      expect(ok.ops.first.after, isFalse);
      expect(ok.ops.last.after, 8080);
      expect(ok.ops.last.before, 9010);

      // 未知键：整笔拒绝，并提示怎么列键
      final unknown = McpServer.planConfigOps(snapshot, [
        {'key': 'nope', 'value': 1},
      ]);
      expect(unknown.error, contains('unknown config key'));
      expect(unknown.ops, isEmpty);

      // 类型不匹配：整笔拒绝
      expect(
        McpServer.planConfigOps(snapshot, [
          {'key': 'enableSsl', 'value': 'maybe'},
        ]).error,
        contains('expects a boolean'),
      );
      expect(
        McpServer.planConfigOps(snapshot, [
          {'key': 'mcpPort', 'value': 'abc'},
        ]).error,
        contains('expects an integer'),
      );
      expect(
        McpServer.planConfigOps(snapshot, [
          {'key': 'mcpToolsEnabled', 'value': 'x'},
        ]).error,
        contains('expects an object'),
      );
      // value 缺省（null）也按类型不匹配拒绝，不会把字段写成 null
      expect(
        McpServer.planConfigOps(snapshot, [
          {'key': 'mcpPort'},
        ]).error,
        contains('expects an integer'),
      );
    });

    test('pickBaseline：按名字 / 下标 / 未命中回落 0', () {
      const names = ['baseline', 'no-auth', 'gzip'];
      expect(McpServer.pickBaseline(names, 'gzip'), 2);
      expect(McpServer.pickBaseline(names, 1), 1);
      expect(McpServer.pickBaseline(names, 'missing'), 0);
      expect(McpServer.pickBaseline(names, 99), 0);
      expect(McpServer.pickBaseline(names, null), 0);
    });
  });
}
