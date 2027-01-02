/*
 * MCP 运行时热路径的小回归。
 *
 * `McpAuditLog.recent()` 是 `get_mcp_audit` 的取数口，每次调用都会走一遍：
 * 之前的实现为了「从最新往前取 limit 条」先 `_records.toList()` 复制整条
 * 环形缓冲（满时 500 条），再 `reversed` 出第二个列表 —— 注释里写着要避免
 * 全量复制，代码里其实照做。现在改成「正序遍历 + 定长环形收集」：
 * Queue 直接迭代（零拷贝），只保留 limit 个槽位。
 *
 * 换算法最容易错的是「顺序」与「滤波后的取数」—— 这里逐条盯住。
 */
import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/mcp/mcp_runtime.dart';

void main() {
  group('McpAuditLog.recent：环形收集与旧语义一致', () {
    final log = McpAuditLog.instance;

    void seed(int count) {
      log.clear();
      for (var i = 0; i < count; i++) {
        log.add(McpCallRecord(
          at: DateTime.now(),
          tool: i.isEven ? 'a' : 'b',
          caller: 'test',
          durationMs: i,
          ok: i % 3 != 0,
        ));
      }
    }

    test('按时间顺序返回最近 limit 条', () {
      seed(12);
      final all = log.recent(limit: 100);
      expect(all, hasLength(12));
      expect(all.map((r) => r.durationMs).toList(),
          [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]);

      final last3 = log.recent(limit: 3);
      expect(last3.map((r) => r.durationMs).toList(), [9, 10, 11]);
    });

    test('工具过滤后仍取最新的 limit 条', () {
      seed(12);
      final onlyA = log.recent(limit: 3, tool: 'a');
      expect(onlyA.every((r) => r.tool == 'a'), isTrue);
      expect(onlyA.map((r) => r.durationMs).toList(), [6, 8, 10]);
      final onlyB = log.recent(limit: 10, tool: 'b');
      expect(onlyB.map((r) => r.durationMs).toList(), [1, 3, 5, 7, 9, 11]);
    });

    test('onlyFailed 只回失败条目', () {
      seed(12);
      final failed = log.recent(limit: 100, onlyFailed: true);
      expect(failed.map((r) => r.durationMs).toList(), [0, 3, 6, 9]);
      expect(failed.every((r) => !r.ok), isTrue);
    });

    test('limit 大于总数 / 空缓冲 / limit<=0', () {
      seed(5);
      expect(log.recent(limit: 50), hasLength(5));
      expect(log.recent(limit: 0), isEmpty);
      log.clear();
      expect(log.recent(limit: 10), isEmpty);
    });

    test('超过容量的环形缓冲只保留最后 capacity 条', () {
      final saved = log.capacity;
      log.capacity = 40;
      seed(100); // 环形缓冲自身按 capacity 裁剪
      final all = log.recent(limit: 1000);
      expect(all, hasLength(40));
      expect(all.first.durationMs, 60);
      expect(all.last.durationMs, 99);
      log.capacity = saved;
      log.clear();
    });
  });
}
