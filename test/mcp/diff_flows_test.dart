/*
 * compare（比较两条 flow）的契约测试。
 *
 * v1.69.87 起 diff_flows / compare_requests 合并成 compare（mode: patch|meta），
 * 旧名仍可用（走重定向表），所以后半段直接拿 diff_flows 调，顺便锁住兼容层。
 *
 * 只测「不依赖真实流量」的部分：参数校验与 schema 形状。
 * 真正的 diff 结果由 lib/utils/text_diff.dart 的引擎测试覆盖，这里不重复造数据。
 */

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/mcp/mcp_server.dart';

void main() {
  final server = McpServer();

  test('compare 已注册，schema 声明了必需的 id_a / id_b', () {
    final tools = server.getTools();
    final tool = tools.firstWhere((t) => t['name'] == 'compare',
        orElse: () => throw StateError('compare 没有注册到 tools/list'));
    final schema = tool['inputSchema'] as Map;
    expect(schema['type'], 'object');
    final props = schema['properties'] as Map;
    expect(props.keys, containsAll(['id_a', 'id_b', 'mode', 'side', 'history_id']));
    expect((schema['required'] as List), containsAll(['id_a', 'id_b']));
    // 描述要带能力分组前缀，模型才知道这是抓包类工具
    expect((tool['description'] as String).startsWith('[capture]'), isTrue,
        reason: 'compare 应归到 capture 组');
  });

  test('diff_flows 作为旧名不再单列（但调用仍然有效）', () {
    final names = server.getTools().map((t) => t['name'] as String).toSet();
    expect(names.contains('diff_flows'), isFalse);
    expect(names.contains('compare_requests'), isFalse);
  });

  test('缺参数时返回可读错误而不是抛异常', () async {
    final r = await server.executeTool('diff_flows', {}) as Map;
    expect(r['error'], isA<String>());
    expect(r['error'].toString(), contains('id_a'));

    final r2 = await server.executeTool('diff_flows', {'id_a': 'x'}) as Map;
    expect(r2['error'], isA<String>());
  });

  test('side 只接受 request / response', () async {
    final r = await server.executeTool('diff_flows',
        {'id_a': 'a', 'id_b': 'b', 'side': 'header'}) as Map;
    expect(r['error'], isA<String>());
    expect(r['error'].toString(), contains('side'));
  });

  test('找不到 flow 时明确报 id，而不是静默返回空结果', () async {
    final r = await server.executeTool('diff_flows', {'id_a': 'nope', 'id_b': 'nope2'}) as Map;
    expect(r['error'], isA<String>());
    expect(r['error'].toString(), contains('nope'));
  });
}
