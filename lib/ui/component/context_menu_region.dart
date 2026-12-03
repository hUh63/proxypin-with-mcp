import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

typedef ContextMenuBuilder = List<ContextMenuButtonItem> Function();

/// 根据用户手势显示和隐藏上下文菜单。
/// 默认情况下，在右键单击和长按时显示菜单。
class ContextMenuRegion extends StatefulWidget {
  const ContextMenuRegion({
    super.key,
    required this.child,
    this.contextMenuBuilder,
    this.menuBuilder,
    this.enableLongPress,
  }) : assert(contextMenuBuilder != null || menuBuilder != null,
            'provide contextMenuBuilder or menuBuilder');

  /// 上游原 API：返回一组 [ContextMenuButtonItem]（无图标、无子菜单）。
  final ContextMenuBuilder? contextMenuBuilder;

  /// 本项目扩展：直接给定点击位置，由调用方弹自己的菜单
  /// （图标 / 子菜单 / 分隔符都能用，避免为了「接入组件」而降级菜单）。
  final void Function(Offset globalPosition)? menuBuilder;

  /// 是否接管长按。默认按平台：移动端接管、桌面端只管右键。
  /// 传 false 可把长按留给子级（例如请求列表「长按进多选」）。
  final bool? enableLongPress;

  /// The child widget that will be listened to for gestures.
  final Widget child;

  @override
  State<ContextMenuRegion> createState() => _ContextMenuRegionState();
}

class _ContextMenuRegionState extends State<ContextMenuRegion> {
  Offset? _longPressOffset;

  final ContextMenuController _contextMenuController = ContextMenuController();

  static bool get _longPressEnabled {
    switch (defaultTargetPlatform) {
      case TargetPlatform.android:
      case TargetPlatform.iOS:
        return true;
      case TargetPlatform.macOS:
      case TargetPlatform.fuchsia:
      case TargetPlatform.linux:
      case TargetPlatform.windows:
        return false;
    }
  }

  void _onSecondaryTapUp(TapUpDetails details) {
    _show(details.globalPosition);
  }

  void _onTap() {
    if (!_contextMenuController.isShown) {
      return;
    }
    _hide();
  }

  void _onLongPressStart(LongPressStartDetails details) {
    _longPressOffset = details.globalPosition;
  }

  void _onLongPress() {
    assert(_longPressOffset != null);
    _show(_longPressOffset!);
    _longPressOffset = null;
  }

  void _show(Offset position) {
    final custom = widget.menuBuilder;
    if (custom != null) {
      // 交给调用方自己的菜单（能力与不接入组件时完全一致）。
      custom(position);
      return;
    }
    final builder = widget.contextMenuBuilder;
    if (builder == null) return;
    _contextMenuController.show(
      context: context,
      contextMenuBuilder: (context) {
        return AdaptiveTextSelectionToolbar.buttonItems(
            buttonItems: builder.call(),
            anchors: TextSelectionToolbarAnchors(primaryAnchor: position));
      },
    );
  }

  bool get _longPressOn => widget.enableLongPress ?? _longPressEnabled;

  void _hide() {
    _contextMenuController.remove();
  }

  @override
  void dispose() {
    _hide();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onSecondaryTapUp: _onSecondaryTapUp,
      onTap: _onTap,
      onLongPress: _longPressOn ? _onLongPress : null,
      onLongPressStart: _longPressOn ? _onLongPressStart : null,
      child: widget.child,
    );
  }
}
