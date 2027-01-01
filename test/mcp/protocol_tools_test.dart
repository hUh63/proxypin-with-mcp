/*
 * 新 MCP 协议栈（lib/mcp/protocol）的工具表契约测试：
 *   1) tools/list 名字唯一、description 非空、inputSchema 形状合法、required 都声明了；
 *   2) 设备控制工具 virtual_display 已对外暴露（标准 /mcp 端点，之前只有旧工具表里有）；
 *   3) 未知工具名返回 JSON-RPC invalidParams 错误（不是崩）。
 *
 * 全部不依赖真实流量 / Android 平台调用，可在单元测试环境直接跑。
 */

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/mcp/capture/flow_store.dart';
import 'package:proxypin/mcp/protocol/mcp_actions.dart';
import 'package:proxypin/mcp/protocol/mcp_server.dart';

void main() {
  final store = FlowStore();
  final server = McpServer(
    store: store,
    redactEnabled: () => true,
    extraTools: [...McpActions(store: store).tools(), McpActions.virtualDisplayTool()],
  );

  Future<List<Map>> listTools() async {
    final res = await server.handle({'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'});
    return (((res!['result'] as Map)['tools'] as List)).cast<Map>();
  }

  test('tools/list: 名字唯一、描述非空、schema 形状合法', () async {
    final tools = await listTools();
    expect(tools, isNotEmpty);
    final names = tools.map((t) => t['name'] as String).toList();
    expect(names.toSet().length, names.length, reason: 'tools/list 出现重名工具');
    for (final t in tools) {
      final name = t['name'] as String;
      expect(name.trim(), isNotEmpty);
      expect((t['description'] as String).trim(), isNotEmpty, reason: '$name 描述为空');
      final schema = t['inputSchema'] as Map;
      expect(schema['type'], 'object', reason: '$name schema.type');
      final props = schema['properties'] as Map;
      final required = (schema['required'] as List?) ?? const [];
      for (final key in required) {
        expect(props.containsKey(key), isTrue, reason: '$name 的 required 参数 $key 没有在 properties 里声明');
      }
    }
  });

  test('virtual_display 工具已暴露且动作齐全', () async {
    final tools = await listTools();
    final vd = tools.firstWhere((t) => t['name'] == 'virtual_display',
        orElse: () => throw StateError('virtual_display 不在 tools/list 里'));
    final schema = vd['inputSchema'] as Map;
    final action = (schema['properties'] as Map)['action'] as Map;
    expect(
        action['enum'],
        containsAll([
          'status',
          'start',
          'stop',
          'launch',
          'tap_text',
          'longpress_text',
          'wait_text',
          'wait_gone_text',
          'wait_change',
          'dump_ui',
          'screenshot',
          'run_script',
        ]));
    expect(schema['required'], contains('action'));
    expect((vd['description'] as String), contains('tap_text'));
  });

  test('tools/list 结果会被缓存复用（同一实例多次调用返回同一份列表对象）', () async {
    final a = await server.handle({'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'});
    final b = await server.handle({'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'});
    final la = (a!['result'] as Map)['tools'] as List;
    final lb = (b!['result'] as Map)['tools'] as List;
    expect(identical(la, lb), isTrue);
  });

  test('未知工具名返回 invalidParams 错误', () async {
    final res = await server.handle({
      'jsonrpc': '2.0',
      'id': 3,
      'method': 'tools/call',
      'params': {'name': 'no_such_tool', 'arguments': {}}
    });
    final err = res!['error'] as Map;
    expect(err['code'], -32602);
    expect('${err['message']}', contains('no_such_tool'));
  });
}
