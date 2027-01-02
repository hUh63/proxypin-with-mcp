/*
 * Copyright 2026 Hongen Wang All rights reserved.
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

// 工具箱统一的工具条与「整块上色」切换控件。
//
// 设计约束（用户反馈汇总）：
//   * 每个工具页的工具列看起来都一样：图标 20dp、视觉胶囊 40×40、圆角 10dp、
//     **命中区 48×48**（Material 最小可点击尺寸，视觉尺寸不变），
//     选中/打开态是**整块** secondaryContainer 胶囊，不是只给图标染个色；
//   * 窄屏下工具条横向滚动，不再折行把编辑区顶下去（原来 Wrap 换行后高度翻倍）；
//   * 图标必须一眼能看出是什么：同一语义在所有页面用同一图标（见 [ToolIcons]）。

import 'package:flutter/material.dart';

/// 工具条动作按钮的尺寸规范（同一工具条内所有按钮共用，避免大小不一）。
class ToolActionMetrics {
  ToolActionMetrics._();

  /// 命中区边长：Material 最小可点击尺寸 48×48dp。
  static const double tapSize = 48;

  /// 视觉胶囊边长（整块上色区域）与图标尺寸。
  static const double visualSize = 40;
  static const double iconSize = 20;

  /// 视觉圆角。
  static const double radius = 10;

  /// 视觉圆角常量（供其它需要同款胶囊的地方复用）。
  static const BorderRadius borderRadius = BorderRadius.all(Radius.circular(radius));
}

/// 工具箱里各动作的统一图标表（同一语义跨页面保持同一个图标）。
class ToolIcons {
  ToolIcons._();

  static const IconData openFile = Icons.folder_open_outlined;
  static const IconData paste = Icons.content_paste_go_outlined;
  static const IconData format = Icons.format_align_left_outlined;
  static const IconData compact = Icons.compress_outlined;
  static const IconData wrap = Icons.wrap_text_outlined;
  static const IconData search = Icons.search_outlined;
  static const IconData copy = Icons.copy_all_outlined;
  static const IconData clear = Icons.backspace_outlined;
  static const IconData download = Icons.save_alt_outlined;
  static const IconData invisible = Icons.visibility_off_outlined;
  static const IconData more = Icons.more_vert_outlined;
  static const IconData editor = Icons.edit_note_outlined;
  static const IconData restore = Icons.auto_fix_high_outlined;
  static const IconData detect = Icons.fingerprint;
  static const IconData verify = Icons.fact_check_outlined;
  static const IconData logs = Icons.terminal_outlined;
}

/// 工具条上的单个动作按钮：命中区 48×48 / 视觉胶囊 40×40 / 20dp 图标 / 圆角 10dp。
///
/// 命中区比视觉大一圈（Material 要求最小点击尺寸 48dp），圆角与视觉一致，
/// 所以水波纹不会显得比按钮本身更方；[selected] 为 true 时整块按钮上色
/// （secondaryContainer + onSecondaryContainer），不再是「只有图标/文字变色」。
class ToolActionButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;

  /// 开关类动作（自动换行、搜索、不可见字符…）的选中态：整块胶囊上色。
  final bool selected;

  /// 角标（lint 问题数）。为 null 不显示；0 也显示（对勾语义由调用方决定）。
  final int? badge;

  /// 角标/选中态的语义色；默认用主题主色。
  final Color? accent;

  const ToolActionButton({
    super.key,
    required this.icon,
    required this.tooltip,
    this.onPressed,
    this.selected = false,
    this.badge,
    this.accent,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final enabled = onPressed != null;
    final Color fg;
    final Color? bg;
    if (!enabled) {
      fg = cs.onSurface.withValues(alpha: 0.38);
      bg = null;
    } else if (selected) {
      fg = cs.onSecondaryContainer;
      bg = cs.secondaryContainer;
    } else {
      fg = accent ?? cs.onSurfaceVariant;
      bg = null;
    }
    final badgeColor = accent ?? (selected ? cs.onSecondaryContainer : cs.primary);
    return Tooltip(
      message: tooltip,
      waitDuration: const Duration(milliseconds: 400),
      child: SizedBox(
        width: ToolActionMetrics.tapSize,
        height: ToolActionMetrics.tapSize,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: onPressed,
            borderRadius: ToolActionMetrics.borderRadius,
            child: Center(
              // 视觉尺寸固定 40×40：选中/按下态的整块胶囊仍是 40，命中区是外圈 48。
              child: Ink(
                width: ToolActionMetrics.visualSize,
                height: ToolActionMetrics.visualSize,
                decoration: BoxDecoration(
                  color: bg ?? Colors.transparent,
                  borderRadius: ToolActionMetrics.borderRadius,
                ),
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Icon(icon, size: ToolActionMetrics.iconSize, color: fg),
                    if (badge != null && badge! > 0)
                      Positioned(
                        right: 3,
                        top: 3,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 3.5, vertical: 1),
                          decoration: BoxDecoration(
                            color: badgeColor,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          constraints: const BoxConstraints(minWidth: 15),
                          child: Text(
                            badge! > 99 ? '99+' : '$badge',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 9.5,
                              height: 1.15,
                              fontWeight: FontWeight.w600,
                              color: selected ? cs.secondaryContainer : cs.surface,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 工具条容器：横向可滚动（窄屏不折行、不溢出），统一右内边距与高度。
class ToolActionBar extends StatelessWidget {
  final List<Widget> children;

  /// 左侧标题（选填），与按钮基线对齐。
  final Widget? leading;

  /// 是否靠右对齐（默认靠右，和 AppBar 动作区一致）。
  final bool alignEnd;

  const ToolActionBar({super.key, required this.children, this.leading, this.alignEnd = true});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final row = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final c in children)
          Padding(padding: const EdgeInsets.symmetric(horizontal: 2), child: c),
      ],
    );
    return Container(
      // 高度 = 命中区边长：按钮命中区放大到 48 后，44 的老高度会把子项压到溢出。
      height: ToolActionMetrics.tapSize,
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.45), width: 0.6)),
      ),
      child: Row(
        children: [
          if (leading != null)
            Padding(padding: const EdgeInsets.only(left: 12, right: 4), child: leading!),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.only(left: 4, right: 8),
              reverse: alignEnd,
              child: row,
            ),
          ),
        ],
      ),
    );
  }
}

/// 现代分段式视图切换（整块胶囊上色）。
///
/// 既可用于 TabBar 场景（文本 / Tree / 图形化 / 节点列表），也可用于
/// 2~4 项的类型切换；选中项整块用 secondaryContainer 填色。
class ToolPillTabs extends StatelessWidget {
  final List<String> labels;
  final List<IconData>? icons;
  final int index;
  final ValueChanged<int> onChanged;
  final bool expand;

  /// 是否需要外层横向内边距（默认 8）。
  final EdgeInsetsGeometry margin;

  /// 紧凑高度（36）；传 true 用 32。
  final bool dense;

  const ToolPillTabs({
    super.key,
    required this.labels,
    required this.index,
    required this.onChanged,
    this.icons,
    this.expand = true,
    this.margin = const EdgeInsets.fromLTRB(8, 6, 8, 6),
    this.dense = false,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final height = dense ? 32.0 : 36.0;
    Widget item(int i) {
      final selected = i == index;
      final fg = selected ? cs.onSecondaryContainer : cs.onSurfaceVariant;
      final content = Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (icons != null && i < icons!.length) ...[
            Icon(icons![i], size: dense ? 15 : 16, color: fg),
            const SizedBox(width: 5),
          ],
          Text(
            labels[i],
            maxLines: 1,
            softWrap: false,
            style: TextStyle(fontSize: dense ? 12 : 12.5, fontWeight: selected ? FontWeight.w600 : FontWeight.w400, color: fg),
          ),
        ],
      );
      // 「图标 + 标签」整块按比例缩放到胶囊宽度内，而不是截断或溢出：
      // 旧写法把内容 Row 直接交给 Center，`expand: true` 时每个胶囊宽度均分，
      // 窄屏 / 系统大字体下内容总宽超过均分宽度 → RenderFlex overflow（黄黑条纹），
      // 而 Text 又带 maxLines: 1，长文案被硬切掉一半、连省略号都没有。
      // FittedBox 只在放不下时缩放，放得下时 scale = 1，正常尺寸下视觉零变化。
      final fitted = FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.center,
        child: content,
      );
      return Semantics(
        selected: selected,
        button: true,
        child: Material(
          color: selected ? cs.secondaryContainer : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => onChanged(i),
            child: SizedBox(
              height: height,
              child: Center(child: fitted),
            ),
          ),
        ),
      );
    }

    final row = Row(
      children: [
        for (var i = 0; i < labels.length; i++) ...[
          if (i > 0) const SizedBox(width: 2),
          if (expand) Expanded(child: item(i)) else Flexible(child: item(i)),
        ],
      ],
    );
    return Padding(
      padding: margin,
      child: Container(
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(12),
        ),
        child: row,
      ),
    );
  }
}

/// 统一组卡：20dp 圆角、1dp 描边、elevation 0、surfaceContainerHigh 背景。
/// 工具页的内容分区统一用它，避免各页散落不同圆角/描边/底色的 Container。
class ToolSectionCard extends StatelessWidget {
  final String? title;
  final Widget? trailing;
  final EdgeInsetsGeometry? margin;
  final EdgeInsetsGeometry? padding;
  final Widget child;
  final bool expand;

  const ToolSectionCard({
    super.key,
    this.title,
    this.trailing,
    this.margin,
    this.padding,
    this.expand = false,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final content = Padding(
      padding: padding ?? const EdgeInsets.fromLTRB(12, 6, 12, 12),
      child: child,
    );
    return Container(
      margin: margin ?? const EdgeInsets.fromLTRB(12, 8, 12, 0),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: cs.outlineVariant, width: 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title != null || trailing != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 8, 2),
              child: Row(children: [
                if (title != null)
                  Expanded(
                    child: Text(title!,
                        style: TextStyle(
                            fontSize: 13, fontWeight: FontWeight.w600, color: cs.onSurface)),
                  ),
                if (trailing != null) trailing!,
              ]),
            ),
          if (expand) Expanded(child: content) else content,
        ],
      ),
    );
  }
}
