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

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:code_forge/code_forge.dart';
import 'package:proxypin/native/rust_diff.dart';
import 'package:proxypin/ui/component/multi_window_compat.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:proxypin/ui/component/editor_theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/network/http/content_type.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/ui/component/json/json_viewer.dart' as proxy_json;
import 'package:proxypin/ui/component/json/theme.dart';
import 'package:proxypin/ui/component/invisible_char_highlighter.dart';
import 'package:proxypin/ui/component/search/finder.dart';
import 'package:proxypin/ui/component/tool_action_bar.dart';
import 'package:proxypin/ui/component/lint_binding.dart';
import 'package:proxypin/ui/component/snippet_bar.dart';
import 'package:proxypin/utils/lang.dart' show stripLeadingBom;
import 'package:proxypin/utils/highlight_languages.dart';
import 'package:proxypin/utils/tool_snippets.dart';
import 'package:proxypin/utils/code_keywords.dart';
import 'package:proxypin/utils/code_lint.dart';
import 'package:proxypin/utils/smart_completion.dart';
import 'package:proxypin/utils/smart_suggestions.dart';
import 'package:proxypin/utils/platform.dart';
import 'package:share_plus/share_plus.dart';
import 'package:proxypin/utils/suggestion_stats.dart';

/// JSON 查看 / 格式化工具
/// @author Hongen Wang
class JsonViewerPage extends StatefulWidget {
  final String? windowId;
  final String? initialText;

  const JsonViewerPage({super.key, this.windowId, this.initialText});

  @override
  State<JsonViewerPage> createState() => _JsonViewerPageState();
}

class _JsonViewerPageState extends State<JsonViewerPage> with SingleTickerProviderStateMixin {
  late final CodeForgeController _controller;

  late final LintBinding _lintBinding = LintBinding();

  void _onLintChanged() {
    _lintBinding.schedule(_controller, langLabel: 'JSON', langKey: 'json');
  }
  late final FindController _find;
  late final TabController _tabs;

  dynamic _parsed;

  /// 树视图解析中（大 JSON 走 isolate，避免卡主线程）
  bool _parsing = false;

  /// 解析轮次号：只有最新一轮的结果才允许写回状态。
  /// isolate 往返期间用户又改了文本时，上一次的结果必须丢弃，
  /// 否则慢的那次「先发后到」会把新的树视图 / 错误信息覆盖掉。
  int _parseSeq = 0;

  /// 小于这个长度直接同步解析；超过则丢 isolate（主线程 jsonDecode 会掉帧）
  static const int _treeSyncParseLimit = 262144;

  /// 树视图节点上限：超过就不建树（全量构建几万个 widget 必卡死），
  /// 按节点数而不是文本长度判断，结构简单的超大 JSON 依然能看
  static const int _treeNodeLimit = 200000;

  String? _parseError;

  /// `_parsed` 对应的源文本快照；
  String? _parsedSource;

  /// 编辑器自动换行；CodeForge 的 lineWrap 是 late final，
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
    _controller.extraSuggestions = on ? CodeKeywords.json : const <String>[];
    _controller.contextSuggestionProvider = on
        ? (ctx) {
            final words = SmartSuggestions.suggest(
              language: 'JSON',
              key: 'json',
              documentText: ctx.documentText,
              linePrefix: ctx.linePrefix,
              prefix: ctx.prefix,
              cursorOffset: ctx.cursorOffset,
            );
            if (words.isEmpty) return words;
            // 无输入时的联想曝光计数 + 按「这个人常用的词」重排。
            if (ctx.prefix.isEmpty) SuggestionStats.recordShown('JSON', words);
            return SuggestionStats.rank('JSON', words);
          }
        : null;
    _controller.onSuggestionAccepted =
        on ? (accepted, _) => SuggestionStats.recordAccepted('JSON', accepted) : null;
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
    _controller.addListener(_onLintChanged);
    _lintBinding.schedule(_controller, langLabel: 'JSON', langKey: 'json');
    _tabs = TabController(length: 2, vsync: this);

    if (Platforms.isDesktop() && widget.windowId != null) {
      HardwareKeyboard.instance.addHandler(_onKeyEvent);
    }
    _tabs.addListener(() {
      if (_tabs.index == 1) {
        unawaited(_reparse());
      }
    });
  }

  @override
  void dispose() {
    SmartCompletion.enabled.removeListener(_onSmartChanged);
    _controller.removeListener(_onLintChanged);
    _lintBinding.dispose();
    _find.dispose();
    _controller.dispose();
    _tabs.dispose();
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

  Future<void> _reparse() async {
    final text = _controller.text.trim();
    if (text == _parsedSource && !_parsing) return;
    _parsedSource = text;
    final seq = ++_parseSeq;

    if (text.isEmpty) {
      if (_parsed != null || _parseError != null || _parsing) {
        setState(() {
          _parsed = null;
          _parseError = null;
          _parsing = false;
        });
      }
      return;
    }

    // 大 JSON：解析 + 节点计数丢到 isolate，主线程掉帧都在这段
    if (text.length > _treeSyncParseLimit) {
      setState(() => _parsing = true);
      final result = await compute(_parseJsonForTree, text);
      if (!mounted) return;
      // isolate 往返期间用户又改了文本：本次结果已经过期，直接丢弃
      // （旧实现无条件写回，慢的那次先发后到会把新的树视图 / 错误信息冲掉）。
      if (seq != _parseSeq) return;
      if (result['ok'] != true) {
        setState(() {
          _parsed = null;
          _parsing = false;
          _parseError = result['error']?.toString();
        });
        return;
      }
      final nodes = (result['nodes'] as int?) ?? 0;
      setState(() {
        _parsing = false;
        if (nodes > _treeNodeLimit) {
          _parsed = null;
          _parseError = localizations.jsonTreeTooManyNodes(nodes);
        } else {
          _parsed = result['value'];
          _parseError = null;
        }
      });
      return;
    }

    try {
      final value = jsonDecode(text);
      final nodes = _jsonNodeCount(value);
      setState(() {
        // 同步路径本来就是「当前最新结果」，顺手把残留的 parsing 标记清掉：
        // 否则上一次 isolate 解析被 seq 判为过期后，_parsing 会永远停在 true。
        _parsing = false;
        if (nodes > _treeNodeLimit) {
          _parsed = null;
          _parseError = localizations.jsonTreeTooManyNodes(nodes);
        } else {
          _parsed = value;
          _parseError = null;
        }
      });
    } on FormatException catch (e, st) {
      logger.w('JSON parse error: ${e.message} at ${e.offset}', error: e, stackTrace: st);
      // 失败时清掉旧的解析结果，让树视图显示错误
      setState(() {
        _parsing = false;
        _parsed = null;
        _parseError = e.toString();
      });
    }
  }

  // ---------- 操作 ----------
  Future<void> _format() async {
    final text = _controller.text;
    if (text.trim().isEmpty) return;
    // 大 JSON 在主线程 jsonDecode + 重新编码会把 UI 卡住几百毫秒，挪到 isolate。
    if (text.length > 262144) {
      final pretty = await compute(_prettyJsonIsolate, text);
      if (pretty == null) {
        _toast('${localizations.fail}: invalid JSON');
        return;
      }
      if (mounted && pretty != _controller.text) _controller.text = pretty;
      return;
    }
    try {
      final s = stripLeadingBom(text);
      final pretty = RustDiff.jsonFormat(s, pretty: true) ?? const JsonEncoder.withIndent('  ').convert(jsonDecode(s));
      if (pretty != text) _controller.text = pretty;
    } on FormatException catch (e) {
      _toast('${localizations.fail}: $e');
    }
  }

  Future<void> _compact() async {
    final text = _controller.text;
    if (text.trim().isEmpty) return;
    if (text.length > 262144) {
      final compact = await compute(_compactJsonIsolate, text);
      if (compact == null) {
        _toast('${localizations.fail}: invalid JSON');
        return;
      }
      if (mounted && compact != _controller.text) _controller.text = compact;
      return;
    }
    try {
      final s = stripLeadingBom(text);
      final compact = RustDiff.jsonFormat(s, pretty: false) ?? jsonEncode(jsonDecode(s));
      if (compact != text) _controller.text = compact;
    } on FormatException catch (e) {
      _toast('${localizations.fail}: $e');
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
    // 切到 Tree tab 时再 reparse；这里直接清掉缓存让树视图立即显示空状态
    setState(() {
      _parsed = null;
      _parseError = null;
      _parsedSource = '';
    });
  }

  Future<void> _openFile() async {
    String? path;
    try {
      final picked = await FilePicker.pickFile(type: FileType.any);
      path = picked?.path;
    } catch (_) {
      // 某些平台 (e.g. Linux) custom + extensions 可能抛错，回退到任意类型
      final picked = await FilePicker.pickFile();
      path = picked?.path;
    }

    if (path == null) return;
    try {
      final content = await File(path).readAsString();
      // 读文件期间页面可能已被关闭：dispose() 里已经释放了 _controller，
      // 此时再赋值会抛 "used after being disposed"。
      if (!mounted) return;
      _controller.text = content;
    } catch (e) {
      _toast('${localizations.fail}: $e');
    }
  }

  Future<void> _download() async {
    final text = _controller.text;
    if (text.isEmpty) return;

    if (Platforms.isMobile()) {
      // 手机端通过系统分享面板让用户选择保存位置
      final file = XFile.fromData(utf8.encode(text), mimeType: 'application/json');
      RenderBox? box;
      if (await Platforms.isIpad() && mounted) {
        box = context.findRenderObject() as RenderBox?;
      }
      await SharePlus.instance.share(
          ShareParams(files: [file], fileNameOverrides: const ['data.json'], sharePositionOrigin: box?.paintBounds));
      return;
    }

    final saved = await FilePicker.saveFile(fileName: 'data.json', bytes: utf8.encode(text));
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
    final body = Column(children: [
      _toolbar(),
      AnimatedBuilder(
        animation: _tabs,
        builder: (_, __) => ToolPillTabs(
          labels: [localizations.text, 'Tree'],
          icons: const [Icons.article_outlined, Icons.account_tree_outlined],
          index: _tabs.index,
          onChanged: (i) {
            if (i != _tabs.index) _tabs.animateTo(i);
          },
        ),
      ),
      Expanded(
        // 用 IndexedStack 让两个视图同时挂载，切回 Text 时编辑器不会丢光标 / 滚动位置
        child: AnimatedBuilder(
          animation: _tabs,
          builder: (_, __) => IndexedStack(
            index: _tabs.index,
            children: [
              _textView(),
              _treeView(),
            ],
          ),
        ),
      ),
      _snippetBar(),
      AnimatedBuilder(
        animation: _find,
        builder: (_, __) => FindPanelView(controller: _find),
      ),
    ]);

    if (widget.windowId != null && Platform.isWindows) {
      return Scaffold(
        body: body,
      );
    }

    return Scaffold(
      appBar: PreferredSize(
        preferredSize: Platforms.isDesktop() ? const Size.fromHeight(23) : const Size.fromHeight(36),
        child: AppBar(
            title: Text(localizations.jsonViewer,
                style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500)),
            centerTitle: true),
      ),
      body: body,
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
          onPressed: () => _lintBinding.schedule(_controller, langLabel: 'JSON', langKey: 'json'),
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
      scope: 'json',
      defaults: ToolSnippetDefaults.json,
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
          key: ValueKey('json-editor-${SmartCompletion.enabled.value}-$_wrap'),
          controller: _controller,
          lineWrap: _wrap,
          language: HighlightLanguages.getLanguage(ContentType.json),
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

  Widget _treeView() {
    if (_parseError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.error_outline, size: 18, color: Theme.of(context).colorScheme.error),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  '${localizations.fail}: $_parseError',
                  style: TextStyle(color: Theme.of(context).colorScheme.error, height: 1.4),
                  textAlign: TextAlign.start,
                ),
              ),
            ],
          ),
        ),
      );
    }
    if (_parsing) {
      return const Center(
        child: SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)),
      );
    }
    if (_parsed == null) {
      return Center(
        child: Text(
          localizations.jsonViewerEmptyHint,
          style: TextStyle(color: Theme.of(context).hintColor),
        ),
      );
    }
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.fromLTRB(8, 2, 8, 8),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.6)),
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(10),
        child: SelectionArea(child: proxy_json.JsonViewer(_parsed, colorTheme: ColorTheme.of(context))),
      ),
    );
  }
}

/// isolate 入口：解析 JSON 并统计节点数。
/// 返回 Map（异常不能跨 isolate 传），value 为解码结果。
Map<String, dynamic> _parseJsonForTree(String text) {
  try {
    final value = jsonDecode(text);
    return {'ok': true, 'value': value, 'nodes': _jsonNodeCount(value)};
  } on FormatException catch (e) {
    return {'ok': false, 'error': '${e.message} at ${e.offset}'};
  }
}

/// 统计 JSON 节点数（迭代实现，避免深嵌套爆栈）。超过 20 万即提前返回。
int _jsonNodeCount(Object? root, {int limit = 200001}) {
  var count = 0;
  final stack = <Object?>[root];
  while (stack.isNotEmpty) {
    final value = stack.removeLast();
    if (++count >= limit) return count;
    if (value is Map) {
      stack.addAll(value.values);
    } else if (value is List) {
      stack.addAll(value);
    }
  }
  return count;
}

/// isolate 入口：美化 JSON。解析失败返回 null（异常不能跨 isolate 传）。
String? _prettyJsonIsolate(String text) {
  final s = stripLeadingBom(text);
  final fast = RustDiff.jsonFormat(s, pretty: true);
  if (fast != null) return fast;
  try {
    return const JsonEncoder.withIndent('  ').convert(jsonDecode(s));
  } catch (_) {
    return null;
  }
}

/// isolate 入口：压缩 JSON。
String? _compactJsonIsolate(String text) {
  final s = stripLeadingBom(text);
  final fast = RustDiff.jsonFormat(s, pretty: false);
  if (fast != null) return fast;
  try {
    return jsonEncode(jsonDecode(s));
  } catch (_) {
    return null;
  }
}
