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
import 'dart:io';

import 'package:code_forge/code_forge.dart';
import 'package:proxypin/ui/component/multi_window_compat.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:proxypin/ui/component/editor_theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/network/http/content_type.dart';
import 'package:proxypin/ui/component/invisible_char_highlighter.dart';
import 'package:proxypin/ui/component/search/finder.dart';
import 'package:proxypin/ui/component/tool_action_bar.dart';
import 'package:proxypin/utils/code_lint.dart';
import 'package:proxypin/ui/component/lint_binding.dart';
import 'package:proxypin/ui/component/snippet_bar.dart';
import 'package:proxypin/utils/highlight_languages.dart';
import 'package:proxypin/utils/tool_snippets.dart';
import 'package:proxypin/utils/code_keywords.dart';
import 'package:proxypin/utils/smart_completion.dart';
import 'package:proxypin/utils/smart_suggestions.dart';
import 'package:proxypin/utils/platform.dart';
import 'package:share_plus/share_plus.dart';
import 'package:xml/xml.dart';
import 'package:proxypin/utils/suggestion_stats.dart';

/// XML 查看 / 格式化工具
/// 跟 [JsonViewerPage] 风格一致，但只有文本视图：
/// XML 缺少现成的 tree 组件，且通常嵌套不深，编辑器配合美化已经够用。
///
/// @author Hongen Wang
class XmlViewerPage extends StatefulWidget {
  final String? windowId;
  final String? initialText;

  const XmlViewerPage({super.key, this.windowId, this.initialText});

  @override
  State<XmlViewerPage> createState() => _XmlViewerPageState();
}

class _XmlViewerPageState extends State<XmlViewerPage> {
  late final CodeForgeController _controller;

  late final LintBinding _lintBinding = LintBinding();

  void _onLintChanged() {
    _lintBinding.schedule(_controller, langLabel: 'XML', langKey: 'xml');
  }
  late final FindController _find;

  /// 编辑器自动换行；CodeForge 的 lineWrap 是 late final，切换需要靠新的 key 重建组件，
  /// controller 在本 State 持有，重建不会丢文本与撤销栈。
  bool _wrap = true;

  /// 不可见字符（空格 / 控制字符 / Unicode 特殊字符）可视化
  final InvisibleCharHighlighter _invisible = InvisibleCharHighlighter();

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  /// 开关变化时重建候选来源（文档词之外的部分）。
  void _onSmartChanged() {
    if (mounted) setState(_applySmart);
  }

  void _applySmart() {
    final on = SmartCompletion.enabled.value;
    _controller.extraSuggestions = on ? CodeKeywords.xml : const <String>[];
    _controller.contextSuggestionProvider = on
        ? (ctx) {
            final words = SmartSuggestions.suggest(
              language: 'XML / HTML',
              key: 'xml',
              documentText: ctx.documentText,
              linePrefix: ctx.linePrefix,
              prefix: ctx.prefix,
              cursorOffset: ctx.cursorOffset,
            );
            if (words.isEmpty) return words;
            // 无输入时的联想曝光计数 + 按「这个人常用的词」重排。
            if (ctx.prefix.isEmpty) SuggestionStats.recordShown('XML / HTML', words);
            return SuggestionStats.rank('XML / HTML', words);
          }
        : null;
    _controller.onSuggestionAccepted =
        on ? (accepted, _) => SuggestionStats.recordAccepted('XML / HTML', accepted) : null;
  }

  @override
  void initState() {
    super.initState();
    _controller = CodeForgeController()..text = widget.initialText ?? '';
    _find = FindController(_controller);
    // 智能预测：文档词 + 语言关键字 + 按光标上下文 / 代码格式推断的候选。
    SmartCompletion.load();
    SmartCompletion.enabled.addListener(_onSmartChanged);
    _applySmart();
    // 语法检查要挂上 controller 监听才会随输入自动重跑：
    // 以前只在 dispose 里 removeListener、却没有 addListener，也没有首次 schedule，
    // 于是 XML 语法检查永远不会自动触发（只有手点刷新按钮才出结果）。
    _controller.addListener(_onLintChanged);
    _lintBinding.schedule(_controller, langLabel: 'XML', langKey: 'xml');

    if (Platforms.isDesktop() && widget.windowId != null) {
      HardwareKeyboard.instance.addHandler(_onKeyEvent);
    }
  }

  @override
  void dispose() {
    SmartCompletion.enabled.removeListener(_onSmartChanged);
    _controller.removeListener(_onLintChanged);
    _lintBinding.dispose();
    _find.dispose();
    _controller.dispose();
    if (Platforms.isDesktop() && widget.windowId != null) {
      HardwareKeyboard.instance.removeHandler(_onKeyEvent);
    }
    super.dispose();
  }

  bool _onKeyEvent(KeyEvent event) {
    if (widget.windowId == null) return false;
    if ((HardwareKeyboard.instance.isMetaPressed || HardwareKeyboard.instance.isControlPressed) &&
        event.logicalKey == LogicalKeyboardKey.keyW) {
      HardwareKeyboard.instance.removeHandler(_onKeyEvent);
      WindowController.fromWindowId(widget.windowId!).close();
      return true;
    }
    return false;
  }

  // ---------- 操作 ----------

  /// 不复用 [XML.pretty]：那个工具吞掉解析错误，我们这里希望失败有反馈。
  Future<void> _format() async {
    final text = _controller.text;
    if (text.trim().isEmpty) return;
    // 大 XML 建树 + 重新序列化很贵，超过 256KB 挪到 isolate。
    if (text.length > 262144) {
      final pretty = await compute(_prettyXmlIsolate, text);
      if (pretty == null) {
        _toast('${localizations.fail}: invalid XML');
        return;
      }
      if (mounted && pretty != _controller.text) _controller.text = pretty;
      return;
    }
    try {
      final pretty = XmlDocument.parse(text).toXmlString(pretty: true, indent: '  ');
      if (pretty != text) _controller.text = pretty;
    } on XmlException catch (e) {
      _toast('${localizations.fail}: ${e.message}');
    }
  }

  /// 压缩 XML（去掉缩进 / 换行）—— 与 JSON 页的「压缩」对称。
  Future<void> _compact() async {
    final text = _controller.text;
    if (text.trim().isEmpty) return;
    if (text.length > 262144) {
      final compact = await compute(_compactXmlIsolate, text);
      if (compact == null) {
        _toast('${localizations.fail}: invalid XML');
        return;
      }
      if (mounted && compact != _controller.text) _controller.text = compact;
      return;
    }
    try {
      final compact = XmlDocument.parse(text).toXmlString(pretty: false);
      if (compact != text) _controller.text = compact;
    } on XmlException catch (e) {
      _toast('${localizations.fail}: ${e.message}');
    }
  }

  void _copy() {
    final text = _controller.text;
    if (text.isEmpty) return;
    Clipboard.setData(ClipboardData(text: text));
    _toast(localizations.copied);
  }

  void _clear() {
    if (_controller.text.isEmpty) return;
    _controller.text = '';
  }

  Future<void> _openFile() async {
    String? path;
    try {
      final picked = await FilePicker.pickFile(type: FileType.any);
      path = picked?.path;
    } catch (_) {
      // 某些平台（e.g. Linux）custom + extensions 可能抛错，回退到任意类型
      final picked = await FilePicker.pickFile();
      path = picked?.path;
    }

    if (path == null) return;
    try {
      final content = await File(path).readAsString();
      _controller.text = content;
    } catch (e) {
      _toast('${localizations.fail}: $e');
    }
  }

  Future<void> _download() async {
    final text = _controller.text;
    if (text.isEmpty) return;

    if (Platforms.isMobile()) {
      final file = XFile.fromData(utf8.encode(text), mimeType: 'application/xml');
      RenderBox? box;
      if (await Platforms.isIpad() && mounted) {
        box = context.findRenderObject() as RenderBox?;
      }
      await SharePlus.instance.share(
          ShareParams(files: [file], fileNameOverrides: const ['data.xml'], sharePositionOrigin: box?.paintBounds));
      return;
    }

    final saved = await FilePicker.saveFile(fileName: 'data.xml', bytes: utf8.encode(text));
    if (saved == null) return;
    if (mounted) _toast(localizations.saveSuccess);
  }

  void _toast(String msg) {
    if (!mounted) return;
    FlutterToastr.show(msg, context, duration: 3);
  }

  // ---------- UI ----------

  @override
  Widget build(BuildContext context) {
    bool isNewWindows = widget.windowId != null && Platform.isWindows;

    return Scaffold(
      appBar: isNewWindows
          ? null
          : PreferredSize(
              preferredSize: Platforms.isDesktop() ? const Size.fromHeight(23) : const Size.fromHeight(36),
              child: AppBar(
                title: Text(localizations.xmlViewer,
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500)),
                centerTitle: true,
              ),
            ),
      body: Column(children: [
        _toolbar(),
        Expanded(child: _textView()),
        _snippetBar(),
        AnimatedBuilder(
          animation: _find,
          builder: (_, __) => FindPanelView(controller: _find),
        ),
      ]),
    );
  }

  Widget _toolbar() {
    return ToolActionBar(children: [
      _iconBtn(ToolIcons.openFile, localizations.selectFile, _openFile),
      _iconBtn(ToolIcons.format, localizations.format, _format),
      _iconBtn(ToolIcons.compact, localizations.compact, _compact),
      _iconBtn(ToolIcons.wrap, localizations.wordWrap, () => setState(() => _wrap = !_wrap), selected: _wrap),
      AnimatedBuilder(
        animation: _find,
        builder: (_, __) => _iconBtn(ToolIcons.search, localizations.search, _toggleFind, selected: _find.isActive),
      ),
      _lintButton(),
      _iconBtn(ToolIcons.copy, localizations.copy, _copy),
      _iconBtn(ToolIcons.clear, localizations.clear, _clear),
      _iconBtn(ToolIcons.download, localizations.download, _download),
      _invisibleMenu(),
    ]);
  }

  /// 语法检查结果按钮：与其它工具按钮同尺寸，问题数以角标呈现。
  Widget _lintButton() {
    return ValueListenableBuilder<LintReport?>(
      valueListenable: _lintBinding.report,
      builder: (context, report, _) {
        final count = report?.diagnostics.length ?? 0;
        final Color accent = switch (report?.worst) {
          LintSeverity.error => Theme.of(context).colorScheme.error,
          LintSeverity.warning => Colors.orange,
          LintSeverity.info => Colors.blueGrey,
          null => Theme.of(context).colorScheme.primary,
        };
        return ToolActionButton(
          icon: count > 0 ? Icons.report_problem_outlined : Icons.check_circle_outline,
          tooltip: count > 0 ? '${localizations.editorLintIssues}: $count' : localizations.editorLintClean,
          onPressed: () => _lintBinding.schedule(_controller, langLabel: 'XML', langKey: 'xml'),
          badge: count > 0 ? count : null,
          accent: accent,
        );
      },
    );
  }

  /// 不可见字符可视化开关。
  Widget _invisibleMenu() {
    return PopupMenuButton<String>(
      tooltip: localizations.editorShowAsciiControl,
      padding: EdgeInsets.zero,
      position: PopupMenuPosition.under,
      // 与 ToolActionButton 同尺寸：命中区 48×48（视觉图标仍 20dp）。
      child: SizedBox(
        width: ToolActionMetrics.tapSize,
        height: ToolActionMetrics.tapSize,
        child: Center(
          child: Icon(
            ToolIcons.invisible,
            size: ToolActionMetrics.iconSize,
            color: (_invisible.showAscii || _invisible.showUnicode)
                ? Theme.of(context).colorScheme.onSecondaryContainer
                : Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ),
      onSelected: (value) {
        setState(() {
          if (value == 'ascii') {
            _invisible.setAscii(!_invisible.showAscii);
          } else if (value == 'unicode') {
            _invisible.setUnicode(!_invisible.showUnicode);
          } else if (value == 'smart') {
            SmartCompletion.setEnabled(!SmartCompletion.enabled.value).ignore();
          }
        });
      },
      itemBuilder: (context) => [
        CheckedPopupMenuItem(
          value: 'ascii',
          checked: _invisible.showAscii,
          child: Text(localizations.editorShowAsciiControl),
        ),
        CheckedPopupMenuItem(
          value: 'unicode',
          checked: _invisible.showUnicode,
          child: Text(localizations.editorShowUnicodeSpecial),
        ),
        const PopupMenuDivider(),
        CheckedPopupMenuItem(
          value: 'smart',
          checked: SmartCompletion.enabled.value,
          child: Text(localizations.smartCompletion),
        ),
      ],
    );
  }

  Widget _iconBtn(IconData icon, String tooltip, VoidCallback onTap, {bool selected = false}) {
    return ToolActionButton(icon: icon, tooltip: tooltip, onPressed: onTap, selected: selected);
  }

  /// 可滑动 / 可展开的快捷输入行。
  /// 打开搜索时默认收起（不展开替换行）。
  void _toggleFind() {
    if (!_find.isActive) _find.isReplaceMode = false;
    _find.toggleActive();
  }

  Widget _snippetBar() {
    return SnippetBar(
      scope: 'xml',
      defaults: ToolSnippetDefaults.xml,
      onInsert: _insertSnippet,
    );
  }

  /// 在当前光标处插入片段。
  void _insertSnippet(String insert) {
    final c = _controller;
    final text = c.text;
    final sel = c.selection;
    if (sel.isValid && !sel.isCollapsed) {
      c.text = text.replaceRange(sel.start, sel.end, insert);
      c.selection = TextSelection.collapsed(offset: sel.start + insert.length);
    } else {
      final offset = sel.isValid ? sel.start : text.length;
      c.text = text.replaceRange(offset, offset, insert);
      c.selection = TextSelection.collapsed(offset: offset + insert.length);
    }
  }

  Widget _textView() {
    // 背景/默认文字色跟着配色方案（editorThemeOf 统一处理），语法 token 色仍是 atom-one。
    final editorTheme = editorThemeOf(context);

    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 2, 8, 8),
      child: Container(
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: cs.surfaceContainerLow,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.6)),
        ),
        child: CodeForge(
          // CodeForge 的 lineWrap 是 late final，切换换行靠新 key 重建；
          // controller 在 State 里复用，文本不会丢。
          key: ValueKey('xml-editor-wrap-$_wrap-${SmartCompletion.enabled.value}'),
          controller: _controller,
          lineWrap: _wrap,
          language: HighlightLanguages.getLanguage(ContentType.xml),
          enableGuideLines: false,
          enableLocalSuggestions: SmartCompletion.enabled.value,
          invisibleChars: _invisible.style,
          editorTheme: editorTheme,
          textStyle: const TextStyle(fontSize: 13),
          findController: _find,
          selectionStyle: CodeSelectionStyle(cursorColor: Theme.of(context).colorScheme.primary),
        
          enableMinimap: false,),
      ),
    );
  }
}

/// isolate 入口：美化 XML。解析失败返回 null。
String? _prettyXmlIsolate(String text) {
  try {
    return XmlDocument.parse(text).toXmlString(pretty: true, indent: '  ');
  } catch (_) {
    return null;
  }
}

/// isolate 入口：压缩 XML（去掉缩进）。解析失败返回 null。
String? _compactXmlIsolate(String text) {
  try {
    return XmlDocument.parse(text).toXmlString(pretty: false);
  } catch (_) {
    return null;
  }
}
