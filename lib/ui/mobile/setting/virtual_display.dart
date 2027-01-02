import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/native/installed_apps.dart';
import 'package:proxypin/native/mcp_screen.dart';
import 'package:proxypin/native/vd_script.dart';
import 'package:proxypin/native/vd_stream.dart';
import 'package:proxypin/native/virtual_display.dart';
import 'package:proxypin/network/bin/configuration.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/ui/component/vd_frame_view.dart';
import 'package:proxypin/ui/mobile/setting/vd_float_window.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:proxypin/ui/component/utils.dart' as ui_cm;

/// 实时流重连退避（毫秒，纯函数，可单测）。
///
/// 宿主被杀掉以后 `connected` 会掉，页面就会一轮轮「status() → connect()」重试：
/// 以前固定 900ms 一次，等于永远每 1.2s 打一趟 Shizuku。改成按连续失败次数线性退避
/// （900 → 1800 → 2700 … 上限 6000），宿主一直不在时特权通道的开销降到 1/6。
int vdStreamRetryDelayMs(int consecutiveFailures) {
  const int base = 900;
  const int maxDelay = 6000;
  if (consecutiveFailures <= 0) return base;
  // 第 n 次连续失败等 (n+1)×base：首次 900，二次 1800，……封顶 6000。
  final int d = base * (consecutiveFailures + 1);
  return d > maxDelay ? maxDelay : d;
}

/// 虚拟屏：把目标 App 投到一块用户看不见的屏上后台运行，手机前台照常使用。
///
/// 依赖 Shizuku（或 root）拉起 shell 身份的宿主进程；本页只做四件事：
/// 状态 + 启动/停止、画面预览（**点=点击、长按=长按**都直接转发到虚拟屏）、
/// 应用列表一键投屏、快捷按键（返回/主页/拉回主屏）。
class VirtualDisplayPage extends StatefulWidget {
  const VirtualDisplayPage({super.key});

  static Future<void> show(BuildContext context) {
    return Navigator.of(context).push(MaterialPageRoute(builder: (_) => const VirtualDisplayPage()));
  }

  @override
  State<VirtualDisplayPage> createState() => _VirtualDisplayPageState();
}

/// 常用虚拟屏尺寸
const List<({String label, int width, int height, int dpi})> _kSizes = [
  (label: '720 × 1280', width: 720, height: 1280, dpi: 320),
  (label: '1080 × 1920', width: 1080, height: 1920, dpi: 420),
  (label: '1080 × 2340', width: 1080, height: 2340, dpi: 440),
];

/// 记住上次投屏的应用，重开页面时直接高亮/一键拉起
const String _kLastAppKey = 'virtual_display_last_app_v1';

class _VirtualDisplayPageState extends State<VirtualDisplayPage> {
  AppLocalizations get localizations => AppLocalizations.of(context)!;

  VirtualDisplayState? _state;
  Uint8List? _shot;
  List<AppInfo> _apps = const [];
  List<AppInfo> _filtered = const [];
  /// 应用列表分页显示：几百个应用全部建 Tile + Image 会明显拖慢首帧和大列表滚动，
  /// 先渲染前 30 个，点「显示更多」继续追加（不是限制，随时可以展开全部）
  static const int _appPageSize = 30;

  /// 过滤/构建用的应用列表上限（见 _applyFilter）
  static const int _kMaxApps = 500;

  int _appVisible = _appPageSize;
  String _query = '';
  bool _loading = false;
  bool _busy = false;
  /// 截图失败过：显示可重试的提示而不是永久转圈（原来是 null 就永远转，看不出卡在哪）
  bool _shotFailed = false;
  bool _autoRefresh = false;
  bool _autoStarted = false;
  int _sizeIndex = 0;

  /// 实时画面流（宿主推帧）；连接失败时自动回退到定时截图
  bool _streaming = false;
  bool _streamRetryScheduled = false;

  /// 本页在 [VirtualDisplayStream] 里的帧消费者标识：页面只摘自己这一份订阅，
  /// 悬浮小窗（'float'）还在看画面时绝不会把推流一起停掉。
  static const String _framesId = 'page';
  /// 连续几次「状态探测也看不到虚拟屏」：单次 Shizuku 抖动会让 status() 返回 null，
  /// 误判成停机比迟钝更糟，所以连续两次才把页面收回「未运行」。
  int _missedAlive = 0;
  /// _refresh 的代际计数器（只让最新一次刷新的结果落账，见 _refresh）
  int _refreshSeq = 0;
  /// 实时流连续重连失败次数：用来做退避，别在宿主已经没了以后还每 900ms 烧一趟 shell
  int _streamRetryFails = 0;
  /// 0 = 自动（跟随屏幕刷新率，90/120/144Hz 跑满），否则用指定帧率
  int _streamFps = 0;
  double _refreshRate = 60;

  /// 跨应用原生悬浮窗是否正在显示
  bool _overlayRunning = false;
  /// 上次启动原生悬浮窗时用的宿主 port / token：宿主重启后二者会变，悬浮窗需要跟着重启
  int _overlayPort = 0;
  String _overlayToken = '';

  /// 预览视图大小：默认自适应宽度，可自定义精确宽高（dp，不只是比例）
  bool _customPreview = false;
  double _previewW = 240;
  double _previewH = 420;

  /// 自定义虚拟屏分辨率（大小下拉的最后一项）
  int _customW = 720;
  int _customH = 1280;
  int _customDpi = 320;

  static const String _kViewPrefsKey = 'vd_preview_view_v1';
  static const String _kCustomSizeKey = 'vd_custom_size_v1';
  static const String _kFpsKey = 'vd_stream_fps_v1';
  /// 当前投在虚拟屏上的包：以 [VirtualDisplay.launchedPackage] 为唯一真源
  /// （MCP 那边发起的 launch 也会更新它，页面重进不会显示成「没投屏」）
  String? get _launchedPackage => VirtualDisplay.launchedPackage;
  static String? _lastPackage;
  Future<void>? _shotInflight;
  Timer? _autoTimer;
  /// 在预览画面上拖动时的起点/当前点（预览本地坐标）：松手换算成虚拟屏坐标发 swipe
  /// 拖动反馈状态（起点, 当前点）。用 ValueNotifier 而不是 setState：拖动时每个 pointer move
  /// 都调 setState 会把整页（含 30+ 个应用行）重建一遍，高刷屏上明显掉帧。
  final ValueNotifier<(Offset, Offset)?> _dragState = ValueNotifier<(Offset, Offset)?>(null);

  /// 录制模式：把用户在预览上的手动操作记成一行一步的脚本（点「结束」直接进自动化面板修改/保存/运行）。
  bool _recording = false;
  final List<String> _recorded = <String>[];

  /// 录制步数上限：脚本是「一行一步」的文本，要交给自动化面板读/改；到 200 步以上
  /// 基本是误触或忘了停，既改不动也不是正常用法。到顶**不静默丢步骤**：立刻停录 + 提示，
  /// 已经记下的原样保留，用户点「结束」照样能拿到完整脚本。
  static const int _kMaxRecordedSteps = 200;

  /// 换行压空格用的正则（`_record` 每次都要用，别每次都新建一个 RegExp）。
  static final RegExp _recordNewlines = RegExp(r'[\r\n]+');

  /// 录到上限：停录并提示（不静默丢用户数据）。
  void _stopRecordingAtLimit() {
    if (!_recording) return;
    logger.w('vd recording reached step limit $_kMaxRecordedSteps, stop recording');
    if (!mounted) {
      _recording = false;
      return;
    }
    setState(() => _recording = false);
    _toast('${localizations.virtualDisplayRecordHint} (${_kMaxRecordedSteps})');
  }

  /// 把一步操作追加进录制缓冲（换行会破坏「一行一步」的文本格式，压成空格）
  void _record(String line) {
    if (!_recording) return;
    final single = line.replaceAll(_recordNewlines, ' ').trim();
    if (single.isEmpty) return;
    if (_recorded.length >= _kMaxRecordedSteps) {
      _stopRecordingAtLimit();
      return;
    }
    // 录制步骤多半在 await 之后才落（交互必须先等宿主回执）：这页面可能已经退出了，
    // 直接 setState 会抛「setState() called after dispose」把交互流程打断。
    if (!mounted) {
      _recorded.add(single);
      return;
    }
    setState(() => _recorded.add(single));
  }

  /// 先把命令发给宿主，**真的被接受**了才记进录制缓冲。
  ///
  /// 以前不管成败先 `_record(...)`：宿主拒绝（例如 `INJECT_SKIP invalid displayId=-1`
  /// —— resize 建屏失败之后）时，录出来的脚本里全是根本没发生过的步骤，重放也不会成功。
  Future<void> _recordOnSuccess(String line, Future<bool> Function() action) async {
    final ok = await action();
    if (!ok) {
      final reason = VirtualDisplay.lastCommandError;
      logger.w('vd preview action failed: $line · ${reason ?? ''}');
      if (mounted) {
        _toast(reason == null || reason.isEmpty ? localizations.fail : '${localizations.fail}: $reason');
      }
      return;
    }
    _record(line);
  }

  void _toggleRecording() {
    if (_recording) {
      final body = _recorded.join('\n');
      setState(() => _recording = false);
      if (body.trim().isEmpty) {
        _toast(localizations.virtualDisplayRecordEmpty);
        return;
      }
      // 顺手存成「上次脚本」：录制完没点运行就关了面板，回来还能接着用
      unawaited(_saveLastScript(body));
      unawaited(_showAutomationSheet(initialScript: body));
      return;
    }
    setState(() {
      _recording = true;
      _recorded.clear();
      final pkg = _launchedPackage;
      if (pkg != null && pkg.isNotEmpty) _recorded.add('launch $pkg');
    });
    _toast(localizations.virtualDisplayRecordHint);
  }

  Future<void> _unlockScreen() async {
    final ok = await VirtualDisplay.unlock();
    if (!mounted) return;
    if (!ok) _toast(localizations.fail);
    await _refresh();
  }

  /// 自定义虚拟屏分辨率（宽/高/DPI 输入）
  Future<void> _editCustomSize() async {
    final wc = TextEditingController(text: '$_customW');
    final hc = TextEditingController(text: '$_customH');
    final dc = TextEditingController(text: '$_customDpi');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(localizations.virtualDisplayCustomSize),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(
              controller: wc,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(labelText: localizations.virtualDisplayWidth, isDense: true)),
          const SizedBox(height: 8),
          TextField(
              controller: hc,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(labelText: localizations.virtualDisplayHeight, isDense: true)),
          const SizedBox(height: 8),
          TextField(
              controller: dc,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: 'DPI', isDense: true)),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(localizations.cancel)),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: Text(localizations.confirm)),
        ],
      ),
    );
    final w = int.tryParse(wc.text.trim());
    final h = int.tryParse(hc.text.trim());
    final d = int.tryParse(dc.text.trim());
    unawaited(Future<void>.delayed(const Duration(milliseconds: 400), () {
      wc.dispose();
      hc.dispose();
      dc.dispose();
    }));
    if (ok != true || !mounted) return;
    if (w == null || h == null || d == null || w < 240 || w > 2400 || h < 240 || h > 3000 || d < 120 || d > 640) {
      _toast(localizations.fail);
      return;
    }
    setState(() {
      _customW = w;
      _customH = h;
      _customDpi = d;
      _sizeIndex = _kSizes.length;
    });
    unawaited(SharedPreferencesAsync()
        .setString(_kCustomSizeKey, jsonEncode({'w': w, 'h': h, 'dpi': d}))
        .catchError((Object _) {}));
  }

  /// 预览大小：自适应宽度 / 自定义精确宽高（dp）
  Future<void> _showViewSettings() async {
    var custom = _customPreview;
    final wc = TextEditingController(text: _previewW.round().toString());
    final hc = TextEditingController(text: _previewH.round().toString());
    final result = await showModalBottomSheet<({bool custom, double w, double h})>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => Padding(
          padding: EdgeInsets.only(
              left: 16, right: 16, top: 8, bottom: MediaQuery.viewInsetsOf(ctx).bottom + 14),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(localizations.virtualDisplayViewSize, style: Theme.of(ctx).textTheme.titleMedium),
            const SizedBox(height: 6),
            SwitchListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: Text(localizations.virtualDisplayViewCustom),
              subtitle: Text(localizations.virtualDisplayViewAuto, style: const TextStyle(fontSize: 11)),
              value: custom,
              onChanged: (v) => setSheet(() => custom = v),
            ),
            if (custom)
              Row(children: [
                Expanded(
                  child: TextField(
                      controller: wc,
                      keyboardType: TextInputType.number,
                      decoration:
                          InputDecoration(labelText: localizations.virtualDisplayWidth, isDense: true)),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: TextField(
                      controller: hc,
                      keyboardType: TextInputType.number,
                      decoration:
                          InputDecoration(labelText: localizations.virtualDisplayHeight, isDense: true)),
                ),
              ]),
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton(
                onPressed: () {
                  final w = double.tryParse(wc.text.trim());
                  final h = double.tryParse(hc.text.trim());
                  Navigator.pop(ctx, (
                    custom: custom,
                    w: (w ?? _previewW).clamp(120.0, 900.0),
                    h: (h ?? _previewH).clamp(120.0, 1200.0),
                  ));
                },
                child: Text(localizations.confirm),
              ),
            ),
          ]),
        ),
      ),
    );
    unawaited(Future<void>.delayed(const Duration(milliseconds: 400), () {
      wc.dispose();
      hc.dispose();
    }));
    if (result == null || !mounted) return;
    setState(() {
      _customPreview = result.custom;
      if (result.custom) {
        _previewW = result.w;
        _previewH = result.h;
      }
    });
    final prefs = SharedPreferencesAsync();
    unawaited((result.custom
            ? prefs.setString(_kViewPrefsKey, jsonEncode({'w': result.w, 'h': result.h}))
            : prefs.remove(_kViewPrefsKey))
        .catchError((Object _) {}));
    if (_autoRefresh) unawaited(_startStream());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final rr = View.maybeOf(context)?.display.refreshRate ?? 0;
    if (rr > 0) _refreshRate = rr;
  }

  int _effectiveFps() {
    if (_streamFps > 0) return VirtualDisplayStream.clampFps(_streamFps);
    final auto = _refreshRate.round();
    return VirtualDisplayStream.clampFps(auto > 0 ? auto : 60);
  }

  @override
  void initState() {
    super.initState();
    _refresh();
    _loadApps();
    _restoreLastApp();
    _loadViewPrefs();
    VirtualDisplayStream.instance.connected.addListener(_onStreamState);
  }

  @override
  void dispose() {
    _dragState.dispose();
    _autoTimer?.cancel();
    // 只是不再需要画面：还有别的消费者（悬浮小窗）就不停推
    VirtualDisplayStream.instance.detachFrames(_framesId);
    VirtualDisplayStream.instance.connected.removeListener(_onStreamState);
    // 页面关了又没开悬浮小窗：断开画面流（悬浮小窗自己会用着）
    if (!VdFloatWindow.isShowing && !VirtualDisplayStream.instance.hasFrameSubscribers) {
      unawaited(VirtualDisplayStream.instance.close());
    }
    super.dispose();
  }

  Future<void> _loadViewPrefs() async {
    try {
      final prefs = SharedPreferencesAsync();
      final view = await prefs.getString(_kViewPrefsKey);
      if (view != null && view.isNotEmpty) {
        final m = jsonDecode(view);
        if (m is Map) {
          final w = (m['w'] as num?)?.toDouble();
          final h = (m['h'] as num?)?.toDouble();
          if (w != null && h != null && w > 0 && h > 0) {
            _customPreview = true;
            _previewW = w;
            _previewH = h;
          }
        }
      }
      final fp = await prefs.getInt(_kFpsKey);
      if (fp != null) _streamFps = fp;
      final size = await prefs.getString(_kCustomSizeKey);
      if (size != null && size.isNotEmpty) {
        final m = jsonDecode(size);
        if (m is Map) {
          _customW = (m['w'] as num?)?.toInt() ?? _customW;
          _customH = (m['h'] as num?)?.toInt() ?? _customH;
          _customDpi = (m['dpi'] as num?)?.toInt() ?? _customDpi;
        }
      }
      if (mounted) setState(() {});
    } catch (_) {}
  }

  ({int width, int height, int dpi}) _sizeAt(int index) {
    if (index >= 0 && index < _kSizes.length) {
      final s = _kSizes[index];
      return (width: s.width, height: s.height, dpi: s.dpi);
    }
    return (width: _customW, height: _customH, dpi: _customDpi);
  }

  void _onStreamState() {
    if (!mounted) return;
    final connected = VirtualDisplayStream.instance.connected.value;
    if (connected && !_streaming) {
      // 连上实时流就把兜底的定时截图停掉：定时器还在跑的话每 1.2s 白跑一趟 shell 截图
      _stopAutoRefresh();
      setState(() => _streaming = true);
    } else if (!connected && _streaming) {
      setState(() => _streaming = false);
    }
    // 连上了就把重连退避清零（下次断线重新从最短间隔开始）
    if (connected) _streamRetryFails = 0;
    // 小窗关闭 / 宿主重启后自动重连（只在用户开着实时预览时）。
    // 宿主重启后 port/token/displayId 都会变：先重新取一次状态再连，不能拿着旧参数重试
    if (!connected && _autoRefresh && _state != null && !_streamRetryScheduled) {
      _streamRetryScheduled = true;
      final int delayMs = vdStreamRetryDelayMs(_streamRetryFails);
      unawaited(Future<void>.delayed(Duration(milliseconds: delayMs), () {
        _streamRetryScheduled = false;
        if (!mounted || !_autoRefresh || _state == null) return;
        if (!VirtualDisplayStream.instance.connected.value) {
          _streamRetryFails++;
          unawaited(_refreshStateAndRetryStream());
        }
      }));
    }
  }

  Future<void> _refreshStateAndRetryStream() async {
    final st = await VirtualDisplay.status();
    if (!mounted) return;
    if (st == null) {
      // 宿主被系统杀掉 / 自己退出了：status() 已经看不到屏了。以前这里什么都不做，
      // 页面会一直停在「运行中」（各种按钮/提示全都不成立），预览也停在最后一帧。
      // 单次探测失败可能是 Shizuku 抖动，连续两次才判定停机。
      _missedAlive++;
      if (_missedAlive >= 2) {
        _markNotRunning();
        return;
      }
    } else {
      _missedAlive = 0;
      setState(() {
        _state = st;
        if (_sizeIndex >= 0 && _sizeIndex < _kSizes.length &&
            (_kSizes[_sizeIndex].width != st.width ||
                _kSizes[_sizeIndex].height != st.height ||
                _kSizes[_sizeIndex].dpi != st.dpi)) {
          _sizeIndex = _kSizes.length;
          _customW = st.width;
          _customH = st.height;
          _customDpi = st.dpi;
        }
      });
    }
    if (!mounted || !_autoRefresh) return;
    if (!VirtualDisplayStream.instance.connected.value) {
      await _startStream();
    }
  }

  /// 宿主已经不在了：把页面状态收回「未运行」。
  ///
  /// 虚拟屏是被系统杀掉的（低内存 / 用户强停），Dart 这边没有任何推送通知；
  /// 以前只有用户手动点「刷新」才会发现，页面就一直显示「运行中 + 停止按钮」。
  void _markNotRunning() {
    _missedAlive = 0;
    _streamRetryFails = 0;
    _stopAutoRefresh();
    if (mounted) {
      setState(() {
        _state = null;
        _shot = null;
        _shotFailed = false;
        _autoRefresh = false;
        _autoStarted = false;
        _streaming = false;
        _recording = false;
      });
    } else {
      _autoRefresh = false;
      _autoStarted = false;
      _streaming = false;
    }
    // 先收回状态再断流：connect 的 connected 变化会回调 _onStreamState，
    // 此时 _autoRefresh 已经是 false、_state 也是 null，不会再排一次「重连」重试。
    unawaited(VirtualDisplayStream.instance.close());
  }

  int _streamTargetWidth() {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    var w = _customPreview ? _previewW : MediaQuery.sizeOf(context).width;
    return (w * dpr).round().clamp(240, 720);
  }

  Future<void> _startStream() async {
    final state = _state;
    if (state == null) return;
    // 登记本页的画面需求（按消费者聚合：小窗也开着时不会互相顶掉参数）
    VirtualDisplayStream.instance
        .attachFrames(_framesId, maxWidth: _streamTargetWidth(), fps: _effectiveFps());
    // 宿主没起来流服务（port=0，绑端口失败）时不在这里特判：connect(0) 直接返回 false，
    // 走下面的失败分支回退到定时截图，行为一致又少一条兼容旁路
    final ok = await VirtualDisplayStream.instance
        .connect(state.port,
            maxWidth: _streamTargetWidth(), fps: _effectiveFps(), token: state.token);
    if (!mounted) return;
    if (ok) {
      _autoTimer?.cancel();
      _autoTimer = null;
      if (!_streaming) setState(() => _streaming = true);
    } else if (_autoRefresh) {
      _startAutoRefresh();
    }
  }

  Future<void> _restoreLastApp() async {
    try {
      final saved = await SharedPreferencesAsync().getString(_kLastAppKey);
      if (saved != null && saved.isNotEmpty) {
        _lastPackage = saved;
        if (mounted) setState(() {});
      }
    } catch (_) {}
  }

  Future<void> _loadApps() async {
    try {
      final apps = await InstalledApps.getInstalledApps(true);
      if (!mounted) return;
      // 排序键只算一次（Schwartzian）：原来的比较函数每次比较都 toLowerCase 两遍，
      // 800 个应用 ≈ 8000 次比较 ≈ 16000 次小写化，每次还都分配新字符串。
      final keyed = <(AppInfo, String)>[
        for (final app in apps) (app, (app.name ?? '').toLowerCase())
      ];
      keyed.sort((a, b) => a.$2.compareTo(b.$2));
      final sorted = <AppInfo>[for (final e in keyed) e.$1];
      if (sorted.length > _kMaxApps) {
        logger.w('virtual display app list is large (${sorted.length}), '
            'ui filter caps at $_kMaxApps');
      }
      setState(() {
        _apps = sorted;
        _applyFilter();
      });
    } catch (e) {
      logger.w('load apps for virtual display failed', error: e);
    }
  }

  void _applyFilter() {
    _appVisible = _appPageSize;
    final query = _query.trim().toLowerCase();
    final matched = query.isEmpty
        ? _apps
        : _apps
            .where((app) =>
                (app.name ?? '').toLowerCase().contains(query) ||
                (app.packageName ?? '').toLowerCase().contains(query))
            .toList();
    // 过滤结果封顶：`_filtered` 是每次 setState（含输入每个字符）都要参与过滤、并整表丢给
    // ListView 的热列表。装 800+ 应用的老机器上这一条就够卡；UI 另有 30 条分页，超过 500
    // 的部分基本等于不存在。注意**不截断 `_apps` 本体**：截掉数据源会让被截掉的应用
    // 永远搜不到，那是功能缺失而不是优化。
    _filtered = matched.length > _kMaxApps ? matched.sublist(0, _kMaxApps) : matched;
  }

  Future<void> _refresh({bool force = false}) async {
    // force：resize / 脚本跑完之后必须拿一份**真实**的宿主状态（宽高、displayId 都变了）。
    // 以前这里不看条件一律 return，那些路径上是「调用完什么都没发生」，页面继续显示旧尺寸。
    if (_loading && !force) return;
    // 代际：force 刷新会绕过 _loading 与在途刷新并发，两个 status() 谁后回来谁写 state。
    // 慢的那次（可能是 resize 之前的旧状态）后到时会把新状态盖回去 —— 只让最新一次落账。
    final seq = ++_refreshSeq;
    if (mounted) setState(() => _loading = true);
    final state = await VirtualDisplay.status();
    var overlay = _overlayRunning;
    try {
      overlay = await McpScreen.isVdOverlayRunning();
    } catch (_) {}
    if (!mounted) return;
    if (seq != _refreshSeq) return;
    setState(() {
      _state = state;
      _overlayRunning = overlay;
      _loading = false;
      if (state != null) _missedAlive = 0;
      if (state == null) {
        _shot = null;
        _autoRefresh = false;
        _autoStarted = false;
        _streaming = false;
        _recording = false;
        _stopAutoRefresh();
      } else if (state.width > 0 && state.height > 0) {
        // 让尺寸下拉跟随实际运行尺寸，避免显示与实际不一致
        final index = _kSizes.indexWhere((s) => s.width == state.width && s.height == state.height);
        if (index >= 0) {
          _sizeIndex = index;
        } else if (state.width != _customW || state.height != _customH || state.dpi != _customDpi) {
          _customW = state.width;
          _customH = state.height;
          _customDpi = state.dpi;
          _sizeIndex = _kSizes.length;
        }
      }
    });
    if (state == null) {
      unawaited(VirtualDisplayStream.instance.close());
    } else {
      // 宿主被系统杀掉后重启：port / token 都换了，正在显示的原生悬浮窗还拿着旧参数重试，
      // 这里按新参数重新下发让它重连
      if (overlay && (_overlayPort != state.port || _overlayToken != state.token)) {
        unawaited(_restartOverlayFor(state));
      }
      // 已经连上实时流就不必再截图（一帧马上会被推过来）；没连上才抓一张兜底
      if (!VirtualDisplayStream.instance.isConnected) unawaited(_capture());
      // 第一次看到运行状态：默认打开实时预览（连得上就推流，连不上回退定时截图）
      if (!_autoStarted) {
        _autoStarted = true;
        if (mounted) {
          setState(() => _autoRefresh = true);
        } else {
          _autoRefresh = true;
        }
      }
      if (_autoRefresh) unawaited(_startStream());
    }
  }

  Future<void> _capture({int? maxWidth}) async {
    final state = _state;
    if (state?.displayId == null) return;
    final inflight = _shotInflight;
    if (inflight != null) {
      await inflight;
      return;
    }
    final future = () async {
      // 预览默认缩到 540 宽再编码：宿主最近邻缩放几乎零成本，base64 返回体积按平方下降，
      // 手机预览宽度下画质看不出差别，截图/预览都更快
      final bytes = await VirtualDisplay.screenshot(state!.displayId!, maxWidth: maxWidth ?? 540);
      if (!mounted) return;
      setState(() {
        if (bytes != null) {
          _shot = bytes;
          _shotFailed = false;
        } else {
          _shotFailed = true;
        }
      });
      if (bytes != null) {
        _missedAlive = 0;
        return;
      }
      // 截图失败时顺便确认宿主还在不在（currentDisplayId 有 3 秒缓存，不会每次都多跑 shell）：
      // 宿主被系统杀掉后定时器会一直每 1.2s 抓一次空图，页面却仍然显示「运行中」。
      final id = await VirtualDisplay.currentDisplayId();
      if (!mounted) return;
      if (id != null) {
        _missedAlive = 0;
        return;
      }
      _missedAlive++;
      if (_missedAlive >= 2) _markNotRunning();
    }();
    _shotInflight = future;
    try {
      await future;
    } finally {
      _shotInflight = null;
    }
  }

  void _startAutoRefresh() {
    _autoTimer?.cancel();
    _autoTimer = Timer.periodic(const Duration(milliseconds: 1200), (_) {
      if (!mounted || _state?.displayId == null) return;
      // 页面被别的页面盖住时别继续跑 shell（用户看不到，纯浪费）
      final route = ModalRoute.of(context);
      if (route != null && !route.isCurrent) return;
      // 上一帧还没回来就跳过这一拍，避免请求堆积
      if (_shotInflight != null) return;
      // 轮询帧缩到 540 宽：base64 体积小近一半，手机预览宽度下看不出差别
      unawaited(_capture(maxWidth: 540));
    });
  }

  void _stopAutoRefresh() {
    _autoTimer?.cancel();
    _autoTimer = null;
  }

  Future<void> _start() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _startFlow();
    } catch (e) {
      logger.w('virtual display start failed', error: e);
      if (mounted) _toast(localizations.fail);
    } finally {
      // 任何异常路径都必须放开 _busy：否则「启动」按钮会永久禁用（转圈再也回不来）
      if (mounted && _busy) setState(() => _busy = false);
    }
  }

  Future<void> _startFlow() async {
    // 没授权时先弹授权面板（Shizuku / Root / Dhizuku 任选），以前直接失败只弹一个「失败」
    final allowed = await _ensurePrivilege();
    if (!mounted) return;
    if (!allowed) {
      setState(() => _busy = false);
      return;
    }
    // 必须走 _sizeAt：选了自定义尺寸时 _sizeIndex == _kSizes.length，
    // 直接下标会 RangeError（启动按钮还会永久卡在 _busy 的转圈状态）
    final size = _sizeAt(_sizeIndex);
    final state = await VirtualDisplay.start(width: size.width, height: size.height, dpi: size.dpi);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _state = state;
      _shot = null;
      _shotFailed = false;
      if (state == null) {
        // 启动失败：和 _refresh() 发现「未运行」时保持一致的干净状态
        _autoRefresh = false;
        _autoStarted = false;
        _streaming = false;
      }
    });
    if (state == null) {
      final log = await VirtualDisplay.logTail();
      if (!mounted) return;
      _toast(localizations.fail);
      if (log.trim().isNotEmpty) {
        await showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(localizations.virtualDisplayLog),
            content: SingleChildScrollView(child: SelectableText(log, contextMenuBuilder: ui_cm.contextMenu)),
            actions: [
              TextButton(onPressed: () => Navigator.pop(context), child: Text(localizations.close)),
            ],
          ),
        );
      }
      return;
    }
    unawaited(_capture());
    // 启动成功后接上实时预览：以前只有 _refresh() 会置 _autoStarted/_autoRefresh，
    // 「停止 → 再启动」时开关还留在「开」但既没连流也没起定时器，预览永久静止
    if (!_autoStarted) {
      _autoStarted = true;
      setState(() => _autoRefresh = true);
    }
    if (_autoRefresh) unawaited(_startStream());
    // 上次用过的应用直接拉起，省一次翻列表
    final last = _lastPackage;
    if (last != null && last.isNotEmpty) {
      unawaited(_launchByPackage(last));
    }
  }

  Future<void> _stop() async {
    if (_busy) return;
    setState(() => _busy = true);
    _stopAutoRefresh();
    try {
      // 摘掉本页订阅再关连接（停屏后推流也没了）
      VirtualDisplayStream.instance.detachFrames(_framesId);
      await VirtualDisplayStream.instance.close();
      await VirtualDisplay.stop();
    } catch (e) {
      logger.w('virtual display stop failed', error: e);
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _state = null;
      _shot = null;
      _shotFailed = false;
      // 停屏后自动刷新/推流都不在了：不清掉的话下次启动会显示成「实时预览开着」却没画面
      _autoRefresh = false;
      _autoStarted = false;
      _streaming = false;
    });
  }

  Future<void> _resize() async {
    final state = _state;
    if (state == null || _busy) return;
    final size = _sizeAt(_sizeIndex);
    if (size.width == state.width && size.height == state.height && size.dpi == state.dpi) return;
    setState(() => _busy = true);
    try {
      // resize 现在是「发命令 + 轮询校验新尺寸」：失败时宿主会保留旧尺寸（或直接停机），
      // 旧实现把返回值丢掉，用户只看到点了一下什么都没发生 —— 把原因显式提示出来
      final ok = await VirtualDisplay.resize(size.width, size.height, size.dpi);
      if (!mounted) return;
      if (!ok) {
        final reason = VirtualDisplay.lastCommandError;
        _toast(reason == null || reason.isEmpty ? localizations.fail : '${localizations.fail}: $reason');
      }
      setState(() {
        _shot = null;
        _shotFailed = false;
      });
      await Future.delayed(const Duration(milliseconds: 600));
      // force：resize 已经把宿主换成新尺寸了，这里必须真的重新取一次状态，
      // 否则（上一拍 _refresh 还在飞时）页面继续显示旧宽高、分辨率下拉也对不上
      await _refresh(force: true);
      if (!mounted) return;
      setState(() => _busy = false);
      final last = _launchedPackage ?? _lastPackage;
      if (last != null && last.isNotEmpty) {
        // resize 会销毁屏上的任务，重新拉起刚才那个应用
        unawaited(_launchByPackage(last));
      }
    } catch (e) {
      logger.w('virtual display resize failed', error: e);
    } finally {
      // 异常路径也要放开 _busy，否则「调整分辨率」按钮永久禁用
      if (mounted && _busy) setState(() => _busy = false);
    }
  }

  Future<void> _launchByPackage(String packageName) async {
    final ok = await VirtualDisplay.launch(packageName);
    if (!mounted) return;
    if (ok) {
      setState(() {});
      await Future.delayed(const Duration(milliseconds: 1200));
      unawaited(_capture());
    }
  }

  Future<void> _launch(AppInfo app) async {
    final packageName = app.packageName;
    if (packageName == null || packageName.isEmpty) return;
    final ok = await VirtualDisplay.launch(packageName);
    if (!mounted) return;
    if (ok) {
      setState(() {});
      _lastPackage = packageName;
      unawaited(SharedPreferencesAsync().setString(_kLastAppKey, packageName).catchError((Object _) {}));
      _toast(app.name ?? packageName);
      await Future.delayed(const Duration(milliseconds: 1200));
      unawaited(_capture());
    } else {
      // 宿主现在会回执具体原因（包没有 launcher 入口 / displayId 无效 …）：带上，别只弹「失败」
      final reason = VirtualDisplay.lastCommandError;
      _toast(reason == null || reason.isEmpty ? localizations.fail : '${localizations.fail}: $reason');
    }
  }

  /// 把当前应用拉回主屏，用户就可以正常接管它
  Future<void> _takeover() async {
    final pkg = _launchedPackage ?? _lastPackage;
    if (pkg == null || pkg.isEmpty) {
      _toast(localizations.virtualDisplayNoApp);
      return;
    }
    final ok = await VirtualDisplay.takeover(pkg);
    if (!mounted) return;
    _toast(ok ? localizations.virtualDisplayTakeoverDone : localizations.fail);
    if (ok) {
      await Future.delayed(const Duration(milliseconds: 800));
      unawaited(_refresh());
    }
  }

  void _handleShotTap(TapUpDetails details, Size boxSize) {
    final point = _toDisplayPoint(details.localPosition, boxSize);
    if (point == null) return;
    unawaited(_recordOnSuccess(
        'tap ${point.$1} ${point.$2}', () => VirtualDisplay.tap(point.$1, point.$2)));
    _scheduleCapture(220);
  }

  void _handleShotLongPress(LongPressStartDetails details, Size boxSize) {
    final point = _toDisplayPoint(details.localPosition, boxSize);
    if (point == null) return;
    unawaited(_recordOnSuccess('longpress ${point.$1} ${point.$2}',
        () => VirtualDisplay.longPress(point.$1, point.$2)));
    _scheduleCapture(350);
  }

  void _handleShotDragStart(DragStartDetails details) {
    _dragState.value = (details.localPosition, details.localPosition);
  }

  void _handleShotDragUpdate(DragUpdateDetails details) {
    final cur = _dragState.value;
    if (cur == null) return;
    _dragState.value = (cur.$1, details.localPosition);
  }

  /// 拖动结束：把起点/终点换算成虚拟屏坐标，按滑动距离给时长（短拖≈轻推，长拖≈快滑）
  void _handleShotDragEnd(Size boxSize) {
    final drag = _dragState.value;
    _dragState.value = null;
    final start = drag?.$1;
    final end = drag?.$2;
    if (start == null || end == null) return;
    final a = _toDisplayPoint(start, boxSize, clamp: true);
    final b = _toDisplayPoint(end, boxSize, clamp: true);
    if (a == null || b == null) return;
    if (a.$1 == b.$1 && a.$2 == b.$2) return;
    final state = _state;
    final span = math.max(state?.width ?? 720, state?.height ?? 1280);
    final dx = (b.$1 - a.$1).toDouble();
    final dy = (b.$2 - a.$2).toDouble();
    final dist = math.sqrt(dx * dx + dy * dy);
    var duration = (80 + dist / span * 600).round();
    if (duration < 80) duration = 80;
    if (duration > 800) duration = 800;
    unawaited(_recordOnSuccess(
        'swipe ${a.$1} ${a.$2} ${b.$1} ${b.$2} $duration',
        () => VirtualDisplay.swipe(a.$1, a.$2, b.$1, b.$2, durationMs: duration)));
    _scheduleCapture(duration + 180);
  }

  void _handleShotDragCancel() {
    _dragState.value = null;
  }

  /// 交互后延迟抓一帧：实时预览开着就让定时器来，关着也要让用户马上看到结果
  void _scheduleCapture([int delayMs = 300]) {
    // 正在推流：画面会自动更新，别再起一次 shell 截图（每次交互省一趟 8s 级别的 shell）
    if (_streaming || VirtualDisplayStream.instance.isConnected) return;
    unawaited(Future<void>.delayed(Duration(milliseconds: delayMs), () {
      if (!mounted || _state?.displayId == null) return;
      if (_streaming || VirtualDisplayStream.instance.isConnected) return;
      unawaited(_capture());
    }));
  }

  /// 输入文字对话框：发给虚拟屏当前聚焦的输入框（无障碍 ACTION_SET_TEXT，支持中文）
  Future<void> _typeText() async {
    final controller = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(localizations.virtualDisplayTypeText),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(
            hintText: localizations.virtualDisplayTypeTextHint,
            border: const OutlineInputBorder(),
            isDense: true,
          ),
          onSubmitted: (value) => Navigator.pop(ctx, value),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(localizations.cancel)),
          TextButton(
              onPressed: () => Navigator.pop(ctx, controller.text),
              child: Text(localizations.virtualDisplayTypeTextSend)),
        ],
      ),
    );
    Future.delayed(const Duration(milliseconds: 400), controller.dispose);
    if (text == null || text.isEmpty || !mounted) return;
    final ok = await VirtualDisplay.text(text);
    if (!mounted) return;
    if (!ok) {
      _toast(localizations.fail);
    } else {
      _record('text $text');
    }
    _scheduleCapture(220);
  }

  static bool _hasPrivilege(Map<String, dynamic> info) =>
      info['hasRoot'] == true || info['shizukuGranted'] == true || info['hasDhizuku'] == true;

  /// 启动前权限自检：已具备直接返回 true；否则弹授权面板，用户授权成功后返回 true。
  Future<bool> _ensurePrivilege() async {
    if (!McpScreen.isSupported) return false;
    Map<String, dynamic> info = const {};
    try {
      info = await McpScreen.getDeviceInfo();
    } catch (e) {
      logger.w('virtual display privilege check failed', error: e);
    }
    if (_hasPrivilege(info)) return true;
    if (!mounted) return false;
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _VdAuthDialog(initial: info),
    );
    return ok == true;
  }

  /// 预览是 BoxFit.contain，需要把点按位置换算回虚拟屏像素
  (int, int)? _toDisplayPoint(Offset local, Size boxSize, {bool clamp = false}) {
    final state = _state;
    if (state == null || state.width <= 0 || state.height <= 0) return null;
    final imageAspect = state.width / state.height;
    final boxAspect = boxSize.width / boxSize.height;
    double renderWidth;
    double renderHeight;
    if (boxAspect > imageAspect) {
      renderHeight = boxSize.height;
      renderWidth = renderHeight * imageAspect;
    } else {
      renderWidth = boxSize.width;
      renderHeight = renderWidth / imageAspect;
    }
    final offsetX = (boxSize.width - renderWidth) / 2;
    final offsetY = (boxSize.height - renderHeight) / 2;
    final x = ((local.dx - offsetX) / renderWidth * state.width).round();
    final y = ((local.dy - offsetY) / renderHeight * state.height).round();
    if (clamp) {
      // 拖动时手指可能滑出画面：掐到屏内，而不是整段手势丢弃
      final cx = x < 0 ? 0 : (x >= state.width ? state.width - 1 : x);
      final cy = y < 0 ? 0 : (y >= state.height ? state.height - 1 : y);
      return (cx, cy);
    }
    if (x < 0 || y < 0 || x >= state.width || y >= state.height) return null;
    return (x, y);
  }

  void _toast(String message) {
    if (!mounted) return;
    FlutterToastr.show(message, context, duration: 2);
  }

  // ==================== 自动化 ====================

  /// 自动化面板：写一行一步的脚本、保存、运行，逐步看结果。
  ///
  /// 虚拟屏不需要用户一直盯着看 —— 脚本跑在后台，手机前台照常用。
  Future<void> _showAutomationSheet({String? initialScript}) async {
    final textController = TextEditingController(text: initialScript ?? await _loadLastScript());
    final results = <VdStepResult>[];
    var captured = <Map<String, dynamic>>[];
    var running = false;
    var savedScripts = await _loadSavedScripts();

    if (!mounted) {
      textController.dispose();
      return;
    }
    _stopAutoRefresh();

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, setSheet) {
          Future<void> run() async {
            final parsed = VdScript.parse(textController.text);
            if (!parsed.ok) {
              _toast(parsed.error ?? localizations.fail);
              return;
            }
            setSheet(() {
              running = true;
              results.clear();
              captured = [];
            });
            unawaited(_saveLastScript(textController.text));
            final result = await VdScriptRunner.run(
              parsed.steps,
              onStep: (step) {
                if (!sheetContext.mounted) return;
                setSheet(() => results.add(step));
              },
            );
            if (!sheetContext.mounted) return;
            setSheet(() {
              running = false;
              captured = result.captured;
            });
            if (result.ok) {
              _toast(localizations.virtualDisplayScriptDone(results.length));
            } else {
              _toast(result.error ?? localizations.fail);
            }
            // 脚本可能改了投屏的 App / resize / 停屏，回来同步页面状态（必须真的刷一次）
            unawaited(_refresh(force: true));
          }

          Future<void> save() async {
            final name = await _askScriptName();
            if (name == null || name.trim().isEmpty) return;
            final next = {...savedScripts, name.trim(): textController.text};
            await _saveSavedScripts(next);
            if (!sheetContext.mounted) return;
            setSheet(() => savedScripts = next);
            _toast(localizations.virtualDisplayScriptSaved);
          }

          final maxHeight = MediaQuery.sizeOf(sheetContext).height * 0.85;
          return ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxHeight),
            child: Padding(
              padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(sheetContext).bottom),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 16),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                  Row(children: [
                    const Icon(Icons.bolt, size: 20),
                    const SizedBox(width: 6),
                    Text(localizations.virtualDisplayAutomation,
                        style: Theme.of(sheetContext).textTheme.titleMedium),
                    const Spacer(),
                    TextButton(
                      onPressed: running
                          ? null
                          : () {
                              setSheet(() => textController.text = VdScriptStore.sampleBody);
                            },
                      child: Text(localizations.virtualDisplayScriptSample),
                    ),
                  ]),
                  Text(localizations.virtualDisplayScriptHint,
                      style: Theme.of(sheetContext).textTheme.bodySmall),
                  const SizedBox(height: 8),
                  TextField(
                    controller: textController,
                    minLines: 6,
                    maxLines: 12,
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(children: [
                    FilledButton.icon(
                      onPressed: running ? null : () => unawaited(run()),
                      icon: running
                          ? const SizedBox(
                              width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.play_arrow, size: 18),
                      label: Text(localizations.virtualDisplayScriptRun),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      onPressed: running ? null : () => unawaited(save()),
                      icon: const Icon(Icons.save_outlined, size: 17),
                      label: Text(localizations.save),
                    ),
                  ]),
                  if (savedScripts.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Text(localizations.virtualDisplayScriptSavedList,
                        style: Theme.of(sheetContext).textTheme.titleSmall),
                    const SizedBox(height: 4),
                    Wrap(spacing: 6, runSpacing: 4, children: [
                      for (final entry in savedScripts.entries)
                        InputChip(
                          label: Text(entry.key),
                          onPressed: running
                              ? null
                              : () => setSheet(() => textController.text = entry.value),
                          onDeleted: () async {
                            final next = {...savedScripts}..remove(entry.key);
                            await _saveSavedScripts(next);
                            if (!sheetContext.mounted) return;
                            setSheet(() => savedScripts = next);
                          },
                        ),
                    ]),
                  ],
                  if (results.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Text(localizations.virtualDisplayScriptResult,
                        style: Theme.of(sheetContext).textTheme.titleSmall),
                    const SizedBox(height: 4),
                    for (final r in results)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Icon(r.ok ? Icons.check_circle : Icons.error,
                              size: 15, color: r.ok ? Colors.green : Colors.red),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              '${r.op}${r.arg.isEmpty ? '' : ' ${r.arg}'}'
                              '${r.message == null || r.message!.isEmpty ? '' : ' · ${r.message}'}',
                              style: const TextStyle(fontSize: 11.5),
                            ),
                          ),
                          Text('${r.elapsedMs}ms',
                              style: TextStyle(fontSize: 10.5, color: Theme.of(sheetContext).hintColor)),
                        ]),
                      ),
                  ],
                  // 脚本期间虚拟屏里发出来的请求：点完按钮到底发没发包，这里一眼能看到
                  if (captured.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Text(localizations.virtualDisplayScriptCaptured(captured.length),
                        style: Theme.of(sheetContext).textTheme.titleSmall),
                    const SizedBox(height: 4),
                    for (final item in captured.take(8))
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Text(
                          '${item['method'] ?? ''} ${item['url'] ?? ''}'
                          '${item['status'] == null ? '' : ' · ${item['status']}'}',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 11),
                        ),
                      ),
                  ],
                ]),
              ),
            ),
          );
        },
      ),
    );

    // 关闭动画期间 builder 还会重建，延后释放
    Future.delayed(const Duration(milliseconds: 400), textController.dispose);
    // 进面板时把定时截图停了（见上面的 _stopAutoRefresh）：用户直接关掉没跑脚本时
    // 之前不会恢复，预览就永久冻在最后一帧。这里按当前开关重新拉起实时流/定时截图。
    if (mounted && _autoRefresh && _state != null) {
      unawaited(_startStream());
    }
  }

  Future<String> _loadLastScript() async {
    try {
      final saved = await SharedPreferencesAsync().getString('virtual_display_last_script_v1');
      if (saved != null && saved.trim().isNotEmpty) return saved;
    } catch (_) {}
    return VdScriptStore.sampleBody;
  }

  Future<void> _saveLastScript(String body) async {
    try {
      await SharedPreferencesAsync().setString('virtual_display_last_script_v1', body);
    } catch (_) {}
  }

  Future<Map<String, String>> _loadSavedScripts() async {
    try {
      final raw = await SharedPreferencesAsync().getString(VdScriptStore.key);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          return decoded.map((k, v) => MapEntry(k.toString(), v.toString()));
        }
      }
    } catch (e) {
      logger.w('load vd scripts failed', error: e);
    }
    return const {};
  }

  Future<void> _saveSavedScripts(Map<String, String> scripts) async {
    try {
      await SharedPreferencesAsync().setString(VdScriptStore.key, jsonEncode(scripts));
    } catch (e) {
      logger.w('save vd scripts failed', error: e);
    }
  }

  Future<String?> _askScriptName() async {
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(localizations.virtualDisplayScriptSaveAs),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(border: OutlineInputBorder(), isDense: true),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: Text(localizations.cancel)),
          TextButton(
              onPressed: () => Navigator.pop(context, controller.text), child: Text(localizations.save)),
        ],
      ),
    );
    Future.delayed(const Duration(milliseconds: 400), controller.dispose);
    return name;
  }

  @override
  Widget build(BuildContext context) {
    final state = _state;
    return Scaffold(
      appBar: AppBar(
        title: Text(localizations.virtualDisplay),
        actions: [
          IconButton(
            tooltip: localizations.virtualDisplayAutomation,
            onPressed: () => unawaited(_showAutomationSheet()),
            icon: const Icon(Icons.bolt),
          ),
          IconButton(
            tooltip: localizations.refresh,
            onPressed: _loading ? null : _refresh,
            icon: _loading
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        children: [
          if (!VirtualDisplay.isSupported)
            _hintCard(localizations.virtualDisplayNeedPrivilege)
          else if (!VirtualDisplay.isEnabled)
            _disabledCard()
          else ...[
            if (state == null) _startCard() else _runningCard(state),
            const SizedBox(height: 12),
            if (state != null) ...[
              _previewCard(state),
              const SizedBox(height: 12),
            ],
            Text(localizations.virtualDisplayLaunchHint, style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 6),
            TextField(
              decoration: InputDecoration(
                isDense: true,
                prefixIcon: const Icon(Icons.search, size: 20),
                hintText: localizations.search,
                border: const OutlineInputBorder(),
              ),
              onChanged: (value) => setState(() {
                _query = value;
                _applyFilter();
              }),
            ),
            const SizedBox(height: 6),
            for (final app in (_filtered.length > _appVisible
                ? _filtered.sublist(0, _appVisible)
                : _filtered))
              ListTile(
                dense: true,
                enabled: state != null,
                leading: app.icon == null
                    ? const SizedBox(width: 32, height: 32, child: Icon(Icons.android, size: 24))
                    : Image.memory(app.icon!,
                        width: 32, height: 32, gaplessPlayback: true, cacheWidth: 64),
                title: Text(app.name ?? '', maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(app.packageName ?? '',
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11)),
                trailing: _launchedPackage == app.packageName
                    ? Icon(Icons.play_circle_fill, color: Theme.of(context).colorScheme.primary)
                    : (_lastPackage == app.packageName && state != null
                        ? const Icon(Icons.history, size: 18)
                        : const Icon(Icons.open_in_new, size: 18)),
                onTap: state == null ? null : () => _launch(app),
              ),
            if (_filtered.length > _appVisible)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: TextButton(
                  onPressed: () => setState(() => _appVisible += _appPageSize * 2),
                  child: Text('${localizations.more} (${_filtered.length - _appVisible})'),
                ),
              ),
            if (_filtered.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 24),
                child: Column(children: [
                  Text(localizations.virtualDisplayNoApp),
                  // 列表为空有两种原因：搜索没命中 / 首次枚举失败。没有关键词时给个重试入口。
                  if (_query.trim().isEmpty)
                    TextButton(onPressed: _loadApps, child: Text(localizations.refresh)),
                ]),
              ),
            const SizedBox(height: 24),
          ],
        ],
      ),
    );
  }

  Widget _hintCard(String text) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(children: [
          const Icon(Icons.info_outline),
          const SizedBox(width: 10),
          Expanded(child: Text(text)),
        ]),
      ),
    );
  }

  /// 总开关关着时的提示卡：页面里直接给个启用按钮，不用退回设置页找开关
  Widget _disabledCard() {
    final theme = Theme.of(context);
    return Card(
      margin: const EdgeInsets.only(top: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(Icons.power_settings_new, size: 20, color: theme.colorScheme.primary),
            const SizedBox(width: 8),
            Text(localizations.virtualDisplayDisabled, style: theme.textTheme.titleMedium),
          ]),
          const SizedBox(height: 8),
          Text(localizations.virtualDisplayDisabledHint, style: theme.textTheme.bodySmall),
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.icon(
              onPressed: () {
                final cfg = Configuration.loaded;
                if (cfg != null) {
                  cfg.virtualDisplayEnabled = true;
                  unawaited(cfg.flushConfig());
                }
                setState(() {});
                unawaited(_refresh());
              },
              icon: const Icon(Icons.check, size: 18),
              label: Text(localizations.virtualDisplayEnable),
            ),
          ),
        ]),
      ),
    );
  }

  Widget _startCard() {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            const Icon(Icons.smartphone, size: 20),
            const SizedBox(width: 8),
            Text(localizations.virtualDisplayNotRunning, style: theme.textTheme.titleMedium),
          ]),
          const SizedBox(height: 8),
          Text(localizations.virtualDisplayDesc, style: theme.textTheme.bodySmall),
          const SizedBox(height: 12),
          Row(children: [
            // Flexible + ellipsis：窄屏 / 大字体 / 横屏下「分辨率」标签缩短，而不是把 Dropdown 和按钮挤出 Overflow
            Flexible(
              child: Text(localizations.virtualDisplayResolution,
                  style: theme.textTheme.bodySmall, maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
            const SizedBox(width: 10),
            DropdownButton<int>(
              value: _sizeIndex,
              isDense: true,
              items: [
                for (var i = 0; i < _kSizes.length; i++)
                  DropdownMenuItem(value: i, child: Text(_kSizes[i].label)),
                // 自定义尺寸那一项：_sizeIndex == _kSizes.length 时（停掉自定义尺寸的虚拟屏后
                // 回到这个卡片）没有它 value 就找不到对应 item，DropdownButton 断言失败
                DropdownMenuItem(value: _kSizes.length, child: Text('$_customW × $_customH')),
              ],
              onChanged: (value) {
                if (value != null) setState(() => _sizeIndex = value);
              },
            ),
            const Spacer(),
            FilledButton.icon(
              onPressed: _busy ? null : _start,
              icon: _busy
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.play_arrow, size: 18),
              label: Text(localizations.virtualDisplayStart),
            ),
          ]),
        ]),
      ),
    );
  }

  /// 虚拟屏里那个 App 抓到的请求列表（只看 virtualDisplay 标记的）：虚拟屏 × 抓包融合入口
  Future<void> _showFlowsSheet() async {
    var items = VdScriptRunner.captureSince(0, limit: 200);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => StatefulBuilder(builder: (sheetContext, setSheet) {
        final theme = Theme.of(sheetContext);
        return ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.7),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 6, 4),
              child: Row(children: [
                const Icon(Icons.compare_arrows, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(localizations.virtualDisplayFlows(items.length),
                      style: theme.textTheme.titleSmall, overflow: TextOverflow.ellipsis),
                ),
                IconButton(
                  tooltip: localizations.refresh,
                  icon: const Icon(Icons.refresh, size: 20),
                  onPressed: () => setSheet(() => items = VdScriptRunner.captureSince(0, limit: 200)),
                ),
              ]),
            ),
            if (items.isEmpty)
              Padding(padding: const EdgeInsets.all(24), child: Text(localizations.virtualDisplayNoFlows))
            else
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: items.length,
                  itemBuilder: (context, index) {
                    final item = items[index];
                    final status = item['status'];
                    final cost = item['costMs'];
                    final codeOk = status is int && status < 400;
                    return ListTile(
                      dense: true,
                      visualDensity: VisualDensity.compact,
                      leading: SizedBox(
                        width: 44,
                        child: Text('${item['method'] ?? ''}',
                            style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
                      ),
                      title: Text('${item['url'] ?? ''}',
                          maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12)),
                      trailing: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          Text(status == null ? '...' : '$status',
                              style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.bold,
                                  color: status is! int
                                      ? theme.colorScheme.outline
                                      : (codeOk ? Colors.green : Colors.orange))),
                          if (cost is int)
                            Text(cost >= 1000 ? '${(cost / 1000).toStringAsFixed(1)}s' : '${cost}ms',
                                style: TextStyle(fontSize: 10, color: theme.colorScheme.outline)),
                        ],
                      ),
                    );
                  },
                ),
              ),
          ]),
        );
      }),
    );
  }

  Widget _runningCard(VirtualDisplayState state) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(children: [
          Row(children: [
            Icon(Icons.smartphone, size: 20, color: theme.colorScheme.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(localizations.virtualDisplayRunning, style: theme.textTheme.titleMedium),
                const SizedBox(height: 2),
                Text(
                  'Display #${state.displayId ?? '?'} · ${state.width}×${state.height}@${state.dpi}'
                  '${VirtualDisplay.requestCount > 0 ? ' · ${localizations.virtualDisplayFlows(VirtualDisplay.requestCount)}' : ''}',
                  style: theme.textTheme.bodySmall,
                ),
              ]),
            ),
            OutlinedButton.icon(
              onPressed: _busy ? null : _stop,
              icon: const Icon(Icons.stop, size: 18),
              label: Text(localizations.virtualDisplayStop),
            ),
          ]),
          if (state.locked)
            Container(
              margin: const EdgeInsets.only(top: 10),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: theme.colorScheme.errorContainer.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(children: [
                Icon(Icons.lock_outline, size: 16, color: theme.colorScheme.error),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(localizations.virtualDisplayLocked,
                      style: TextStyle(fontSize: 12, color: theme.colorScheme.onErrorContainer)),
                ),
                TextButton(
                  onPressed: _busy ? null : () => unawaited(_unlockScreen()),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  child: Text(localizations.virtualDisplayUnlock),
                ),
              ]),
            ),
          if (VirtualDisplay.requestCount > 0)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: () => unawaited(_showFlowsSheet()),
                icon: const Icon(Icons.list_alt, size: 16),
                label: Text(localizations.virtualDisplayViewFlows),
              ),
            ),
        ]),
      ),
    );
  }

  Widget _previewAction(IconData icon, String tooltip, VoidCallback onTap, {Color? color}) {
    return IconButton(
      tooltip: tooltip,
      visualDensity: VisualDensity.compact,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(minWidth: 40, minHeight: 38),
      onPressed: onTap,
      icon: Icon(icon, size: 19, color: color),
    );
  }

  Future<void> _sendAndCapture(Future<void> Function() action) async {
    await action();
    _scheduleCapture(260);
  }

  Future<void> _pickFps() async {
    const options = <int>[0, 30, 60, 90, 120, 144];
    final chosen = await showModalBottomSheet<int>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            dense: true,
            title: Text(localizations.virtualDisplayFps,
                style: const TextStyle(fontWeight: FontWeight.w600)),
          ),
          for (final f in options)
            ListTile(
              dense: true,
              title: Text(f == 0
                  ? '${localizations.virtualDisplayFpsAuto} (${_refreshRate.round()} fps)'
                  : '$f fps'),
              trailing: f == _streamFps ? const Icon(Icons.check, size: 18) : null,
              onTap: () => Navigator.pop(ctx, f),
            ),
        ]),
      ),
    );
    if (chosen == null || !mounted) return;
    setState(() => _streamFps = chosen);
    unawaited(SharedPreferencesAsync().setInt(_kFpsKey, chosen).catchError((Object _) {}));
    if (_streaming || _autoRefresh) {
      // 重新登记（而不是直接 requestFrames）：还有别的消费者时按聚合结果下发
      VirtualDisplayStream.instance
          .attachFrames(_framesId, maxWidth: _streamTargetWidth(), fps: _effectiveFps());
    }
  }

  /// 宿主换了实例：用最新 state 的端口/令牌重新下发悬浮窗参数（服务内部会断开重连）。
  Future<void> _restartOverlayFor(VirtualDisplayState state) async {
    if (state.port <= 0) return;
    try {
      final aspect = state.width > 0 && state.height > 0 ? state.width / state.height : 0.5625;
      final wDp = _customPreview ? _previewW : 180.0;
      final hDp = _customPreview ? _previewH : (wDp / aspect).clamp(160.0, 520.0);
      final dpr = MediaQuery.devicePixelRatioOf(context);
      final r = await McpScreen.startVdOverlay(
        port: state.port,
        fps: _effectiveFps(),
        widthDp: wDp.round().clamp(120, 400),
        heightDp: hDp.round().clamp(140, 700),
        maxWidth: (wDp * dpr).round().clamp(160, 1080),
        virtualW: state.width,
        virtualH: state.height,
        token: state.token,
      );
      if (!mounted) return;
      if (r['success'] == true) {
        _overlayPort = state.port;
        _overlayToken = state.token;
      }
    } catch (_) {
    }
  }

  /// 跨应用悬浮窗（原生 TYPE_APPLICATION_OVERLAY 窗口）：离开 App 也能看/操作虚拟屏。
  Future<void> _toggleSystemOverlay(VirtualDisplayState state) async {
    if (!McpScreen.isSupported) return;
    try {
      if (await McpScreen.isVdOverlayRunning()) {
        await McpScreen.stopVdOverlay();
        if (mounted) setState(() => _overlayRunning = false);
        return;
      }
      if (!await McpScreen.canDrawOverlays()) {
        await McpScreen.openOverlaySettings();
        if (mounted) _toast(localizations.virtualDisplayOverlayHint);
        return;
      }
      if (state.port <= 0) {
        if (mounted) _toast(localizations.fail);
        return;
      }
      final aspect = state.width > 0 && state.height > 0 ? state.width / state.height : 0.5625;
      final wDp = _customPreview ? _previewW : 180.0;
      final hDp = _customPreview ? _previewH : (wDp / aspect).clamp(160.0, 520.0);
      final dpr = MediaQuery.devicePixelRatioOf(context);
      final r = await McpScreen.startVdOverlay(
        port: state.port,
        fps: _effectiveFps(),
        widthDp: wDp.round().clamp(120, 400),
        heightDp: hDp.round().clamp(140, 700),
        maxWidth: (wDp * dpr).round().clamp(160, 1080),
        virtualW: state.width,
        virtualH: state.height,
        token: state.token,
      );
      if (!mounted) return;
      if (r['success'] == true) {
        setState(() {
          _overlayRunning = true;
          _overlayPort = state.port;
          _overlayToken = state.token;
        });
      } else if (r['needOverlayPermission'] == true) {
        await McpScreen.openOverlaySettings();
        if (mounted) _toast(localizations.virtualDisplayOverlayHint);
      } else {
        _toast('${localizations.fail}: ${r['error'] ?? ''}');
      }
    } catch (e) {
      logger.w('vd overlay toggle failed', error: e);
      if (mounted) _toast(localizations.fail);
    }
  }

  Widget _previewCard(VirtualDisplayState state) {
    final theme = Theme.of(context);
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 10, 0),
          child: Row(children: [
            Expanded(
                child: Text(localizations.virtualDisplayTapHint,
                    style: const TextStyle(fontSize: 11), overflow: TextOverflow.ellipsis)),
            if (_recording)
              GestureDetector(
                onTap: _toggleRecording,
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.fiber_manual_record, size: 10, color: Colors.red),
                  const SizedBox(width: 4),
                  Text(localizations.virtualDisplayRecording(_recorded.length),
                      style: const TextStyle(
                          fontSize: 11, color: Colors.red, fontWeight: FontWeight.bold)),
                ]),
              ),
            if (_autoRefresh)
              ValueListenableBuilder<int>(
                valueListenable: VirtualDisplayStream.instance.fps,
                builder: (_, liveFps, __) {
                  if (!_streaming) {
                    // 自动刷新开着但推流没连上 = 在走兜底定时截图：这里挂「LIVE」是骗人的
                    return Tooltip(
                      message: localizations.virtualDisplayRefreshShot,
                      child: Icon(Icons.photo_camera_outlined,
                          size: 12, color: theme.colorScheme.outline),
                    );
                  }
                  return Text(_streaming && liveFps > 0 ? 'LIVE $liveFps' : 'LIVE',
                      style: TextStyle(
                          fontSize: 10,
                          color: theme.colorScheme.primary,
                          fontWeight: FontWeight.bold));
                },
              ),
          ]),
        ),
        // 快捷操作：横向可滚，窄屏不挤（以前一行 5 个图标 + 提示文字，再加按钮就溢出）
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Row(children: [
            _previewAction(Icons.arrow_back, localizations.virtualDisplayBack,
                () => unawaited(_sendAndCapture(
                    () => _recordOnSuccess('back', () => VirtualDisplay.back())))),
            _previewAction(Icons.home_outlined, localizations.virtualDisplayHome,
                () => unawaited(_sendAndCapture(
                    () => _recordOnSuccess('home', () => VirtualDisplay.home())))),
            _previewAction(Icons.apps_outlined, localizations.virtualDisplayRecents,
                () => unawaited(_sendAndCapture(
                    () => _recordOnSuccess('recents', () => VirtualDisplay.recents())))),
            _previewAction(Icons.keyboard_alt_outlined, localizations.virtualDisplayTypeText,
                () => unawaited(_typeText())),
            _previewAction(Icons.open_in_full, localizations.virtualDisplayTakeover,
                _busy ? () {} : () => unawaited(_takeover())),
            _previewAction(
              _autoRefresh ? Icons.pause_circle_outline : Icons.play_circle_outline,
              _autoRefresh ? localizations.virtualDisplayAutoOn : localizations.virtualDisplayAutoOff,
              () {
                setState(() => _autoRefresh = !_autoRefresh);
                if (_autoRefresh) {
                  unawaited(_startStream());
                } else {
                  _stopAutoRefresh();
                  // 只摘掉本页这份订阅：悬浮小窗还在看画面就不许停推
                  VirtualDisplayStream.instance.detachFrames(_framesId);
                  setState(() => _streaming = false);
                }
              },
            ),
            _previewAction(Icons.speed, localizations.virtualDisplayFps,
                () => unawaited(_pickFps())),
            _previewAction(Icons.aspect_ratio, localizations.virtualDisplayViewSize,
                () => unawaited(_showViewSettings())),
            _previewAction(Icons.picture_in_picture_alt, localizations.virtualDisplayFloatWindow,
                () => unawaited(VdFloatWindow.show(context, state: state))),
            _previewAction(
              _overlayRunning ? Icons.stop_screen_share_outlined : Icons.open_in_browser,
              localizations.virtualDisplayOverlay,
              () => unawaited(_toggleSystemOverlay(state)),
              color: _overlayRunning ? theme.colorScheme.error : null,
            ),
            _previewAction(Icons.photo_camera_outlined, localizations.virtualDisplayRefreshShot,
                () => unawaited(_capture())),
            _previewAction(
              Icons.fiber_manual_record,
              _recording
                  ? localizations.virtualDisplayRecording(_recorded.length)
                  : localizations.virtualDisplayRecord,
              _toggleRecording,
              color: _recording ? Colors.red : null,
            ),
          ]),
        ),
        LayoutBuilder(builder: (context, outer) {
          // 自适应宽度 = 撑满卡片；自定义 = 精确 dp 宽高（不只按比例，可摆成任意矩形）
          final aspect = state.width > 0 && state.height > 0 ? state.width / state.height : 0.5625;
          var boxW = outer.maxWidth;
          var boxH = boxW / aspect;
          if (_customPreview) {
            // clamp(下界, 上界) 要求下界 <= 上界：窄屏 / 分屏 / 折叠屏半屏时
            // outer.maxWidth 可能小于 120，直接 clamp(120.0, maxWidth) 会抛
            // ArgumentError，整张预览卡片构建失败（红屏），而不是「预览小一点」。
            final limitW = outer.maxWidth < 120.0 ? 120.0 : outer.maxWidth;
            boxW = _previewW.clamp(120.0, limitW);
            boxH = _previewH.clamp(120.0, 1200.0);
          }
          return Center(
            child: SizedBox(
              width: boxW,
              height: boxH,
              child: LayoutBuilder(builder: (context, constraints) {
                // cacheWidth 按实际显示宽度解码：实时流每帧新 PNG，若按原尺寸解码，
                // imageCache 会攒下几十 MB 位图；缩到屏幕宽度后单张只有几百 KB。
                final dpr = MediaQuery.devicePixelRatioOf(context);
                final cacheWidth = (constraints.maxWidth * dpr).round();
                final box = constraints.biggest;
                return GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapUp: (details) => _handleShotTap(details, box),
                  onLongPressStart: (details) => _handleShotLongPress(details, box),
                  // 用纵向/横向 drag 而不是 pan：预览在 ListView 里，父级纵向滚动的 slop(18)
                  // 比 pan 的 slop(36) 小，用 pan 时纵向拖动会被列表抢走变成翻页而不是滑虚拟屏；
                  // 方向 drag 与父级同 slop，子级先入 arena 能赢得手势。
                  onVerticalDragStart: _handleShotDragStart,
                  onVerticalDragUpdate: _handleShotDragUpdate,
                  onVerticalDragEnd: (_) => _handleShotDragEnd(box),
                  onVerticalDragCancel: _handleShotDragCancel,
                  onHorizontalDragStart: _handleShotDragStart,
                  onHorizontalDragUpdate: _handleShotDragUpdate,
                  onHorizontalDragEnd: (_) => _handleShotDragEnd(box),
                  onHorizontalDragCancel: _handleShotDragCancel,
                  child: ValueListenableBuilder<Uint8List?>(
                    valueListenable: VirtualDisplayStream.instance.frame,
                    builder: (context, liveFrame, _) {
                      // 正在推流且已有帧：画实时帧（只重建这块图片，不整页 setState）；
                      // 否则用最近一次静态截图兜底。
                      final Uint8List? displayed = (_streaming && liveFrame != null) ? liveFrame : _shot;
                      if (displayed == null) {
                        if (_shotFailed && !_streaming) {
                          return Center(
                            child: Column(mainAxisSize: MainAxisSize.min, children: [
                              Text(localizations.virtualDisplayShotFailed,
                                  textAlign: TextAlign.center, style: const TextStyle(fontSize: 12)),
                              TextButton(
                                  onPressed: () => unawaited(_capture()),
                                  child: Text(localizations.refresh)),
                            ]),
                          );
                        }
                        return const Center(
                          child: SizedBox(
                              width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)),
                        );
                      }
                      return Stack(fit: StackFit.expand, children: [
                        VdFrameView(
                          bytes: displayed,
                          decodeWidth: cacheWidth > 0 ? cacheWidth : null,
                          fit: BoxFit.contain,
                        ),
                        // 拖动反馈：手指按住的位置画个圈 + 起点到当前点的连线，松手才真正发 swipe。
                        // 只让这一层跟着 ValueNotifier 重绘，不重建整页。
                        ValueListenableBuilder<(Offset, Offset)?>(
                          valueListenable: _dragState,
                          builder: (_, drag, __) {
                            if (drag == null) return const SizedBox.shrink();
                            return IgnorePointer(
                              child: CustomPaint(
                                painter: _DragFeedbackPainter(
                                  start: drag.$1,
                                  current: drag.$2,
                                  color: theme.colorScheme.primary,
                                ),
                              ),
                            );
                          },
                        ),
                      ]);
                    },
                  ),
                );
              }),
            ),
          );
        }),
        // 运行中也能切分辨率（重建屏 + 重新拉起当前应用）
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 4, 6),
          child: Row(children: [
            // Flexible + ellipsis：窄屏 / 大字体 / 横屏下「分辨率」标签缩短，而不是把 Dropdown 和按钮挤出 Overflow
            Flexible(
              child: Text(localizations.virtualDisplayResolution,
                  style: theme.textTheme.bodySmall, maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
            const SizedBox(width: 8),
            DropdownButton<int>(
              value: _sizeIndex,
              isDense: true,
              items: [
                for (var i = 0; i < _kSizes.length; i++)
                  DropdownMenuItem(value: i, child: Text(_kSizes[i].label)),
                DropdownMenuItem(value: _kSizes.length, child: Text('$_customW × $_customH')),
              ],
              onChanged: (value) {
                if (value != null) setState(() => _sizeIndex = value);
              },
            ),
            IconButton(
              tooltip: localizations.virtualDisplayCustomSize,
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
              icon: const Icon(Icons.tune, size: 18),
              onPressed: _editCustomSize,
            ),
            const Spacer(),
            if (_sizeAt(_sizeIndex).width != state.width ||
                _sizeAt(_sizeIndex).height != state.height ||
                _sizeAt(_sizeIndex).dpi != state.dpi)
              TextButton(
                onPressed: _busy ? null : _resize,
                child: Text(localizations.virtualDisplayResize),
              ),
          ]),
        ),
      ]),
    );
  }
}

/// 拖动时的触点反馈（起点虚线圈 + 当前点实心圈 + 连线）
class _DragFeedbackPainter extends CustomPainter {
  final Offset start;
  final Offset current;
  final Color color;

  const _DragFeedbackPainter({required this.start, required this.current, required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final line = Paint()
      ..color = color.withValues(alpha: 0.55)
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(start, current, line);
    final ring = Paint()
      ..color = color.withValues(alpha: 0.7)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    canvas.drawCircle(start, 12, ring);
    final dot = Paint()..color = color.withValues(alpha: 0.8);
    canvas.drawCircle(current, 9, dot);
    canvas.drawCircle(current, 15, ring);
  }

  @override
  bool shouldRepaint(_DragFeedbackPainter old) =>
      old.start != start || old.current != current || old.color != color;
}

/// 虚拟屏授权面板：Shizuku / Root / Dhizuku 任选其一授权，授权成功即 pop(true) 继续启动。
/// 无障碍服务是可选增强（按文字点按、输入中文），单独列一行。
class _VdAuthDialog extends StatefulWidget {
  final Map<String, dynamic> initial;

  const _VdAuthDialog({required this.initial});

  @override
  State<_VdAuthDialog> createState() => _VdAuthDialogState();
}

class _VdAuthDialogState extends State<_VdAuthDialog> {
  late Map<String, dynamic> _info = widget.initial;
  bool _busy = false;

  bool get _root => _info['hasRoot'] == true;
  bool get _shizukuInstalled => _info['shizukuInstalled'] == true;
  bool get _shizukuRunning => _info['hasShizuku'] == true;
  bool get _shizukuGranted => _info['shizukuGranted'] == true;
  bool get _dhizukuInstalled => _info['dhizukuInstalled'] == true;
  bool get _dhizukuRunning => _info['hasDhizuku'] == true;
  bool get _accessibility => _info['accessibilityEnabled'] == true;
  bool get _ready => _root || _shizukuGranted || _dhizukuRunning;

  Future<void> _refresh() async {
    try {
      final info = await McpScreen.getDeviceInfo();
      if (mounted) setState(() => _info = info);
    } catch (_) {}
  }

  Future<void> _grant(Future<bool> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    var ok = false;
    try {
      ok = await action();
    } catch (_) {}
    if (!mounted) return;
    setState(() => _busy = false);
    await _refresh();
    if (!mounted) return;
    if (ok || _ready) Navigator.pop(context, true);
  }

  Future<void> _run(Future<bool> Function() action) async {
    try {
      await action();
    } catch (_) {}
    await _refresh();
  }

  Widget _row({
    required IconData icon,
    required String title,
    required String status,
    required bool ok,
    Widget? action,
  }) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(children: [
        Icon(icon, size: 20, color: ok ? Colors.green : theme.colorScheme.outline),
        const SizedBox(width: 10),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: theme.textTheme.bodyMedium),
            Text(status,
                style: theme.textTheme.bodySmall?.copyWith(color: ok ? Colors.green : Colors.orange)),
          ]),
        ),
        if (action != null) action,
      ]),
    );
  }

  Widget _button(String label, VoidCallback? onTap) =>
      TextButton(onPressed: _busy ? null : onTap, child: Text(label));

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    final okText = loc.virtualDisplayAuthStatusOk;
    final grant = loc.virtualDisplayAuthGrant;
    return AlertDialog(
      title: Text(loc.virtualDisplayAuthTitle),
      content: SizedBox(
        width: 340,
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(loc.virtualDisplayAuthDesc, style: const TextStyle(fontSize: 12.5)),
            const SizedBox(height: 10),
            // Shizuku
            _row(
              icon: Icons.verified_user_outlined,
              title: 'Shizuku',
              status: _shizukuGranted
                  ? okText
                  : (!_shizukuInstalled
                      ? loc.virtualDisplayAuthNotInstalled
                      : (!_shizukuRunning ? loc.virtualDisplayAuthShizukuNotRunning : loc.virtualDisplayAuthNotGranted)),
              ok: _shizukuGranted,
              action: _shizukuGranted
                  ? null
                  : (_shizukuInstalled
                      ? _button(_shizukuRunning ? grant : loc.virtualDisplayAuthOpenApp,
                          () => unawaited(_grant(McpScreen.requestShizukuAuthorization)))
                      : null),
            ),
            if (_shizukuInstalled && _shizukuRunning && !_shizukuGranted)
              Align(
                alignment: Alignment.centerRight,
                child: _button(loc.virtualDisplayAuthOpenApp,
                    () => unawaited(_run(McpScreen.openShizukuSettings))),
              ),
            // Root
            _row(
              icon: Icons.admin_panel_settings_outlined,
              title: 'Root',
              status: _root ? okText : loc.virtualDisplayAuthNotGranted,
              ok: _root,
              action: _root ? null : _button(grant, () => unawaited(_grant(McpScreen.requestRootAuthorization))),
            ),
            // Dhizuku
            if (_dhizukuInstalled)
              _row(
                icon: Icons.manage_accounts_outlined,
                title: 'Dhizuku',
                status: _dhizukuRunning ? okText : loc.virtualDisplayAuthNotGranted,
                ok: _dhizukuRunning,
                action: _dhizukuRunning
                    ? null
                    : _button(grant, () => unawaited(_grant(McpScreen.requestDhizukuAuthorization))),
              ),
            const Divider(),
            // 无障碍（可选）
            _row(
              icon: Icons.accessibility_new,
              title: loc.virtualDisplayAuthAccessibility,
              status: _accessibility ? okText : loc.virtualDisplayAuthNotGranted,
              ok: _accessibility,
              action: _accessibility
                  ? null
                  : _button(loc.virtualDisplayAuthOpenApp, () => unawaited(_run(McpScreen.openAccessibilitySettings))),
            ),
          ]),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => unawaited(_refresh()),
          child: Text(loc.virtualDisplayAuthRecheck),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, _ready),
          child: Text(_ready ? loc.confirm : loc.close),
        ),
      ],
    );
  }
}
