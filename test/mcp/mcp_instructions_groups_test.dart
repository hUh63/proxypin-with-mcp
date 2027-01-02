/*
 * MCP 分组元信息的自洽性测试（v1.69.202）。
 *
 * 背景：`initialize.instructions` 里原本手写了一份 10 组的分组图例，而
 * `_computeToolGroup()` 实际会产出 20 个组（analyze / mutate / history /
 * diagnose / security / network_condition / websocket / quic / artex …）。
 * 手写清单必然落后：模型看到的组名与 tools/list 描述前缀 `[group]` 对不上，
 * 也没法从 catalog 判断某一组值不值得拉 schema。
 *
 * 现在图例从「当前启用工具」现算（按启用指纹缓存），并同步进 get_tool_catalog
 * 的 group_notes。这里锁住三者一致：
 *   catalog.groups ⊆ instructions 的 [group] 图例
 *   catalog.group_notes 覆盖 catalog.groups，且每条都非空
 *   tools/list?group=<g> 只回该组的工具（描述前缀就是这个组）
 */

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/mcp/mcp_server.dart';

void main() {
  final server = McpServer();

  group('分组图例与目录一致', () {
    test('initialize.instructions 覆盖 catalog 里出现的每一个分组', () async {
      final init = await server.sendRequest('initialize', {});
      expect(init, isNotNull);
      final instructions = init!['instructions'] as String;
      final catalog = await server.executeTool('get_tool_catalog', {}) as Map;
      final groups = (catalog['groups'] as Map).keys.cast<String>().toList();
      expect(groups, isNotEmpty);
      for (final g in groups) {
        expect(instructions, contains('[$g]'),
            reason: 'instructions 里缺少分组 [$g]（手写图例过期了）');
      }
    });

    test('get_tool_catalog 给每组附一句说明，且没有空值', () async {
      final catalog = await server.executeTool('get_tool_catalog', {}) as Map;
      final groups = (catalog['groups'] as Map).keys.cast<String>().toList();
      final notes = catalog['group_notes'] as Map?;
      expect(notes, isNotNull, reason: 'catalog 必须带 group_notes');
      for (final g in groups) {
        final note = notes![g];
        expect(note, isA<String>(), reason: '分组 $g 缺少一句话说明');
        expect((note as String).trim(), isNotEmpty);
      }
    });

    test('tools/list?group=<g> 只回该组工具，描述前缀与组名一致', () async {
      final catalog = await server.executeTool('get_tool_catalog', {}) as Map;
      final groups = (catalog['groups'] as Map).keys.cast<String>().toList();
      final probe = groups.first;
      final res = await server.sendRequest('tools/list', {'group': probe});
      expect(res, isNotNull);
      final tools = (res!['tools'] as List).cast<Map>();
      expect(tools, isNotEmpty);
      for (final t in tools) {
        expect((t['description'] as String).startsWith('[$probe] '), isTrue,
            reason: '${t['name']} 的描述前缀与 group=$probe 不一致');
      }
    });

    test('instructions / catalog 都在缓存下复用同一份图例（同指纹）', () async {
      final a = await server.sendRequest('initialize', {});
      final b = await server.sendRequest('initialize', {});
      expect(identical(a!['instructions'], b!['instructions']), isTrue,
          reason: '同一指纹下 instructions 应命中缓存，逐次拼接是白做功');
      final c1 = await server.executeTool('get_tool_catalog', {}) as Map;
      final c2 = await server.executeTool('get_tool_catalog', {}) as Map;
      expect(identical(c1, c2), isTrue, reason: 'catalog 缓存未命中');
    });
  });
}
