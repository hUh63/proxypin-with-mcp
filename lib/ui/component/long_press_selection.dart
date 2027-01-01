/*
 * Copyright 2026 Hongen Wang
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

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:proxypin/l10n/app_localizations.dart';

/// 长按选择交互的状态机（纯逻辑，可单元测试）。
///
/// 语义（与参考图一致）：
/// - 长按选中 → 选中文本 + 快捷菜单出现；
/// - 滑动 / 点击菜单按钮 → 保持选中文本，仅隐藏快捷菜单；
/// - 再次长按选中 / 点击已选中的文本 → 快捷菜单重新出现；
/// - 点击编辑器空白处 → 取消选中并隐藏菜单。
class LongPressSelectionState extends ChangeNotifier {
  bool _hasSelection = false;
  bool _menuVisible = false;

  bool get hasSelection => _hasSelection;
  bool get menuVisible => _menuVisible;

  void _set({required bool selection, required bool menu}) {
    if (_hasSelection == selection && _menuVisible == menu) return;
    _hasSelection = selection;
    _menuVisible = menu;
    notifyListeners();
  }

  /// 长按触发了选区：既标记选中，也显示菜单。
  void onLongPressed() => _set(selection: true, menu: true);

  /// 底层选区变化：选区消失时连带收起菜单；选区出现时显示菜单。
  void onSelectionChanged(bool selected) => _set(selection: selected, menu: selected);

  /// 滑动或执行菜单动作：保持选中文本，只隐藏菜单。
  void hideMenuKeepSelection() => _set(selection: _hasSelection, menu: false);

  /// 点击已选中的文本：菜单重新出现。
  void onTapSelected() {
    if (_hasSelection) _set(selection: true, menu: true);
  }

  /// 点击空白处：取消选中。
  void onTapBlank() => _set(selection: false, menu: false);
}

/// 长按快捷菜单的 6 个主按钮动作（与参考图一致：搜索 / 剪切 / 复制 / 粘贴 / 全选 / 更多）。
class LongPressMenuActions {
  final VoidCallback? search;
  final VoidCallback? cut;
  final VoidCallback? copy;
  final VoidCallback? paste;
  final VoidCallback? selectAll;
  final VoidCallback? clear;

  const LongPressMenuActions({
    this.search,
    this.cut,
    this.copy,
    this.paste,
    this.selectAll,
    this.clear,
  });
}

/// 顶部胶囊式长按快捷菜单（深灰圆角条 + 6 个等间距白色线条图标，参考图 2）。
///
/// 更多按钮弹出圆角纵向卡片（参考图 3：← 返回 + 图标/文字列表）。
/// 每个按钮点击后都会先调用 [onBeforeAction]（通常是「隐藏菜单但保持选中」），
/// 再执行对应动作，以满足「点按钮只隐藏菜单、选中不丢」的交互约定。
class LongPressSelectionBar extends StatelessWidget {
  final LongPressMenuActions actions;
  final VoidCallback onBeforeAction;
  final bool canEdit;

  const LongPressSelectionBar({
    super.key,
    required this.actions,
    required this.onBeforeAction,
    this.canEdit = true,
  });

  void _run(BuildContext context, VoidCallback? action) {
    onBeforeAction();
    final a = action;
    if (a != null) a();
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    // 参考图：深灰半透明胶囊，图标白色线条；深色/浅色主题下都保持高对比度。
    final barBg = (theme.brightness == Brightness.dark
            ? const Color(0xFF4A4A4A)
            : const Color(0xFF3C3C3C))
        .withValues(alpha: 0.96);
    const iconColor = Colors.white;

    Widget btn(IconData icon, String tip, VoidCallback? action) {
      return IconButton(
        tooltip: tip,
        padding: EdgeInsets.zero,
        visualDensity: VisualDensity.compact,
        constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
        onPressed: action == null ? null : () => _run(context, action),
        icon: Icon(icon, size: 21, color: iconColor),
      );
    }

    return Align(
      alignment: Alignment.topCenter,
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.only(top: 6, left: 8, right: 8),
          child: Material(
            elevation: 6,
            color: barBg,
            borderRadius: BorderRadius.circular(24),
            clipBehavior: Clip.antiAlias,
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              btn(Icons.search, loc.search, actions.search),
              if (canEdit) btn(Icons.content_cut, loc.cut, actions.cut),
              btn(Icons.content_copy, loc.copy, actions.copy),
              if (canEdit) btn(Icons.content_paste, loc.paste, actions.paste),
              btn(Icons.select_all, loc.selectAll, actions.selectAll),
              btn(Icons.more_vert, loc.more, () {
                // 先隐藏菜单，再弹更多卡片；选区保持不动。
                onBeforeAction();
                _showMore(context, loc, barBg, iconColor);
              }),
            ]),
          ),
        ),
      ),
    );
  }

  void _showMore(BuildContext context, AppLocalizations loc, Color barBg, Color iconColor) {
    final items = <(IconData, String, VoidCallback?)>[
      (Icons.content_copy, loc.copy, actions.copy),
      (Icons.search, loc.search, actions.search),
      (Icons.select_all, loc.selectAll, actions.selectAll),
      if (actions.clear != null) (Icons.highlight_off, loc.diffClearSelection, actions.clear),
    ];
    showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) => Dialog(
        backgroundColor: barBg,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Align(
              alignment: Alignment.centerLeft,
              child: IconButton(
                tooltip: MaterialLocalizations.of(context).backButtonTooltip,
                icon: const Icon(Icons.arrow_back, color: iconColor),
                onPressed: () => Navigator.of(ctx).pop(),
              ),
            ),
            for (final (icon, label, action) in items)
              ListTile(
                dense: true,
                leading: Icon(icon, size: 22, color: iconColor),
                title: Text(label, style: const TextStyle(color: iconColor, fontSize: 14)),
                onTap: () {
                  Navigator.of(ctx).pop();
                  if (action != null) {
                    onBeforeAction();
                    action();
                  }
                },
              ),
          ]),
        ),
      ),
    );
  }
}
