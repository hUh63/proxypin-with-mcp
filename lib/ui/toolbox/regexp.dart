/*
 * Copyright 2024 Hongen Wang All rights reserved.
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

import 'package:proxypin/ui/component/multi_window_compat.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/ui/component/buttons.dart';
import 'package:proxypin/ui/component/snippet_manager.dart';
import 'package:proxypin/ui/component/text_field.dart';
import 'package:proxypin/ui/component/tool_action_bar.dart';
import 'package:proxypin/ui/toolbox/regexp_help.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/utils/platform.dart';
import 'package:proxypin/utils/regexp_util.dart';
import 'package:proxypin/utils/tool_snippets.dart';

///正则表达式工具
///@author Hongen Wang
class RegExpPage extends StatefulWidget {
  final String? windowId;

  const RegExpPage({super.key, this.windowId});

  @override
  State<StatefulWidget> createState() {
    return _RegExpPageState();
  }
}

class _RegExpPageState extends State<RegExpPage> {
  var pattern = TextEditingController();
  var input = HighlightTextEditingController();
  var replaceText = TextEditingController();
  String? resultInput;

  // 修饰符
  RegexpFlags _flags = const RegexpFlags();

  // 快捷插入条目（可自定义）
  List<ToolSnippet> _snippets = ToolSnippetDefaults.regexp;

  // 匹配状态
  RegExp? _regex;
  int _matchCount = 0;
  String? _patternError;
  List<CaptureGroup> _groups = const <CaptureGroup>[];

  bool _onMatch = false;

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  void initState() {
    super.initState();
    pattern.addListener(_scheduleRecompute);
    input.addListener(_scheduleRecompute);
    _loadSnippets();

    if (Platforms.isDesktop() && widget.windowId != null) {
      HardwareKeyboard.instance.addHandler(onKeyEvent);
    }
  }

  Future<void> _loadSnippets() async {
    final saved = await ToolSnippetStore.load('regexp');
    if (!mounted || saved == null) return;
    setState(() => _snippets = saved);
  }

  @override
  void dispose() {
    pattern.removeListener(_scheduleRecompute);
    input.removeListener(_scheduleRecompute);
    pattern.dispose();
    input.dispose();
    replaceText.dispose();
    if (Platforms.isDesktop() && widget.windowId != null) {
      HardwareKeyboard.instance.removeHandler(onKeyEvent);
    }
    super.dispose();
  }

  bool onKeyEvent(KeyEvent event) {
    if (widget.windowId == null) return false;
    if ((HardwareKeyboard.instance.isMetaPressed || HardwareKeyboard.instance.isControlPressed) &&
        event.logicalKey == LogicalKeyboardKey.keyW) {
      HardwareKeyboard.instance.removeHandler(onKeyEvent);
      WindowController.fromWindowId(widget.windowId!).close();
      return true;
    }

    return false;
  }

  // ---------- 匹配 ----------

  /// 输入时防抖，避免每个字符都重算高亮。
  void _scheduleRecompute() {
    if (_onMatch) return;
    _onMatch = true;
    Future.delayed(const Duration(milliseconds: 300), () {
      _onMatch = false;
      if (!mounted) return;
      _recompute();
    });
  }

  void _recompute() {
    final p = pattern.text;
    if (p.isEmpty) {
      input.highlightPattern = null;
      setState(() {
        _regex = null;
        _matchCount = 0;
        _patternError = null;
        _groups = const <CaptureGroup>[];
      });
      return;
    }

    try {
      final re = RegExp(p,
          caseSensitive: !_flags.ignoreCase,
          multiLine: _flags.multiLine,
          dotAll: _flags.dotAll,
          unicode: _flags.unicode);
      final matches = re.allMatches(input.text).toList();
      input.highlightPattern = re;
      setState(() {
        _regex = re;
        _patternError = null;
        _matchCount = matches.length;
        _groups = matches.isEmpty ? const <CaptureGroup>[] : captureGroupsOf(matches.first);
      });
    } on FormatException catch (e) {
      input.highlightPattern = null;
      setState(() {
        _regex = null;
        _patternError = e.message;
        _matchCount = 0;
        _groups = const <CaptureGroup>[];
      });
    }
  }

  void _setFlags(RegexpFlags next) {
    setState(() => _flags = next);
    _recompute();
  }

  // ---------- 快捷插入 ----------

  void _insertInto(TextEditingController ctl, String text) {
    // 快捷插入应该插在光标处（并替换已选中的片段）。
    // 原来无条件 ctl.text + text：光标在中间时会把片段甩到末尾，用户还得自己剪贴。
    final current = ctl.text;
    final sel = ctl.selection;
    final int start = sel.isValid ? sel.start.clamp(0, current.length) : current.length;
    final int end = sel.isValid ? sel.end.clamp(0, current.length) : current.length;
    final next = current.replaceRange(start, end, text);
    ctl.value = TextEditingValue(
        text: next, selection: TextSelection.collapsed(offset: start + text.length));
  }

  Future<void> _manageSnippets() async {
    final result = await showDialog<List<ToolSnippet>>(
      context: context,
      builder: (_) => SnippetManagerDialog(
        scope: 'regexp',
        items: _snippets,
        defaults: ToolSnippetDefaults.regexp,
      ),
    );
    if (result == null) return;
    if (!mounted) return;
    setState(() => _snippets = result);
    await ToolSnippetStore.save('regexp', result);
  }

  // ---------- 替换 ----------

  void _runReplace() {
    if (pattern.text.isEmpty) return;
    final re = _regex;
    if (re == null) {
      FlutterToastr.show(localizations.regexpInvalid(_patternError ?? ''), context, duration: 3);
      return;
    }
    final r = replaceWithExpansion(input.text, re, replaceText.text);
    setState(() {
      resultInput = r.text;
    });
    FlutterToastr.show(localizations.regexpReplaced(r.count), context, duration: 2);
  }

  /// 把替换结果写回测试数据，便于继续链式处理。
  void _applyResultToInput() {
    if (resultInput == null) return;
    setState(() {
      input.text = resultInput!;
      resultInput = null;
    });
    _recompute();
  }

  // ---------- UI ----------

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
        appBar: PreferredSize(
            preferredSize: const Size.fromHeight(50),
            child: AppBar(
                title: Text(localizations.regExp, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w500)),
                centerTitle: true)),
        resizeToAvoidBottomInset: false,
        body: Column(children: [
          ToolActionBar(children: [
            ToolActionButton(
              icon: Icons.menu_book_outlined,
              tooltip: localizations.regexpHelp,
              onPressed: () => Navigator.of(context)
                  .push(MaterialPageRoute(builder: (context) => const RegexpHelpPage())),
            ),
            ToolActionButton(
              icon: Icons.tune,
              tooltip: localizations.snippetManagerTitle,
              onPressed: _manageSnippets,
            ),
            ToolActionButton(
              icon: ToolIcons.clear,
              tooltip: localizations.clear,
              onPressed: pattern.text.isEmpty ? null : () => pattern.clear(),
            ),
          ]),
          Expanded(
            child: ListView(children: [
              ToolSectionCard(
                title: localizations.regexpPattern,
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  TextField(
                    controller: pattern,
                    minLines: 1,
                    maxLines: 3,
                    onTapOutside: (event) => FocusManager.instance.primaryFocus?.unfocus(),
                    decoration: decoration(context,
                        hintText: localizations.regexpPatternHint,
                        suffixIcon: IconButton(
                            tooltip: localizations.clear,
                            icon: const Icon(Icons.clear),
                            onPressed: () => pattern.clear())),
                  ),
                  const SizedBox(height: 6),
                  _modifierRow(),
                  const SizedBox(height: 6),
                  _quickPatternBar(),
                  _snippetBar(),
                ]),
              ),
              ToolSectionCard(
                title: localizations.testData,
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  _matchStatus(),
                  const SizedBox(height: 6),
                  TextField(
                    controller: input,
                    minLines: 5,
                    maxLines: 8,
                    onTapOutside: (event) => FocusManager.instance.primaryFocus?.unfocus(),
                    decoration: decoration(context, hintText: localizations.enterMatchData),
                  ),
                ]),
              ),
              ToolSectionCard(
                title: localizations.regexpReplaceText,
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Row(children: [
                    Expanded(
                      child: TextField(
                        controller: replaceText,
                        onTapOutside: (event) => FocusManager.instance.primaryFocus?.unfocus(),
                        decoration: decoration(context, hintText: localizations.regexpReplaceHint),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                        onPressed: _runReplace,
                        style: Buttons.buttonStyle,
                        icon: const Icon(Icons.play_arrow_rounded, size: 18),
                        label: Text(localizations.commonRun, style: const TextStyle(fontSize: 12.5))),
                  ]),
                  const SizedBox(height: 6),
                  _replaceHelperRow(),
                ]),
              ),
              if (resultInput != null)
                ToolSectionCard(
                  title: localizations.regexpResult,
                  margin: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                  trailing: ToolActionBar(children: [
                    ToolActionButton(
                      icon: ToolIcons.copy,
                      tooltip: localizations.copy,
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: resultInput!));
                        FlutterToastr.show(localizations.copied, context, duration: 3);
                      },
                    ),
                    ToolActionButton(
                      icon: Icons.input_outlined,
                      tooltip: localizations.regexpApplyToInput,
                      onPressed: _applyResultToInput,
                    ),
                  ]),
                  child: Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      border: Border.all(color: cs.outlineVariant),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: SelectableText.rich(
                      showCursor: true,
                      TextSpan(
                        children: _buildHighlightedText(),
                        style: Theme.of(context).textTheme.bodyLarge,
                      ),
                    ),
                  ),
                ),
            ]),
          ),
        ]));
  }

  /// i / m / s / u 修饰符开关：自适应换行，窄屏不溢出。
  Widget _modifierRow() {
    final cs = Theme.of(context).colorScheme;
    Widget chip(String label, bool selected, VoidCallback onTap) {
      return FilterChip(
        label: Text(label, style: const TextStyle(fontSize: 12, fontFamily: 'monospace')),
        selected: selected,
        visualDensity: VisualDensity.compact,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        onSelected: (_) => onTap(),
        side: BorderSide(color: selected ? cs.primary : cs.outlineVariant),
      );
    }

    return Wrap(spacing: 6, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
      Text('${localizations.regexpModifiers}:',
          style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
      chip('i', _flags.ignoreCase, () => _setFlags(_flags.copyWith(ignoreCase: !_flags.ignoreCase))),
      chip('m', _flags.multiLine, () => _setFlags(_flags.copyWith(multiLine: !_flags.multiLine))),
      chip('s', _flags.dotAll, () => _setFlags(_flags.copyWith(dotAll: !_flags.dotAll))),
      chip('u', _flags.unicode, () => _setFlags(_flags.copyWith(unicode: !_flags.unicode))),
    ]);
  }

  /// 常用正则片段：横向滚动，窄屏不堆叠挤压。
  Widget _quickPatternBar() {
    final items = <(String, String)>[
      (localizations.regexpDigits, r'\d+'),
      (localizations.regexpLetters, r'[a-zA-Z]+'),
      (localizations.regexpAlphanumeric, r'[a-zA-Z0-9]+'),
      (localizations.regexpEmail, r'\w+@\w+\.\w+'),
      ('URL', r'(https?|ftp)://[^\s/$.?#].[^\s]*'),
      (localizations.regexpDate, r'\d{4}-\d{2}-\d{2}'),
    ];
    return SizedBox(
      height: 36,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: items.length,
        separatorBuilder: (_, __) => const SizedBox(width: 6),
        itemBuilder: (context, i) => ActionChip(
          label: Text(items[i].$1, style: const TextStyle(fontSize: 12)),
          visualDensity: VisualDensity.compact,
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          onPressed: () => _insertInto(pattern, items[i].$2),
        ),
      ),
    );
  }

  /// 可自定义的元字符 / 片段快捷插入条。
  Widget _snippetBar() {
    if (_snippets.isEmpty) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.only(top: 4),
      height: 38,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: _snippets.length,
        separatorBuilder: (_, __) => const SizedBox(width: 6),
        itemBuilder: (context, i) {
          final s = _snippets[i];
          return ActionChip(
            label: Text(s.label, style: const TextStyle(fontSize: 12, fontFamily: 'monospace')),
            visualDensity: VisualDensity.compact,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            onPressed: () => _insertInto(pattern, s.insert),
          );
        },
      ),
    );
  }

  /// 替换框专用符号（插入到替换表达式）。
  Widget _replaceHelperRow() {
    final cs = Theme.of(context).colorScheme;
    const items = [r'$0', r'$1', r'$2', r'\l', r'\u', r'\L', r'\U', r'\$', r'\n', r'\t'];
    return Wrap(
      spacing: 4,
      runSpacing: 2,
      children: items
          .map((t) => InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: () => _insertInto(replaceText, t),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                  child: Text(t,
                      style: TextStyle(fontSize: 12, fontFamily: 'monospace', color: cs.primary)),
                ),
              ))
          .toList(),
    );
  }

  Widget _matchStatus() {
    final cs = Theme.of(context).colorScheme;
    if (pattern.text.isEmpty) {
      return Align(
          alignment: Alignment.centerLeft,
          child: Text(localizations.testData, style: TextStyle(color: cs.onSurfaceVariant)));
    }
    if (_patternError != null) {
      return Align(
          alignment: Alignment.centerLeft,
          child: Text(localizations.regexpInvalid(_patternError!),
              style: TextStyle(color: cs.error, fontSize: 13)));
    }
    final color = _matchCount > 0 ? cs.primary : cs.error;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Wrap(spacing: 10, crossAxisAlignment: WrapCrossAlignment.center, children: [
        Text(localizations.testData, style: TextStyle(color: cs.onSurfaceVariant)),
        Text(localizations.regexpMatches(_matchCount), style: TextStyle(color: color, fontSize: 13)),
      ]),
      if (_groups.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Wrap(
            spacing: 8,
            runSpacing: 4,
            children: _groups
                .map((g) => Text(
                      '${g.index}: ${g.value ?? '(空)'}',
                      style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant, fontFamily: 'monospace'),
                    ))
                .toList(),
          ),
        ),
    ]);
  }

  List<InlineSpan> _buildHighlightedText() {
    if (resultInput == null) return [];
    final cs = Theme.of(context).colorScheme;
    final re = _regex;
    if (re == null) return [TextSpan(text: input.text)];

    final spans = <InlineSpan>[];
    int start = 0;

    var text = input.text; // Use original input for highlighting
    var matches = re.allMatches(text);

    for (var match in matches) {
      if (start < match.start) {
        spans.add(TextSpan(text: text.substring(start, match.start)));
      }
      // Calculate the actual replacement text for this match
      var replacement = expandReplacement(replaceText.text, match);
      spans.add(TextSpan(
          text: replacement, style: TextStyle(color: cs.error, fontWeight: FontWeight.bold)));
      start = match.end;
    }

    if (start < text.length) {
      spans.add(TextSpan(text: text.substring(start)));
    }
    return spans;
  }
}
