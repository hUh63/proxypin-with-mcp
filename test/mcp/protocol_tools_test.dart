/*
 * 现行 MCP 协议栈（lib/network/mcp）的工具表契约测试。
 *
 * 这份文件原先打的是**上游旧协议栈**（lib/mcp/protocol/mcp_server.dart 的 JSON-RPC 处理器
 * + lib/mcp/mcp_service.dart 端点）。旧栈已整条删除，这里改写为对现行 McpServer 的契约校验，
 * 保留旧文件当初唯一没被别的测试覆盖的那一条：
 *   - 设备控制工具 virtual_display 已对外暴露（标准 /mcp 端点），动作枚举齐全。
 *
 * 名字唯一 / description 非空 / inputSchema 形状 / 未知工具名错误语义
 * 已由 test/mcp/mcp_tools_test.dart 覆盖，不再重复。
 */

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/mcp/mcp_server.dart';

void main() {
  final server = McpServer();

  test('virtual_display 工具已暴露且动作齐全', () {
    final tools = server.getTools();
    final vd = tools.firstWhere((t) => t['name'] == 'virtual_display',
        orElse: () => throw StateError('virtual_display 不在 tools/list 里'));
    final schema = vd['inputSchema'] as Map;
    final action = (schema['properties'] as Map)['action'] as Map;
    expect(
        action['enum'],
        containsAll([
          'status',
          'apps',
          'start',
          'stop',
          'launch',
          'takeover',
          'resize',
          'tap',
          'double_tap',
          'longpress',
          'swipe',
          'key',
          'text',
          'screenshot',
          'dump_ui',
          'tap_text',
          'longpress_text',
          'wait_text',
          'wait_gone_text',
          'wait_change',
          'scripts',
          'run_script',
          'run_status',
          'app_traffic',
        ]));
    expect(schema['required'], contains('action'));
    expect((vd['description'] as String), contains('tap_text'));
  });
}
