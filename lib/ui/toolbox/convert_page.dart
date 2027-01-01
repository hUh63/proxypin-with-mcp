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

// 转换工具：进制 / 字节 / 浮点 / 简繁 / 文本。
//
// 这页是把「编码工具箱 Pro Max」里跟编码有关的几块搬到一起：
// 它那边是一个算法一屏、输入框上下堆叠；这里按「一类操作一个 Tab」重排，
// 底部统一「转换 → 结果 → 复制」，输入框保持多行（粘一大段日志不用滚来滚去）。

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/utils/num_convert.dart';
import 'package:proxypin/utils/smali_tool.dart';
import 'package:proxypin/utils/zh_convert.dart';
import 'package:proxypin/ui/component/tool_action_bar.dart';
import 'package:proxypin/ui/component/utils.dart' as ui_cm;

class ConvertPage extends StatefulWidget {
  const ConvertPage({super.key});

  @override
  State<ConvertPage> createState() => _ConvertPageState();
}

class _ConvertPageState extends State<ConvertPage> {
  int _tabIndex = 0;

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(title: Text(loc.toolboxConvert)),
      body: Column(children: [
        ToolPillTabs(
          labels: [loc.convertRadix, loc.convertBytes, loc.convertFloat, loc.convertZh, loc.convertText, 'Smali'],
          index: _tabIndex,
          onChanged: (i) => setState(() => _tabIndex = i),
          dense: true,
        ),
        Expanded(
          child: IndexedStack(
            index: _tabIndex,
            children: const [
              _RadixTab(),
              _BytesTab(),
              _FloatTab(),
              _ZhTab(),
              _TextTab(),
              _SmaliTab(),
            ],
          ),
        ),
      ]),
    );
  }
}

/// 每个 Tab 的公共骨架：上面动作行 + 输入、下面结果（统一组卡）。
class _ToolScaffold extends StatelessWidget {
  final List<Widget> controls;
  final List<Widget> actions;
  final String inputHint;
  final TextEditingController input;
  final String output;
  final bool mono;

  const _ToolScaffold({
    required this.controls,
    required this.input,
    required this.output,
    this.actions = const [],
    this.inputHint = '',
    this.mono = true,
  });

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (actions.isNotEmpty)
        ToolSectionCard(
          padding: EdgeInsets.zero,
          child: ToolActionBar(alignEnd: false, children: actions),
        ),
      if (controls.isNotEmpty)
        ToolSectionCard(
          padding: EdgeInsets.zero,
          child: ToolActionBar(alignEnd: false, children: controls),
        ),
      Flexible(
        flex: 5,
        child: ToolSectionCard(
          expand: true,
          child: TextField(
            controller: input,
            maxLines: null,
            expands: true,
            textAlignVertical: TextAlignVertical.top,
            style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
            decoration: InputDecoration(
              hintText: inputHint,
              border: OutlineInputBorder(borderSide: BorderSide(color: cs.outlineVariant)),
              isDense: true,
              contentPadding: const EdgeInsets.all(8),
            ),
          ),
        ),
      ),
      Flexible(
        flex: 5,
        child: ToolSectionCard(
          expand: true,
          trailing: SizedBox(
            width: 52,
            child: ToolActionBar(children: [
              ToolActionButton(
                icon: ToolIcons.copy,
                tooltip: loc.copy,
                onPressed: output.isEmpty
                    ? null
                    : () async {
                        await Clipboard.setData(ClipboardData(text: output));
                        if (context.mounted) {
                          FlutterToastr.show(loc.copied, context, duration: 1);
                        }
                      },
              ),
            ]),
          ),
          child: SingleChildScrollView(
            child: SelectableText(
              output.isEmpty ? '—' : output,
              style: TextStyle(
                  fontSize: 13,
                  fontFamily: mono ? 'monospace' : null,
                  color: output.isEmpty ? cs.onSurfaceVariant : cs.onSurface),
              contextMenuBuilder: ui_cm.contextMenu,
            ),
          ),
        ),
      ),
    ]);
  }
}

Widget _chip(String label, bool active, VoidCallback onTap) {
  return ChoiceChip(
    label: Text(label, style: const TextStyle(fontSize: 12)),
    selected: active,
    visualDensity: VisualDensity.compact,
    onSelected: (_) => onTap(),
  );
}

// ---------------- 进制 ----------------

class _RadixTab extends StatefulWidget {
  const _RadixTab();

  @override
  State<_RadixTab> createState() => _RadixTabState();
}

class _RadixTabState extends State<_RadixTab> {
  final _input = TextEditingController();
  int _from = 10;
  int _to = 16;
  String _out = '';

  static const List<int> _radixes = [2, 8, 10, 16, 32, 36];

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _run() {
    final loc = AppLocalizations.of(context)!;
    final r = NumConvert.radix(_input.text, from: _from, to: _to);
    setState(() => _out = r ?? loc.convertInvalid);
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    return _ToolScaffold(
      input: _input,
      inputHint: loc.convertRadixHint,
      output: _out,
      controls: [
        Text('${loc.convertFrom} ', style: const TextStyle(fontSize: 12)),
        for (final r in _radixes) _chip('$r', _from == r, () => setState(() => _from = r)),
        const SizedBox(width: 8),
        Text('${loc.convertTo} ', style: const TextStyle(fontSize: 12)),
        for (final r in _radixes) _chip('$r', _to == r, () => setState(() => _to = r)),
      ],
      actions: [
        FilledButton.icon(
            onPressed: _run,
            icon: const Icon(Icons.arrow_forward, size: 16),
            label: Text(loc.convert, style: const TextStyle(fontSize: 12.5)),
            style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                minimumSize: const Size(0, 36))),
      ],
    );
  }
}

// ---------------- 字节 / ASCII ----------------

class _BytesTab extends StatefulWidget {
  const _BytesTab();

  @override
  State<_BytesTab> createState() => _BytesTabState();
}

class _BytesTabState extends State<_BytesTab> {
  final _input = TextEditingController();
  int _radix = 10;
  String _out = '';

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  /// 两个方向一起给出：用户不用先想「我这是往哪边转」。
  void _run() {
    final loc = AppLocalizations.of(context)!;
    final text = _input.text;
    if (text.isEmpty) {
      setState(() => _out = '');
      return;
    }
    final asBytes = NumConvert.textToBytes(text, radix: _radix, pad: _radix == 16);
    final asText = NumConvert.bytesToText(text);
    final buf = StringBuffer();
    buf.writeln('${loc.convertAsBytes}（$_radix）:');
    buf.writeln(asBytes);
    buf.writeln();
    buf.writeln('${loc.convertAsText}:');
    buf.writeln(asText ?? loc.convertInvalid);
    setState(() => _out = buf.toString());
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    return _ToolScaffold(
      input: _input,
      inputHint: loc.convertBytesHint,
      output: _out,
      controls: [
        _chip('DEC', _radix == 10, () => setState(() => _radix = 10)),
        _chip('HEX', _radix == 16, () => setState(() => _radix = 16)),
        _chip('BIN', _radix == 2, () => setState(() => _radix = 2)),
      ],
      actions: [
        FilledButton.icon(
            onPressed: _run,
            icon: const Icon(Icons.arrow_forward, size: 16),
            label: Text(loc.convert, style: const TextStyle(fontSize: 12.5)),
            style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                minimumSize: const Size(0, 36))),
        ToolActionButton(
          icon: ToolIcons.clear,
          tooltip: loc.clear,
          onPressed: () => setState(() {
            _input.text = '';
            _out = '';
          }),
        ),
      ],
    );
  }
}

// ---------------- 浮点 ----------------

class _FloatTab extends StatefulWidget {
  const _FloatTab();

  @override
  State<_FloatTab> createState() => _FloatTabState();
}

class _FloatTabState extends State<_FloatTab> {
  final _input = TextEditingController();
  bool _asFloat32 = true;
  String _out = '';

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _run() {
    final loc = AppLocalizations.of(context)!;
    final v = _input.text.trim();
    if (v.isEmpty) {
      setState(() => _out = '');
      return;
    }
    final buf = StringBuffer();
    // 输入能当浮点就按「值 → 位模式」，否则按「位模式 → 值」，两个方向都试。
    final hex = NumConvert.doubleToHex(v, asFloat32: _asFloat32);
    if (hex != null) {
      buf.writeln('${loc.convertValueToBits}:');
      buf.writeln('$v  →  $hex');
      buf.writeln();
    }
    final decoded = NumConvert.hexToDouble(v, asFloat32: _asFloat32);
    if (decoded != null) {
      buf.writeln('${loc.convertBitsToValue}:');
      buf.writeln('$v  →  $decoded');
    }
    setState(() => _out = buf.isEmpty ? loc.convertInvalid : buf.toString());
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    return _ToolScaffold(
      input: _input,
      inputHint: loc.convertFloatHint,
      output: _out,
      controls: [
        _chip('float32', _asFloat32, () => setState(() => _asFloat32 = true)),
        _chip('float64', !_asFloat32, () => setState(() => _asFloat32 = false)),
      ],
      actions: [
        FilledButton.icon(
            onPressed: _run,
            icon: const Icon(Icons.arrow_forward, size: 16),
            label: Text(loc.convert, style: const TextStyle(fontSize: 12.5)),
            style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                minimumSize: const Size(0, 36))),
      ],
    );
  }
}

// ---------------- 简繁 ----------------

class _ZhTab extends StatefulWidget {
  const _ZhTab();

  @override
  State<_ZhTab> createState() => _ZhTabState();
}

class _ZhTabState extends State<_ZhTab> {
  final _input = TextEditingController();
  String _out = '';

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _toTrad() => setState(() => _out = ZhConvert.toTraditional(_input.text));

  void _toSimp() => setState(() => _out = ZhConvert.toSimplified(_input.text));

  /// 自动判断方向：夹着繁体字就转简体，否则转繁体。
  /// 从别处粘一段话过来，不用先自己判断它是简还是繁。
  void _auto() {
    final t = _input.text;
    if (t.trim().isEmpty) return;
    setState(() => _out = ZhConvert.looksTraditional(t)
        ? ZhConvert.toSimplified(t)
        : ZhConvert.toTraditional(t));
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    return _ToolScaffold(
      input: _input,
      inputHint: loc.convertZhHint,
      output: _out,
      mono: false,
      actions: [
        FilledButton.icon(
            onPressed: _toTrad,
            icon: const Icon(Icons.arrow_forward, size: 16),
            label: Text('${loc.convertSimple} → ${loc.convertTrad}',
                style: const TextStyle(fontSize: 12.5)),
            style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                minimumSize: const Size(0, 36))),
        OutlinedButton.icon(
            onPressed: _toSimp,
            icon: const Icon(Icons.arrow_back, size: 16),
            label: Text('${loc.convertTrad} → ${loc.convertSimple}',
                style: const TextStyle(fontSize: 12.5)),
            style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                minimumSize: const Size(0, 36))),
        OutlinedButton.icon(
            onPressed: _auto,
            icon: const Icon(Icons.auto_awesome_outlined, size: 16),
            label: Text(loc.convertZhAuto, style: const TextStyle(fontSize: 12.5)),
            style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                minimumSize: const Size(0, 36))),
      ],
      controls: [
        Text('${ZhConvert.tableSize} ${loc.convertZhTable}',
            style: TextStyle(fontSize: 11, color: Theme.of(context).colorScheme.onSurfaceVariant)),
      ],
    );
  }
}

// ---------------- 文本（反转 / 大小写） ----------------

class _TextTab extends StatefulWidget {
  const _TextTab();

  @override
  State<_TextTab> createState() => _TextTabState();
}

class _TextTabState extends State<_TextTab> {
  final _input = TextEditingController();
  String _out = '';

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _apply(String mode) {
    final text = _input.text;
    setState(() {
      _out = switch (mode) {
        'reverse' => NumConvert.reverse(text),
        'upper' => NumConvert.changeCase(text, 'upper'),
        'lower' => NumConvert.changeCase(text, 'lower'),
        'title' => NumConvert.changeCase(text, 'title'),
        _ => NumConvert.changeCase(text, 'swap'),
      };
    });
  }

  /// 从一段日志里把 `[12, 34, 56]` / `0x0c 0x22` 这类字节数组全部抠出来解码。
  /// 逆向调试时日志里刷一大片 byte 数组，一个个粘太慢。
  void _decodeArrays() {
    final hits = NumConvert.decodeByteArrays(_input.text);
    setState(() {
      _out = hits.isEmpty ? '' : hits.map((h) => '${h.raw}  →  ${h.text}').join('\n\n');
    });
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    return _ToolScaffold(
      input: _input,
      inputHint: loc.convertTextHint,
      output: _out,
      mono: false,
      controls: [
        _chip(loc.convertByteArrays, false, _decodeArrays),
        _chip(loc.convertReverse, false, () => _apply('reverse')),
        _chip(loc.convertUpper, false, () => _apply('upper')),
        _chip(loc.convertLower, false, () => _apply('lower')),
        _chip(loc.convertTitle, false, () => _apply('title')),
        _chip(loc.convertSwapCase, false, () => _apply('swap')),
      ],
    );
  }
}


// ---------------- Smali ----------------

class _SmaliTab extends StatefulWidget {
  const _SmaliTab();

  @override
  State<_SmaliTab> createState() => _SmaliTabState();
}

class _SmaliTabState extends State<_SmaliTab> {
  final _input = TextEditingController();
  String _out = '';

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _apply(String mode) {
    final loc = AppLocalizations.of(context)!;
    final text = _input.text;
    if (text.trim().isEmpty) {
      setState(() => _out = '');
      return;
    }
    switch (mode) {
      case 'regex':
        setState(() => _out = SmaliTool.toRegex(text.trim()));
      case 'strings':
        final list = SmaliTool.extractStringConstants(text);
        setState(() => _out = list.isEmpty ? loc.convertInvalid : list.join('\n'));
      case 'invokes':
        final list = SmaliTool.extractInvocations(text);
        setState(() => _out = list.isEmpty ? loc.convertInvalid : list.join('\n'));
      case 'java':
        setState(() => _out = SmaliTool.descriptorsToJava(text.trim()));
    }
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    return _ToolScaffold(
      input: _input,
      inputHint: loc.convertSmaliHint,
      output: _out,
      controls: [
        _chip(loc.convertSmaliRegex, false, () => _apply('regex')),
        _chip(loc.convertSmaliStrings, false, () => _apply('strings')),
        _chip(loc.convertSmaliInvokes, false, () => _apply('invokes')),
        _chip(loc.convertSmaliJava, false, () => _apply('java')),
      ],
    );
  }
}
