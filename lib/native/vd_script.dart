import 'dart:convert';

import 'package:proxypin/native/virtual_display.dart';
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
        'longpress',
        'swipe',
        'text',
        'key',
        'scroll',
        'open_url',
        'expect_request',
        'expect_status',
        'text_from_request',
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
  void check() {
    if (canceled) throw const VdScriptCanceled();
  }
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
  /// [limit] 默认不设上限：固定 limit 会把更早但尚未匹配的请求截掉，导致
  /// expect_request / expect_status 漏判。
  static List<Map<String, dynamic>> captureSince(int fromIndex, {int? limit}) {
    try {
      final bridge = McpBridge();
      final total = bridge.sourceLength;
      if (total <= fromIndex) return const <Map<String, dynamic>>[];
      final out = <Map<String, dynamic>>[];
      for (var i = total - 1; i >= fromIndex && (limit == null || out.length < limit); i--) {
        final request = bridge.sourceAt(i);
        if (request == null || request.attributes['virtualDisplay'] != true) continue;
        final response = request.response;
        out.add({
          'method': request.methodLabel,
          'url': request.requestUrl,
          if (response != null && response.status.code > 0) 'status': response.status.code,
          if (response != null)
            'costMs':
                response.responseTime.difference(request.requestTime).inMilliseconds.clamp(0, 1 << 30).toInt(),
        });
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

  static Future<VdScriptRunResult> run(
    List<VdStep> steps, {
    Duration timeout = const Duration(seconds: 120),
    void Function(VdStepResult step)? onStep,
    List<Map<String, dynamic>> Function()? captured,
  }) async {
    if (!VirtualDisplay.isEnabled) {
      return const VdScriptRunResult(
          ok: false, steps: [], error: 'virtual display is disabled in settings');
    }
    final total = Stopwatch()..start();
    final results = <VdStepResult>[];
    final ctx = _VdRunContext();
    void cancel() => ctx.canceled = true;
    VirtualDisplay.onStop(cancel);
    // 单调游标：每一步开始时对齐当前抓包桥长度，断言只看本步之后新增的请求，
    // 而不是脚本起点之前的旧请求；也不设固定 limit，避免漏匹配。
    var sinceIndex = _sourceLength();
    final probe = captured ?? () => captureSince(sinceIndex);
    try {
      for (final step in steps) {
        ctx.check();
        final remainingMs = timeout.inMilliseconds - total.elapsedMilliseconds;
        if (remainingMs <= 0) {
          final item = VdStepResult(
              op: step.op, arg: step.arg, ok: false, elapsedMs: 0, message: 'script timeout');
          results.add(item);
          onStep?.call(item);
          return VdScriptRunResult(
              ok: false,
              steps: results,
              error: 'script timeout after ${timeout.inSeconds}s',
              captured: probe());
        }
        final current = _sourceLength();
        if (current > sinceIndex) sinceIndex = current;
        final deadline = DateTime.now().add(Duration(milliseconds: remainingMs));
        final sw = Stopwatch()..start();
        bool ok;
        String? message;
        try {
          final r = await _exec(step, probe, ctx, deadline);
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
        onStep?.call(item);
        if (!ok) {
          return VdScriptRunResult(
              ok: false,
              steps: results,
              error: '${step.op} failed: ${message ?? ''}',
              captured: probe());
        }
      }
      return VdScriptRunResult(ok: true, steps: results, captured: probe());
    } finally {
      VirtualDisplay.removeStopListener(cancel);
    }
  }

  /// 等某个请求出现：点完按钮后断言「真的发了请求」，比截图更可靠。
  static Future<(bool, String?)> _expectRequest(
      String arg, List<Map<String, dynamic>> Function()? captured,
      _VdRunContext ctx, DateTime deadline) async {
    if (captured == null) return (false, 'no capture probe attached');
    final parts = arg.split(_wsRun).where((e) => e.isNotEmpty).toList();
    if (parts.isEmpty) return (false, 'pattern required');
    final pattern = parts.first.toLowerCase();
    final waitMs = _remainingMs(
        deadline, parts.length > 1 ? (int.tryParse(parts[1]) ?? 8000) : 8000);
    if (waitMs <= 0) return (false, 'script timeout');
    final clock = Stopwatch()..start();
    var seen = 0;
    while (clock.elapsedMilliseconds <= waitMs) {
      ctx.check();
      final list = captured();
      seen = list.length;
      for (final item in list) {
        final url = '${item['url'] ?? ''}'.toLowerCase();
        if (!url.contains(pattern)) continue;
        final text = '${item['method'] ?? ''} ${item['url'] ?? ''}'.trim();
        return (true, text.length > 160 ? text.substring(0, 160) : text);
      }
      final left = waitMs - clock.elapsedMilliseconds;
      if (left <= 0) break;
      await _delayCancellable(left < 300 ? left : 300, ctx.check);
    }
    return (false, 'no request matching "$pattern" in ${clock.elapsedMilliseconds}ms ($seen seen)');
  }

  /// `expect_status <code|Nxx> [urlPart] [timeoutMs]`：等到某条请求**真的拿到**指定状态码。
  ///
  /// `expect_request` 只保证发出去了；这一条可以用来断言「登录成功（200）」或
  /// 「token 被拒（401）」，比截图判断可靠得多。
  static Future<(bool, String?)> _expectStatus(
      String arg, List<Map<String, dynamic>> Function()? captured,
      _VdRunContext ctx, DateTime deadline) async {
    if (captured == null) return (false, 'no capture probe attached');
    final parts = arg.split(_wsRun).where((e) => e.isNotEmpty).toList();
    if (parts.isEmpty) return (false, 'expect_status needs a status, e.g. expect_status 200 /login 8000');
    final spec = parts.first.toLowerCase();
    int? exact;
    String? cls;
    if (_statusDigits.hasMatch(spec)) {
      exact = int.parse(spec);
    } else if (_statusClass.hasMatch(spec)) {
      cls = spec.substring(0, 1);
    } else {
      return (false, 'status must be a 3-digit code or Nxx, got "$spec"');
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
    if (waitMs <= 0) return (false, 'script timeout');
    final clock = Stopwatch()..start();
    var seen = 0;
    var lastStatus = 0;
    bool matches(int code) => exact != null ? code == exact : '$code'.startsWith(cls!);
    while (clock.elapsedMilliseconds <= waitMs) {
      ctx.check();
      final list = captured();
      seen = list.length;
      for (final item in list) {
        final url = '${item['url'] ?? ''}'.toLowerCase();
        if (pattern.isNotEmpty && !url.contains(pattern)) continue;
        final status = item['status'];
        if (status is! int || status <= 0) continue;
        lastStatus = status;
        if (!matches(status)) continue;
        final text = 'HTTP $status ${item['method'] ?? ''} ${item['url'] ?? ''}'.trim();
        return (true, text.length > 160 ? text.substring(0, 160) : text);
      }
      final left = waitMs - clock.elapsedMilliseconds;
      if (left <= 0) break;
      await _delayCancellable(left < 300 ? left : 300, ctx.check);
    }
    return (
      false,
      'no request matching "$pattern" got $spec in ${clock.elapsedMilliseconds}ms'
          ' ($seen seen${lastStatus > 0 ? ', last status $lastStatus' : ''})'
    );
  }

  /// `text_from_request <urlPart> [regex]`：把最近一条匹配请求的响应内容填进虚拟屏的输入框。
  ///
  /// 这是虚拟屏和抓包真正打通的地方：点「获取验证码」→ 抓短信接口 → 正则取出 6 位码
  /// → 自动写进当前聚焦的输入框，整个过程后台完成，不需要把 App 拉到前台。
  /// 不给正则时取整段响应（去首尾空白）；给了正则取第 1 个分组（没有分组取整条匹配）。
  static Future<(bool, String?)> _fillFromRequest(String arg) async {
    final space = arg.indexOf(_wsOne);
    final urlPart = (space < 0 ? arg : arg.substring(0, space)).trim().toLowerCase();
    final expr = space < 0 ? '' : arg.substring(space + 1).trim();
    if (urlPart.isEmpty) return (false, 'text_from_request needs a url part');
    final body = await _latestResponseBody(urlPart);
    if (body == null) return (false, 'no response yet from a request matching "$urlPart"');
    String value;
    if (expr.isEmpty) {
      value = body.trim();
    } else {
      final RegExp re;
      try {
        re = RegExp(expr);
      } catch (e) {
        return (false, 'bad regex: $e');
      }
      final m = re.firstMatch(body);
      if (m == null) return (false, 'pattern "$expr" not found in response');
      value = (m.groupCount >= 1 ? (m.group(1) ?? m.group(0)) : m.group(0)) ?? '';
    }
    value = value.trim();
    if (value.isEmpty) return (false, 'extracted value is empty');
    final ok = await VirtualDisplay.text(value);
    final shown = value.length > 32 ? '${value.substring(0, 32)}...' : value;
    return (ok, ok ? 'typed "$shown"' : 'failed to type "$shown"');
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

  static Future<(bool, String?)> _exec(
      VdStep step, List<Map<String, dynamic>> Function()? captured,
      _VdRunContext ctx, DateTime deadline) async {
    final arg = step.arg;
    switch (step.op) {
      case 'expect_request':
        return await _expectRequest(arg, captured, ctx, deadline);
      case 'expect_status':
        return await _expectStatus(arg, captured, ctx, deadline);
      case 'text_from_request':
        return await _fillFromRequest(arg);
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
        return (await VirtualDisplay.launch(arg), null);
      case 'takeover':
        return (await VirtualDisplay.takeover(arg), null);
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
        return (hit != null, hit);
      case 'longpress_text':
        final hit = await VirtualDisplay.longPressText(arg);
        return (hit != null, hit);
      case 'tap':
        final p = _ints(arg, 2);
        if (p == null) return (false, 'tap needs x y');
        return (await VirtualDisplay.tap(p[0], p[1]), null);
      case 'longpress':
        final p = _ints(arg, 2);
        if (p == null) return (false, 'longpress needs x y');
        return (await VirtualDisplay.longPress(p[0], p[1]), null);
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
        return (await VirtualDisplay.swipe(p[0], p[1], p[2], p[3],
            durationMs: durationMs ?? 300), null);
      case 'text':
        return (await VirtualDisplay.text(arg), null);
      case 'key':
        final code = int.tryParse(arg);
        if (code == null) return (false, 'key needs a keycode');
        return (await VirtualDisplay.key(code), null);
      case 'back':
        return (await VirtualDisplay.back(), null);
      case 'home':
        return (await VirtualDisplay.home(), null);
      case 'recents':
        return (await VirtualDisplay.recents(), null);
      case 'scroll':
        final dir = arg.toLowerCase();
        if (!const {'down', 'up', 'left', 'right'}.contains(dir)) {
          return (false, 'scroll needs down/up/left/right');
        }
        return (await VirtualDisplay.scroll(dir), null);
      case 'open_url':
        return (await VirtualDisplay.openUrl(arg), null);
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
''';
}
