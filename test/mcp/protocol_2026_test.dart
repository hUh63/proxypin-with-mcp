/**
 * MCP 2026-07-28 协议契约 + 本次协议层增强的锁定测试。
 *
 * 纯 schema 契约，不启动真实 server、不读应用文档目录
 * （`list_histories` 之类需要 ServicesBinding 的调用一律不触发）。
 *
 * 锁什么：
 *   1) 协议版本字符串 = 2026-07-28（无状态核心），旧版仍在兼容列表里；
 *   2) bundle 的五种「省往返」手段在 schema 里真的有：group / names / compact
 *      走的是 tools/list 的 params（不是工具定义），这里只锁 batch 的
 *      batch 的 mode / calls / stop_on_error；
 *   3) 工具总数与 compare（diff_flows / compare_requests 合并后的入口）的存在。
 */
import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/mcp/protocol/mcp_tool.dart';
import 'package:proxypin/network/mcp/mcp_server.dart';

void main() {
  final server = McpServer();

  group('协议版本', () {
    test('主版本是 2026-07-28 无状态核心', () {
      expect(McpServer.protocolVersion, '2026-07-28');
    });

    test('旧版仍在兼容列表（2024-11-05 / 2025-03-26 / 2025-06-18 / 2025-11-25）', () {
      expect(McpServer.legacyProtocolVersions, contains('2024-11-05'));
      expect(McpServer.legacyProtocolVersions, contains('2025-06-18'));
      expect(McpServer.legacyProtocolVersions, contains('2025-11-25'));
      // 新版本不能出现在 legacy 里（否则 initialize 会把手写版本当成别人的）
      expect(McpServer.legacyProtocolVersions, isNot(contains('2026-07-28')));
    });

    test('无状态模式默认开启', () {
      expect(McpServer.statelessEnabled, isTrue);
    });
  });

  group('batch：串联 + 并发两种模式', () {
    Map<String, dynamic> schemaOf() {
      final tool = server.getTools().firstWhere((t) => t['name'] == 'batch');
      return tool['inputSchema'] as Map<String, dynamic>;
    }

    test('mode 有 chain / parallel 两个值', () {
      final props = (schemaOf()['properties'] as Map);
      final mode = props['mode'] as Map;
      expect(mode['enum'], containsAll(<String>['chain', 'parallel']));
    });

    test('calls 上限 50（并发模式）', () {
      final props = (schemaOf()['properties'] as Map);
      final calls = props['calls'] as Map;
      expect(calls['maxItems'], 50);
    });

    test('parallel 是 mode=parallel 的别名', () {
      final props = (schemaOf()['properties'] as Map);
      expect(props.containsKey('parallel'), isTrue);
      expect((props['parallel'] as Map)['type'], 'boolean');
    });

    test('stop_on_error 可选', () {
      final props = (schemaOf()['properties'] as Map);
      expect((props['stop_on_error'] as Map)['type'], 'boolean');
    });

    test('batch_call 旧名既不单列，也不再可调用', () async {
      final names = server.getTools().map((t) => t['name'] as String).toSet();
      expect(names.contains('batch_call'), isFalse);
      expect(names.contains('batch'), isTrue);
      await expectLater(
        server.executeTool('batch_call', {'calls': []}),
        throwsA(isA<ToolException>()),
      );
    });
  });

  group('工具表', () {
    test('compare 在表里且描述了 id_a / id_b（diff_flows 已并入）', () {
      final names = server.getTools().map((t) => t['name'] as String).toSet();
      expect(names.contains('diff_flows'), isFalse);
      final tool = server.getTools().firstWhere((t) => t['name'] == 'compare');
      final props = (tool['inputSchema'] as Map)['properties'] as Map;
      expect(props.keys, containsAll(['id_a', 'id_b', 'mode']));
      expect((tool['inputSchema'] as Map)['required'],
          containsAll(['id_a', 'id_b']));
    });

    test('工具名唯一且数量在合理区间', () {
      final names = server.getTools().map((t) => t['name'] as String).toList();
      expect(names.toSet().length, names.length);
      // 演进：129 → 114（20 个 CRUD → 5 个 action）→ 105（11 个流量读取 → flows/flow）
      // → 101（stats / batch / compare）→ 93（9 个设备动作 → device）
      // → 92（har 导入/导出合并）→ 89（4 个分析工具 → inspect）。
      // 旧名一律不再保留为别名：列表里没有的名字就是不可调用的。
      // 旧名不再保留（调用会报 Unknown tool），列表与实现一一对应。
      expect(names.length, greaterThanOrEqualTo(85));
      expect(names.length, lessThan(150));
    });
  });
}
