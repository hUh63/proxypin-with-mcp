/*
 * 「读流量」工具的对外契约回归测试。
 *
 * 历史：上游旧协议栈的 `McpServer.builtinTools()`（lib/mcp/protocol/mcp_server.dart）
 * 曾提供 9 个「读流量」工具。**旧协议栈已整条删除**：其中 6 个
 * （list_flows / search_flows / get_flow_detail / get_flow_body / get_flow_messages /
 * export_flow_curl）彻底下线，统一由 `flows`（找）/ `flow`（取）承载；另外 3 个
 * （get_proxy_status / list_histories / get_ssl_proxying_list）由 fork 侧原生实现承载，
 * 参数与返回字段是官方那份的超集。
 *
 * 这组测试锁住这三条，避免以后改动把「官方字段」弄丢（那等于把按官方文档写的
 * 客户端重新变回「不可用」）。
 */

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/mcp/protocol/mcp_tool.dart';
import 'package:proxypin/network/mcp/mcp_server.dart';

void main() {
  final server = McpServer();
  final names = server.getTools().map((t) => t['name'] as String).toSet();

  group('上游 builtin 工具全部可用', () {
    test('3 个同名工具可直接调用，6 个旧名已彻底移除（不可调用）', () async {
      // v1.69.84 起：读取流量的 6 个官方 builtin 不再单列，统一由
      // flows（找）/ flow（取）承载，官方参数（history_id / redact /
      // include_binary / offset / limit）全部实现。
      // v1.69.89 起：这 6 个旧名不再保留为别名 —— 调用会抛 ToolException。
      // 「列表里没了但还能调」等于没整合，模型会照旧习惯走老路径。
      final tools = server.getTools();
      final exposed = tools.map((t) => t['name'] as String).toSet();
      expect(exposed.containsAll(<String>['get_proxy_status', 'list_histories', 'get_ssl_proxying_list']),
          isTrue, reason: '三个同名工具仍应直接出现在列表里');
      expect(exposed.containsAll(<String>['flows', 'flow']), isTrue,
          reason: '统一入口必须在列表里');
      // 被吸收的 6 个不应再单列
      const absorbed = [
        'list_flows',
        'search_flows',
        'get_flow_detail',
        'get_flow_body',
        'get_flow_messages',
        'export_flow_curl',
      ];
      final stillListed = absorbed.where(exposed.contains).toList();
      expect(stillListed, isEmpty, reason: '这些已并入 flows/flow，不应再单列：$stillListed');
      for (final legacy in absorbed) {
        await expectLater(
          server.executeTool(legacy, {}),
          throwsA(isA<ToolException>()),
          reason: '$legacy 是旧名，应报 Unknown tool',
        );
      }
    });

    test('统一入口的 schema 覆盖了官方参数', () {
      final tools = server.getTools();
      final flows = tools.firstWhere((t) => t['name'] == 'flows');
      final flow = tools.firstWhere((t) => t['name'] == 'flow');
      final flowsProps = (flows['inputSchema'] as Map)['properties'] as Map;
      for (final k in ['history_id', 'keyword', 'side', 'limit']) {
        expect(flowsProps.containsKey(k), isTrue, reason: 'flows 缺参数 $k');
      }
      final flowProps = (flow['inputSchema'] as Map)['properties'] as Map;
      for (final k in ['id', 'history_id', 'part', 'offset', 'limit', 'redact', 'include_binary']) {
        expect(flowProps.containsKey(k), isTrue, reason: 'flow 缺参数 $k');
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
