import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:proxypin/native/mcp_screen.dart';
import 'package:proxypin/native/vd_stream.dart';
import 'package:proxypin/network/bin/configuration.dart';
import 'package:proxypin/network/util/logger.dart';

/// 隐藏虚拟屏（非 root）—— 把目标 App 投到一块用户看不见的屏上后台跑，
/// 前台的手机屏幕仍然归用户自己用，抓包照常进行。
///
/// 实现方式：由 ProxyPin 通过 Shizuku（shell uid 2000）以 `app_process` 拉起宿主进程
/// `vd.VdHost`，它自己 createVirtualDisplay（owner 是 shell，系统才允许把别的 App 投上去）。
/// 宿主与本类之间只用两个文件通信：
///   /data/local/tmp/proxypin_vd.state —— displayId / pid / 尺寸
///   /data/local/tmp/proxypin_vd.cmd   —— 一行命令，宿主读完即删
/// 这样不需要长连接，宿主被系统杀掉也不会留下悬空 socket。
class VirtualDisplay {
  static const String packageId = 'com.network.proxy';
  static const String _stateFile = '/data/local/tmp/proxypin_vd.state';
  static const String _cmdFile = '/data/local/tmp/proxypin_vd.cmd';
  static const String _logFile = '/data/local/tmp/proxypin_vd.log';

  static bool get isSupported => Platform.isAndroid;

  /// 总开关（设置页里可单独关闭）：关掉后页面/脚本/MCP 都不再启动或操作虚拟屏。
  static bool get isEnabled {
    try {
      return Configuration.loaded?.virtualDisplayEnabled ?? true;
    } catch (_) {
      return true;
    }
  }

  /// 最近一次投到虚拟屏上的包（跳转/回显用）。多个包同时投在虚拟屏上时这里是最后那个，
  /// 完整集合见 [launchedPackages]。
  static String? _launchedLast;

  /// 当前投到虚拟屏上的包（保留既有读取点：UI/MCP 都读它）。
  static String? get launchedPackage => _launchedLast;

  /// 虚拟屏上所有投过的包：支持连续 `launch A` `launch B`（多任务并存在隐藏屏上），
  /// takeover/stop 才逐个移除。旧实现是单个 String?，后一个 launch 会把前一个覆盖掉。
  static final Set<String> launchedPackages = <String>{};

  /// 每个投屏包各自抓到的请求数（旧实现只有一个总数，多包时算不清是谁的流量）
  static final Map<String, int> _packageRequests = <String, int>{};

  /// 最近一次 `status()` 读到的虚拟屏尺寸（只有 status 成功时才更新）。
  ///
  /// 给 [tap] / [swipe] 这些注入命令做**前置**坐标夹取用：夹取是纯本地计算，
  /// 不能为了知道 width/height 再跑一趟 shell。真的越界由宿主按自己的真实尺寸再夹一次。
  static int _cachedWidth = 0;
  static int _cachedHeight = 0;

  /// 最近一次「读到了 state 且可用」的状态。
  ///
  /// shell 通道本身失败（Shizuku 抖动 / 超时）时 stdout 里的东西不可信，
  /// 不能据此判定「屏不可用」去清投屏包记录，也尽量别让调用方立刻显示「未运行」：
  /// 这时把上一次可用状态还回去。
  static VirtualDisplayState? _lastState;

  /// 本次投屏期间这些 App 被抓到的请求数（进页面就能看到，不用再翻列表找）。
  ///
  /// 必须保留成**可写字段**：mobile.dart 的流量打标处会直接 `VirtualDisplay.requestCount++`。
  static int requestCount = 0;

  /// 记一个包上屏（[launch] 成功后调用；测试可直接用）。
  static void trackPackage(String packageName) {
    if (packageName.isEmpty) return;
    launchedPackages.add(packageName);
    _packageRequests.putIfAbsent(packageName, () => 0);
    _launchedLast = packageName;
  }

  /// 把某个包从「虚拟屏上的 App」里去掉（[takeover] 成功后调用）。
  static void untrackPackage(String packageName) {
    if (packageName.isEmpty) return;
    launchedPackages.remove(packageName);
    final removed = _packageRequests.remove(packageName);
    if (removed != null) {
      requestCount -= removed;
      if (requestCount < 0) requestCount = 0;
    }
    if (_launchedLast == packageName) {
      _launchedLast = launchedPackages.isEmpty ? null : launchedPackages.last;
    }
  }

  /// 清空投屏包/请求计数（stop、status 发现不可用、resize 失败/成功都要清）。
  static void clearTracking() {
    launchedPackages.clear();
    _packageRequests.clear();
    requestCount = 0;
    _launchedLast = null;
    // 屏被判为不可用：缓存的尺寸/状态一并作废（下次 status() 成功会重新填）
    _cachedWidth = 0;
    _cachedHeight = 0;
    _lastState = null;
  }

  /// 心跳：请求进来时由监听到匹配包名的地方调用
  static void noteRequestFor(String? packageName) {
    if (packageName == null || packageName.isEmpty) return;
    if (!launchedPackages.contains(packageName)) return;
    _packageRequests[packageName] = (_packageRequests[packageName] ?? 0) + 1;
    requestCount++;
  }

  /// 某个投屏包自己的请求数（多包时用来区分是谁的流量）。
  static int requestCountOf(String packageName) => _packageRequests[packageName] ?? 0;

  /// 执行一条特权 shell。
  ///
  /// 默认 `auto`（root → Shizuku → Dhizuku）：以前写死 `shizuku`，只装了 root 没装
  /// Shizuku 的机器上直接失败；调用方也可显式指定 `root` / `shizuku` / `dhizuku`。
  static Future<Map<String, dynamic>> _shell(String command, {int timeoutMs = 10000, String? mode}) {
    return McpScreen.shell(command, mode: mode ?? 'auto', timeoutMs: timeoutMs);
  }

  static String _q(String value) => "'${value.replaceAll("'", r"'\''")}'";

  /// 最近一次已知的 displayId 缓存（有值时 3 秒有效，未运行时只抑制 300ms）。
  ///
  /// `wait_text` / `wait_change` 每 300ms 轮询一次 `dumpUi`，每次再跑一趟 shell 问
  /// `status()` 等于每拍多花一次 IPC；start / stop / resize 会立刻写/清这个缓存。
  static int? _displayIdCache;
  static DateTime _displayIdAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 有 displayId 时的缓存有效期
  static const int _displayIdTtlMs = 3000;

  /// 未运行（displayId 为 null）时的有效期：不做 3 秒负缓存——外部（另一脚本 / MCP）
  /// 在这期间启动宿主时，dumpUi 会连续 3 秒拿不到 displayId；只短暂抑制重复 status。
  static const int _displayIdNegTtlMs = 300;

  /// 在途的 displayId 探测（单飞）：并发调用共用同一次 `status()` shell。
  ///
  /// wait_text / 预览截图 / MCP 常常同时问 displayId，以前每个调用各自跑一趟
  /// status()（cat state + kill -0），多花好几趟 Shizuku IPC 拿的是同一份结果。
  static Future<int?>? _idProbe;

  static Future<int?> _currentDisplayId() {
    final now = DateTime.now();
    // 注意：命中窗口必须由 TTL 决定，不能要求 _displayIdCache != null —— 以前那样写，
    // 未运行时（缓存值是 null）这个上限根本没生效，每次 dumpUi 都要多跑一趟 status shell。
    final ttl = _displayIdCache == null ? _displayIdNegTtlMs : _displayIdTtlMs;
    if (now.difference(_displayIdAt).inMilliseconds < ttl) {
      return Future<int?>.value(_displayIdCache);
    }
    final inflight = _idProbe;
    if (inflight != null) return inflight;
    final fut = _probeDisplayId();
    _idProbe = fut;
    fut.whenComplete(() {
      if (identical(_idProbe, fut)) _idProbe = null;
    }).catchError((Object _) => null);
    return fut;
  }

  static Future<int?> _probeDisplayId() async {
    final state = await status();
    final id = state?.displayId;
    _displayIdCache = id;
    _displayIdAt = DateTime.now();
    return id;
  }

  static void _rememberDisplayId(int? id) {
    _displayIdCache = id;
    _displayIdAt = DateTime.now();
  }

  /// 当前虚拟屏的 displayId（3 秒缓存）。截图等只要 displayId 的场景走这个，
  /// 省掉一次完整的 shell roundtrip（status() 要 cat state + kill -0）。
  static Future<int?> currentDisplayId() => _currentDisplayId();

  /// 只有 pid 存活、且 displayId>0 的 state 才代表可用的虚拟屏。
  /// resize 建屏失败时宿主可能写出 display=-1 但 pid 仍在，必须判为不可用。
  static bool isUsableState(VirtualDisplayState? state) =>
      state != null && state.alive && (state.displayId ?? 0) > 0;

  /// 读取当前虚拟屏状态；未运行时返回 null。
  static Future<VirtualDisplayState?> status({String? mode}) async {
    if (!isSupported) return null;
    const command = 'if [ -f $_stateFile ]; then '
        'cat $_stateFile; '
        'PID=\$(sed -n "s/^pid=//p" $_stateFile); '
        'if [ -n "\$PID" ] && kill -0 \$PID 2>/dev/null; then echo alive=1; else echo alive=0; fi; '
        'else echo alive=0; fi';
    try {
      final result = await _shell(command, timeoutMs: 8000, mode: mode);
      final stdout = (result['stdout'] ?? '').toString();
      if (result['success'] != true) {
        // shell 通道失败（Shizuku 没起来 / 超时 / 权限掉了）：stdout 里可能是错误文本，
        // 拿它去 parse 一定得到「不可用 state」，接着 clearTracking() 就把「虚拟屏上的 App」
        // 记录清掉了 —— 一次 Shizuku 抖动等于投屏包全部丢失。这里保留上一次状态。
        if (stdout.isNotEmpty) {
          logger.w('virtual display status shell failed, keep last state: '
              '${(result['stderr'] ?? '').toString().trim()}');
        }
        return _lastState;
      }
      final state = VirtualDisplayState.parse(stdout);
      if (!isUsableState(state)) {
        // display=-1 但 pid 存活（resize 建屏失败等）绝不是可用虚拟屏：
        // 顺手清掉「当前投屏包」，否则后续请求会继续被标成虚拟屏流量
        clearTracking();
        _displayIdCache = null;
        return null;
      }
      _rememberDisplayId(state.displayId);
      _cachedWidth = state.width;
      _cachedHeight = state.height;
      _lastState = state;
      return state;
    } catch (e) {
      logger.w('virtual display status failed', error: e);
      // 通道异常同上（不清 tracking、不改缓存），把上一次可用状态还回去
      return _lastState;
    }
  }

  /// 只杀 cmdline 含 proxypin_vd 的进程，避免按 PID 误杀已复用该 PID 的其它进程。
  static const String _pidGuard = '_vd_pid_ok() { '
      '[ -r "/proc/\$1/cmdline" ] || return 1; '
      'tr "\\0" " " < "/proc/\$1/cmdline" | grep -q proxypin_vd; '
      '}';

  /// 代际令牌：每次 start/stop 都递增，用来作废在途启动，
  /// 避免 stop 后旧 start 收尾把孤儿宿主当成可用状态写进缓存。
  static int _epoch = 0;

  static Future<VirtualDisplayState?>? _starting;
  static Future<void>? _stopping;

  /// stop() 时通知在途脚本/等待取消，避免停屏后脚本继续轮询。
  static final List<void Function()> _stopListeners = [];
  static void onStop(void Function() listener) => _stopListeners.add(listener);
  static void removeStopListener(void Function() listener) => _stopListeners.remove(listener);
  static void _notifyStop() {
    for (final listener in List<void Function()>.of(_stopListeners)) {
      try {
        listener();
      } catch (_) {}
    }
  }

  /// 启动虚拟屏。成功后返回状态（含 displayId）。
  ///
  /// 并发调用（连点启动 / 自动恢复和手动同时触发）合并成同一次启动；
  /// 在途启动遇到 stop 时会校验代际并回收刚拉起的孤儿宿主。
  static Future<VirtualDisplayState?> start({
    int width = 720,
    int height = 1280,
    int dpi = 320,
    String? mode,
    bool keepExisting = true,
  }) {
    final inflight = _starting;
    if (inflight != null) return inflight;
    final myEpoch = ++_epoch;
    final prevStop = _stopping;
    late final Future<VirtualDisplayState?> fut;
    fut = (prevStop ?? Future<void>.value())
        .then((_) => _startOnce(
              myEpoch,
              width: width,
              height: height,
              dpi: dpi,
              mode: mode,
              keepExisting: keepExisting,
            ))
        .whenComplete(() {
      if (identical(_starting, fut)) _starting = null;
    });
    _starting = fut;
    return fut;
  }

  static Future<VirtualDisplayState?> _startOnce(
    int epoch, {
    int width = 720,
    int height = 1280,
    int dpi = 320,
    String? mode,
    bool keepExisting = true,
  }) async {
    if (!isSupported || epoch != _epoch) return null;
    if (!isEnabled) {
      logger.w('virtual display is disabled in settings');
      return null;
    }
    if (keepExisting) {
      final existing = await status(mode: mode);
      if (epoch != _epoch) return null;
      if (existing != null) return existing;
    }

    final command = 'APK=\$(pm path $packageId | head -n1 | sed "s/^package://"); '
        'if [ -z "\$APK" ]; then echo NO_APK; exit 3; fi; '
        'rm -f $_cmdFile $_stateFile; '
        'CLASSPATH="\$APK" nohup app_process /system/bin --nice-name=proxypin_vd vd.VdHost '
        '--start $width $height $dpi $_cmdFile $_stateFile > $_logFile 2>&1 & '
        'i=0; while [ \$i -lt 25 ]; do i=\$((i+1)); '
        'if [ -f $_stateFile ]; then cat $_stateFile; exit 0; fi; sleep 0.2; done; '
        'echo TIMEOUT; tail -n 20 $_logFile';
    try {
      final result = await _shell(command, timeoutMs: 20000, mode: mode);
      final stdout = (result['stdout'] ?? '').toString();
      // 启动期间被 stop/新 start 取代：放弃本次结果并回收可能已经拉起的宿主
      if (epoch != _epoch) {
        await _reclaimOrphans(stdout, mode: mode);
        return null;
      }
      final state = VirtualDisplayState.parse(stdout);
      if (state.displayId == null || state.displayId! <= 0) {
        logger.w('virtual display start failed',
            error: 'stdout=$stdout stderr=${result['stderr']} exit=${result['exitCode']}');
        await _reclaimOrphans(stdout, mode: mode);
        return null;
      }
      // 宿主刚写出 state 时还没来得及打印 alive=1，这里按「有 displayId 即视为活着」收尾
      _rememberDisplayId(state.displayId);
      return state.copyWith(alive: true);
    } catch (e) {
      logger.w('virtual display start failed', error: e);
      if (epoch == _epoch) await _reclaimOrphans('', mode: mode);
      return null;
    }
  }

  /// 清理启动超时/被取代时残留的宿主进程与 state（只杀 cmdline 含 proxypin_vd 的进程）。
  static Future<void> _reclaimOrphans(String stdout, {String? mode}) async {
    final pid = VirtualDisplayState.parse(stdout).pid;
    final safePid = pid != null && pid > 0 ? pid.toString() : '';
    final command = '$_pidGuard; '
        'if [ -n "$safePid" ] && _vd_pid_ok $safePid && kill -0 $safePid 2>/dev/null; '
        'then kill $safePid 2>/dev/null; fi; '
        'for P in \$(pidof proxypin_vd 2>/dev/null); do '
        'if _vd_pid_ok "\$P"; then kill "\$P" 2>/dev/null; fi; done; '
        'rm -f $_stateFile $_cmdFile; true';
    try {
      await _shell(command, timeoutMs: 6000, mode: mode);
    } catch (_) {}
  }

  /// 最近一条命令的失败原因（宿主回执 / shell 写失败）。
  ///
  /// 宿主 `handleCommand` 以前对未知命令、`displayId<=0` 的注入都是静默 no-op，
  /// Dart 侧只看「命令写进 socket 了」就返回 true —— 调用方（脚本 / MCP / UI）会
  /// 以为点成功了。现在宿主回 `err <原因>`（如 `INJECT_SKIP invalid displayId=-1`），
  /// 这里存下来给调用方展示；宿主没回执（卡住/连接断开）时按成功处理，绝不误报失败。
  static String? lastCommandError;

  /// 写一条命令给宿主（宿主每 200ms 取一次）。
  ///
  /// 文件协议和 socket 协议都是「一行一条命令」：必须统一清洗 \r\n，
  /// 否则 text/open_url 携带换行会注入出多条任意命令。
  ///
  /// 返回 `(ok, acked)`：`acked=true` 表示宿主已经**明确回执**（`ok @seq ...` /
  /// `err @seq ...`），也就是这条命令真的执行完了；`acked=false` 表示走的是命令
  /// 文件通道（没有回执通道）或宿主只是慢到超时（回执没等到）。调用方（resize）
  /// 靠这个区分「可以立刻去捞结果」还是「只能轮询等」。
  static Future<({bool ok, bool acked})> _sendCommandDetailed(String command, {String? mode}) async {
    final clean = command.replaceAll(_newlines, ' ');
    // 实时预览 / 悬浮窗连着宿主时，命令直接走 loopback socket：
    // 不用每次交互都跑一趟 Shizuku shell 去 echo 命令文件（省 100ms+）。
    // 必须同时确认 isConnected：宿主刚被杀时 socket 未必已经触发 onDone，
    // 往半死连接里 add() 会成功返回但数据直接丢掉（点了没反应）。
    final stream = VirtualDisplayStream.instance;
    if (stream.isConnected) {
      final r = await stream.sendCommandWithAck(clean);
      if (r.sent) {
        if (r.error != null) {
          // 宿主明确拒绝（INJECT_SKIP / unknown ...），或者连接在回执到达前断掉
          // （[VirtualDisplayStream.ackLostError]：命令是否执行无从得知，绝不能当成功）
          lastCommandError = r.error;
          logger.w('virtual display command rejected by host: $clean · ${r.error}');
          return (ok: false, acked: true);
        }
        // error==null：拿到 ok 回执，或宿主只是慢（r.lost=true 表示没等到回执，
        // 命令已经写进 socket，按成功处理不误报失败）
        lastCommandError = null;
        return (ok: true, acked: !r.lost);
      }
    }
    try {
      // 追加而不是覆盖：连点两下（tap tap）时后一条不会把前一条冲掉
      final result = await _shell('echo ${_q(clean)} >> $_cmdFile', timeoutMs: 8000, mode: mode);
      if (result['success'] == true) {
        // 命令文件通道没有回执：写成功即视为已送达
        lastCommandError = null;
        return (ok: true, acked: false);
      }
      lastCommandError = 'shell write failed: ${(result['stderr'] ?? '').toString().trim()}';
      return (ok: false, acked: false);
    } catch (e) {
      logger.w('virtual display command failed', error: e);
      lastCommandError = '$e';
      return (ok: false, acked: false);
    }
  }

  /// 写一条命令给宿主（宿主每 200ms 取一次）。只看成败的调用方用这个。
  static Future<bool> _sendCommand(String command, {String? mode}) async =>
      (await _sendCommandDetailed(command, mode: mode)).ok;

  /// 把应用启动到虚拟屏（[activity] 省略时按 launcher intent 启动）
  static Future<bool> launch(String packageName, {String? activity, String? mode}) async {
    final ok =
        await _sendCommand('launch $packageName${activity == null || activity.isEmpty ? '' : ' $activity'}',
            mode: mode);
    if (ok) trackPackage(packageName);
    return ok;
  }

  /// 把应用拉回主屏（用户接管）
  static Future<bool> takeover(String packageName, {String? activity, String? mode}) async {
    final ok = await _sendCommand(
        'takeover $packageName${activity == null || activity.isEmpty ? '' : ' $activity'}',
        mode: mode);
    // 已经拉回主屏，就不再把它当「虚拟屏上的 App」
    if (ok) untrackPackage(packageName);
    return ok;
  }

  /// resize 校验的探测节奏（毫秒，纯函数可单测）。
  ///
  /// 一次 `status()` 就是一趟完整的 Shizuku/shell IPC，以前的写法是「每 200ms 打一次、
  /// 最多 5 秒」= 最坏 25 趟，白等的时候把特权通道打满。现在按有没有回执分开：
  ///  - [acked]=true：宿主是在 writeState 之后才回 `ok resize W H DPI` 的，state 里已经
  ///    是新尺寸，第一趟探测基本就命中，只需要短促重试；
  ///  - [acked]=false：走命令文件通道（没有回执）或宿主超时没回执，用逐步退避代替匀速轮询，
  ///    总体仍然覆盖 ~5.8 秒，但最多只打 8 趟。
  static List<int> resizeProbeDelays({required bool acked}) => acked
      ? const <int>[0, 120, 250, 400]
      : const <int>[0, 250, 400, 600, 800, 1000, 1200, 1500];

  /// 重建虚拟屏（屏上的任务会被销毁，需要重新 launch）。
  ///
  /// 宿主侧 resize 是异步的（release → create → writeState）：把命令写进去成功
  /// **不等于**新尺寸建成。以前直接返回 true，宿主回滚旧尺寸 / 干脆停机时调用方
  /// 仍以为成功了，后面全按新宽高算坐标（点哪儿都不对）。现在发送后轮询 state 校验
  /// 新尺寸，失败就清掉投屏包/缓存并返回 false（原因在 [lastCommandError]）。
  static Future<bool> resize(int width, int height, int dpi, {String? mode}) async {
    if (width <= 0 || height <= 0 || dpi <= 0) {
      lastCommandError = 'resize needs positive width/height/dpi';
      return false;
    }
    _displayIdCache = null;
    final sent = await _sendCommandDetailed('resize $width $height $dpi', mode: mode);
    if (!sent.ok) {
      // 命令都没送出去 / 宿主直接拒绝：屏上的任务状态未知，按最坏情况清理
      clearTracking();
      lastCommandError ??= 'resize command was not accepted by the host';
      return false;
    }
    var missing = 0;
    for (final delay in resizeProbeDelays(acked: sent.acked)) {
      if (delay > 0) await Future<void>.delayed(Duration(milliseconds: delay));
      final st = await status(mode: mode);
      if (st != null && st.width == width && st.height == height && st.dpi == dpi) {
        // 建屏成功：屏上的任务已被销毁，投屏包记录跟着清掉（需要重新 launch）
        clearTracking();
        lastCommandError = null;
        return true;
      }
      // 宿主已经停机（连续两趟都拿不到可用的屏）：再等也不会变成新尺寸，立刻收尾。
      // 单趟 null 可能只是 Shizuku 抖动，不据此提前放弃。
      if (st == null) {
        missing++;
        if (missing >= 2) break;
      } else {
        missing = 0;
      }
    }
    // 校验失败（宿主回滚了旧尺寸，或者已经停机）：清干净，别让旧记录继续骗人
    clearTracking();
    _displayIdCache = null;
    lastCommandError = 'resize to ${width}x$height@$dpi failed (host kept the old display or stopped)';
    logger.w('virtual display resize failed: $lastCommandError');
    return false;
  }

  /// 长按（虚拟屏坐标）
  static Future<bool> longPress(num x, num y, {String? mode}) => _sendCommand(
      'longpress ${clampVdCoord(x, _cachedWidth)} ${clampVdCoord(y, _cachedHeight)}',
      mode: mode);

  static Future<bool> tap(num x, num y, {String? mode}) =>
      _sendCommand('tap ${clampVdCoord(x, _cachedWidth)} ${clampVdCoord(y, _cachedHeight)}',
          mode: mode);

  /// 双击（虚拟屏坐标）：宿主连发两次 tap，间隔约 90ms。
  ///
  /// 拆成两次 [tap] 会走两条命令，中间可能被别的命令插队（双击就失效了）。
  static Future<bool> doubleTap(num x, num y, {String? mode}) =>
      _sendCommand('double_tap ${clampVdCoord(x, _cachedWidth)} ${clampVdCoord(y, _cachedHeight)}',
          mode: mode);

  /// 滑动/拖动。 [durationMs] 越大越慢（拖动时按住不放的感觉）。
  static Future<bool> swipe(num x1, num y1, num x2, num y2, {int durationMs = 300, String? mode}) =>
      _sendCommand(
          'swipe ${clampVdCoord(x1, _cachedWidth)} ${clampVdCoord(y1, _cachedHeight)} '
          '${clampVdCoord(x2, _cachedWidth)} ${clampVdCoord(y2, _cachedHeight)} '
          '${durationMs.clamp(30, 5000)}',
          mode: mode);

  static Future<bool> key(int keyCode, {String? mode}) => _sendCommand('key $keyCode', mode: mode);

  /// 返回上一页（隐藏屏自己的返回键，不等同于主屏的返回）。
  static Future<bool> back({String? mode}) => _sendCommand('back', mode: mode);

  /// 回到主屏（隐藏屏里的主屏，即回到桌面，不是把 App 拉回手机主屏）。
  static Future<bool> home({String? mode}) => _sendCommand('home', mode: mode);

  /// 打开最近任务。
  static Future<bool> recents({String? mode}) => _sendCommand('recents', mode: mode);

  /// 用 Intent 打开链接/深链（在隐藏屏里，不需要把 App 装到前台）。
  static Future<bool> openUrl(String url, {String? mode}) => _sendCommand('open_url $url', mode: mode);

  /// 整屏滚动：down/up/left/right（down = 看后面的内容）。
  static Future<bool> scroll(String direction, {String? mode}) {
    const allowed = {'down', 'up', 'left', 'right'};
    final dir = direction.toLowerCase();
    if (!allowed.contains(dir)) {
      // 以前直接 return false 不写原因：调用方（脚本/MCP/UI）只能弹一个光秃秃的「失败」
      lastCommandError = 'scroll direction must be one of down/up/left/right, got "$direction"';
      return Future.value(false);
    }
    return _sendCommand('scroll $dir', mode: mode);
  }

  static final RegExp _newlines = RegExp(r'[\r\n]+');
  static final RegExp _base64Whitespace = RegExp(r'\s+');

  /// 往虚拟屏的输入框写文字。
  ///
  /// 先走无障碍（`ACTION_SET_TEXT`，支持中文/emoji），失败再退回 `input text`（只支持 ASCII）。
  static Future<bool> text(String value, {String? mode}) async {
    final displayId = await _currentDisplayId();
    if (displayId != null) {
      try {
        if (await McpScreen.setTextOnDisplay(displayId, value)) return true;
      } catch (_) {
        // 无障碍没开 / 低版本：回退 shell
      }
    }
    // shell 回退走「一行一条命令」的文件协议，换行会把命令写坏成两条
    final singleLine = value.replaceAll(_newlines, ' ');
    return _sendCommand('text $singleLine', mode: mode);
  }

  /// 读虚拟屏里的控件树（无障碍）。
  ///
  /// 这是「虚拟屏无法自动化」的主要限制的解法：`rootInActiveWindow` 只覆盖用户当前
  /// 操作的那块屏，而 `AccessibilityService.getWindows()` 能列出所有 display 的窗口。
  /// 需要无障碍服务已开启（不需要 root/Shizuku）。
  static Future<String?> dumpUi(
      {bool clickableOnly = false,
      String? packageFilter,
      bool compact = true,
      bool withResId = false}) async {
    if (!isSupported) return null;
    final displayId = await _currentDisplayId();
    if (displayId == null) return null;
    try {
      return await McpScreen.dumpUi(
          clickableOnly: clickableOnly,
          packageFilter: packageFilter,
          displayId: displayId,
          compact: compact,
          withResId: withResId);
    } catch (e) {
      logger.w('virtual display dumpUi failed', error: e);
      return null;
    }
  }

  /// 按文本点击虚拟屏上的控件：先 dump 无障碍树找到中心点，再转发 tap。
  ///
  /// 比让模型猜像素可靠得多 —— 换分辨率、换机型以后坐标都会变，文本不会。
  /// 返回命中的标签与坐标（调试/回显用），没找到返回 null。
  static Future<String?> tapText(String text) async {
    final hit = await _locateText(text);
    if (hit == null) return null;
    final ok = await tap(hit.$2, hit.$3);
    if (!ok) return null;
    return '${hit.$1} @ (${hit.$2}, ${hit.$3})';
  }

  /// 按文本长按虚拟屏上的控件（长按菜单、拖拽手柄、多选模式等）。
  ///
  /// 和 [tapText] 用同一套「找控件」逻辑：可点击的优先，同样可点击时取标签更短的。
  static Future<String?> longPressText(String text) async {
    final hit = await _locateText(text);
    if (hit == null) return null;
    final ok = await longPress(hit.$2, hit.$3);
    if (!ok) return null;
    return '${hit.$1} @ (${hit.$2}, ${hit.$3})';
  }

  /// 在无障碍树里按文字找控件：返回 (标签, centerX, centerY)；找不到返回 null。
  static Future<(String, int, int)?> _locateText(String text) async {
    final needle = text.trim().toLowerCase();
    if (needle.isEmpty) return null;
    final json = await dumpUi();
    if (json == null) return null;
    dynamic nodes;
    try {
      nodes = jsonDecode(json);
    } catch (_) {
      return null;
    }
    if (nodes is! List) return null;

    Map? best;
    var bestLabelLength = 1 << 30;
    for (final raw in nodes) {
      if (raw is! Map) continue;
      final labelLength = vdLabelMatchLength(raw, needle);
      if (labelLength == null) continue;
      final clickable = raw['clickable'] == true;
      final bestClickable = best?['clickable'] == true;
      // 可点击的优先；同样可点击时取标签更短的（更精确的那一个）
      if (best != null) {
        if (bestClickable && !clickable) continue;
        if (bestClickable == clickable && labelLength >= bestLabelLength) continue;
      }
      best = raw;
      bestLabelLength = labelLength;
    }
    if (best == null) return null;

    final x = (best['centerX'] as num?)?.toInt();
    final y = (best['centerY'] as num?)?.toInt();
    if (x == null || y == null) return null;
    final label = (best['text']?.toString().isNotEmpty ?? false)
        ? best['text'].toString()
        : (best['contentDesc']?.toString() ?? '');
    return (label, x, y);
  }

  /// 纯 ASCII 且不含引号/反斜杠的短词：可以直接对无障碍树 JSON 原文做包含判断。
  static final RegExp _plainAsciiText = RegExp(r'^[\x20-\x7e]+$');

  /// 无障碍树 JSON 里是否出现 [needle]（text / contentDesc，不区分大小写）。
  ///
  /// 返回 null 表示树不可用（无障碍没开 / 虚拟屏没跑）。
  /// 快路径：普通英文短词在 JSON 原文里就是明文，先做一次字符串包含；
  /// 没命中直接返回 false（wait_text 每 250ms 轮询一次，省掉整棵树的 jsonDecode）；
  /// 命中时再解析一次确认，避免命中的是 `"text"` 这类键名。
  static bool? treeHasText(String? json, String needle) {
    if (json == null) return null;
    final lowerNeedle = needle.trim().toLowerCase();
    if (lowerNeedle.isEmpty) return true;
    final plain = _plainAsciiText.hasMatch(lowerNeedle) &&
        !lowerNeedle.contains('"') &&
        !lowerNeedle.contains('\\');
    if (plain && !json.toLowerCase().contains(lowerNeedle)) return false;
    try {
      final nodes = jsonDecode(json);
      if (nodes is! List) return false;
      for (final raw in nodes) {
        if (raw is! Map) continue;
        if (vdLabelMatchLength(raw, lowerNeedle) != null) return true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// 解锁屏幕（`wm dismiss-keyguard` + KEYCODE_MENU）。
  ///
  /// 锁屏/息屏时虚拟屏会被 Keyguard 盖住，画面全黑。设备没有密码时这一步能直接解除；
  /// 有密码时只能让用户手动解锁后重试。
  static Future<bool> unlock({String? mode}) async {
    if (!isSupported) return false;
    try {
      // 先亮屏（224=WAKEUP）再 dismiss-keyguard，最后再让宿主重写一份 state（含 locked=）
      final result = await _shell(
          'input keyevent 224; wm dismiss-keyguard; input keyevent 82; '
          'echo state >> $_cmdFile',
          timeoutMs: 10000,
          mode: mode);
      if (result['success'] == true) return true;
      // 失败别静默：调用方（页面/MCP）只能弹一个光秃秃的「失败」
      lastCommandError = 'unlock failed: ${(result['stderr'] ?? '').toString().trim()}';
      return false;
    } catch (e) {
      logger.w('virtual display unlock failed', error: e);
      return false;
    }
  }

  /// 让屏幕保持常亮（`svc power stayon`），避免息屏后虚拟屏停止渲染。
  static Future<bool> stayOn(bool enabled, {String? mode}) async {
    if (!isSupported) return false;
    try {
      final result =
          await _shell('svc power stayon ${enabled ? 'true' : 'false'}', timeoutMs: 8000, mode: mode);
      return result['success'] == true;
    } catch (e) {
      logger.w('virtual display stayOn failed', error: e);
      return false;
    }
  }

  static const String _shotFile = '/data/local/tmp/proxypin_vd.shot.png';

  /// 截虚拟屏（PNG 字节）。
  ///
  /// 首选让宿主直接从虚拟屏自己的 ImageReader 取帧（VdHost 的 `shot` 命令）：
  /// 那本来就是虚拟屏的输出 surface，有画面就一定有帧，也不依赖 `screencap -d`
  /// （后者每次多起一个进程，部分机型对 virtual display 返回空 → 预览一直转圈）。
  /// 宿主还没有帧（应用还没渲染 / shot 超时）时，再退回 screencap。
  /// [maxWidth] > 0 时让宿主直接缩到该宽度再编码（base64 体积按平方下降，预览用）
  static Future<Uint8List?> screenshot(int displayId, {String? mode, int? maxWidth}) async {
    if (!isSupported) return null;
    final hostShot = await _shotViaHost(mode: mode, maxWidth: maxWidth);
    if (hostShot != null) return hostShot;
    if (displayId <= 0) {
      // 没有有效 displayId：`screencap -d` 那一趟必然失败（还可能卡到 8 秒超时），
      // 预览定时器每 1.2s 一拍就会白烧一次特权 shell
      return null;
    }
    try {
      return await McpScreen.screencapDisplay(displayId);
    } catch (e) {
      logger.w('virtual display screenshot failed', error: e);
      return null;
    }
  }

  static int _shotSeq = 0;

  /// 一条 shell 干完「发 shot 命令 → 等新文件（≤1.5s）→ 取 base64」，只占一次 Shizuku 调用。
  static Future<Uint8List?> _shotViaHost({String? mode, int? maxWidth}) async {
    // 用带 pid+序号的临时文件：UI 每 1.2s 一帧、MCP 可能同时要图，共用一个文件名会互相 rm 掉
    final arg = (maxWidth != null && maxWidth > 0) ? ' $maxWidth' : '';
    final shotFile = '$_shotFile.${DateTime.now().microsecondsSinceEpoch}.${++_shotSeq}';
    final command = 'F=$shotFile; rm -f \$F; echo "shot \$F$arg" >> $_cmdFile; '
        'i=0; while [ \$i -lt 40 ]; do [ -s \$F ] && break; sleep 0.03; i=\$((i+1)); done; '
        'base64 \$F 2>/dev/null; rm -f \$F';
    // 只有在「shell 没跑到末尾的 rm」时才需要兜底清理（超时 / 异常 / 空输出）：
    // 成功路径上那条 rm 已经在同一次 shell 里执行过了，不该再为它多跑一趟 Shizuku。
    var needCleanup = true;
    try {
      final result = await _shell(command, timeoutMs: 8000, mode: mode);
      final text = (result['stdout'] ?? '').toString();
      final clean = text.replaceAll(_base64Whitespace, '');
      if (clean.isEmpty) {
        logger.w('virtual display host shot empty: ${(result['stderr'] ?? '').toString().trim()}');
        return null;
      }
      final bytes = base64Decode(clean);
      if (bytes.isEmpty) return null;
      needCleanup = false;
      return bytes;
    } catch (e) {
      logger.w('virtual display host shot failed', error: e);
      return null;
    } finally {
      // shell 超时 / 宿主未响应时兜底删掉本次临时文件，避免 /data/local/tmp 堆积孤儿截图
      if (needCleanup) {
        try {
          await _shell('rm -f $shotFile', timeoutMs: 3000, mode: mode);
        } catch (_) {}
      }
    }
  }

  /// 把 PNG 缩到指定宽度（返回新的 PNG 字节）。
  ///
  /// 抓屏给模型看时原图 720×1280 的 base64 有几百 KB —— 缩小一半能把 MCP 响应
  /// 压到 1/4，画面内容仍然够判断界面。缩放失败时返回 null（调用方回退原图）。
  static Future<Uint8List?> shrinkPng(Uint8List bytes, {int targetWidth = 360}) async {
    if (targetWidth <= 0) return bytes;
    ui.Codec? codec;
    ui.Image? image;
    try {
      codec = await ui.instantiateImageCodec(bytes, targetWidth: targetWidth);
      final frame = await codec.getNextFrame();
      image = frame.image;
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) return null;
      // ByteData 可能是更大底层缓冲的一个视图：必须按 offset/length 切，不能整个 buffer 返回
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } catch (e) {
      logger.w('virtual display shrink failed', error: e);
      return null;
    } finally {
      image?.dispose();
      codec?.dispose();
    }
  }

  /// 轮询 state 消失（替代固定 sleep：宿主正常退出通常 100ms 内完成）。
  static Future<void> _waitStateGone({String? mode, int maxMs = 2500}) async {
    final sw = Stopwatch()..start();
    while (sw.elapsedMilliseconds < maxMs) {
      if (await status(mode: mode) == null) return;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  /// 停止虚拟屏：先发 stop（让宿主自己 release），再按已核验 PID 兜底 kill。
  ///
  /// 与 start 通过 [_epoch] 代际隔离：stop 会作废在途 start 并回收其孤儿；
  /// 反过来 start 会等前一次 stop 落定，避免旧宿主的 state 覆盖新宿主。
  static Future<void> stop({String? mode}) async {
    _notifyStop();
    if (!isSupported) return;
    final epoch = ++_epoch;
    final prevStop = _stopping;
    final startFut = _starting;
    late final Future<void> fut;
    fut = (prevStop ?? Future<void>.value()).then((_) async {
      if (epoch != _epoch) return;
      if (startFut != null) {
        try {
          await startFut;
        } catch (_) {}
      }
      if (epoch == _epoch) await _stopOnce(epoch, mode: mode);
    }).whenComplete(() {
      if (identical(_stopping, fut)) _stopping = null;
    });
    _stopping = fut;
    return fut;
  }

  static Future<void> _stopOnce(int epoch, {String? mode}) async {
    if (epoch != _epoch) return;
    await VirtualDisplayStream.instance.close();
    clearTracking();
    _displayIdCache = null;
    _notifyStop();
    try {
      await McpScreen.stopVdOverlay();
    } catch (_) {}
    final command = '$_pidGuard; '
        'if [ -f $_stateFile ]; then '
        'PID=\$(sed -n "s/^pid=//p" $_stateFile); '
        'echo stop > $_cmdFile; '
        'i=0; while [ \$i -lt 20 ]; do [ -f $_stateFile ] || break; sleep 0.05; i=\$((i+1)); done; '
        'if [ -n "\$PID" ] && _vd_pid_ok "\$PID" && kill -0 "\$PID" 2>/dev/null; '
        'then kill "\$PID" 2>/dev/null; fi; '
        'i=0; while [ \$i -lt 20 ]; do [ -f $_stateFile ] || break; sleep 0.05; i=\$((i+1)); done; '
        'rm -f $_stateFile $_cmdFile; '
        'fi; '
        'for P in \$(pidof proxypin_vd 2>/dev/null); do '
        'if _vd_pid_ok "\$P"; then kill "\$P" 2>/dev/null; fi; done; true';
    try {
      await _shell(command, timeoutMs: 12000, mode: mode);
    } catch (e) {
      logger.w('virtual display stop failed', error: e);
    }
    await _waitStateGone(mode: mode);
  }

  /// 宿主日志尾部（启动失败时用于定位，例如 APK 路径取不到 / 类加载失败）
  static Future<String> logTail({int lines = 40, String? mode}) async {
    if (!isSupported) return '';
    try {
      final result = await _shell('tail -n $lines $_logFile 2>/dev/null', timeoutMs: 8000, mode: mode);
      return (result['stdout'] ?? '').toString();
    } catch (e) {
      return '';
    }
  }

  // ==================== 跨应用悬浮窗（原生 SYSTEM_ALERT_WINDOW 小窗） ====================

  /// 启动跨应用悬浮窗：离开 App 也能看/操作虚拟屏。
  /// 返回结果 map：`{success: true}` / `{success:false, needOverlayPermission:true}` / `{success:false, error:...}`
  static Future<Map<String, dynamic>> startSystemOverlay({
    int fps = 60,
    int widthDp = 180,
    int heightDp = 320,
    int maxWidth = 360,
    String? mode,
  }) async {
    if (!isSupported) return {'success': false, 'error': 'only available on Android'};
    if (!isEnabled) return {'success': false, 'error': 'virtual display is disabled in settings'};
    final state = await status(mode: mode);
    if (state == null) return {'success': false, 'error': 'virtual display is not running'};
    if (state.port <= 0) return {'success': false, 'error': 'host does not expose a stream port'};
    try {
      if (!await McpScreen.canDrawOverlays()) {
        await McpScreen.openOverlaySettings();
        return {'success': false, 'needOverlayPermission': true};
      }
      return await McpScreen.startVdOverlay(
        port: state.port,
        fps: fps,
        widthDp: widthDp,
        heightDp: heightDp,
        maxWidth: maxWidth,
        virtualW: state.width,
        virtualH: state.height,
        token: state.token,
      );
    } catch (e) {
      logger.w('start system overlay failed', error: e);
      return {'success': false, 'error': '$e'};
    }
  }

  /// 关闭跨应用悬浮窗
  static Future<bool> stopSystemOverlay() async {
    if (!isSupported) return false;
    try {
      return await McpScreen.stopVdOverlay();
    } catch (e) {
      return false;
    }
  }

  /// 跨应用悬浮窗是否正在显示
  static Future<bool> isSystemOverlayRunning() async {
    if (!isSupported) return false;
    try {
      return await McpScreen.isVdOverlayRunning();
    } catch (_) {
      return false;
    }
  }
}

/// 虚拟屏状态（宿主进程写出的 state 文件）
class VirtualDisplayState {
  final int? displayId;
  final int? pid;
  final int width;
  final int height;
  final int dpi;
  final bool alive;

  /// 主屏是否处于锁屏状态（宿主用 KeyguardManager.isKeyguardLocked 读出）。
  /// 锁屏时虚拟屏可能黑屏/无法交互 —— UI 会提示用户先解锁，而不是让预览一直黑着。
  final bool locked;

  /// 实时画面流的 loopback TCP 端口（宿主写出；流服务没起来时为 0）
  final int port;

  /// 宿主画面流/控制 socket 的握手令牌（state 里的 `token=`）。
  /// 任何本机 App 都能连 127.0.0.1，必须带这串令牌才能收画面/下命令。
  final String token;

  const VirtualDisplayState({
    required this.displayId,
    required this.pid,
    required this.width,
    required this.height,
    required this.dpi,
    required this.alive,
    this.locked = false,
    this.port = 0,
    this.token = '',
  });

  VirtualDisplayState copyWith(
      {int? displayId,
      int? pid,
      int? width,
      int? height,
      int? dpi,
      bool? alive,
      bool? locked,
      int? port,
      String? token}) {
    return VirtualDisplayState(
      displayId: displayId ?? this.displayId,
      pid: pid ?? this.pid,
      width: width ?? this.width,
      height: height ?? this.height,
      dpi: dpi ?? this.dpi,
      alive: alive ?? this.alive,
      locked: locked ?? this.locked,
      port: port ?? this.port,
      token: token ?? this.token,
    );
  }

  static VirtualDisplayState parse(String output) {
    int? displayId;
    int? pid;
    int width = 0;
    int height = 0;
    int dpi = 0;
    var alive = false;
    var locked = false;
    var port = 0;
    var token = '';
    for (final line in output.split('\n')) {
      final text = line.trim();
      if (text.startsWith('display=')) {
        displayId = int.tryParse(text.substring(8));
      } else if (text.startsWith('pid=')) {
        pid = int.tryParse(text.substring(4));
      } else if (text.startsWith('width=')) {
        width = int.tryParse(text.substring(6)) ?? 0;
      } else if (text.startsWith('height=')) {
        height = int.tryParse(text.substring(7)) ?? 0;
      } else if (text.startsWith('dpi=')) {
        dpi = int.tryParse(text.substring(4)) ?? 0;
      } else if (text == 'alive=1') {
        alive = true;
      } else if (text.startsWith('locked=')) {
        locked = text == 'locked=1';
      } else if (text.startsWith('port=')) {
        port = int.tryParse(text.substring(5)) ?? 0;
      } else if (text.startsWith('token=')) {
        token = text.substring(6).trim();
      }
    }
    return VirtualDisplayState(
      displayId: displayId,
      pid: pid,
      width: width,
      height: height,
      dpi: dpi,
      alive: alive,
      locked: locked,
      port: port,
      token: token,
    );
  }
}

/// 把虚拟屏坐标夹进 `[0, max-1]`（纯函数，可单测）。
///
/// 坐标来源有三个：脚本、MCP、页面手势换算。任何一处算错（resize 前后尺寸不一致、
/// 手势比例除以 0、模型瞎猜）都会传出负数 / 超大值 / NaN / Infinity —— 宿主以前会
/// 原样注入，事件落到屏外完全没有反馈（看起来就是「点了没反应」）。
///
/// [max] <= 0 表示还不知道屏的尺寸（没跑过 `status()`）：这时只保证非负，
/// 真正的上界夹取交给宿主（它手里有真实 width/height，见 VdHost.clampCoord）。
int clampVdCoord(num value, int max) {
  if (value.isNaN) return 0;
  final int limit = max > 0 ? max - 1 : 0;
  if (value.isInfinite) return value.isNegative ? 0 : limit;
  var v = value.round();
  if (v < 0) v = 0;
  if (max > 0 && v > limit) v = limit;
  return v;
}

/// 无障碍节点是否命中 [needle]：命中返回「标签长度」（[tapText] 用它挑最精确的候选），
/// 不命中返回 null。[needle] 必须已经 trim + 转小写（调用方统一做，避免每个节点重复算）。
///
/// 这是解析热路径：一屏上百个节点，`wait_text` 每 300ms 一拍、`tapText` 每次找控件都跑一遍。
/// 以前每个节点都拼一次 `'$text $contentDesc'` 再整体 `toLowerCase()`（每个节点 1 次字符串
/// 插值 + 1 次全串小写 = 每拍几百次临时分配），现在直接判两个字段、不拼串。
/// 同时修掉一个误匹配：needle 跨越 `text` 与 `contentDesc` 的边界（text="设置"、
/// contentDesc="打开" 而 needle="置 打"）以前会命中 —— 那是两个互不相关的字段。
int? vdLabelMatchLength(Map raw, String needle) {
  if (needle.isEmpty) return null;
  final text = raw['text'];
  final desc = raw['contentDesc'];
  final t = text == null ? '' : text.toString().toLowerCase();
  final d = desc == null ? '' : desc.toString().toLowerCase();
  if (!t.contains(needle) && !d.contains(needle)) return null;
  return t.length + d.length;
}
