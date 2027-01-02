/*
 * Copyright 2023 Hongen Wang
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      https://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */
import 'dart:async';

/// 一次「等待型」工具调用（wait_for_flow / expect_request …）的结束原因。
enum McpWaitOutcome {
  /// 被监听的事件命中了等待条件。
  matched,

  /// 等到了超时上限，仍没有命中。
  timedOut,

  /// 客户端发了 `notifications/cancelled`。
  cancelled,
}

/// [mcpAwaitOnce] 的返回值：结束原因 + 命中时的值。
class McpWaitResult<T> {
  const McpWaitResult._(this.outcome, this.value);

  final McpWaitOutcome outcome;
  final T? value;

  bool get isMatched => outcome == McpWaitOutcome.matched;

  bool get isCancelled => outcome == McpWaitOutcome.cancelled;

  bool get isTimedOut => outcome == McpWaitOutcome.timedOut;
}

/// 一次性、事件驱动的等待：在「命中 / 超时 / 取消」三者中取最先发生的一个。
///
/// 为什么不是轮询：`wait_for_flow` 之类的工具原本写的是
/// `while (!matched && elapsed < timeoutMs) { await Future.delayed(20ms); }`。
/// 20ms 一次 → 默认 10s 是 500 次唤醒，最长 120s 是 6000 次唤醒；而 MCP 的
/// 并发闸允许几十个调用同时在跑，纯忙等既白烧 CPU 也让事件循环里排满短定时器。
/// 这里改为三路竞争（命中由监听回调 complete，超时用**单个** Timer，取消直接等
/// cancel token 的 signal），等待期间零唤醒。
///
/// 语义保证：
///   - 返回的 [McpWaitResult.outcome] 只可能是三种之一，绝不含糊；
///   - 超时/取消返回时，超时用的 Timer 一定被 cancel（不会留到超时点）；
///   - [matched] 抛出的错误会原样抛出（旧实现 `await matched.future` 也是这个语义），
///     且不会变成「未捕获的异步错误」；
///   - [matched] 在超时/取消之后才完成时不会有任何副作用（Completer 已完成即忽略）；
///   - 命中与取消同时就绪时命中优先（旧实现也是先判 isCompleted 再判取消）。
///
/// [isCancelled] 用于进入等待前先判一次已取消（例如取消通知早于等待开始就到了）；
/// [cancelSignal] 是取消令牌的 `Future`，缺省表示这次调用不可取消。
Future<McpWaitResult<T>> mcpAwaitOnce<T>({
  required Future<T> matched,
  required int timeoutMs,
  Future<void>? cancelSignal,
  bool Function()? isCancelled,
}) {
  // 已经取消了就别等：立刻按取消返回（与旧轮询实现的第一个循环判断等价）。
  if (isCancelled != null && isCancelled()) {
    return Future<McpWaitResult<T>>.value(
        McpWaitResult<T>._(McpWaitOutcome.cancelled, null));
  }
  final completer = Completer<McpWaitResult<T>>();
  Timer? timer;

  void settle(McpWaitOutcome outcome, T? value) {
    if (completer.isCompleted) return;
    timer?.cancel();
    timer = null;
    completer.complete(McpWaitResult<T>._(outcome, value));
  }

  // 单个 Timer 负责超时（不是每 20ms 一个，也不是 Future.delayed 链）。
  timer = Timer(Duration(milliseconds: timeoutMs), () {
    settle(McpWaitOutcome.timedOut, null);
  });

  matched.then((value) {
    settle(McpWaitOutcome.matched, value);
  }, onError: (Object error, StackTrace stack) {
    if (completer.isCompleted) return;
    timer?.cancel();
    timer = null;
    completer.completeError(error, stack);
  });

  // 只在真的有取消信号时才挂监听。
  //
  // 不能用一个「共享的永不完成 Future」当默认值：`then` 会给它加监听器而它
  // 永远不完成 → 监听器链只增不减，每个不可取消的等待都往同一条链表上钉一个
  // 闭包（顺带钉住 completer），是个只会涨的记忆泄漏。
  final cancel = cancelSignal;
  if (cancel != null) {
    // 取消信号完成后立刻结算（已取消时上面的 isCancelled 检查会先拦住，
    // 但 token 也可能在「检查之后、注册监听之前」这一刻被触发）。
    unawaited(cancel.then((_) {
      settle(McpWaitOutcome.cancelled, null);
    }));
  }

  return completer.future;
}
