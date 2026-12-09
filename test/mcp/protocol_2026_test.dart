/**
 * MCP 2026-07-28 协议契约 + 本次协议层增强的锁定测试。
 *
 * 纯 schema 契约，不启动真实 server、不读应用文档目录
 * （`list_histories` 之类需要 ServicesBinding 的调用一律不触发）。
 *
 * 锁什么：
 *   1) 协议版本字符串 = 2026-07-28（无状态核心），旧版仍在兼容列表里；
 *   2) bundle 的五种「省往返」手段在 schema 里真的有：group / names / compact
 *      走的是 tools/list 的 params（不是工具定义），这里只锁 batch_call 的
 *      width / stop_on_error；
 *   3) 工具总数与 diff_flows 的存在（防止某次 merge 把它丢了）。
 */
import 'package:flutter_test/flutter_test.dart';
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

  group('batch_call：省往返的批量入口', () {
    Map<String, dynamic> schemaOf() {
      final tool = server.getTools().firstWhere((t) => t['name'] == 'batch_call');
      return tool['inputSchema'] as Map<String, dynamic>;
    }

    test('calls 必填且上限 50', () {
      final s = schemaOf();
      expect(s['required'], contains('calls'));
      final calls = (s['properties'] as Map)['calls'] as Map;
      expect(calls['maxItems'], 50);
    });

    test('width 可选，范围 1~16', () {
      final props = (schemaOf()['properties'] as Map);
      final w = props['width'] as Map;
      expect(w['type'], 'integer');
      expect(w['minimum'], 1);
      expect(w['maximum'], 16);
    });

    test('stop_on_error 可选，默认 false', () {
      final props = (schemaOf()['properties'] as Map);
      final s = props['stop_on_error'] as Map;
      expect(s['type'], 'boolean');
      expect(s['default'], false);
    });

    test('parallel 描述不再写死「4 at a time」', () {
      final props = (schemaOf()['properties'] as Map);
      final desc = (props['parallel'] as Map)['description'] as String;
      expect(desc.contains('4 at a time'), isFalse);
      expect(desc.contains('input order'), isTrue);
    });
  });

  group('工具表', () {
    test('diff_flows 在表里且描述了 id_a / id_b', () {
      final tool = server.getTools().firstWhere((t) => t['name'] == 'diff_flows');
      final props = (tool['inputSchema'] as Map)['properties'] as Map;
      expect(props.keys, containsAll(['id_a', 'id_b']));
      expect((tool['inputSchema'] as Map)['required'],
          containsAll(['id_a', 'id_b']));
    });

    test('工具名唯一且数量在合理区间', () {
      final names = server.getTools().map((t) => t['name'] as String).toList();
      expect(names.toSet().length, names.length);
      // v1.69.83 把 20 个 CRUD 动作合并成 5 个 action 入口（129 → 114）；
      // v1.69.84 又把 11 个流量读取工具收敛成 flows / flow（114 → 105）。
      // 旧名全部保留为别名，只是不再出现在列表里。
      expect(names.length, greaterThanOrEqualTo(100));
      expect(names.length, lessThan(150));
    });
  });
}
