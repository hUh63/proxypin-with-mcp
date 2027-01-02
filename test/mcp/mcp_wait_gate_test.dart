/*
 * `mcpAwaitOnce`（事件驱动等待闸）的纯 Dart 单元测试。
 *
 * 背景：`wait_for_flow` 原来是
 * `while (!matched.isCompleted && elapsed < timeoutMs) { await Future.delayed(20ms); }`
 * —— 默认 10 秒 500 次唤醒、最长 120 秒 6000 次唤醒的纯忙等，并发闸允许多个调用
 * 同时在跑时这些短定时器会一直占着事件循环。现在改成「命中 / 超时（单个 Timer）/
 * 取消（cancel token 的 signal）」三路竞争。
 *
 * 这个文件盯死的正是「换算法不许换语义」：三种结束原因各自的结果、超时/取消之后
 * 才命中的情况、以及命中抛错时的传播。
 */
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/mcp/mcp_wait_gate.dart';

void main() {
  group('mcpAwaitOnce：三种结束原因', () {
    test('命中：返回 matched + 值，不等超时', () async {
      final matched = Completer<String>();
      Timer(const Duration(milliseconds: 20), () => matched.complete('flow-1'));
      final sw = Stopwatch()..start();
      final r = await mcpAwaitOnce<String>(matched: matched.future, timeoutMs: 5000);
      expect(r.outcome, McpWaitOutcome.matched);
      expect(r.isMatched, isTrue);
      expect(r.value, 'flow-1');
      expect(sw.elapsedMilliseconds, lessThan(2000), reason: '命中就该立刻返回，不能等到 timeout');
    });

    test('超时：返回 timedOut，耗时贴近 timeoutMs', () async {
      final matched = Completer<int>();
      final sw = Stopwatch()..start();
      final r = await mcpAwaitOnce<int>(matched: matched.future, timeoutMs: 120);
      final ms = sw.elapsedMilliseconds;
      expect(r.outcome, McpWaitOutcome.timedOut);
      expect(r.value, isNull);
      expect(ms, greaterThanOrEqualTo(100), reason: '不能提前超时');
      expect(ms, lessThan(1000), reason: '单个 Timer 到点就该回，不该多睡');
    });

    test('取消：等 cancelSignal 完成即返回 cancelled', () async {
      final matched = Completer<int>();
      final cancel = Completer<void>();
      Timer(const Duration(milliseconds: 20), () => cancel.complete());
      final sw = Stopwatch()..start();
      final r = await mcpAwaitOnce<int>(
        matched: matched.future,
        timeoutMs: 5000,
        cancelSignal: cancel.future,
      );
      expect(r.outcome, McpWaitOutcome.cancelled);
      expect(r.isCancelled, isTrue);
      expect(sw.elapsedMilliseconds, lessThan(2000));
    });

    test('进入等待前就已取消：立刻返回 cancelled（不再等一个超时周期）', () async {
      final matched = Completer<int>();
      final sw = Stopwatch()..start();
      final r = await mcpAwaitOnce<int>(
        matched: matched.future,
        timeoutMs: 10000,
        isCancelled: () => true,
      );
      expect(r.outcome, McpWaitOutcome.cancelled);
      expect(sw.elapsedMilliseconds, lessThan(200));
    });

    test('没有取消信号（不可取消的调用）时只由命中/超时决定', () async {
      final matched = Completer<int>();
      final r = await mcpAwaitOnce<int>(matched: matched.future, timeoutMs: 60);
      expect(r.outcome, McpWaitOutcome.timedOut);
    });
  });

  group('mcpAwaitOnce：边界与错误路径', () {
    test('超时之后才命中：不抛错、不改变已经返回的结果', () async {
      final matched = Completer<int>();
      final r = await mcpAwaitOnce<int>(matched: matched.future, timeoutMs: 50);
      expect(r.outcome, McpWaitOutcome.timedOut);
      // 超时后事件才到（真实场景：迟到的流量命中）。此时 Completer 已结算，
      // 迟到的一次 complete 不能把错误冒到 Zone 里变成未捕获异步错误。
      matched.complete(42);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(r.value, isNull);
    });

    test('取消之后才命中：同样被忽略', () async {
      final matched = Completer<int>();
      final cancel = Completer<void>();
      Timer(const Duration(milliseconds: 10), () => cancel.complete());
      final r = await mcpAwaitOnce<int>(
        matched: matched.future,
        timeoutMs: 5000,
        cancelSignal: cancel.future,
      );
      expect(r.outcome, McpWaitOutcome.cancelled);
      matched.complete(7);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(r.value, isNull);
    });

    test('命中抛错：错误原样传播（与 await matched.future 同语义）', () async {
      final matched = Completer<int>();
      Timer(const Duration(milliseconds: 10), () => matched.completeError(StateError('boom')));
      await expectLater(
        mcpAwaitOnce<int>(matched: matched.future, timeoutMs: 5000),
        throwsA(isA<StateError>()),
      );
    });

    test('已经完成的 matched：正常取到值（不挂、不超时）', () async {
      final r = await mcpAwaitOnce<String>(
        matched: Future<String>.value('already'),
        timeoutMs: 5000,
      );
      expect(r.outcome, McpWaitOutcome.matched);
      expect(r.value, 'already');
    });

    test('命中与取消同时就绪时，命中优先（语义不变）', () async {
      final matched = Completer<int>();
      final cancel = Completer<void>();
      // 先让 matched 完成，再触发取消：await 之前两者都已完成，
      // 结果必须是 matched（旧实现的循环里也是先判 isCompleted 再判取消）。
      matched.complete(1);
      cancel.complete();
      final r = await mcpAwaitOnce<int>(
        matched: matched.future,
        timeoutMs: 5000,
        cancelSignal: cancel.future,
      );
      expect(r.outcome, McpWaitOutcome.matched);
      expect(r.value, 1);
    });
  });

  group('mcpAwaitOnce：并发与超时精度', () {
    test('单个 Timer 到点才结算：timeoutMs=300 不会提前也不会多睡', () async {
      final matched = Completer<int>();
      final sw = Stopwatch()..start();
      final r = await mcpAwaitOnce<int>(matched: matched.future, timeoutMs: 300);
      final ms = sw.elapsedMilliseconds;
      expect(r.outcome, McpWaitOutcome.timedOut);
      expect(ms, greaterThanOrEqualTo(280));
      expect(ms, lessThan(1500));
    });

    test('并发 50 个等待：各自独立结算，互不串台', () async {
      final results = <int, McpWaitOutcome>{};
      final futures = <Future<void>>[];
      for (var i = 0; i < 50; i++) {
        final index = i;
        final matched = Completer<int>();
        // 偶数号在 15ms 后命中，奇数号一直不命中 → 60ms 超时
        if (index.isEven) {
          Timer(Duration(milliseconds: 10 + index % 7), () => matched.complete(index));
        }
        futures.add(mcpAwaitOnce<int>(matched: matched.future, timeoutMs: 70).then((r) {
          results[index] = r.outcome;
        }));
      }
      await Future.wait(futures);
      expect(results.length, 50);
      expect(results[0], McpWaitOutcome.matched);
      expect(results[1], McpWaitOutcome.timedOut);
      expect(results[48], McpWaitOutcome.matched);
      expect(results[49], McpWaitOutcome.timedOut);
    });
  });
}
