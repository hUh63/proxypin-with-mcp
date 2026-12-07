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

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 文本编辑器的显示 / 排版偏好（「更多 → 设置」里可调，全局共享）。
///
/// 与编辑器实例无关，改完之后所有打开的文档都会用新设置重建编辑区。
/// 编辑器「工作区」根目录的偏好键。
///
/// 编辑器页与目录对比页都要读它，写成一处免得两边字面量漂移（那时会出现
/// 「编辑器里加了工作区，目录对比里填不出来」这种莫名其妙的现象）。
const String kTextEditorWorkspaceKey = 'text_editor_workspace_v1';

class TextEditorPrefs {
  /// 字号。
  final double fontSize;

  /// 行距倍数。
  final double lineHeight;

  /// 是否显示行号栏。
  final bool showGutter;

  /// 行号栏与正文之间是否画分隔线。
  final bool gutterDivider;

  /// 是否显示缩进参考线。
  final bool guideLines;

  /// 是否高亮光标所在行（VS Code 的 current line highlight）。
  final bool highlightCurrentLine;

  /// 注释里的 TODO / FIXME 等标记是否在行号栏标出来（VS 的 TODO Highlight）。
  final bool highlightTodos;

  /// 是否检查排版风格（行尾空白 / 连续空行 / 文件末尾换行）。默认关。
  final bool styleLint;

  /// 光标所在词在全文的所有出现处是否淡淡标出来（VS 的行为）。
  final bool highlightOccurrences;

  /// 全篇括号按嵌套深度着色（VS 的 bracket pair colorization）。
  /// 关掉的话只保留「包住光标的那几层」的配对高亮。
  final bool rainbowBrackets;

  /// 右侧文本缩略图（minimap）：整篇压缩成一条，点哪跳哪。
  ///
  /// 默认**开**：以前默认关，开关又埋在设置里，多数人根本不知道有这个功能，
  /// 反馈就变成「看不到缩略图」。现在绘制按像素桶聚合，几万行也只画屏高的矩形数。
  /// 手机窄屏默认关，桌面/平板可以打开。
  final bool minimap;

  /// 缩略图「极简」：只画标记（书签 / 磁盘差异 / 语法问题）与视口框，
  /// 不画正文文字条。几万行的日志里文字条本来就是一片噪点，
  /// 标记列反而能一眼看出问题分布。
  final bool minimapCompact;

  /// 粘性滚动：滚到哪，包含这一行的「函数 / 类」钉在顶部（VS Code 的 sticky scroll）。
  final bool stickyScroll;

  /// 内联 diff：行号栏标出「相对磁盘改了哪几行」（绿=新增 蓝=修改 红=删除）。
  final bool inlineDiff;

  /// 保存时先按语言格式化（VS 的 format on save）。默认关：它会改用户原文。
  final bool formatOnSave;

  /// 保存时去掉每行行尾空白（VS Code 的 files.trimTrailingWhitespace）。默认关。
  final bool trimOnSave;

  /// 底部控制台面板的高度（手机上调过之后要记住，否则每次重开又变回去）。
  final double consoleHeight;

  /// 底部「问题栏」是否按规则分组。
  ///
  /// 这两个状态是「用户怎么用」而不是「哪份文件」的属性，切文档、重进编辑器都该保持。
  final bool lintGrouped;

  /// 底部「问题栏」是否整体收起。
  final bool lintCollapsed;

  /// 是否允许折叠代码。
  final bool enableFolding;

  /// 缩进是否用制表符（否则用空格）。
  final bool useTabs;

  /// 一个制表符等于几个空格。
  final int tabSize;

  /// 回车时是否延续当前行的缩进（内核开关）。
  final bool autoIndent;

  /// 粘贴多行内容时，把后续行对齐到光标所在行的缩进（VS 的 Reindent on paste）。
  final bool pasteReindent;

  /// 粘贴时去掉「行号前缀」。
  ///
  /// 从聊天/文档/工单里复制的代码经常长这样：`12: foo()`、`12| foo()`、
  /// `12	foo()`。手机上没法像桌面那样手动删，粘进来直接是错的缩进。
  final bool pasteStripLineNumbers;

  /// 双指捏合缩放编辑器字号。
  final bool pinchZoom;

  /// 启用放大镜（底部显示当前行的放大视图）。
  final bool magnifier;

  /// 自动补全成对符号：敲 `(` 补 `)`、写 `"` 补 `"`，光标停在中间。
  final bool autoPair;

  /// 「语法」子菜单里启用的语言（label 列表）。为空表示全部启用。
  final List<String> enabledLangs;

  /// 「更多」菜单里隐藏的菜单项 id。
  final List<String> hiddenMenu;

  /// 长按浮动菜单里显示的项 id。为空表示默认（全不显示自定义项）。
  final List<String> floatMenu;

  /// 长按浮动菜单的默认项。
  ///
  /// 一开始这里是空的（等于不用自定义菜单、走系统那套）。但这半年往里加了
  /// 「转大写 / 转小写 / 格式化选中 / 选择下一个相同词」这些只有这里才顺手的操作，
  /// 默认空着等于谁都看不到。所以默认给一套「复制粘贴 + 几个编辑动作」。
  static const List<String> defaultFloatMenu = <String>[
    'copy',
    'cut',
    'paste',
    'selectAll',
    'upper',
    'lower',
    'formatSel',
    'selectNext',
  ];

  /// 隐藏单独出现的空格（只标记连续空格 / 制表符 / 控制字符）。
  final bool hideSingleSpace;

  /// 软换行时在断行处显示小箭头。
  final bool softWrapArrow;

  /// 回车接受当前高亮候选（仅桌面 / 外接键盘）。
  final bool enterSuggestion;

  /// 补全候选窗口的最大高度。
  final double suggestionMaxHeight;

  /// 是否显示底部的快捷功能栏（快捷输入行）。
  final bool shortcutBar;

  /// 底部「程序员符号输入条」（{} [] <> $ \ | …）：手机打代码时省掉反复切键盘页。
  final bool symbolBar;

  /// 底部「光标方向键」：手机上精确移动光标（配合放大镜）。
  final bool cursorBar;

  /// 状态栏放顶部还是底部（Sora 的 Line Info Panel Position）。
  /// 大屏/横屏编辑时眼睛在屏幕上半部，底部的行列信息要抬头看才能瞄到。
  final bool statusBarTop;

  /// 打开文件后检测它是否被其它程序修改 / 删除。
  final bool checkFileModified;

  /// 退出前再确认一次。
  final bool confirmExitTwice;

  /// 新建文件时沿用当前排版偏好（字号 / 行距等）。
  final bool newFileKeepPrefs;

  /// 自动分页大小（字符数）。0 表示不分页。
  final int autoPageSize;

  /// 上次使用的文件编码名。
  final String encodingName;

  /// 块注释里回车是否自动续行（VS 的行为：`/**` 回车补 ` * `）。
  final bool autoCommentContinue;

  /// 闭合括号提示：在块结束的 `}` 后面灰字显示这一块的名字（VS 的
  /// *Show closing brace comments*）。
  final bool closingBraceHints;

  /// 把 `#region` / `#endregion` 标记变成可折叠区域（VS/VS Code/JetBrains 都支持）。
  final bool regionFolding;

  /// 光标在行尾停约 1 秒后自动请求行内 AI 补全（Copilot 式）。
  /// 默认关：每次都发请求会持续消耗接口额度。
  final bool aiInlineAuto;

  /// 编辑器配色方案（auto / quietLight / solarizedDark / ayuDark）。
  ///
  /// auto 是「atom-one 的 token 色 + App 主题底色」；其余三套取自
  /// sora-editor Demo 的 TextMate 主题，自带底色。
  final String editorColorPreset;

  const TextEditorPrefs({
    this.fontSize = 13,
    this.lineHeight = 1.0,
    this.showGutter = true,
    this.gutterDivider = false,
    this.guideLines = false,
    this.highlightCurrentLine = true,
    this.highlightTodos = true,
    this.styleLint = false,
    this.highlightOccurrences = true,
    this.rainbowBrackets = true,
    this.minimap = true,
    this.minimapCompact = false,
    this.stickyScroll = true,
    this.inlineDiff = true,
    this.formatOnSave = false,
    this.trimOnSave = false,
    this.consoleHeight = 232,
    this.lintGrouped = false,
    this.lintCollapsed = false,
    this.enableFolding = true,
    this.useTabs = false,
    this.tabSize = 4,
    this.autoIndent = true,
    this.pasteReindent = true,
    this.pasteStripLineNumbers = true,
    this.pinchZoom = true,
    this.magnifier = false,
    this.autoPair = true,
    this.autoCommentContinue = true,
    this.closingBraceHints = true,
    this.regionFolding = true,
    this.aiInlineAuto = false,
    this.enabledLangs = const <String>[],
    this.hiddenMenu = const <String>[],
    this.floatMenu = defaultFloatMenu,
    this.hideSingleSpace = false,
    this.softWrapArrow = false,
    this.enterSuggestion = false,
    this.suggestionMaxHeight = 400,
    this.shortcutBar = true,
    this.symbolBar = false,
    this.cursorBar = false,
    this.statusBarTop = false,
    this.checkFileModified = false,
    this.confirmExitTwice = false,
    this.newFileKeepPrefs = true,
    this.autoPageSize = 0,
    this.encodingName = 'UTF-8',
    this.editorColorPreset = 'auto',
  });

  TextEditorPrefs copyWith({
    double? fontSize,
    double? lineHeight,
    bool? showGutter,
    bool? gutterDivider,
    bool? guideLines,
    bool? highlightCurrentLine,
    bool? highlightTodos,
    bool? styleLint,
    bool? highlightOccurrences,
    bool? rainbowBrackets,
    bool? minimap,
    bool? minimapCompact,
    bool? stickyScroll,
    bool? inlineDiff,
    bool? formatOnSave,
    bool? trimOnSave,
    double? consoleHeight,
    bool? lintGrouped,
    bool? lintCollapsed,
    bool? enableFolding,
    bool? useTabs,
    int? tabSize,
    bool? autoIndent,
    bool? pasteReindent,
    bool? pasteStripLineNumbers,
    bool? pinchZoom,
    bool? magnifier,
    bool? autoPair,
    bool? autoCommentContinue,
    bool? closingBraceHints,
    bool? regionFolding,
    bool? aiInlineAuto,
    List<String>? enabledLangs,
    List<String>? hiddenMenu,
    List<String>? floatMenu,
    bool? hideSingleSpace,
    bool? softWrapArrow,
    bool? enterSuggestion,
    double? suggestionMaxHeight,
    bool? shortcutBar,
    bool? symbolBar,
    bool? cursorBar,
    bool? statusBarTop,
    bool? checkFileModified,
    bool? confirmExitTwice,
    bool? newFileKeepPrefs,
    int? autoPageSize,
    String? encodingName,
    String? editorColorPreset,
  }) {
    return TextEditorPrefs(
      fontSize: fontSize ?? this.fontSize,
      lineHeight: lineHeight ?? this.lineHeight,
      showGutter: showGutter ?? this.showGutter,
      gutterDivider: gutterDivider ?? this.gutterDivider,
      guideLines: guideLines ?? this.guideLines,
      highlightCurrentLine: highlightCurrentLine ?? this.highlightCurrentLine,
      highlightTodos: highlightTodos ?? this.highlightTodos,
      styleLint: styleLint ?? this.styleLint,
      highlightOccurrences: highlightOccurrences ?? this.highlightOccurrences,
      rainbowBrackets: rainbowBrackets ?? this.rainbowBrackets,
      minimap: minimap ?? this.minimap,
      minimapCompact: minimapCompact ?? this.minimapCompact,
      stickyScroll: stickyScroll ?? this.stickyScroll,
      inlineDiff: inlineDiff ?? this.inlineDiff,
      formatOnSave: formatOnSave ?? this.formatOnSave,
      trimOnSave: trimOnSave ?? this.trimOnSave,
      consoleHeight: consoleHeight ?? this.consoleHeight,
      lintGrouped: lintGrouped ?? this.lintGrouped,
      lintCollapsed: lintCollapsed ?? this.lintCollapsed,
      enableFolding: enableFolding ?? this.enableFolding,
      useTabs: useTabs ?? this.useTabs,
      tabSize: tabSize ?? this.tabSize,
      autoIndent: autoIndent ?? this.autoIndent,
      pasteReindent: pasteReindent ?? this.pasteReindent,
      pasteStripLineNumbers: pasteStripLineNumbers ?? this.pasteStripLineNumbers,
      pinchZoom: pinchZoom ?? this.pinchZoom,
      magnifier: magnifier ?? this.magnifier,
      autoPair: autoPair ?? this.autoPair,
      autoCommentContinue: autoCommentContinue ?? this.autoCommentContinue,
      closingBraceHints: closingBraceHints ?? this.closingBraceHints,
      regionFolding: regionFolding ?? this.regionFolding,
      aiInlineAuto: aiInlineAuto ?? this.aiInlineAuto,
      enabledLangs: enabledLangs ?? this.enabledLangs,
      hiddenMenu: hiddenMenu ?? this.hiddenMenu,
      floatMenu: floatMenu ?? this.floatMenu,
      hideSingleSpace: hideSingleSpace ?? this.hideSingleSpace,
      softWrapArrow: softWrapArrow ?? this.softWrapArrow,
      enterSuggestion: enterSuggestion ?? this.enterSuggestion,
      suggestionMaxHeight: suggestionMaxHeight ?? this.suggestionMaxHeight,
      shortcutBar: shortcutBar ?? this.shortcutBar,
      symbolBar: symbolBar ?? this.symbolBar,
      cursorBar: cursorBar ?? this.cursorBar,
      statusBarTop: statusBarTop ?? this.statusBarTop,
      checkFileModified: checkFileModified ?? this.checkFileModified,
      confirmExitTwice: confirmExitTwice ?? this.confirmExitTwice,
      newFileKeepPrefs: newFileKeepPrefs ?? this.newFileKeepPrefs,
      autoPageSize: autoPageSize ?? this.autoPageSize,
      encodingName: encodingName ?? this.encodingName,
      editorColorPreset: editorColorPreset ?? this.editorColorPreset,
    );
  }

  Map<String, dynamic> toJson() => {
        'fontSize': fontSize,
        'lineHeight': lineHeight,
        'showGutter': showGutter,
        'gutterDivider': gutterDivider,
        'guideLines': guideLines,
        'highlightCurrentLine': highlightCurrentLine,
        'highlightTodos': highlightTodos,
        'styleLint': styleLint,
        'highlightOccurrences': highlightOccurrences,
        'rainbowBrackets': rainbowBrackets,
        'minimap': minimap,
        'minimapCompact': minimapCompact,
        'stickyScroll': stickyScroll,
        'inlineDiff': inlineDiff,
        'formatOnSave': formatOnSave,
        'trimOnSave': trimOnSave,
        'consoleHeight': consoleHeight,
        'lintGrouped': lintGrouped,
        'lintCollapsed': lintCollapsed,
        'enableFolding': enableFolding,
        'useTabs': useTabs,
        'tabSize': tabSize,
        'autoIndent': autoIndent,
        'pasteReindent': pasteReindent,
        'pasteStripLineNumbers': pasteStripLineNumbers,
        'pinchZoom': pinchZoom,
        'magnifier': magnifier,
        'autoPair': autoPair,
        'autoCommentContinue': autoCommentContinue,
        'closingBraceHints': closingBraceHints,
        'regionFolding': regionFolding,
        'aiInlineAuto': aiInlineAuto,
        'enabledLangs': enabledLangs,
        'hiddenMenu': hiddenMenu,
        'floatMenu': floatMenu,
        'hideSingleSpace': hideSingleSpace,
        'softWrapArrow': softWrapArrow,
        'enterSuggestion': enterSuggestion,
        'suggestionMaxHeight': suggestionMaxHeight,
        'shortcutBar': shortcutBar,
        'symbolBar': symbolBar,
        'cursorBar': cursorBar,
        'statusBarTop': statusBarTop,
        'checkFileModified': checkFileModified,
        'confirmExitTwice': confirmExitTwice,
        'newFileKeepPrefs': newFileKeepPrefs,
        'autoPageSize': autoPageSize,
        'encodingName': encodingName,
        'editorColorPreset': editorColorPreset,
      };

  static List<String> _strList(dynamic v) {
    if (v is List) return v.whereType<String>().toList();
    return const <String>[];
  }

  static TextEditorPrefs fromJson(Map<String, dynamic> json) {
    return TextEditorPrefs(
      fontSize: (json['fontSize'] as num?)?.toDouble() ?? 13,
      lineHeight: (json['lineHeight'] as num?)?.toDouble() ?? 1.0,
      showGutter: json['showGutter'] as bool? ?? true,
      gutterDivider: json['gutterDivider'] as bool? ?? false,
      guideLines: json['guideLines'] as bool? ?? false,
      highlightCurrentLine: json['highlightCurrentLine'] as bool? ?? true,
      highlightTodos: json['highlightTodos'] as bool? ?? true,
      styleLint: json['styleLint'] as bool? ?? false,
      highlightOccurrences: json['highlightOccurrences'] as bool? ?? true,
      rainbowBrackets: json['rainbowBrackets'] as bool? ?? true,
      minimap: json['minimap'] as bool? ?? true,
      minimapCompact: json['minimapCompact'] as bool? ?? false,
      stickyScroll: json['stickyScroll'] as bool? ?? true,
      inlineDiff: json['inlineDiff'] as bool? ?? true,
      formatOnSave: json['formatOnSave'] as bool? ?? false,
      trimOnSave: json['trimOnSave'] as bool? ?? false,
      consoleHeight: (json['consoleHeight'] as num?)?.toDouble() ?? 232,
      lintGrouped: json['lintGrouped'] as bool? ?? false,
      lintCollapsed: json['lintCollapsed'] as bool? ?? false,
      enableFolding: json['enableFolding'] as bool? ?? true,
      useTabs: json['useTabs'] as bool? ?? false,
      tabSize: (json['tabSize'] as num?)?.toInt() ?? 4,
      autoIndent: json['autoIndent'] as bool? ?? true,
      pasteReindent: json['pasteReindent'] as bool? ?? true,
      pasteStripLineNumbers: json['pasteStripLineNumbers'] as bool? ?? true,
      pinchZoom: json['pinchZoom'] as bool? ?? true,
      magnifier: json['magnifier'] as bool? ?? false,
      autoPair: json['autoPair'] as bool? ?? true,
      autoCommentContinue: json['autoCommentContinue'] as bool? ?? true,
      closingBraceHints: json['closingBraceHints'] as bool? ?? true,
      regionFolding: json['regionFolding'] as bool? ?? true,
      aiInlineAuto: json['aiInlineAuto'] as bool? ?? false,
      enabledLangs: _strList(json['enabledLangs']),
      hiddenMenu: _strList(json['hiddenMenu']),
      floatMenu: json['floatMenu'] == null ? defaultFloatMenu : _strList(json['floatMenu']),
      hideSingleSpace: json['hideSingleSpace'] as bool? ?? false,
      softWrapArrow: json['softWrapArrow'] as bool? ?? false,
      enterSuggestion: json['enterSuggestion'] as bool? ?? false,
      suggestionMaxHeight:
          (json['suggestionMaxHeight'] as num?)?.toDouble() ?? 400,
      shortcutBar: json['shortcutBar'] as bool? ?? true,
      symbolBar: json['symbolBar'] as bool? ?? false,
      cursorBar: json['cursorBar'] as bool? ?? false,
      statusBarTop: json['statusBarTop'] as bool? ?? false,
      checkFileModified: json['checkFileModified'] as bool? ?? false,
      confirmExitTwice: json['confirmExitTwice'] as bool? ?? false,
      newFileKeepPrefs: json['newFileKeepPrefs'] as bool? ?? true,
      autoPageSize: (json['autoPageSize'] as num?)?.toInt() ?? 0,
      encodingName: json['encodingName'] as String? ?? 'UTF-8',
      editorColorPreset: json['editorColorPreset'] as String? ?? 'auto',
    );
  }
}

/// 全局编辑器偏好：一个可监听的值，编辑器与设置页共用。
class TextEditorPrefsStore {
  TextEditorPrefsStore._();

  static const String _key = 'text_editor_prefs_v1';

  static final ValueNotifier<TextEditorPrefs> notifier =
      ValueNotifier(const TextEditorPrefs());

  static bool _loaded = false;

  static Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final raw = await SharedPreferencesAsync().getString(_key);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        notifier.value = TextEditorPrefs.fromJson(decoded);
      }
    } catch (_) {
      // 读取失败保持默认。
    }
  }

  static Future<void> update(TextEditorPrefs prefs) async {
    notifier.value = prefs;
    try {
      await SharedPreferencesAsync().setString(_key, jsonEncode(prefs.toJson()));
    } catch (_) {
      // 落盘失败不影响本次会话。
    }
  }
}
