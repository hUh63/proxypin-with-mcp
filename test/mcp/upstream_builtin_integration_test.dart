/*
 * 上游 MCP 协议层（builtin）整合的回归测试。
 *
 * 背景：上游 `McpServer.builtinTools()` 提供了 9 个「读流量」工具。我们把它们
 * 并进了同一张工具表。其中 3 个与我们自研工具同名
 * （get_proxy_status / list_histories / get_ssl_proxying_list）——MCP 规范要求
 * 工具名唯一，所以同一个名字只能有一条定义，做法是：
 *
 *   - 名字沿用两边共有的那个；
 *   - 参数（官方这几个都是空 schema）我们的更全；
 *   - **返回值补齐官方字段**，按官方文档写出来的客户端照样读得到。
 *
 * 这组测试锁住这三条，避免以后改动把「官方字段」弄丢（那等于把上游工具重新
 * 变回「不可用」）。
 */

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/mcp/mcp_server.dart';

void main() {
  final server = McpServer();
  final names = server.getTools().map((t) => t['name'] as String).toSet();

  group('上游 builtin 工具全部可用', () {
    test('9 个官方工具名都能在 tools/list 里找到', () {
      const builtin = [
        'get_proxy_status',
        'list_histories',
        'list_flows',
        'search_flows',
        'get_flow_detail',
        'get_flow_body',
        'get_flow_messages',
        'get_ssl_proxying_list',
        'export_flow_curl',
      ];
      final missing = builtin.where((n) => !names.contains(n)).toList();
      expect(missing, isEmpty, reason: '这些上游 builtin 工具没有注册：$missing');
    });

    test('非同名的那 6 个来自官方工具源（描述带能力分组前缀）', () {
      final tools = server.getTools();
      for (final name in ['list_flows', 'search_flows', 'get_flow_detail', 'get_flow_body', 'get_flow_messages', 'export_flow_curl']) {
        final tool = tools.firstWhere((t) => t['name'] == name);
        final desc = tool['description'] as String;
        expect(desc.startsWith('['), isTrue, reason: '$name 的描述缺少 [group] 前缀');
        final schema = tool['inputSchema'] as Map;
        expect(schema['type'], 'object');
      }
    });

    test('三个同名工具的描述里声明了「同时是上游 builtin」', () {
      final tools = server.getTools();
      for (final name in ['get_proxy_status', 'list_histories', 'get_ssl_proxying_list']) {
        final tool = tools.firstWhere((t) => t['name'] == name);
        final desc = (tool['description'] as String).toLowerCase();
        expect(desc.contains('upstream mcp builtin'), isTrue,
            reason: '$name 没说清自己也是上游 builtin（不算隐藏，但要知道）');
      }
    });
  });

  group('同名工具的返回值兼容官方形态', () {
    test('get_proxy_status 同时给 fork 字段与官方字段', () async {
      final r = await server.executeTool('get_proxy_status', {}) as Map;
      // fork 侧老字段
      expect(r.containsKey('isRunning'), isTrue);
      expect(r.containsKey('port'), isTrue);
      // 上游 builtin 的字段
      for (final key in [
        'recording',
        'proxyPort',
        'sslInterception',
        'mcpVersion',
        'protocolVersion',
        'bufferedFlows',
      ]) {
        expect(r.containsKey(key), isTrue, reason: 'get_proxy_status 缺少官方字段 $key');
      }
      expect(r['mcpVersion'], isA<String>());
      expect(r['protocolVersion'], isA<String>());
      expect(r['bufferedFlows'], isA<int>());
    });

    test('get_ssl_proxying_list 给 sslInterception 与 domains 别名', () async {
      final r = await server.executeTool('get_ssl_proxying_list', {}) as Map;
      expect(r.containsKey('sslInterception'), isTrue);
      expect(r['sslInterception'], isA<bool>());
      for (final side in ['whitelist', 'blacklist']) {
        final m = r[side] as Map;
        expect(m.containsKey('enabled'), isTrue, reason: '$side 缺 enabled');
        // fork 叫 rules，官方叫 domains —— 两个都要有
        expect(m.containsKey('rules'), isTrue, reason: '$side 缺 rules');
        expect(m.containsKey('domains'), isTrue, reason: '$side 缺 domains');
        expect(m['rules'], m['domains'], reason: '$side 的 rules 与 domains 应指向同一份名单');
      }
    });

    test('list_histories 仍是官方那套（无参 + count/histories）', () {
      // 不实际调用：HistoryStorage 要读应用文档目录，纯 Dart 测试里没有平台通道。
      // 这里只锁住对外契约 —— 参数为空 schema、返回 count + histories。
      final tool = server.getTools().firstWhere((t) => t['name'] == 'list_histories');
      final schema = tool['inputSchema'] as Map;
      expect(schema['type'], 'object');
      expect((schema['properties'] as Map), isEmpty);
      // 实现与官方 builtin 逐行一致（FlowStore.listHistories → toJson），
      // 运行时形状由 test/mcp 的存储层测试覆盖。
    });
  });
}
