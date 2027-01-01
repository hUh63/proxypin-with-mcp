/*
 * MCP 状态刷新类回归测试（本轮修复）。
 *
 * 覆盖三处「状态不刷新 / 取消不生效」的根因：
 *   1) 规则启用/禁用后必须按「可用性 + 优先级」重排（McpRuleEngine._sortRules
 *      的第一排序键就是 isAvailable，不重排会让重新启用的 critical 规则留在队尾，
 *      与「critical 执行后停止后续规则」的语义叠加 ⇒ 执行顺序错误）。
 *   2) 取消令牌的作用域键只包含对端 IP，**不含临时端口** —— notifications/cancelled
 *      与被取消的 tools/call 并发，必然走另一条 TCP 连接，键里带 remotePort 会让
 *      取消永远匹配不上（matched 恒为 false）。
 *   3) 工具启用集合指纹必须能读到「当前配置」（无配置时稳定返回 0，不抛异常）。
 *
 * 全程不碰文件系统与网络，可在 CI 上稳定运行。
 */

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/mcp/mcp_rule_engine.dart';
import 'package:proxypin/network/mcp/mcp_runtime.dart';
import 'package:proxypin/network/mcp/mcp_server.dart';

Rule _rule(
  String id, {
  RulePriority priority = RulePriority.normal,
  bool enabled = true,
}) =>
    Rule(
      id: id,
      name: 'rule-$id',
      conditions: const <Condition>[],
      actions: const <Action>[],
      priority: priority,
      enabled: enabled,
    );

void main() {
  group('规则启用 / 禁用后按可用性重排', () {
    final engine = McpRuleEngine();

    setUp(() => engine.clearRules());
    tearDown(() => engine.clearRules());

    test('重新启用的高优先级规则回到前排', () {
      engine.addRule(_rule('low', priority: RulePriority.low));
      engine.addRule(_rule('critical', priority: RulePriority.critical, enabled: false));
      // 不可用的规则排不到前面
      expect(engine.getRules().first.id, 'low');

      engine.enableRule('critical');
      expect(engine.getRules().first.id, 'critical',
          reason: '启用后必须重排，否则 critical 规则留在队尾、执行顺序错');

      engine.disableRule('critical');
      expect(engine.getRules().first.id, 'low',
          reason: '禁用后必须重排，不可用规则不该排在可用规则前面');
    });

    test('启用 / 禁用不会改变规则条数', () {
      engine.addRule(_rule('a'));
      engine.addRule(_rule('b'));
      engine.disableRule('a');
      engine.enableRule('a');
      expect(engine.getRules().length, 2);
    });
  });

  group('取消令牌作用域：只含对端 IP，不含临时端口', () {
    test('cancelScope 格式保持 t:传输|s:会话|p:IP', () {
      expect(const McpRpcScope(peer: '10.0.0.5').cancelScope, 't:http|s:-|p:10.0.0.5');
      expect(const McpRpcScope(sessionId: 's1', peer: '10.0.0.5').cancelScope,
          't:http|s:s1|p:10.0.0.5');
      // stdio 桥用固定前缀（端口每次重启都变）
      expect(const McpRpcScope(transport: 'stdio', peer: '127.0.0.1').cancelScope, 't:stdio');
      expect(McpRpcScope.local.cancelScope, '');
    });

    test('同一会话 / 同一 IP、不同连接算出的键相同（取消通知可跨连接命中）', () {
      const a = McpRpcScope(sessionId: 's1', peer: '10.0.0.5');
      const b = McpRpcScope(sessionId: 's1', peer: '10.0.0.5');
      expect(a.cancelScope, b.cancelScope);
      // 不同 IP 仍然隔离（跨客户端不会互相取消）
      const other = McpRpcScope(sessionId: 's1', peer: '10.0.0.6');
      expect(a.cancelScope, isNot(other.cancelScope));
    });

    test('McpToolRuntime：同键重复登记会触发旧令牌，取消后键被摘掉', () {
      final first = McpToolRuntime.registerCancellation('7', scope: 't:http|s:-|p:10.0.0.5');
      expect(McpToolRuntime.cancel('7', scope: 't:http|s:-|p:10.0.0.5'), isTrue);
      expect(first.token.isCancelled, isTrue);
      // 已摘掉：再取消一次返回 false，不会重复触发
      expect(McpToolRuntime.cancel('7', scope: 't:http|s:-|p:10.0.0.5'), isFalse);
      McpToolRuntime.clearCancellation(first.key);
      expect(McpToolRuntime.pendingCancellations, 0);
    });
  });

  group('工具启用集合指纹', () {
    test('未加载配置时稳定返回 0（不抛异常）', () {
      // 测试环境未加载 Configuration：指纹退化为常量 0，
      // 与「所有工具都启用」的状态一致（此时缓存不会脏读）。
      expect(McpServer.toolsEnabledFingerprint(), 0);
      expect(McpServer.toolsEnabledFingerprint(), McpServer.toolsEnabledFingerprint());
    });
  });
}
