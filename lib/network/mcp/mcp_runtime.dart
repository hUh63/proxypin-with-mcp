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
import 'dart:collection';

import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/utils/text_stats.dart' show utf8LengthOf;

/// 单次工具调用的取消令牌：触发标记随 token 存活，
/// 即使调用结束后从登记表移除，仍在后台收尾的协作式轮询也能看到取消状态。
class McpCancelToken {
  final Completer<void> _completer = Completer<void>();

  bool _triggered = false;

  bool get isCancelled => _triggered;

  Future<void> get signal => _completer.future;

  void _fire() {
    if (_triggered) return;
    _triggered = true;
    if (!_completer.isCompleted) _completer.complete();
  }
}

/// MCP 工具调用被并发闸拒绝时抛出（忙时快速失败，而不是排长队）。
class McpBusyException implements Exception {
  final String message;

  McpBusyException(this.message);

  @override
  String toString() => message;
}

/// 客户端 `notifications/cancelled` 取消当前工具调用时抛出。
/// 与 [McpBusyException] 一样属于预期内的执行中止，而非内部错误。
class McpCancelledException implements Exception {
  final String message;

  McpCancelledException(this.message);

  @override
  String toString() => message;
}

/// 单次工具调用的审计条目。
///
/// 出于隐私考虑**只记录参数名，不记录参数值**（值可能含抓包内容与凭据）。
class McpCallRecord {
  final DateTime at;
  final String tool;
  final String caller;
  final int durationMs;
  final bool ok;
  final String? error;
  final List<String> argKeys;
  final int argBytes;

  McpCallRecord({
    required this.at,
    required this.tool,
    required this.caller,
    required this.durationMs,
    required this.ok,
    this.error,
    this.argKeys = const [],
    this.argBytes = 0,
  });

  Map<String, dynamic> toJson() => {
        'at': at.toIso8601String(),
        'tool': tool,
        'caller': caller,
        'duration_ms': durationMs,
        'ok': ok,
        if (error != null) 'error': error,
        'arg_keys': argKeys,
        'arg_bytes': argBytes,
      };
}

class _ToolStat {
  /// 每工具保留的耗时样本数（环形）。128 个 int 只占 1KB，
  /// 但足以让 p95 不被个别极值带偏。
  static const int kSampleSize = 128;

  int calls = 0;
  int failed = 0;
  int totalMs = 0;
  int maxMs = 0;

  final List<int> _samples = List<int>.filled(kSampleSize, 0);
  int _sampleCount = 0;
  int _sampleCursor = 0;

  /// 排序后的样本缓存。旧实现每次取分位都要「拷一份 + 排序」，
  /// 而 `toJson` / `_slowestTools` 一次序列化里会为同一个工具算好几遍
  /// （p95 用于排序、p95 用于输出、p99 用于输出），N 个工具就排 N×3 次。
  List<int>? _sorted;

  void record(int ms, bool ok) {
    calls++;
    if (!ok) failed++;
    totalMs += ms;
    if (ms > maxMs) maxMs = ms;
    _samples[_sampleCursor] = ms;
    _sampleCursor = (_sampleCursor + 1) % kSampleSize;
    if (_sampleCount < kSampleSize) _sampleCount++;
    _sorted = null; // 新样本进来才失效
  }

  /// 有效区间的样本（升序）。没有样本时返回空表。
  List<int> _sortedSamples() {
    final cached = _sorted;
    if (cached != null) return cached;
    // 只对有效区间排序，避免把环形缓冲里的 0 也算进去。
    final list = <int>[
      for (var i = 0; i < _sampleCount; i++) _samples[i],
    ]..sort();
    _sorted = list;
    return list;
  }

  /// 最近样本的 [p] 分位耗时（毫秒）。没有样本时返回 0。
  int percentile(double p) {
    final list = _sortedSamples();
    if (list.isEmpty) return 0;
    var idx = ((list.length - 1) * p / 100).round();
    if (idx < 0) idx = 0;
    if (idx >= list.length) idx = list.length - 1;
    return list[idx];
  }

  Map<String, dynamic> toJson() => {
        'calls': calls,
        'failed': failed,
        'avg_ms': calls == 0 ? 0 : (totalMs / calls).round(),
        'p95_ms': percentile(95),
        'p99_ms': percentile(99),
        'max_ms': maxMs,
        'samples': _sampleCount,
      };
}

/// MCP 运行时指标（进程内累计，服务重启后清零）。
///
/// 与 `get_performance_metrics` 原有的「进程内存 + 抓包统计」不同：
/// 这里衡量的是 **MCP 服务自身**的运行状况（调用量、失败率、并发水位）。
class McpMetrics {
  McpMetrics._();

  static final McpMetrics instance = McpMetrics._();

  DateTime? _startedAt;
  int _totalCalls = 0;
  int _failedCalls = 0;
  int _rejectedCalls = 0;
  int _timeoutCalls = 0;
  int _invalidCalls = 0;
  int _inflight = 0;
  int _peakInflight = 0;
  final Map<String, _ToolStat> _byTool = {};

  /// 全局最近耗时样本（跨工具），用于整机 p95。
  static const int _kSampleSize = 256;
  final List<int> _samples = List<int>.filled(_kSampleSize, 0);
  int _sampleCount = 0;
  int _sampleCursor = 0;

  /// 整机样本的排序缓存（recordCall / reset 时失效）。
  List<int>? _sortedSamples;

  List<int> _sorted() {
    final cached = _sortedSamples;
    if (cached != null) return cached;
    final list = <int>[
      for (var i = 0; i < _sampleCount; i++) _samples[i],
    ]..sort();
    _sortedSamples = list;
    return list;
  }

  int _percentile(double p) {
    final list = _sorted();
    if (list.isEmpty) return 0;
    var idx = ((list.length - 1) * p / 100).round();
    if (idx < 0) idx = 0;
    if (idx >= list.length) idx = list.length - 1;
    return list[idx];
  }

  void markStarted() {
    _startedAt = DateTime.now();
  }

  void markInflight(int delta) {
    _inflight += delta;
    if (_inflight < 0) _inflight = 0;
    if (_inflight > _peakInflight) _peakInflight = _inflight;
  }

  void recordCall(String tool, int durationMs, bool ok) {
    _totalCalls++;
    if (!ok) _failedCalls++;
    (_byTool[tool] ??= _ToolStat()).record(durationMs, ok);
    _samples[_sampleCursor] = durationMs;
    _sampleCursor = (_sampleCursor + 1) % _kSampleSize;
    if (_sampleCount < _kSampleSize) _sampleCount++;
    _sortedSamples = null; // 全局分位缓存失效
  }

  void recordRejected() => _rejectedCalls++;

  void recordTimeout() => _timeoutCalls++;

  void recordInvalid() => _invalidCalls++;

  int get inflight => _inflight;

  void reset() {
    _startedAt = DateTime.now();
    _totalCalls = 0;
    _failedCalls = 0;
    _rejectedCalls = 0;
    _timeoutCalls = 0;
    _invalidCalls = 0;
    _inflight = 0;
    _peakInflight = 0;
    _byTool.clear();
    _sampleCount = 0;
    _sampleCursor = 0;
    _sortedSamples = null;
  }

  /// 按 p95 排的 Top 5 慢工具：让「哪个工具在拖后腿」自己浮出来，
  /// 不用挨个猜（调用少于 3 次的样本没统计意义，不参与排名）。
  List<Map<String, dynamic>> _slowestTools() {
    // 每条工具的分位只算一次：旧实现在 comparator 里反复调 percentile(95)，
    // 排序时是 O(n log n) 次排序计算，算完还得再算一遍写进结果。
    final scored = <({String tool, _ToolStat stat, int p95})>[];
    for (final e in _byTool.entries) {
      if (e.value.calls < 3) continue;
      scored.add((tool: e.key, stat: e.value, p95: e.value.percentile(95)));
    }
    scored.sort((a, b) => b.p95.compareTo(a.p95));
    return [
      for (final s in scored.take(5))
        {
          'tool': s.tool,
          'p95_ms': s.p95,
          'avg_ms': s.stat.calls == 0
              ? 0
              : (s.stat.totalMs / s.stat.calls).round(),
          'calls': s.stat.calls,
        }
    ];
  }

  Map<String, dynamic> toJson() {
    final started = _startedAt;
    final tools = <String, dynamic>{};
    final sorted = _byTool.entries.toList()
      ..sort((a, b) => b.value.calls.compareTo(a.value.calls));
    for (final entry in sorted) {
      tools[entry.key] = entry.value.toJson();
    }
    return {
      'started_at': started?.toIso8601String(),
      'uptime_seconds':
          started == null ? 0 : DateTime.now().difference(started).inSeconds,
      'total_calls': _totalCalls,
      'failed_calls': _failedCalls,
      'rejected_calls': _rejectedCalls,
      'timeout_calls': _timeoutCalls,
      'invalid_calls': _invalidCalls,
      'failure_rate': _totalCalls == 0
          ? 0.0
          : double.parse((_failedCalls / _totalCalls).toStringAsFixed(4)),
      'inflight': _inflight,
      'peak_inflight': _peakInflight,
      'p50_ms': _percentile(50),
      'p95_ms': _percentile(95),
      'p99_ms': _percentile(99),
      'tools_reported': tools.length,
      'slowest_tools': _slowestTools(),
      'by_tool': tools,
    };
  }
}

/// MCP 工具调用审计（内存环形缓冲，默认保留最近 500 条）。
class McpAuditLog {
  McpAuditLog._();

  static final McpAuditLog instance = McpAuditLog._();

  final Queue<McpCallRecord> _records = Queue();

  /// 保留条数上限。
  int capacity = 500;

  void add(McpCallRecord record) {
    _records.addLast(record);
    while (_records.length > capacity) {
      _records.removeFirst();
    }
  }

  int get length => _records.length;

  void clear() => _records.clear();

  List<McpCallRecord> recent({int limit = 100, String? tool, bool? onlyFailed}) {
    if (limit <= 0) return const [];
    // 从队尾（最新）往前取够 limit 条就停：旧实现先 `toList()` 把整张过滤结果
    // 复制一遍（环形缓冲满时是 500 条），再 sublist 砍掉前面那 400 条 ——
    // `get_mcp_audit` 每次都要白复制 500 个记录对象。
    //
    // 但「从队尾往前」在 Queue 上要么复制快照、要么反向迭代；这里换成
    // 正序遍历 + 定长环形收集：Queue 直接迭代（零拷贝），只留 limit 个槽，
    // 记满就是最后 limit 条，再按时间顺序拼出来。
    final filterTool = tool != null && tool.isNotEmpty ? tool : null;
    final failedOnly = onlyFailed == true;
    final ring = List<McpCallRecord?>.filled(limit, null);
    var matched = 0;
    for (final r in _records) {
      if (filterTool != null && r.tool != filterTool) continue;
      if (failedOnly && r.ok) continue;
      ring[matched % limit] = r;
      matched++;
    }
    final take = matched < limit ? matched : limit;
    final out = <McpCallRecord>[];
    for (var i = matched - take; i < matched; i++) {
      out.add(ring[i % limit]!);
    }
    return out;
  }
}

/// 并发闸。
///
/// Dart 标准库没有 Semaphore，这里用「在飞计数 + 等待队列」实现：
/// 超过 [maxConcurrent] 的调用进入队列，队列也满时**立刻拒绝**
/// （忙时快速失败，避免连接排长队把内存吃满）。
class McpGate {
  McpGate({
    // 本地单进程场景：工具大多是内存查询 + 少量 IO 等待，24 路并发足够，
    // 又不会让 list_flows 这类重查询把 CPU 抢满。
    this.maxConcurrent = 24,
    this.queueLimit = 96,
    // 排队上限 8s：5s 在 batch_call(50) 这种批量下容易误判超时，客户端重试
    // 反而更慢；真正的慢工具由 per-tool 超时兜底。
    this.waitTimeout = const Duration(seconds: 8),
  });

  int maxConcurrent;
  int queueLimit;
  Duration waitTimeout;

  int _running = 0;
  int _queued = 0;
  final Queue<Completer<void>> _waiters = Queue();

  bool get isSaturated => _running >= maxConcurrent && _queued >= queueLimit;

  int get queued => _queued;
  int get running => _running;

  Future<T> run<T>(Future<T> Function() task) async {
    if (_running < maxConcurrent) {
      _running++;
    } else {
      if (_queued >= queueLimit) {
        throw McpBusyException(
            'MCP server is busy: $maxConcurrent running, $queueLimit queued. Retry shortly.');
      }
      final completer = Completer<void>();
      _waiters.add(completer);
      _queued++;
      try {
        await completer.future.timeout(waitTimeout);
      } on TimeoutException {
        // 竞态：_handOffSlot 可能恰好在这一刻把名额交给了本 waiter（complete 已生效，
        // 但 timeout 的定时器同时也触发了）。此时名额已经算给自己，必须继续执行 ——
        // 旧实现无条件把它从队列摘掉并抛 busy，那个名额就凭空消失了。反复命中会让
        // 闸门持续缩水（_running 长期偏高、名额越来越少），最终所有调用都返回 busy。
        if (!completer.isCompleted) {
          // 确实是等待超时：把占位从队列里摘掉，避免名额泄漏
          _waiters.remove(completer);
          _queued--;
          throw McpBusyException(
              'MCP server is busy: waited ${waitTimeout.inSeconds}s for a free slot.');
        }
      }
      _queued--;
      // 名额是**交接**过来的：_handOffSlot 把槽位直接转给本 waiter 时没有把
      // _running 减掉（见那里的注释），所以这里不能再 ++。
    }

    try {
      return await task();
    } finally {
      // 直接把槽位交给下一个等待者；没人排队才真正归还计数。
      //
      // 旧实现是「先 _running-- 再 releaseNext」，而 waiter 恢复执行是下一个
      // microtask 才发生的：这个空档里到达的新任务会看到 _running < maxConcurrent
      // 于是再抢一个名额 → 在飞数瞬时超过上限（24 路并发时能到 25~32），
      // 「峰值并发」指标与实际的 CPU/内存压力也对不上。
      if (!_handOffSlot()) _running--;
    }
  }

  /// 把当前槽位直接交接给队首等待者；没有等待者时返回 false（由调用方归还计数）。
  bool _handOffSlot() {
    while (_waiters.isNotEmpty) {
      final next = _waiters.removeFirst();
      if (!next.isCompleted) {
        next.complete();
        return true;
      }
    }
    return false;
  }

  Map<String, dynamic> toJson() => {
        'max_concurrent': maxConcurrent,
        'queue_limit': queueLimit,
        'wait_timeout_ms': waitTimeout.inMilliseconds,
        'running': _running,
        'queued': _queued,
        'saturated': isSaturated,
      };
}

/// 工具调用的统一执行入口。
///
/// 顺序：Schema 校验 → 并发闸 → per-tool 超时 → 指标与审计。
/// 把这段逻辑收敛在一处，避免在 HTTP / SSE / stdio 等多个入口各写一遍。
class McpToolRuntime {
  McpToolRuntime._();

  /// 默认超时（毫秒）。
  static const int defaultTimeoutMs = 120000;

  /// 按工具覆盖超时：设备类工具走 MethodChannel，卡住时不该占用 120 秒。
  static const Map<String, int> toolTimeoutMs = {
    'shell': 60000,
    'screenshot': 30000,
    'dump_ui': 30000,
    'tap_screen': 30000,
    'long_press': 30000,
    'swipe_screen': 30000,
    'key_event': 30000,
    'input_text': 30000,
    'get_current_activity': 20000,
    'get_device_info': 20000,
    'open_accessibility_settings': 20000,
    'start_proxy': 30000,
    'stop_proxy': 30000,
    'har': 60000,
    'diagnose_capture': 45000,
    'get_quic_sessions': 45000,
    'get_client_setup': 20000,
    'keep_alive': 45000,
  };

  /// 是否启用按 inputSchema 的参数校验。
  static bool strictValidation = true;

  static final McpGate gate = McpGate();

  /// `notifications/cancelled` 的「作用域 + requestId」→ 取消令牌。
  ///
  /// 客户端取消通知与正在执行的 tools/call 是两个独立的 HTTP 请求，
  /// 必须通过这张表把取消事件交到对应的工具调用上。
  ///
  /// 键必须是**组合键**：JSON-RPC id 只在单条连接/单个会话内唯一，
  /// 两个客户端（或同一客户端的两条连接）都从 id=1 开始时，用全局 id 做键
  /// 会让一方的 notifications/cancelled 掐掉另一方正在跑的工具调用。
  static final Map<String, McpCancelToken> _cancellations = {};

  /// 取消登记表的组合键：作用域为空时退化为裸 id（进程内直调路径）。
  static String cancelKey(String scope, String requestId) =>
      scope.isEmpty ? requestId : '$scope|id:$requestId';

  /// 当前登记表里的键数（仅用于测试/诊断）。
  static int get pendingCancellations => _cancellations.length;

  /// 登记一个可被取消的调用；返回取消令牌与信号。
  /// 同一键重复登记时先触发旧令牌，避免旧调用悬挂。
  ///
  /// [scope] 见 [cancelKey]：调用方（入口）负责把 sessionId + remoteAddress
  /// 组合起来传进来，保证跨客户端不会互相取消。
  static ({String key, Future<void> signal, McpCancelToken token})
      registerCancellation(String requestId, {String scope = ''}) {
    final key = cancelKey(scope, requestId);
    _cancellations.remove(key)?._fire();
    final token = McpCancelToken();
    _cancellations[key] = token;
    return (key: key, signal: token.signal, token: token);
  }

  /// 客户端发来 notifications/cancelled：中断对应调用（闸门在 finally 里立刻释放）。
  /// 必须用与登记时**同一个 scope** 查找，否则查不到（也就取消不到）。
  static bool cancel(String? requestId, {String scope = ''}) {
    if (requestId == null || requestId.isEmpty) return false;
    final token = _cancellations.remove(cancelKey(scope, requestId));
    if (token == null) return false;
    token._fire();
    return true;
  }

  /// 当前 Zone 内运行的工具是否已被客户端取消。
  /// [run] 用 `runZoned` 注入 token，工具内部的轮询循环无需透传参数即可检查；
  /// token 的触发标记在登记表清理后依然有效。
  static bool isCurrentCancelled() =>
      (Zone.current[#mcp_cancel_token] as McpCancelToken?)?.isCancelled ?? false;

  /// 当前 Zone 内运行的工具的取消信号（未登记可取消调用时为 null）。
  ///
  /// 给「阻塞等待型」工具用：等 `signal` 完成即可在客户端 `notifications/cancelled`
  /// 到达的瞬间被唤醒，不必每隔几十毫秒醒来查一次 [isCurrentCancelled]。
  static Future<void>? get currentCancelSignal =>
      (Zone.current[#mcp_cancel_token] as McpCancelToken?)?.signal;

  static void _cleanupCancellation(String key) {
    _cancellations.remove(key);
  }

  /// 调用结束后清理取消登记，避免长期累积。
  static void clearCancellation(String key) => _cleanupCancellation(key);

  static int timeoutMsFor(String tool) => toolTimeoutMs[tool] ?? defaultTimeoutMs;

  /// 按值迭代估算 UTF-8 字节长度，不构造 args.toString() 全量字符串
  /// （抓包 / base64 body 动辄数 MB，旧实现每次审计都复制一份完整文本）。
  static int estimateUtf8Bytes(Object? value) {
    int total = 0;
    var visited = 0;
    const maxNodes = 4096; // 只用于审计计数，超量后停止展开防止病态输入
    final stack = <Object?>[value];
    while (stack.isNotEmpty && visited < maxNodes) {
      final current = stack.removeLast();
      visited++;
      if (current == null) {
        total += 4;
      } else if (current is String) {
        total += _utf8Length(current);
      } else if (current is int || current is double || current is bool) {
        total += current.toString().length;
      } else if (current is Map) {
        for (final e in current.entries) {
          total += _utf8Length(e.key.toString());
          if (stack.length < maxNodes) stack.add(e.value);
        }
      } else if (current is Iterable) {
        for (final e in current) {
          if (stack.length < maxNodes) stack.add(e);
        }
      } else {
        total += _utf8Length(current.toString());
      }
    }
    return total;
  }

  /// String 的 UTF-8 编码长度。
  ///
  /// 旧实现先跑 `RegExp(r'[^\x00-\x7F]')` 扫一遍，命中后再 `utf8.encode(s)`
  /// **分配一整份字节数组**只为取 `.length`：抓包 body / base64 动辄几 MB，
  /// 每次审计都白分配一份同样大小的临时垃圾（审计是每次工具调用都跑的）。
  /// 改走 [utf8LengthOf]：Rust 内核一趟 u16 扫描，零分配；内核不可用时回退
  /// 同样零分配的 Dart 实现，口径与 `utf8.encode(s).length` 逐位一致。
  static int _utf8Length(String s) => utf8LengthOf(s);

  /// 统一入口。
  ///
  /// [invoke] 是工具的真正实现（通常是 `_executeTool` 的一个分支）。
  /// [inputSchema] 为该工具的声明式参数约束，用于前置校验。
  /// [cancelSignal] 由 `notifications/cancelled` 触发；[cancelKey] 用于协作式轮询检查。
  static Future<dynamic> run(
    String tool,
    Map<String, dynamic> args,
    Future<dynamic> Function() invoke, {
    Map<String, dynamic>? inputSchema,
    String caller = 'unknown',
    bool acquireSlot = true,
    Future<void>? cancelSignal,
    McpCancelToken? cancelToken,
  }) async {
    // 单调时钟计时：旧实现用 DateTime.now() 相减，系统时间被 NTP / 用户调表
    // 往回拨时会算出**负耗时**（指标里的 avg/p95 直接被带偏，审计里出现
    // duration_ms: -3600000）。Stopwatch 不受墙上时钟影响。
    final sw = Stopwatch()..start();

    // 1) 参数校验
    if (strictValidation && inputSchema != null) {
      final problem = validateArguments(tool, args, inputSchema);
      if (problem != null) {
        McpMetrics.instance.recordInvalid();
        _audit(tool, caller, sw.elapsedMilliseconds, false, problem, args);
        // 按 MCP 规范，工具级错误作为结果返回（isError: true），而不是协议错误
        return {'error': 'Invalid arguments: $problem'};
      }
    }

    // 2) 并发闸 + 3) 超时
    McpMetrics.instance.markInflight(1);
    try {
      final timeout = Duration(milliseconds: timeoutMsFor(tool));
      // 超时只在闸内做：闸外再套一层 timeout 会在「等待名额」期间抛异常，
      // 绕过 gate 的 finally，导致并发名额泄漏。
      //
      // acquireSlot=false 用于 batch：batch 自己已经占了名额，内部步骤再申请
      // 会导致「N 个 batch 各持 1 个名额、又都等下一个」的互等死锁。
      Future<dynamic> invokeWithTimeout() => runZoned(() {
            final effectiveSignal = cancelSignal ?? cancelToken?.signal;
            final Future<dynamic> body = effectiveSignal == null
                ? invoke()
                : Future.any<dynamic>([
                    invoke(),
                    effectiveSignal.then<dynamic>(
                        (_) => throw McpCancelledException('Tool "$tool" cancelled')),
                  ]);
            return body.timeout(
              timeout,
              onTimeout: () => throw TimeoutException(
                  'Tool "$tool" timed out after ${timeout.inMilliseconds}ms'),
            );
          }, zoneValues: {#mcp_cancel_token: cancelToken});
      final result = acquireSlot
          ? await gate.run(invokeWithTimeout)
          : await invokeWithTimeout();
      final ok = !(result is Map && result.containsKey('error'));
      McpMetrics.instance.recordCall(tool, sw.elapsedMilliseconds, ok);
      _audit(tool, caller, sw.elapsedMilliseconds, ok,
          // !ok 就等于「result 是 Map 且带 error」，所以这里不用再判 is Map。
          ok ? null : result['error']?.toString(), args);
      return result;
    } on McpBusyException catch (e) {
      McpMetrics.instance.recordRejected();
      _audit(tool, caller, sw.elapsedMilliseconds, false, e.message, args);
      return {'error': e.message};
    } on McpCancelledException catch (e) {
      McpMetrics.instance.recordCall(tool, sw.elapsedMilliseconds, false);
      _audit(tool, caller, sw.elapsedMilliseconds, false, e.message, args);
      return {'error': e.message, 'cancelled': true};
    } on TimeoutException catch (e) {
      McpMetrics.instance.recordTimeout();
      McpMetrics.instance.recordCall(tool, sw.elapsedMilliseconds, false);
      _audit(tool, caller, sw.elapsedMilliseconds, false, e.message ?? 'timeout',
          args);
      return {'error': 'Tool "$tool" timed out'};
    } catch (e) {
      McpMetrics.instance.recordCall(tool, sw.elapsedMilliseconds, false);
      _audit(tool, caller, sw.elapsedMilliseconds, false, e.toString(), args);
      rethrow;
    } finally {
      McpMetrics.instance.markInflight(-1);
    }
  }

  static void _audit(String tool, String caller, int durationMs, bool ok,
      String? error, Map<String, dynamic> args) {
    final bytes = estimateUtf8Bytes(args);
    McpAuditLog.instance.add(McpCallRecord(
      at: DateTime.now(),
      tool: tool,
      caller: caller,
      // 耗时由调用方的 Stopwatch 给出：旧实现这里有两次 DateTime.now()
      // （一次 at、一次再减 startedAt），同一次调用里的两个时间点互相对不上。
      durationMs: durationMs,
      ok: ok,
      error: error,
      argKeys: args.keys.map((k) => k.toString()).toList(growable: false),
      argBytes: bytes,
    ));
  }

  /// 按 JSON-Schema 校验参数，返回第一条错误描述；通过则返回 null。
  ///
  /// 只做**保守**校验：必填项、类型、enum、数值区间。
  /// 未在 schema 中声明的额外参数一律放行（向前兼容）。
  /// 与 `mcpAsInt` 完全相同的归一规则（"50" → 50）。
  /// 校验必须与工具实现同一口径，否则「实现里能吃下 "50"，校验却先把它拒了」。
  static int? normalizeInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value.trim());
    return null;
  }

  /// 与 `mcpAsBool` 完全相同的归一规则（"true" / "1" / "on" → true）。
  static bool? normalizeBool(Object? value) {
    if (value is bool) return value;
    if (value is num) return value != 0;
    if (value is String) {
      final v = value.trim().toLowerCase();
      if (v == 'true' || v == '1' || v == 'yes' || v == 'on') return true;
      if (v == 'false' || v == '0' || v == 'no' || v == 'off') return false;
    }
    return null;
  }

  /// 与 `mcpAsDouble` 完全相同的归一规则（"0.5" → 0.5）。
  static double? normalizeDouble(Object? value) {
    if (value is double) return value;
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value.trim());
    return null;
  }

  static String? validateArguments(
      String tool, Map<String, dynamic> args, Map<String, dynamic> schema) {
    final type = schema['type'];
    if (type is String && type != 'object') return null;

    final required = schema['required'];
    if (required is List) {
      for (final item in required) {
        if (item is String && !args.containsKey(item)) {
          return 'missing required parameter "$item"';
        }
      }
    }

    final properties = schema['properties'];
    if (properties is Map) {
      for (final entry in properties.entries) {
        final key = entry.key.toString();
        if (!args.containsKey(key)) continue;
        final spec = entry.value;
        if (spec is! Map) continue;
        final problem = _checkValue(key, args[key], spec);
        if (problem != null) return problem;
      }
    }
    return null;
  }

  static String? _checkValue(String key, dynamic value, Map spec) {
    if (value == null) return null; // null 交给工具自己处理

    final type = spec['type'];
    // 归一后的值参与 enum / 区间判断：校验与工具实现必须同一口径。
    // 旧实现严格看 JSON 类型（value is! num / is! bool），可工具实现却用
    // mcpAsInt / mcpAsBool 宽容解析 —— "50" / "true" 明明能跑，却在
    // strictValidation 打开时先被校验拒掉，两套规则自相矛盾。
    dynamic effective = value;
    switch (type) {
      case 'string':
        // 宽容：数字与布尔也接受，转成字符串由工具内部处理
        if (value is! String && value is! num && value is! bool) {
          return 'parameter "$key" must be a string';
        }
        break;
      case 'integer':
        final n = normalizeInt(value);
        // 3.5 这类小数不是整数，也不能被 toInt() 悄悄截断成 3
        if (n == null || (value is double && value != value.roundToDouble())) {
          return 'parameter "$key" must be an integer';
        }
        effective = n;
        break;
      case 'number':
        final d = normalizeDouble(value);
        if (d == null) return 'parameter "$key" must be a number';
        effective = d;
        break;
      case 'boolean':
        final b = normalizeBool(value);
        if (b == null) return 'parameter "$key" must be a boolean';
        effective = b;
        break;
      case 'array':
        if (value is! List) return 'parameter "$key" must be an array';
        break;
      case 'object':
        if (value is! Map) return 'parameter "$key" must be an object';
        break;
    }

    final enums = spec['enum'];
    if (enums is List && enums.isNotEmpty) {
      // 归一后比较；再退一步按字符串比（enum 里写 1 而调用方传 "1"）。
      final hit = enums.contains(effective) ||
          enums.any((e) => e != null && '$e' == '$effective');
      if (!hit) {
        return 'parameter "$key" must be one of ${enums.join("/")}';
      }
    }

    if (effective is num) {
      final min = spec['minimum'];
      final max = spec['maximum'];
      if (min is num && effective < min) return 'parameter "$key" must be >= $min';
      if (max is num && effective > max) return 'parameter "$key" must be <= $max';
    }
    return null;
  }

  static String? validateOrNull(
          String tool, Map<String, dynamic> args, Map<String, dynamic>? schema) =>
      schema == null ? null : validateArguments(tool, args, schema);
}

/// 统一记录工具实现内部的异常（供 `_executeTool` 的兜底 catch 使用）。
///
/// 只用位置参数拼接，避免依赖 logger 具名参数的具体签名。
void logMcpError(String where, Object e, [StackTrace? st]) {
  logger.w('MCP tool failed in $where: $e${st == null ? '' : '\n$st'}');
}
