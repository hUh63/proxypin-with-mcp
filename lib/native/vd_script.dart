import 'dart:convert';

import 'package:proxypin/native/virtual_display.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/mcp/mcp_bridge.dart';
import 'package:proxypin/network/util/logger.dart';

/// 虚拟屏自动化脚本：**一行一个步骤**。
///
/// 选文本格式而不是可视化编排，是因为它同时满足三种用法：
///  - 用户自己手写（`tap_text 登录` 一眼就懂）；
///  - AI 直接生成（不用理解一堆嵌套 JSON）；
///  - 存进 SharedPreferences 就是一个字符串，不需要 schema 迁移。
///
/// 支持的步骤：
/// ```
/// # 注释
/// launch com.tencent.mm     启动到虚拟屏
/// takeover com.tencent.mm   拉回主屏
/// wait 1500                 等 1.5 秒
/// wait_text 通讯录 8000     等到某个文字出现（默认 8 秒超时）
/// wait_change 5000          等界面发生变化（点完按钮等跳转，默认 5 秒超时）
/// wait_gone_text 加载中 5000   等某个文字消失（等弹窗/加载提示消失再继续，默认 5 秒超时）
/// tap_text 搜索             按文字点击（先 dump 无障碍树找中心点）
/// longpress_text 消息       按文字长按（长按菜单 / 拖拽手柄）
/// tap 360 812               按坐标点击
/// double_tap 360 812        双击（宿主连发两次 tap，间隔约 90ms）
/// longpress 360 812         长按
/// swipe 360 1200 360 400    滑动
/// text 你好                 输入文字（无障碍，支持中文）
/// key 66                    按键（66 = 回车）
/// back / home / recents     返回 / 主屏 / 最近任务（都在隐藏屏里）
/// scroll down               整屏滚动（down/up/left/right）
/// open_url https://a.com    用 Intent 打开链接（不必把 App 拉到前台）
/// expect_request /login 8000  等虚拟屏里出现匹配的请求（默认 8 秒；探针默认就是抓包桥）
/// expect_status 200 /login 8000   等匹配请求拿到指定状态码（也认 2xx/4xx/5xx）
/// text_from_request /sms/code (\d{6})  把最近一条匹配响应的内容（正则第一个分组）填进输入框
/// set code /sms/code (\d{6})  从最近一条匹配响应里取值存进变量（不落输入框）
/// text $code                步骤参数里的 $name 会展开成变量值
/// assert_text 首页          断言当前无障碍树里出现该文字（区分「树读不到」与「不存在」）
/// shot                      截一张图（只回字节数，用于确认）
/// overlay on|off            打开/关闭跨应用悬浮窗（离开 App 也能看/操作虚拟屏）
/// stop                      关闭虚拟屏
/// ```
class VdStep {
  final String op;
  final String arg;

  const VdStep(this.op, this.arg);

  Map<String, dynamic> toJson() => {'op': op, 'arg': arg};
}

/// 解析结果：ok=false 时 [error] 指向具体哪一行看不懂。
class VdParseResult {
  final List<VdStep> steps;
  final String? error;

  const VdParseResult(this.steps, this.error);

  bool get ok => error == null;
}

class VdScript {
  /// 空白切分（静态复用，解析/等待参数时每行都要用，别每次 new）
  static final RegExp _wsOne = RegExp(r'\s');

  /// 允许的步骤名（未知步骤在解析时就报错，而不是执行到一半才失败）
  static const Set<String> ops = {
    'launch',
    'takeover',
    'wait',
    'wait_text',
    'wait_change',
    'wait_gone_text',
    'tap_text',
    'longpress_text',
    'tap',
    'double_tap',
    'longpress',
    'swipe',
    'text',
    'key',
    'shot',
    'stop',
    'back',
    'home',
    'recents',
    'scroll',
    'open_url',
    'expect_request',
    'expect_status',
    'text_from_request',
    'set',
    'assert_text',
    'overlay',
  };

  static VdParseResult parse(String body) {
    final steps = <VdStep>[];
    final lines = body.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final space = line.indexOf(_wsOne);
      final op = (space < 0 ? line : line.substring(0, space)).toLowerCase();
      final arg = space < 0 ? '' : line.substring(space + 1).trim();
      if (!ops.contains(op)) {
        return VdParseResult(steps, 'line ${i + 1}: unknown step "$op"');
      }
      final missingArg = _requiresArg(op) && arg.isEmpty;
      if (missingArg) {
        return VdParseResult(steps, 'line ${i + 1}: "$op" needs an argument');
      }
      steps.add(VdStep(op, arg));
    }
    if (steps.isEmpty) return const VdParseResult([], 'script is empty');
    return VdParseResult(steps, null);
  }

  static bool _requiresArg(String op) => const {
        'launch',
        'takeover',
        'wait',
        'wait_text',
        'wait_gone_text',
        'tap_text',
        'longpress_text',
        'tap',
        'double_tap',
        'longpress',
        'swipe',
        'text',
        'key',
        'scroll',
        'open_url',
        'expect_request',
        'expect_status',
        'text_from_request',
        'set',
        'assert_text',
        'overlay',
      }.contains(op);
}

class VdStepResult {
  final String op;
  final String arg;
  final bool ok;
  final int elapsedMs;
  final String? message;

  const VdStepResult({
    required this.op,
    required this.arg,
    required this.ok,
    required this.elapsedMs,
    this.message,
  });

  Map<String, dynamic> toJson() => {
        'op': op,
        if (arg.isNotEmpty) 'arg': arg,
        'ok': ok,
        'elapsedMs': elapsedMs,
        if (message != null && message!.isNotEmpty) 'message': message,
      };

  @override
  String toString() => '${ok ? 'OK' : 'FAIL'} $op${arg.isEmpty ? '' : ' $arg'} (${elapsedMs}ms)'
      '${message == null || message!.isEmpty ? '' : ' · $message'}';
}

class VdScriptRunResult {
  final bool ok;
  final List<VdStepResult> steps;
  final String? error;

  /// 脚本执行期间虚拟屏里新增的请求（方法/URL/状态）：自动化闭环的证据，
  /// UI 面板与 MCP 都能直接看到「点完这一下到底发了什么包」。
  final List<Map<String, dynamic>> captured;

  const VdScriptRunResult({required this.ok, required this.steps, this.error, this.captured = const []});

  Map<String, dynamic> toJson() => {
        'ok': ok,
        if (error != null) 'error': error,
        'steps': steps.map((s) => s.toJson()).toList(),
        if (captured.isNotEmpty) 'captured': captured,
      };
}

/// 虚拟屏被 stop() 时抛出的取消异常：脚本的所有等待立即中止，不再空转轮询。
class VdScriptCanceled implements Exception {
  const VdScriptCanceled();

  @override
  String toString() => 'cancelled: virtual display stopped';
}

class _VdRunContext {
  bool canceled = false;

  /// 脚本变量（`set <name> <urlPart> [regex]` 写入，`$name` 在后续步骤参数里展开）
  final Map<String, String> vars = <String, String>{};

  void check() {
    if (canceled) throw const VdScriptCanceled();
  }
}

/// 一条命中项：抓包桥里的下标 + 传给脚本/MCP 的摘要。
class VdCaptureHit {
  final int index;
  final Map<String, dynamic> data;

  const VdCaptureHit(this.index, this.data);
}

/// 「虚拟屏新增请求」的**增量游标 + 消费式断言起点**。
///
/// 两个游标各管一件事，别混：
///  - [_scanCursor]（性能）：只往后扫新到的请求。旧实现每轮轮询都从列表末尾回溯到
///    脚本起点，脚本跑 30 秒、列表几千条时等于每 300ms 全量扫一遍；
///  - [sinceIndex]（正确性）：`expect_request` / `expect_status` 的断言起点，**消费式**。
///    旧实现每步开始都把起点抬到当前长度（`if (current > sinceIndex) sinceIndex = current`），
///    于是 `wait_text` 之前那个 `tap` 触发的请求到 `expect_request` 时被跳过了 —— 假失败。
///    现在起点固定在脚本起点（[base]），只有 `expect_*` 命中后才推进到命中项之后，
///    步与步之间不动。
class VdCaptureCursor {
  VdCaptureCursor({required int base, int? scanFrom})
      : base = base,
        sinceIndex = base,
        _scanCursor = scanFrom ?? base;

  /// 断言起点初值（脚本起点时的抓包桥长度），全程不变
  final int base;

  /// 断言起点：只有 expect_* 命中后才推进（[consume]）
  int sinceIndex;

  int _scanCursor;

  /// 命中的请求（最新在前）与其抓包桥下标
  final List<VdCaptureHit> _hits = <VdCaptureHit>[];

  /// 已经收集到的命中摘要（最新在前），用于 run 结果的 captured 字段
  List<Map<String, dynamic>> get items {
    if (_hits.isEmpty) return const <Map<String, dynamic>>[];
    return _hits.map((h) => h.data).toList();
  }

  /// 还没被消费掉的命中项（index >= sinceIndex），最新在前
  Iterable<VdCaptureHit> get pending sync* {
    for (final hit in _hits) {
      // _hits 恒按 index 降序（poll 头部插入 / debugSeed 按序插入）：一旦小于起点，
      // 后面只会更小，直接收尾。以前每个 300ms 轮询都要把整段历史走完
      // （脚本跑 30 秒、几百条请求时是纯浪费）。
      if (hit.index < sinceIndex) break;
      yield hit;
    }
  }

  /// 抓包列表被清空/缩短到 [total] 时的游标对齐。
  ///
  /// 除了把扫描游标与断言起点夹回当前长度，还必须丢掉 index >= total 的旧命中项：
  /// 列表清空后同一个下标会被新请求复用，旧命中项留着会被 [pending] 当成
  /// 「尚未断言的新请求」再次命中（假的 expect_request 成功）。
  /// [poll] 内部走同一条路径；外部在「清空抓包记录」后也可以主动调一次。
  void resetTo(int total) {
    final limit = total < 0 ? 0 : total;
    _scanCursor = limit;
    _hits.removeWhere((h) => h.index >= limit);
    if (sinceIndex > limit) sinceIndex = limit;
  }

  /// 增量扫描：只处理上次之后新到的请求，返回本次新增的命中项。
  List<VdCaptureHit> poll() {
    final fresh = <VdCaptureHit>[];
    try {
      final bridge = McpBridge();
      final total = bridge.sourceLength;
      if (total < _scanCursor) {
        // 抓包列表被清空/重置过：游标跟着回到当前长度，不回溯历史
        resetTo(total);
      }
      if (total > _scanCursor) {
        // 升序扫新到区间 + 头部插入 → 始终保持「最新在前」
        for (var i = _scanCursor; i < total; i++) {
          final request = bridge.sourceAt(i);
          if (request == null || request.attributes['virtualDisplay'] != true) continue;
          final hit = VdCaptureHit(i, _summarize(request));
          _hits.insert(0, hit);
          fresh.add(hit);
        }
        _scanCursor = total;
      }
    } catch (_) {
      // 抓包桥不可用：当作没有新请求
    }
    return fresh;
  }

  /// 断言命中后消费掉：起点推到命中项之后（步与步之间不会自动推进）。
  void consume(int index) {
    if (index + 1 > sinceIndex) sinceIndex = index + 1;
  }

  /// 直接从抓包桥喂一条命中项（跳过 McpBridge：单测与外部注入用）。
  void debugSeed(int index, Map<String, dynamic> data) {
    final hit = VdCaptureHit(index, data);
    // 与生产 poll() 一致：始终按 index 降序（最新在前）
    var pos = 0;
    while (pos < _hits.length && _hits[pos].index > index) {
      pos++;
    }
    _hits.insert(pos, hit);
  }

  static Map<String, dynamic> _summarize(HttpRequest request) {
    final response = request.response;
    return {
      'method': request.methodLabel,
      'url': request.requestUrl,
      if (response != null && response.status.code > 0) 'status': response.status.code,
      if (response != null)
        'costMs': response.responseTime.difference(request.requestTime).inMilliseconds
            .clamp(0, 1 << 30)
            .toInt(),
    };
  }
}

/// 脚本执行进度（后台 run_script 的 `run_status` 用：`doneSteps` / `lastStep`）。
///
/// 以前后台脚本只在**结束时**才写回 `doneSteps`，中间 30 秒调用方什么都看不到。
/// 现在 [VdScriptRunner.run] 每完成一步就更新这里（每步的 `VdStepResult` 也照旧回调
/// `onStep`），`run_status` 读 `VdScriptRunner.progressOf(id)` / `latestProgress` 即可。
class VdScriptProgress {
  VdScriptProgress({required this.totalSteps, this.id});

  final int totalSteps;
  final String? id;
  int doneSteps = 0;
  bool running = true;
  bool? ok;
  VdStepResult? lastStep;
  String? error;
  final DateTime startedAt = DateTime.now();
  DateTime? finishedAt;

  Map<String, dynamic> toJson() => {
        if (id != null) 'id': id,
        'steps': totalSteps,
        'doneSteps': doneSteps,
        'running': running,
        if (ok != null) 'ok': ok,
        if (lastStep != null) 'lastStep': lastStep!.toJson(),
        if (error != null) 'error': error,
        'startedAt': startedAt.millisecondsSinceEpoch,
        if (finishedAt != null) 'finishedAt': finishedAt!.millisecondsSinceEpoch,
      };
}

/// 逐步执行脚本。
///
/// 每一步失败即中止 —— 后面的步骤基本都依赖前一步的界面状态，硬跑下去只会产生一串假失败。
/// 总时长有上限（默认 120 秒）：脚本里写了死循环 / 页面一直不出现时不能把宿主和 App 拖住。
class VdScriptRunner {
  /// 空白切分（静态复用：等待参数 / 坐标解析每步都要用）
  static final RegExp _wsRun = RegExp(r'\s+');
  static final RegExp _wsOne = RegExp(r'\s');

  /// 虚拟屏里的新增请求（fromIndex 之后、`virtualDisplay` 标记的），最新在前。
  ///
  /// 走 `McpBridge.sourceAt` 零拷贝读：每 300ms 轮询一次不能每次把整张列表拷一份。
  /// 默认**不设上限**（`limit == null`）：固定 limit 会把更早但尚未匹配的请求截掉，
  /// 导致 expect_request / expect_status 漏判。脚本执行已改用 [VdCaptureCursor]
  /// 的增量游标（不再每轮回溯全量历史），这里保留给 MCP/UI 的一次性快照用。
  static List<Map<String, dynamic>> captureSince(int fromIndex, {int? limit}) {
    try {
      final bridge = McpBridge();
      final total = bridge.sourceLength;
      if (total <= fromIndex) return const <Map<String, dynamic>>[];
      final out = <Map<String, dynamic>>[];
      for (var i = total - 1; i >= fromIndex && (limit == null || out.length < limit); i--) {
        final request = bridge.sourceAt(i);
        if (request == null || request.attributes['virtualDisplay'] != true) continue;
        out.add(VdCaptureCursor._summarize(request));
      }
      return out;
    } catch (_) {
      return const <Map<String, dynamic>>[];
    }
  }

  static final RegExp _statusDigits = RegExp(r'^\d{3}$');
  static final RegExp _statusClass = RegExp(r'^[1-5]xx$');

  static int _sourceLength() {
    try {
      return McpBridge().sourceLength;
    } catch (_) {
      return 0;
    }
  }

  /// 单步可用等待时长 = min(步骤自身超时, 脚本总超时剩余)。
  static int _remainingMs(DateTime? deadline, int stepTimeoutMs) {
    final left = deadline == null ? stepTimeoutMs : deadline.difference(DateTime.now()).inMilliseconds;
    return stepTimeoutMs < left ? stepTimeoutMs : left;
  }

  /// 可被 stop() 取消的分片延时：保证 wait / 各类轮询在停屏后立即退出。
  static Future<void> _delayCancellable(int ms, void Function()? isCancelled) async {
    var left = ms;
    while (left > 0) {
      isCancelled?.call();
      final chunk = left < 50 ? left : 50;
      await Future<void>.delayed(Duration(milliseconds: chunk));
      isCancelled?.call();
      left -= chunk;
    }
  }

  /// 后台脚本进度表（`run_status` 用）：id → 进度
  static final Map<String, VdScriptProgress> _progressById = <String, VdScriptProgress>{};
  static VdScriptProgress? _latestProgress;

  /// 按 id 取脚本进度（后台 run_script 的 run_status 用）
  static VdScriptProgress? progressOf(String id) => _progressById[id];

  /// 最近一次脚本执行的进度快照（doneSteps / lastStep）
  static VdScriptProgress? get latestProgress => _latestProgress;

  static Future<VdScriptRunResult> run(
    List<VdStep> steps, {
    Duration timeout = const Duration(seconds: 120),
    void Function(VdStepResult step)? onStep,
    List<Map<String, dynamic>> Function()? captured,
    String? progressId,
  }) async {
    if (!VirtualDisplay.isEnabled) {
      return const VdScriptRunResult(
          ok: false, steps: [], error: 'virtual display is disabled in settings');
    }
    final total = Stopwatch()..start();
    final results = <VdStepResult>[];
    final ctx = _VdRunContext();
    void cancel() => ctx.canceled = true;
    // 断言起点固定在脚本起点，**消费式**推进（expect_* 命中后才往前走）：
    // 旧实现每步开头 `if (current > sinceIndex) sinceIndex = current` 会把
    // 「wait_text 之前的 tap 触发的请求」整段跳过 → expect_request 假失败。
    final cursor = VdCaptureCursor(base: _sourceLength());
    final progress = VdScriptProgress(totalSteps: steps.length, id: progressId);
    _latestProgress = progress;
    if (progressId != null && progressId.isNotEmpty) {
      _progressById[progressId] = progress;
      while (_progressById.length > 20) {
        _progressById.remove(_progressById.keys.first);
      }
    }
    // 结果里的 captured：游标优先（增量扫，不设固定 limit，早期请求不会被截掉），
    // 外部探针兜底（抓包桥不可用时）
    List<Map<String, dynamic>> probe() {
      cursor.poll();
      final items = cursor.items;
      if (items.isNotEmpty) return items;
      try {
        return captured?.call() ?? const <Map<String, dynamic>>[];
      } catch (_) {
        return const <Map<String, dynamic>>[];
      }
    }

    void record(VdStepResult item) {
      progress.doneSteps++;
      progress.lastStep = item;
      onStep?.call(item);
    }

    try {
      // 停屏取消：注册放在 try 里（finally 里摘），中途抛异常也不会把监听器漏在 VirtualDisplay 上
      VirtualDisplay.onStop(cancel);
      for (final step in steps) {
        ctx.check();
        final remainingMs = timeout.inMilliseconds - total.elapsedMilliseconds;
        if (remainingMs <= 0) {
          final item = VdStepResult(
              op: step.op, arg: step.arg, ok: false, elapsedMs: 0, message: 'script timeout');
          results.add(item);
          record(item);
          progress.ok = false;
          progress.error = 'script timeout after ${timeout.inSeconds}s';
          return VdScriptRunResult(
              ok: false,
              steps: results,
              error: 'script timeout after ${timeout.inSeconds}s',
              captured: probe());
        }
        final deadline = DateTime.now().add(Duration(milliseconds: remainingMs));
        final sw = Stopwatch()..start();
        bool ok;
        String? message;
        try {
          // 参数里的 $name 先展开成变量值（set 步骤写入），步骤记录里仍保留脚本原文
          final r = await _exec(step, _expandVars(step.arg, ctx.vars), cursor, ctx, deadline);
          ok = r.$1;
          message = r.$2;
        } on VdScriptCanceled catch (e) {
          ok = false;
          message = e.toString();
        } catch (e) {
          ok = false;
          message = '$e';
          logger.w('vd step failed: ${step.op} ${step.arg}', error: e);
        }
        final item = VdStepResult(
          op: step.op,
          arg: step.arg,
          ok: ok,
          elapsedMs: sw.elapsedMilliseconds,
          message: message,
        );
        results.add(item);
        record(item);
        if (!ok) {
          progress.ok = false;
          progress.error = '${step.op} failed: ${message ?? ''}';
          return VdScriptRunResult(
              ok: false,
              steps: results,
              error: '${step.op} failed: ${message ?? ''}',
              captured: probe());
        }
      }
      progress.ok = true;
      return VdScriptRunResult(ok: true, steps: results, captured: probe());
    } finally {
      progress.running = false;
      progress.finishedAt = DateTime.now();
      VirtualDisplay.removeStopListener(cancel);
    }
  }

  /// 变量引用：`$name`（字母/数字/下划线）。只有确实存在的变量才会被替换，
  /// 所以正则里的 `^...$` 这类美元符号不会被误伤。
  static final RegExp _varRef = RegExp(r'\$([A-Za-z_][A-Za-z0-9_]*)');

  static String _expandVars(String raw, Map<String, String> vars) {
    if (vars.isEmpty || !raw.contains(r'$')) return raw;
    return raw.replaceAllMapped(_varRef, (m) {
      final name = m.group(1)!;
      return vars[name] ?? m.group(0)!;
    });
  }

  /// [expandVars] 的公开入口（脚本变量展开，纯函数，单测用）。
  static String expandVars(String raw, Map<String, String> vars) => _expandVars(raw, vars);

  /// 等某个请求出现：点完按钮后断言「真的发了请求」，比截图更可靠。
  ///
  /// 命中后**消费**掉这条命中项（[VdCaptureCursor.consume]）：断言起点推到它后面，
  /// 下一条 expect_* 不会重复命中同一条请求。返回的第三个值是命中的抓包桥下标。
  static Future<(bool, String?, int?)> _expectRequest(
      String arg, VdCaptureCursor cursor, _VdRunContext ctx, DateTime deadline) async {
    final parts = arg.split(_wsRun).where((e) => e.isNotEmpty).toList();
    if (parts.isEmpty) return (false, 'pattern required', null);
    final pattern = parts.first.toLowerCase();
    final waitMs = _remainingMs(
        deadline, parts.length > 1 ? (int.tryParse(parts[1]) ?? 8000) : 8000);
    if (waitMs <= 0) return (false, 'script timeout', null);
    final clock = Stopwatch()..start();
    var seen = 0;
    while (clock.elapsedMilliseconds <= waitMs) {
      ctx.check();
      cursor.poll();
      for (final hit in cursor.pending) {
        final item = hit.data;
        final url = '${item['url'] ?? ''}'.toLowerCase();
        if (!url.contains(pattern)) continue;
        final text = '${item['method'] ?? ''} ${item['url'] ?? ''}'.trim();
        cursor.consume(hit.index);
        return (true, text.length > 160 ? text.substring(0, 160) : text, hit.index);
      }
      seen = cursor.pending.length;
      final left = waitMs - clock.elapsedMilliseconds;
      if (left <= 0) break;
      await _delayCancellable(left < 300 ? left : 300, ctx.check);
    }
    return (
      false,
      'no request matching "$pattern" in ${clock.elapsedMilliseconds}ms ($seen seen)',
      null
    );
  }

  /// `expect_status <code|Nxx> [urlPart] [timeoutMs]`：等到某条请求**真的拿到**指定状态码。
  ///
  /// `expect_request` 只保证发出去了；这一条可以用来断言「登录成功（200）」或
  /// 「token 被拒（401）」，比截图判断可靠得多。
  static Future<(bool, String?, int?)> _expectStatus(
      String arg, VdCaptureCursor cursor, _VdRunContext ctx, DateTime deadline) async {
    final parts = arg.split(_wsRun).where((e) => e.isNotEmpty).toList();
    if (parts.isEmpty) {
      return (false, 'expect_status needs a status, e.g. expect_status 200 /login 8000', null);
    }
    final spec = parts.first.toLowerCase();
    int? exact;
    String? cls;
    if (_statusDigits.hasMatch(spec)) {
      exact = int.parse(spec);
    } else if (_statusClass.hasMatch(spec)) {
      cls = spec.substring(0, 1);
    } else {
      return (false, 'status must be a 3-digit code or Nxx, got "$spec"', null);
    }
    var rest = parts.sublist(1);
    var waitMs0 = 8000;
    if (rest.isNotEmpty) {
      final tail = int.tryParse(rest.last);
      if (tail != null && tail >= 200) {
        waitMs0 = tail;
        rest = rest.sublist(0, rest.length - 1);
      }
    }
    final pattern = rest.join(' ').toLowerCase();
    final waitMs = _remainingMs(deadline, waitMs0);
    if (waitMs <= 0) return (false, 'script timeout', null);
    final clock = Stopwatch()..start();
    var seen = 0;
    var lastStatus = 0;
    bool matches(int code) => exact != null ? code == exact : '$code'.startsWith(cls!);
    while (clock.elapsedMilliseconds <= waitMs) {
      ctx.check();
      cursor.poll();
      for (final hit in cursor.pending) {
        final item = hit.data;
        final url = '${item['url'] ?? ''}'.toLowerCase();
        if (pattern.isNotEmpty && !url.contains(pattern)) continue;
        final status = item['status'];
        if (status is! int || status <= 0) continue;
        lastStatus = status;
        if (!matches(status)) continue;
        final text = 'HTTP $status ${item['method'] ?? ''} ${item['url'] ?? ''}'.trim();
        cursor.consume(hit.index);
        return (true, text.length > 160 ? text.substring(0, 160) : text, hit.index);
      }
      seen = cursor.pending.length;
      final left = waitMs - clock.elapsedMilliseconds;
      if (left <= 0) break;
      await _delayCancellable(left < 300 ? left : 300, ctx.check);
    }
    return (
      false,
      'no request matching "$pattern" got $spec in ${clock.elapsedMilliseconds}ms'
          ' ($seen seen${lastStatus > 0 ? ', last status $lastStatus' : ''})',
      null
    );
  }

  /// `text_from_request <urlPart> [regex]`：把最近一条匹配请求的响应内容填进虚拟屏的输入框。
  ///
  /// 这是虚拟屏和抓包真正打通的地方：点「获取验证码」→ 抓短信接口 → 正则取出 6 位码
  /// → 自动写进当前聚焦的输入框，整个过程后台完成，不需要把 App 拉到前台。
  /// 不给正则时取整段响应（去首尾空白）；给了正则取第 1 个分组（没有分组取整条匹配）。
  /// 从最近一条匹配请求的响应里取值（`urlPart` + 可选正则；给了正则取第 1 个分组，
  /// 没有分组取整条匹配；不给正则取整段响应）。返回 `(value, error)`。
  ///
  /// `text_from_request`（取出来填输入框）和 `set`（取出来存变量）共用它。
  static Future<(String?, String?)> extractFromRequest(String urlPart, String expr) async {
    if (urlPart.isEmpty) return (null, 'a url part is required');
    final body = await _latestResponseBody(urlPart.toLowerCase());
    if (body == null) return (null, 'no response yet from a request matching "$urlPart"');
    String value;
    if (expr.isEmpty) {
      value = body.trim();
    } else {
      final RegExp re;
      try {
        re = RegExp(expr);
      } catch (e) {
        return (null, 'bad regex: $e');
      }
      final m = re.firstMatch(body);
      if (m == null) return (null, 'pattern "$expr" not found in response');
      value = (m.groupCount >= 1 ? (m.group(1) ?? m.group(0)) : m.group(0)) ?? '';
    }
    value = value.trim();
    if (value.isEmpty) return (null, 'extracted value is empty');
    return (value, null);
  }

  static Future<(bool, String?)> _fillFromRequest(String arg) async {
    final space = arg.indexOf(_wsOne);
    final urlPart = (space < 0 ? arg : arg.substring(0, space)).trim();
    final expr = space < 0 ? '' : arg.substring(space + 1).trim();
    if (urlPart.isEmpty) return (false, 'text_from_request needs a url part');
    final r = await extractFromRequest(urlPart, expr);
    if (r.$1 == null) return (false, r.$2);
    final value = r.$1!;
    final ok = await VirtualDisplay.text(value);
    final shown = value.length > 32 ? '${value.substring(0, 32)}...' : value;
    return (
      ok,
      ok ? 'typed "$shown"' : 'failed to type "$shown"${VirtualDisplay.lastCommandError == null ? '' : ' · ${VirtualDisplay.lastCommandError}'}'
    );
  }

  /// 变量名：字母/数字/下划线
  static final RegExp _varName = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

  /// `set <name> <urlPart> [regex]`：从最近一条匹配请求的响应里取值存进变量。
  ///
  /// 和 `text_from_request` 同一条取值链路，但不落到输入框：验证码/令牌先存起来，
  /// 后面用 `text $code` / `open_url https://x/$code` 在多个步骤里复用。
  static Future<(bool, String?)> _setVar(String arg, _VdRunContext ctx) async {
    final parts = arg.split(_wsRun).where((e) => e.isNotEmpty).toList();
    if (parts.length < 2) {
      return (false, 'set needs <name> <urlPart> [regex], e.g. set code /sms/code (\\d{6})');
    }
    final name = parts[0];
    if (!_varName.hasMatch(name)) {
      return (false, 'bad variable name "$name" (letters, digits and _ only)');
    }
    final urlPart = parts[1];
    final expr = parts.length > 2 ? parts.sublist(2).join(' ') : '';
    final r = await extractFromRequest(urlPart, expr);
    if (r.$1 == null) return (false, r.$2);
    ctx.vars[name] = r.$1!;
    final shown = r.$1!.length > 32 ? '${r.$1!.substring(0, 32)}...' : r.$1!;
    return (true, '$name="$shown"');
  }

  /// `assert_text <text>`：断言当前无障碍树里出现该文字。
  ///
  /// 和 `wait_text` 的区别是**立刻**判定（不等待），并且明确区分两种失败：
  /// 树读不到（无障碍没开 / 虚拟屏没跑）与树里确实没有这段文字 —— 否则「没读到」
  /// 会被误当「断言失败」，排错时看不出到底是谁的问题。
  static Future<(bool, String?)> _assertText(String arg) async {
    final needle = arg.trim();
    if (needle.isEmpty) return (false, 'assert_text needs a text');
    final json = await VirtualDisplay.dumpUi();
    final present = VirtualDisplay.treeHasText(json, needle);
    if (present == null) {
      return (
        false,
        'virtual display is not running, or accessibility is off (could not read the UI tree)'
      );
    }
    if (!present) return (false, '"$needle" not found in the UI tree');
    return (true, '"$needle" present');
  }

  /// 最近一条匹配请求的响应体（只看虚拟屏里那个 App 发的，最新在前）。
  static Future<String?> _latestResponseBody(String urlPart) async {
    try {
      final bridge = McpBridge();
      final total = bridge.sourceLength;
      for (var i = total - 1; i >= 0; i--) {
        final request = bridge.sourceAt(i);
        if (request == null || request.attributes['virtualDisplay'] != true) continue;
        if (!request.requestUrl.toLowerCase().contains(urlPart)) continue;
        final response = request.response;
        final body = response?.body;
        if (response == null || body == null || body.isEmpty) continue;
        try {
          return await response.decodeBodyStringBounded();
        } catch (_) {
          return response.bodyPreview;
        }
      }
    } catch (_) {
      // 抓包桥不可用：当成没有响应
    }
    return null;
  }

  /// 命令类步骤的返回：失败时把宿主回执的原因（如 `INJECT_SKIP invalid displayId=-1`、
  /// `unknown double_tap`）带进步骤消息 —— 以前只回一个光秃秃的 false，看不出是「点空」
  /// 还是「宿主根本没执行」。
  static (bool, String?) _cmdResult(bool ok, String op) {
    if (ok) return (true, null);
    final err = VirtualDisplay.lastCommandError;
    return (false, err == null || err.isEmpty ? '$op failed' : '$op failed: $err');
  }

  static Future<(bool, String?)> _exec(VdStep step, String arg, VdCaptureCursor cursor,
      _VdRunContext ctx, DateTime deadline) async {
    switch (step.op) {
      case 'expect_request':
        final r = await _expectRequest(arg, cursor, ctx, deadline);
        return (r.$1, r.$2);
      case 'expect_status':
        final r = await _expectStatus(arg, cursor, ctx, deadline);
        return (r.$1, r.$2);
      case 'text_from_request':
        return await _fillFromRequest(arg);
      case 'set':
        return await _setVar(arg, ctx);
      case 'assert_text':
        return await _assertText(arg);
      case 'launch':
        // 后台脚本（定时任务 / 事件监听 / MCP）可能在虚拟屏没开时直接跑：先确保它开着再投屏，
        // 「定时把 App 投到隐藏屏上做点事」才是闭环
        var st = await VirtualDisplay.status();
        if (st == null) {
          if (!VirtualDisplay.isEnabled) {
            return (false, 'virtual display is disabled in settings');
          }
          st = await VirtualDisplay.start();
          if (st == null) {
            return (false, 'virtual display is not running (start failed: needs Shizuku/root)');
          }
        }
        return _cmdResult(await VirtualDisplay.launch(arg), 'launch');
      case 'takeover':
        return _cmdResult(await VirtualDisplay.takeover(arg), 'takeover');
      case 'wait':
        final ms = int.tryParse(arg) ?? 0;
        if (ms <= 0) return (false, 'wait needs milliseconds');
        // 总超时下沉到 wait：预算不足以完成步骤时，步骤本身也必须报超时失败，
        // 不能「睡了 250ms 却标成功」让调用方误以为整段等待已完成。
        final budget = _remainingMs(deadline, ms);
        if (budget <= 0) return (false, 'script timeout');
        await _delayCancellable(budget, ctx.check);
        if (budget < ms) return (false, 'script timeout');
        return (true, null);
      case 'wait_text':
        return await _waitText(arg, ctx: ctx, deadline: deadline);
      case 'wait_change':
        return await _waitChange(arg, ctx: ctx, deadline: deadline);
      case 'wait_gone_text':
        return await _waitText(arg, gone: true, ctx: ctx, deadline: deadline);
      case 'tap_text':
        final hit = await VirtualDisplay.tapText(arg);
        return (hit != null, hit ?? VirtualDisplay.lastCommandError ?? 'no control labeled "$arg"');
      case 'longpress_text':
        final hit = await VirtualDisplay.longPressText(arg);
        return (hit != null, hit ?? VirtualDisplay.lastCommandError ?? 'no control labeled "$arg"');
      case 'tap':
        final p = _ints(arg, 2);
        if (p == null) return (false, 'tap needs x y');
        return _cmdResult(await VirtualDisplay.tap(p[0], p[1]), 'tap');
      case 'double_tap':
        final p = _ints(arg, 2);
        if (p == null) return (false, 'double_tap needs x y');
        return _cmdResult(await VirtualDisplay.doubleTap(p[0], p[1]), 'double_tap');
      case 'longpress':
        final p = _ints(arg, 2);
        if (p == null) return (false, 'longpress needs x y');
        return _cmdResult(await VirtualDisplay.longPress(p[0], p[1]), 'longpress');
      case 'swipe':
        // 可选第 5 个参数为时长（与 VirtualDisplay.swipe / VdHost 协议一致）
        final parts = arg.split(_wsRun).where((e) => e.isNotEmpty).toList();
        final p = parts.length >= 4 ? _ints(parts.sublist(0, 4).join(' '), 4) : null;
        if (p == null) return (false, 'swipe needs x1 y1 x2 y2 [durationMs]');
        int? durationMs;
        if (parts.length >= 5) {
          durationMs = int.tryParse(parts[4]);
          if (durationMs == null || durationMs < 30) {
            return (false, 'swipe duration must be >= 30ms');
          }
        }
        return _cmdResult(
            await VirtualDisplay.swipe(p[0], p[1], p[2], p[3], durationMs: durationMs ?? 300),
            'swipe');
      case 'text':
        return _cmdResult(await VirtualDisplay.text(arg), 'text');
      case 'key':
        final code = int.tryParse(arg);
        if (code == null) return (false, 'key needs a keycode');
        return _cmdResult(await VirtualDisplay.key(code), 'key');
      case 'back':
        return _cmdResult(await VirtualDisplay.back(), 'back');
      case 'home':
        return _cmdResult(await VirtualDisplay.home(), 'home');
      case 'recents':
        return _cmdResult(await VirtualDisplay.recents(), 'recents');
      case 'scroll':
        final dir = arg.toLowerCase();
        if (!const {'down', 'up', 'left', 'right'}.contains(dir)) {
          return (false, 'scroll needs down/up/left/right');
        }
        return _cmdResult(await VirtualDisplay.scroll(dir), 'scroll');
      case 'open_url':
        return _cmdResult(await VirtualDisplay.openUrl(arg), 'open_url');
      case 'shot':
        final displayId = await VirtualDisplay.currentDisplayId();
        if (displayId == null) return (false, 'virtual display is not running');
        final bytes = await VirtualDisplay.screenshot(displayId);
        return (bytes != null, bytes == null ? null : '${bytes.length} bytes');
      case 'overlay':
        // 跨应用悬浮窗：overlay on（默认）/ overlay off
        final v = arg.toLowerCase();
        if (v == 'off' || v == 'stop' || v == 'close') {
          return (await VirtualDisplay.stopSystemOverlay(), null);
        }
        final r = await VirtualDisplay.startSystemOverlay(fps: 60);
        if (r['success'] == true) return (true, null);
        if (r['needOverlayPermission'] == true) return (false, 'overlay permission not granted');
        return (false, '${r['error'] ?? 'overlay start failed'}');
      case 'stop':
        await VirtualDisplay.stop();
        return (true, null);
      default:
        return (false, 'unknown step: ${step.op}');
    }
  }

  /// `wait_change [timeoutMs]`：轮询无障碍树，直到内容和刚才不一样。
  ///
  /// 比 `wait 2000` 靠谱得多：慢机型上 2 秒可能还没渲染完，快机型上白等。
  static Future<(bool, String?)> _waitChange(
    String arg, {
    required _VdRunContext ctx,
    required DateTime deadline,
  }) async {
    final timeoutMs = int.tryParse(arg.trim()) ?? 5000;
    final r = await waitForChange(
        timeoutMs: timeoutMs, deadline: deadline, isCancelled: ctx.check);
    if (r.ok) return (true, 'changed after ${r.elapsedMs}ms');
    return (false, r.message ?? 'no change in ${timeoutMs}ms');
  }

  /// 等界面变化（无障碍树文本与现在不同）。返回值给脚本与两套 MCP 工具共用。
  static Future<({bool ok, int elapsedMs, String? message})> waitForChange({
    int timeoutMs = 5000,
    DateTime? deadline,
    void Function()? isCancelled,
  }) async {
    try {
      isCancelled?.call();
      final effective = _remainingMs(deadline, timeoutMs);
      if (effective <= 0) {
        return (ok: false, elapsedMs: 0, message: 'script timeout');
      }
      final before = await VirtualDisplay.dumpUi(compact: true);
      isCancelled?.call();
      if (before == null) {
        return (ok: false, elapsedMs: 0, message: 'virtual display is not running, or accessibility is off');
      }
      final sw = Stopwatch()..start();
      while (sw.elapsedMilliseconds < effective) {
        final left = effective - sw.elapsedMilliseconds;
        await _delayCancellable(left < 250 ? left : 250, isCancelled);
        final now = await VirtualDisplay.dumpUi(compact: true);
        if (now != null && now != before) {
          return (ok: true, elapsedMs: sw.elapsedMilliseconds, message: null);
        }
      }
      return (ok: false, elapsedMs: sw.elapsedMilliseconds, message: 'no change in ${effective}ms');
    } on VdScriptCanceled catch (_) {
      return (ok: false, elapsedMs: 0, message: 'cancelled: virtual display stopped');
    }
  }

  /// `wait_text <label> [timeoutMs]`：轮询无障碍树，直到某个文字出现；
  /// [gone]=true 时反过来 —— 直到该文字消失（等弹窗 / 加载提示关掉再继续）。
  static Future<(bool, String?)> _waitText(String arg,
      {bool gone = false, required _VdRunContext ctx, required DateTime deadline}) async {
    // 「文字可以带空格，最后一段纯数字才当超时」——英文界面上的 "Sign in" 这类文案才写得出来
    final parts = arg.split(_wsRun).where((p) => p.isNotEmpty).toList();
    var label = arg;
    var timeoutMs = 8000;
    if (parts.length >= 2) {
      final tail = int.tryParse(parts.last);
      if (tail != null && tail >= 200) {
        timeoutMs = tail;
        label = parts.sublist(0, parts.length - 1).join(' ');
      }
    }
    final r = await waitForText(label,
        timeoutMs: timeoutMs, gone: gone, deadline: deadline, isCancelled: ctx.check);
    if (r.ok) {
      return (true, gone ? '$label gone after ${r.elapsedMs}ms' : '$label after ${r.elapsedMs}ms');
    }
    return (false, r.message);
  }

  /// 等某段文字出现（[gone]=true 等它消失）。脚本与两套 MCP 工具共用同一份实现。
  ///
  /// 修过一个假成功：`wait_gone_text` 在无障碍树读不到（dumpUi 返回 null：无障碍没开 /
  /// 虚拟屏没跑）时，旧实现把「看不到」当成「已经消失」立刻返回成功 —— 现在只有
  /// 真正读到过树、且确认不含该文字才算消失，全程读不到直接报错。
  static Future<({bool ok, int elapsedMs, String? message})> waitForText(
    String label, {
    int timeoutMs = 8000,
    bool gone = false,
    DateTime? deadline,
    void Function()? isCancelled,
  }) async {
    final needle = label.trim();
    if (needle.isEmpty) {
      return (ok: false, elapsedMs: 0, message: 'text is required');
    }
    final effective = _remainingMs(deadline, timeoutMs);
    if (effective <= 0) {
      return (ok: false, elapsedMs: 0, message: 'script timeout');
    }
    try {
    isCancelled?.call();
    final sw = Stopwatch()..start();
    var readable = false;
    while (sw.elapsedMilliseconds < effective) {
      final json = await VirtualDisplay.dumpUi();
      isCancelled?.call();
      final present = VirtualDisplay.treeHasText(json, needle);
      if (present == null) {
        // 树读不到：不是「不存在」，继续等（可能虚拟屏刚启动 / 无障碍刚连上）
      } else {
        readable = true;
        if (present != gone) {
          return (ok: true, elapsedMs: sw.elapsedMilliseconds, message: null);
        }
      }
      final left = effective - sw.elapsedMilliseconds;
      if (left <= 0) break;
      await _delayCancellable(left < 250 ? left : 250, isCancelled);
    }
    final elapsed = sw.elapsedMilliseconds;
    if (!readable) {
      return (
        ok: false,
        elapsedMs: elapsed,
        message: 'virtual display is not running, or accessibility is off (could not read the UI tree)'
      );
    }
    return (
      ok: false,
      elapsedMs: elapsed,
      message: gone
          ? 'timeout waiting for "$needle" to disappear (${effective}ms)'
          : 'timeout waiting for "$needle" (${effective}ms)'
    );
    } on VdScriptCanceled catch (_) {
      return (ok: false, elapsedMs: 0, message: 'cancelled: virtual display stopped');
    }
  }

  static List<int>? _ints(String arg, int count) {
    final parts = arg.split(_wsRun).where((e) => e.isNotEmpty).toList();
    if (parts.length < count) return null;
    final result = <int>[];
    for (var i = 0; i < count; i++) {
      final v = int.tryParse(parts[i]);
      if (v == null) return null;
      result.add(v);
    }
    return result;
  }
}

/// 脚本仓库：名字 → 脚本文本（用户自定义的部分）
class VdScriptStore {
  static const String key = 'virtual_display_scripts_v1';

  /// 内置示例：打开某个 App、等首页、点搜索。名字带前缀，和用户脚本区分开。
  static const String sampleName = 'example';

  static const String sampleBody = '''# 示例：把 App 投到虚拟屏，等首页出现后点搜索
# 第一行必须是 launch（或虚拟屏已经在跑）
launch com.android.settings
wait_text 设置 8000
tap_text 搜索
wait 800
text hello
key 66
# 断言：这一步之后虚拟屏里的 App 真的发出了请求（不需要就删掉）
# expect_request example.com 8000
# 断言状态码（200 / 4xx / 5xx 都行）：
# expect_status 200 example.com 8000
# 从响应里抠出验证码/令牌，直接写进当前输入框：
# text_from_request /sms/code (\d{6})
# 或者先存进变量，后面多个步骤复用（\$code 会被展开成变量值）：
# set code /sms/code (\d{6})
# text \$code
# 断言界面里确实出现了这段文字（立刻判定，区分「树读不到」与「不存在」）：
# assert_text 首页
# 双击（放大手势 / 点赞）：宿主连发两次 tap，间隔约 90ms
# double_tap 360 812
''';
}
