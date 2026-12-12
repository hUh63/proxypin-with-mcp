import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/native/installed_apps.dart';
import 'package:proxypin/native/virtual_display.dart';
import 'package:proxypin/network/util/logger.dart';

/// 虚拟屏：把目标 App 投到一块用户看不见的屏上后台运行，手机前台照常使用。
///
/// 依赖 Shizuku（或 root）拉起 shell 身份的宿主进程；本页只做「状态 + 启动/停止 +
/// 画面预览（点击即转发到虚拟屏）+ 应用列表」四件事，保持入口足够简单。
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

class _VirtualDisplayPageState extends State<VirtualDisplayPage> {
  AppLocalizations get localizations => AppLocalizations.of(context)!;

  VirtualDisplayState? _state;
  Uint8List? _shot;
  List<AppInfo> _apps = const [];
  List<AppInfo> _filtered = const [];
  String _query = '';
  bool _loading = false;
  bool _busy = false;
  int _sizeIndex = 0;
  String? _launchedPackage;
  Future<void>? _shotInflight;

  @override
  void initState() {
    super.initState();
    _refresh();
    _loadApps();
  }

  Future<void> _loadApps() async {
    try {
      final apps = await InstalledApps.getInstalledApps(true);
      if (!mounted) return;
      apps.sort((a, b) => (a.name ?? '').toLowerCase().compareTo((b.name ?? '').toLowerCase()));
      setState(() {
        _apps = apps;
        _applyFilter();
      });
    } catch (e) {
      logger.w('load apps for virtual display failed', error: e);
    }
  }

  void _applyFilter() {
    final query = _query.trim().toLowerCase();
    if (query.isEmpty) {
      _filtered = _apps;
      return;
    }
    _filtered = _apps
        .where((app) =>
            (app.name ?? '').toLowerCase().contains(query) ||
            (app.packageName ?? '').toLowerCase().contains(query))
        .toList();
  }

  Future<void> _refresh() async {
    if (_loading) return;
    setState(() => _loading = true);
    final state = await VirtualDisplay.status();
    if (!mounted) return;
    setState(() {
      _state = state;
      _loading = false;
      if (state == null) _shot = null;
    });
    if (state != null) unawaited(_capture());
  }

  Future<void> _capture() async {
    final state = _state;
    if (state?.displayId == null) return;
    final inflight = _shotInflight;
    if (inflight != null) {
      await inflight;
      return;
    }
    final future = () async {
      final bytes = await VirtualDisplay.screenshot(state!.displayId!);
      if (!mounted) return;
      if (bytes != null) setState(() => _shot = bytes);
    }();
    _shotInflight = future;
    try {
      await future;
    } finally {
      _shotInflight = null;
    }
  }

  Future<void> _start() async {
    if (_busy) return;
    setState(() => _busy = true);
    final size = _kSizes[_sizeIndex];
    final state = await VirtualDisplay.start(width: size.width, height: size.height, dpi: size.dpi);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _state = state;
    });
    if (state == null) {
      final log = await VirtualDisplay.logTail();
      if (!mounted) return;
      _toast(localizations.fail);
      if (log.trim().isNotEmpty) {
        // 失败原因（APK 路径取不到 / 类加载失败 / 无 Shizuku 权限）直接展示，省一轮排查
        await showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(localizations.virtualDisplayLog),
            content: SingleChildScrollView(child: SelectableText(log)),
            actions: [
              TextButton(onPressed: () => Navigator.pop(context), child: Text(localizations.close)),
            ],
          ),
        );
      }
      return;
    }
    unawaited(_capture());
  }

  Future<void> _stop() async {
    if (_busy) return;
    setState(() => _busy = true);
    await VirtualDisplay.stop();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _state = null;
      _shot = null;
      _launchedPackage = null;
    });
  }

  Future<void> _launch(AppInfo app) async {
    final packageName = app.packageName;
    if (packageName == null || packageName.isEmpty) return;
    final ok = await VirtualDisplay.launch(packageName);
    if (!mounted) return;
    if (ok) {
      setState(() => _launchedPackage = packageName);
      _toast('${app.name ?? packageName}');
      // 应用冷启动需要一点时间，等一拍再抓画面
      await Future.delayed(const Duration(milliseconds: 1200));
      unawaited(_capture());
    } else {
      _toast(localizations.fail);
    }
  }

  void _handleShotTap(TapUpDetails details, Size boxSize) {
    final state = _state;
    if (state == null || state.width <= 0 || state.height <= 0) return;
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
    final x = ((details.localPosition.dx - offsetX) / renderWidth * state.width).round();
    final y = ((details.localPosition.dy - offsetY) / renderHeight * state.height).round();
    if (x < 0 || y < 0 || x >= state.width || y >= state.height) return;
    unawaited(VirtualDisplay.tap(x, y));
  }

  void _toast(String message) {
    if (!mounted) return;
    FlutterToastr.show(message, context, duration: 2);
  }

  @override
  Widget build(BuildContext context) {
    final state = _state;
    return Scaffold(
      appBar: AppBar(
        title: Text(localizations.virtualDisplay),
        actions: [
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
            for (final app in _filtered)
              ListTile(
                dense: true,
                enabled: state != null,
                leading: app.icon == null
                    ? const SizedBox(width: 32, height: 32, child: Icon(Icons.android, size: 24))
                    : Image.memory(app.icon!, width: 32, height: 32, gaplessPlayback: true),
                title: Text(app.name ?? '', maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(app.packageName ?? '',
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11)),
                trailing: _launchedPackage == app.packageName
                    ? Icon(Icons.play_circle_fill, color: Theme.of(context).colorScheme.primary)
                    : const Icon(Icons.open_in_new, size: 18),
                onTap: state == null ? null : () => _launch(app),
              ),
            if (_filtered.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 24),
                child: Center(child: Text(localizations.virtualDisplayNoApp)),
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
            Text(localizations.virtualDisplayResolution, style: theme.textTheme.bodySmall),
            const SizedBox(width: 10),
            DropdownButton<int>(
              value: _sizeIndex,
              isDense: true,
              items: [
                for (var i = 0; i < _kSizes.length; i++)
                  DropdownMenuItem(value: i, child: Text(_kSizes[i].label)),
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

  Widget _runningCard(VirtualDisplayState state) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Row(children: [
          Icon(Icons.smartphone, size: 20, color: theme.colorScheme.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(localizations.virtualDisplayRunning, style: theme.textTheme.titleMedium),
              const SizedBox(height: 2),
              Text(
                'Display #${state.displayId ?? '?'} · ${state.width}×${state.height}@${state.dpi}',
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
      ),
    );
  }

  Widget _previewCard(VirtualDisplayState state) {
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 6, 0),
          child: Row(children: [
            Icon(Icons.smartphone, size: 16, color: Theme.of(context).colorScheme.primary),
            const SizedBox(width: 6),
            Expanded(
                child: Text(localizations.virtualDisplayTapHint, style: const TextStyle(fontSize: 11))),
            IconButton(
              tooltip: localizations.virtualDisplayRefreshShot,
              onPressed: () => unawaited(_capture()),
              icon: const Icon(Icons.photo_camera_outlined, size: 18),
            ),
          ]),
        ),
        AspectRatio(
          aspectRatio: state.width > 0 && state.height > 0 ? state.width / state.height : 0.5625,
          child: LayoutBuilder(builder: (context, constraints) {
            final shot = _shot;
            if (shot == null) {
              return const Center(
                child: SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)),
              );
            }
            return GestureDetector(
              onTapUp: (details) => _handleShotTap(details, constraints.biggest),
              child: Image.memory(shot, fit: BoxFit.contain, gaplessPlayback: true),
            );
          }),
        ),
        const SizedBox(height: 6),
      ]),
    );
  }
}
