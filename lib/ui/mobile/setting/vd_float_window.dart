import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/native/virtual_display.dart';
import 'package:proxypin/native/vd_stream.dart';
import 'package:proxypin/ui/component/vd_frame_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 虚拟屏悬浮小窗（App 内全局浮层）：
///  - 浮在所有页面之上，可拖动（松手自动贴边）、右下角可拖拽调大小、可关闭；
///  - 实时画面来自 [VirtualDisplayStream]（宿主推帧）。
///  - 在小窗里点按 / 长按 / 滑动直接转发到虚拟屏，等于在小窗里操作隐藏屏里的 App。
///
/// 用根 Overlay 实现，所以离开虚拟屏页面（去抓包列表 / 设置 / 任意页）小窗仍然在。
/// 悬浮小窗在 [VirtualDisplayStream] 里的帧消费者标识（和页面预览的 'page' 区分开）。
/// 页面退出/暂停预览时只摘掉自己那份订阅，小窗还在看画面就不许把推流停掉。
const String kVdFloatFramesId = 'float';

/// 尺寸/坐标夹取（纯函数，可单测）。
///
/// 直接写 `v.clamp(lo, hi)` 在 `lo > hi` 时会抛 ArgumentError —— 悬浮小窗里
/// 「上界 = 屏幕宽 - 16 / 屏幕高 - 120」这类表达式在窄屏、分屏、折叠屏半屏、
/// 横屏浮窗下就可能小于下界，一抛就是整棵 OverlayEntry 构建失败（红屏）。
/// 上界小于下界时按下界（宁可略微超出，也不炸）。
double clampVdFloatValue(double value, double min, double max) {
  // 区间本身无效（上界 < 下界）：一律按下界，不再看 value。
  if (max < min) return min;
  if (value < min) return min;
  if (value > max) return max;
  return value;
}

class VdFloatWindow {
  static OverlayEntry? _entry;

  static bool get isShowing => _entry != null;

  static Future<void> show(BuildContext context, {required VirtualDisplayState state}) async {
    if (_entry != null) return;
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) return;
    final entry = OverlayEntry(builder: (_) => _VdFloatWindow(state: state, onClose: close));
    _entry = entry;
    overlay.insert(entry);
  }

  static void close() {
    final entry = _entry;
    _entry = null;
    try {
      entry?.remove();
    } catch (_) {}
    // 先摘掉小窗这份帧订阅（state 的 dispose 下一帧才跑，这里立刻摘保证判断准确）
    final stream = VirtualDisplayStream.instance;
    stream.detachFrames(kVdFloatFramesId);
    // 没有别的消费者了才断开推流（虚拟屏页若还开着，会通过 connected 监听自动重连）
    if (!stream.hasFrameSubscribers) unawaited(stream.close());
  }
}

class _VdFloatWindow extends StatefulWidget {
  final VirtualDisplayState state;
  final VoidCallback onClose;

  const _VdFloatWindow({required this.state, required this.onClose});

  @override
  State<_VdFloatWindow> createState() => _VdFloatWindowState();
}

class _VdFloatWindowState extends State<_VdFloatWindow> {
  double _x = 12;
  double _y = 120;
  double _w = 200;
  double _h = 330;
  bool _inited = false;
  bool _geomReady = false;
  static const String _kGeomKey = 'vd_float_geom_v1';

  Offset? _dragStart;
  Offset? _dragBase;
  double _resizeBaseW = 200;
  double _resizeBaseH = 330;

  // 小窗内的手势（点 / 长按 / 拖）
  Offset? _touchStart;
  Offset? _touchCurrent;

  /// 帧率跟随屏幕刷新率（高刷屏 90/120/144 都能跑满）
  int _fps = 60;

  late VirtualDisplayState _state = widget.state;
  bool _refreshingState = false;

  /// 上一次的屏幕尺寸（用来判断横竖屏 / 分屏变化，见 didChangeDependencies）
  Size? _lastScreen;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_inited) {
      // 横竖屏切换 / 分屏 / 折叠屏展开：屏幕尺寸变了 → build 里的夹取会改 _w，
      // 目标像素宽（_w * dpr）跟着变，必须按新的 maxWidth 重新登记画面需求，
      // 否则流还按旧宽度推（放大后糊），小窗也会短暂跑出屏幕外。
      final size = MediaQuery.sizeOf(context);
      if (size != _lastScreen) {
        _lastScreen = size;
        _sendFrames();
      }
      return;
    }
    _inited = true;
    final screen = MediaQuery.sizeOf(context);
    _lastScreen = screen;
    final aspect = (_state.width > 0 && _state.height > 0) ? _state.width / _state.height : 0.5625;
    _w = clampVdFloatValue(screen.width * 0.5, 160.0, 300.0);
    _h = clampVdFloatValue(_w / aspect, 200.0, screen.height * 0.55);
    _x = 12;
    _y = math.max(60.0, screen.height * 0.12);
    final rr = View.maybeOf(context)?.display.refreshRate ?? 60;
    _fps = rr > 0 ? rr.round().clamp(30, VirtualDisplayStream.maxFps) : 60;
    unawaited(_restoreGeom(screen));
    VirtualDisplayStream.instance.connected.addListener(_onConnectedChanged);
    VirtualDisplayStream.instance.displaySize.addListener(_onDisplaySizeChanged);
    // 登记小窗自己的画面需求：页面退出/暂停预览时不会把小窗的推流一起停掉
    VirtualDisplayStream.instance.attachFrames(kVdFloatFramesId, maxWidth: _targetWidth(), fps: _fps);
    WidgetsBinding.instance.addPostFrameCallback((_) => _ensureStream());
  }

  /// 宿主 resize 成功后推 `size W H`：小窗手里这份 state 是打开时的快照，
  /// 不跟着刷新的话触摸坐标仍按旧宽高换算（点到的地方全是错的）。
  /// 推流过来的帧尺寸是缩放后的 maxWidth，不能拿它当逻辑尺寸用，所以只认这条文本行。
  void _onDisplaySizeChanged() {
    if (!mounted) return;
    final size = VirtualDisplayStream.instance.displaySize.value;
    if (size.length < 2) return;
    final w = size[0];
    final h = size[1];
    if (w <= 0 || h <= 0) return;
    if (w == _state.width && h == _state.height) return;
    setState(() => _state = _state.copyWith(width: w, height: h));
  }

  /// 宿主重启/resize 后 port / token / 尺寸都会变：悬浮小窗手里的 state 是打开时的快照，
  /// 断线时重新向宿主取一次，变了就换新参数重连（以前会拿着旧端口 + 旧令牌无限重试）。
  /// 只对持续断线响应：主动 connect()/自动重连窗口里 _closeSocket 会短暂断开旧 socket，
  /// 此时不能叠加 status()+connect()，否则两份连接互相取消。
  void _onConnectedChanged() {
    if (!mounted) return;
    final stream = VirtualDisplayStream.instance;
    if (stream.isReconnecting || stream.connected.value) return;
    unawaited(_refreshStateAndReconnect());
  }

  Future<void> _refreshStateAndReconnect() async {
    if (_refreshingState || !mounted || VirtualDisplayStream.instance.isReconnecting) return;
    _refreshingState = true;
    try {
      await Future.delayed(const Duration(milliseconds: 300));
      if (!mounted || VirtualDisplayStream.instance.isReconnecting) return;
      final st = await VirtualDisplay.status();
      if (!mounted || st == null || VirtualDisplayStream.instance.isReconnecting) return;
      if (st.displayId != _state.displayId ||
          st.port != _state.port ||
          st.token != _state.token ||
          st.width != _state.width ||
          st.height != _state.height) {
        setState(() => _state = st);
      }
      if (st.port > 0 && mounted && !VirtualDisplayStream.instance.isReconnecting) {
        await VirtualDisplayStream.instance
            .connect(st.port, maxWidth: _targetWidth(), fps: _fps, token: st.token);
      }
    } catch (_) {
    } finally {
      _refreshingState = false;
    }
  }

  Future<void> _restoreGeom(Size screen) async {
    try {
      final raw = await SharedPreferencesAsync().getString(_kGeomKey);
      if (raw != null && raw.isNotEmpty) {
        final m = jsonDecode(raw);
        if (m is Map) {
          final x = (m['x'] as num?)?.toDouble();
          final y = (m['y'] as num?)?.toDouble();
          final w = (m['w'] as num?)?.toDouble();
          final h = (m['h'] as num?)?.toDouble();
          if (x != null && y != null && w != null && h != null && w >= 140 && h >= 160) {
            if (!mounted) return;
            setState(() {
              _x = clampVdFloatValue(x, 0.0, math.max(0.0, screen.width - w));
              _y = clampVdFloatValue(y, 0.0, math.max(0.0, screen.height - h - 60));
              _w = clampVdFloatValue(w, 140.0, screen.width - 16);
              _h = clampVdFloatValue(h, 160.0, screen.height - 120);
            });
          }
        }
      }
    } catch (_) {
      // 坏数据按默认位置
    } finally {
      _geomReady = true;
    }
  }

  void _saveGeom() {
    if (!_geomReady) return;
    unawaited(SharedPreferencesAsync()
        .setString(_kGeomKey, jsonEncode({'x': _x, 'y': _y, 'w': _w, 'h': _h}))
        .catchError((Object _) {}));
  }

  @override
  void dispose() {
    VirtualDisplayStream.instance.connected.removeListener(_onConnectedChanged);
    VirtualDisplayStream.instance.displaySize.removeListener(_onDisplaySizeChanged);
    VirtualDisplayStream.instance.detachFrames(kVdFloatFramesId);
    _saveGeom();
    super.dispose();
  }

  int _targetWidth() {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    return (_w * dpr).round().clamp(200, 720);
  }

  void _ensureStream() {
    final port = _state.port;
    if (port <= 0) return;
    unawaited(VirtualDisplayStream.instance
        .connect(port, maxWidth: _targetWidth(), fps: _fps, token: _state.token));
  }

  void _sendFrames() {
    final port = _state.port;
    if (port <= 0) return;
    final targetWidth = _targetWidth();
    if (VirtualDisplayStream.instance.isConnected) {
      // 用 attachFrames（按消费者聚合）而不是直接 requestFrames：页面也在看画面时不能互相顶掉
      VirtualDisplayStream.instance
          .attachFrames(kVdFloatFramesId, maxWidth: targetWidth, fps: _fps);
    } else if (!VirtualDisplayStream.instance.isReconnecting) {
      unawaited(VirtualDisplayStream.instance
          .connect(port, maxWidth: targetWidth, fps: _fps, token: _state.token));
    }
  }

  /// 浮窗坐标 → 虚拟屏像素（BoxFit.contain 映射）
  (int, int)? _toDisplay(Offset local, Size box, {bool clamp = false}) {
    if (_state.width <= 0 || _state.height <= 0) return null;
    final aspect = _state.width / _state.height;
    double rw, rh;
    if (box.width / box.height > aspect) {
      rh = box.height;
      rw = rh * aspect;
    } else {
      rw = box.width;
      rh = rw / aspect;
    }
    final ox = (box.width - rw) / 2;
    final oy = (box.height - rh) / 2;
    var x = ((local.dx - ox) / rw * _state.width).round();
    var y = ((local.dy - oy) / rh * _state.height).round();
    if (clamp) {
      x = x.clamp(0, _state.width - 1);
      y = y.clamp(0, _state.height - 1);
      return (x, y);
    }
    if (x < 0 || y < 0 || x >= _state.width || y >= _state.height) return null;
    return (x, y);
  }

  void _onTap(TapUpDetails d, Size box) {
    final p = _toDisplay(d.localPosition, box);
    if (p == null) return;
    unawaited(VirtualDisplay.tap(p.$1, p.$2));
  }

  void _onLongPress(LongPressStartDetails d, Size box) {
    final p = _toDisplay(d.localPosition, box);
    if (p == null) return;
    unawaited(VirtualDisplay.longPress(p.$1, p.$2));
  }

  void _onDragEnd(Size box) {
    final s = _touchStart;
    final e = _touchCurrent;
    setState(() {
      _touchStart = null;
      _touchCurrent = null;
    });
    if (s == null || e == null) return;
    final a = _toDisplay(s, box, clamp: true);
    final b = _toDisplay(e, box, clamp: true);
    if (a == null || b == null) return;
    if (a.$1 == b.$1 && a.$2 == b.$2) {
      unawaited(VirtualDisplay.tap(a.$1, a.$2));
      return;
    }
    final span = math.max(_state.width, _state.height);
    final dx = (b.$1 - a.$1).toDouble();
    final dy = (b.$2 - a.$2).toDouble();
    final dist = math.sqrt(dx * dx + dy * dy);
    final duration = (80 + dist / span * 600).round().clamp(80, 800);
    unawaited(VirtualDisplay.swipe(a.$1, a.$2, b.$1, b.$2, durationMs: duration));
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final screen = MediaQuery.sizeOf(context);
    // 拖动/缩放过程中可能越界：渲染前夹到屏幕内（小屏下上界可能小于下界，用 clampVdFloatValue
    // 而不是 num.clamp —— 后者在 lo > hi 时直接抛 ArgumentError，整棵浮窗红屏）
    _w = clampVdFloatValue(_w, 140.0, screen.width - 16);
    _h = clampVdFloatValue(_h, 160.0, screen.height - 120);
    _x = clampVdFloatValue(_x, 0.0, math.max(0.0, screen.width - _w));
    _y = clampVdFloatValue(_y, 0.0, math.max(0.0, screen.height - _h - 60));

    return Positioned(
      left: _x,
      top: _y,
      width: _w,
      height: _h,
      child: Material(
        elevation: 10,
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        color: theme.colorScheme.surface,
        child: Column(children: [
          // 标题栏：整条可拖动移动小窗
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onPanStart: (d) {
              _dragStart = d.globalPosition;
              _dragBase = Offset(_x, _y);
            },
            onPanUpdate: (d) {
              final base = _dragBase;
              final start = _dragStart;
              if (base == null || start == null) return;
              final delta = d.globalPosition - start;
              setState(() {
                _x = (base.dx + delta.dx).clamp(0.0, math.max(0.0, screen.width - _w));
                _y = (base.dy + delta.dy).clamp(0.0, math.max(0.0, screen.height - _h - 60));
              });
            },
            onPanEnd: (_) {
              // 松手贴边：离左右边缘 20px 内自动吸过去，手感像小窗模式
              setState(() {
                if (_x < 20) {
                  _x = 0;
                } else if (_x > screen.width - _w - 20) {
                  _x = math.max(0.0, screen.width - _w);
                }
              });
              _dragStart = null;
              _dragBase = null;
              _saveGeom();
            },
            child: Container(
              height: 30,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              color: theme.colorScheme.surfaceContainerHighest,
              child: Row(children: [
                Icon(Icons.drag_indicator, size: 16, color: theme.colorScheme.onSurfaceVariant),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(loc.virtualDisplay,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600)),
                ),
                _barButton(Icons.arrow_back, loc.virtualDisplayBack, () {
                  unawaited(VirtualDisplay.back());
                }),
                _barButton(Icons.close, loc.close, () {
                  setState(() {
                    _touchStart = null;
                    _touchCurrent = null;
                  });
                  widget.onClose();
                }),
              ]),
            ),
          ),
          // 实时画面 + 触摸转发
          Expanded(
            child: LayoutBuilder(builder: (context, constraints) {
              final box = constraints.biggest;
              return GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapUp: (d) => _onTap(d, box),
                onLongPressStart: (d) => _onLongPress(d, box),
                onPanStart: (d) => setState(() {
                  _touchStart = d.localPosition;
                  _touchCurrent = d.localPosition;
                }),
                onPanUpdate: (d) {
                  if (_touchStart == null) return;
                  setState(() => _touchCurrent = d.localPosition);
                },
                onPanEnd: (_) => _onDragEnd(box),
                onPanCancel: () {
                  if (_touchStart == null && _touchCurrent == null) return;
                  setState(() {
                    _touchStart = null;
                    _touchCurrent = null;
                  });
                },
                child: Stack(fit: StackFit.expand, children: [
                  ColoredBox(color: theme.colorScheme.surfaceContainerLowest),
                  ValueListenableBuilder<Uint8List?>(
                    valueListenable: VirtualDisplayStream.instance.frame,
                    builder: (context, bytes, _) {
                      if (bytes == null) {
                        return const Center(
                          child: SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        );
                      }
                      final dpr = MediaQuery.devicePixelRatioOf(context);
                      final cacheW = (box.width * dpr).round();
                      return VdFrameView(
                        bytes: bytes,
                        decodeWidth: cacheW > 0 ? cacheW : null,
                        fit: BoxFit.contain,
                      );
                    },
                  ),
                  if (_touchStart != null && _touchCurrent != null)
                    CustomPaint(
                      painter: _FloatDragPainter(
                        start: _touchStart!,
                        current: _touchCurrent!,
                        color: theme.colorScheme.primary,
                      ),
                    ),
                  // 右下角缩放把手
                  Positioned(
                    right: 0,
                    bottom: 0,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onPanStart: (_) {
                        _resizeBaseW = _w;
                        _resizeBaseH = _h;
                      },
                      onPanUpdate: (d) {
                        setState(() {
                          // d.delta 是「上一次事件以来」的增量，必须累加进基准：以前写
                          // 「基准 + 单次 delta」，每帧都从初始宽高重算，拖再多窗口也只动 1~2px。
                          // 夹取走 clampVdFloatValue：小屏下上界可能小于下界，num.clamp 会抛
                          _resizeBaseW = clampVdFloatValue(_resizeBaseW + d.delta.dx, 140.0, screen.width - 16);
                          _resizeBaseH = clampVdFloatValue(_resizeBaseH + d.delta.dy, 160.0, screen.height - 120);
                          _w = _resizeBaseW;
                          _h = _resizeBaseH;
                        });
                      },
                      onPanEnd: (_) {
                        _saveGeom();
                        _sendFrames();
                      },
                      child: SizedBox(
                        width: 26,
                        height: 26,
                        child: Align(
                          alignment: Alignment.bottomRight,
                          child: Padding(
                            padding: const EdgeInsets.all(3),
                            child: Icon(Icons.open_in_full,
                                size: 15, color: theme.colorScheme.onSurfaceVariant),
                          ),
                        ),
                      ),
                    ),
                  ),
                ]),
              );
            }),
          ),
        ]),
      ),
    );
  }

  Widget _barButton(IconData icon, String tooltip, VoidCallback onTap) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 4),
          child: Icon(icon, size: 16),
        ),
      ),
    );
  }
}

class _FloatDragPainter extends CustomPainter {
  final Offset start;
  final Offset current;
  final Color color;

  const _FloatDragPainter({required this.start, required this.current, required this.color});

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
    canvas.drawCircle(start, 8, ring);
    final dot = Paint()..color = color.withValues(alpha: 0.8);
    canvas.drawCircle(current, 6, dot);
    canvas.drawCircle(current, 10, ring);
  }

  @override
  bool shouldRepaint(_FloatDragPainter old) =>
      old.start != start || old.current != current || old.color != color;
}
