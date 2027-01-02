/*
 * Copyright 2023 Hongen Wang All rights reserved.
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

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/network/util/js_deobfuscator.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/ui/toolbox/text_editor.dart';
import 'package:proxypin/ui/component/tool_action_bar.dart';
import 'package:proxypin/ui/component/utils.dart' as ui_cm;

/// JS 还原（内置 jsrestore）：把混淆的 JS 反混淆 / 反编译成可读代码。
///
/// 全程离线执行（acorn + jsrestore 都以 assets 打入，用内置 JS 引擎运行），
/// 不联网、不上传代码、也不执行被分析的代码本身。
class JsRestorePage extends StatefulWidget {
  const JsRestorePage({super.key});

  @override
  State<JsRestorePage> createState() => _JsRestorePageState();
}

class _JsRestorePageState extends State<JsRestorePage> {
  final TextEditingController _inputController = TextEditingController();
  final ScrollController _outputScroll = ScrollController();
  final ScrollController _logScroll = ScrollController();

  bool _running = false;
  String _output = '';
  List<String> _logs = [];
  bool _showLogs = false;
  String _lastAction = '';
  String? _inputFileName;

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  void dispose() {
    _inputController.dispose();
    _outputScroll.dispose();
    _logScroll.dispose();
    super.dispose();
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text ?? '';
    if (text.trim().isEmpty) {
      if (mounted) FlutterToastr.show(localizations.jsRestoreClipboardEmpty, context);
      return;
    }
    setState(() {
      _inputController.text = text;
      _inputFileName = null;
    });
  }

  Future<void> _pickFile() async {
    try {
      final result = await FilePicker.pickFiles(type: FileType.custom, allowedExtensions: ['js', 'txt', 'mjs']);
      if (result.isEmpty) return;
      // 列表可能不止一项：single 会抛 StateError，取第一项。
      final file = result.first;
      final content = await file.xFile.readAsString();
      if (!mounted) return;
      setState(() {
        _inputController.text = content;
        _inputFileName = file.name;
      });
    } catch (e, t) {
      logger.e('读取 JS 文件失败', error: e, stackTrace: t);
      if (mounted) FlutterToastr.show(localizations.jsRestoreLoadFailed, context);
    }
  }

  Future<void> _run(String action, {String command = 'restore'}) async {
    final code = _inputController.text;
    if (code.trim().isEmpty) {
      FlutterToastr.show(localizations.jsRestoreEmptyInput, context);
      return;
    }
    setState(() {
      _running = true;
      _lastAction = action;
      _output = '';
      _logs = [];
    });

    try {
      // 让 loading 先绘制出来（evaluate 是同步的，会阻塞一会儿）
      await Future.delayed(const Duration(milliseconds: 80));

      // 纯格式化：只做排版美化，不做任何反混淆
      if (command == 'beautify') {
        final pretty = await JsDeobfuscator.beautify(code);
        if (!mounted) return;
        setState(() {
          _running = false;
          _output = pretty;
          _logs = ['${localizations.jsRestoreBeautify}: ${code.length} → ${pretty.length}'];
          _showLogs = false;
        });
        return;
      }

      final result = await JsDeobfuscator.run(command, code);
      if (!mounted) return;
      setState(() {
        _running = false;
        _output = result.output;
        _logs = result.logs;
        _showLogs = result.output.isEmpty || !result.ok;
      });
      if (!result.ok && result.output.isEmpty) {
        FlutterToastr.show(localizations.jsRestoreFailed, context);
      }
    } catch (e, t) {
      logger.e('JS 还原失败', error: e, stackTrace: t);
      if (!mounted) return;
      setState(() {
        _running = false;
        _logs = ['${localizations.jsRestoreInitFailed}: $e'];
        _showLogs = true;
      });
    }
  }

  Future<void> _copyOutput() async {
    if (_output.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: _output));
    if (mounted) FlutterToastr.show(localizations.jsRestoreCopied, context);
  }

  /// 把还原结果送进文本编辑器继续改（以前只能复制/另存）。
  Future<void> _openInEditor() async {
    if (_output.isEmpty) return;
    await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => TextEditorPage(initialText: _output)));
  }

  Future<void> _saveOutput() async {
    if (_output.isEmpty) return;
    try {
      final base = (_inputFileName ?? 'input.js').replaceAll(RegExp(r'\.(js|txt|mjs)$'), '');
      final Uri? path = await FilePicker.saveFile(
        fileName: '$base.restored.js',
        bytes: utf8.encode(_output),
      );
      if (path == null) return;
      if (mounted) FlutterToastr.show(localizations.jsRestoreSaveSuccess, context);
    } catch (e, t) {
      logger.e('保存还原结果失败', error: e, stackTrace: t);
      if (mounted) FlutterToastr.show('${localizations.jsRestoreSaveFailed} $e', context);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(localizations.jsRestore)),
      body: Column(children: [
        _buildTips(),
        _buildInputCard(),
        _buildActionCard(),
        Expanded(child: _buildOutputCard()),
      ]),
    );
  }

  Widget _buildTips() {
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.6)),
      ),
      child: Row(children: [
        Icon(Icons.info_outline, size: 16, color: cs.primary),
        const SizedBox(width: 8),
        Expanded(
          child: Text(localizations.jsRestoreTips,
              style: TextStyle(fontSize: 11.5, height: 1.35, color: cs.onSurfaceVariant)),
        ),
      ]),
    );
  }

  Widget _buildInputCard() {
    final cs = Theme.of(context).colorScheme;
    return ToolSectionCard(
      title: localizations.jsRestoreInput,
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        if (_inputFileName != null)
          Padding(
            padding: const EdgeInsets.only(right: 4),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 110),
              child: Text(_inputFileName!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
            ),
          ),
        ToolActionButton(
          icon: ToolIcons.paste,
          tooltip: localizations.jsRestorePaste,
          onPressed: _running ? null : _paste,
        ),
        ToolActionButton(
          icon: ToolIcons.openFile,
          tooltip: localizations.jsRestorePickFile,
          onPressed: _running ? null : _pickFile,
        ),
        if (_inputController.text.isNotEmpty)
          ToolActionButton(
            icon: ToolIcons.clear,
            tooltip: localizations.jsRestoreClear,
            onPressed: _running
                ? null
                : () => setState(() {
                      _inputController.clear();
                      _inputFileName = null;
                      _output = '';
                      _logs = [];
                      _showLogs = false;
                    }),
          ),
      ]),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        TextField(
          controller: _inputController,
          minLines: 4,
          maxLines: 8,
          style: const TextStyle(fontSize: 12.5, fontFamily: 'monospace', height: 1.4),
          decoration: InputDecoration(
            hintText: localizations.jsRestoreInputHint,
            filled: true,
            fillColor: cs.surfaceContainerLowest,
            contentPadding: const EdgeInsets.all(10),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6)),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6)),
            ),
          ),
          onChanged: (_) => setState(() {}),
        ),
        if (_inputController.text.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 5, right: 2),
            child: Text('${_inputController.text.length} chars',
                textAlign: TextAlign.right,
                style: TextStyle(fontSize: 10.5, color: cs.onSurfaceVariant)),
          ),
      ]),
    );
  }

  Widget _actionBtn({
    required IconData icon,
    required String label,
    required VoidCallback onPressed,
    required bool primary,
    bool busy = false,
  }) {
    final content = busy
        ? const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
        : Icon(icon, size: 17);
    return primary
        ? FilledButton.icon(
            onPressed: _running ? null : onPressed,
            icon: content,
            label: Text(label, style: const TextStyle(fontSize: 12.5)),
            style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                minimumSize: const Size(0, 36)),
          )
        : OutlinedButton.icon(
            onPressed: _running ? null : onPressed,
            icon: content,
            label: Text(label, style: const TextStyle(fontSize: 12.5)),
            style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                minimumSize: const Size(0, 36)),
          );
  }

  Widget _buildActionCard() {
    return ToolSectionCard(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          _actionBtn(
              icon: ToolIcons.restore,
              label: localizations.jsRestoreRestore,
              primary: true,
              busy: _running && _lastAction == localizations.jsRestoreRestore,
              onPressed: () => _run(localizations.jsRestoreRestore, command: 'restore')),
          _actionBtn(
              icon: ToolIcons.format,
              label: localizations.jsRestoreBeautify,
              primary: false,
              busy: _running && _lastAction == localizations.jsRestoreBeautify,
              onPressed: () => _run(localizations.jsRestoreBeautify, command: 'beautify')),
          _actionBtn(
              icon: ToolIcons.detect,
              label: localizations.jsRestoreDetect,
              primary: false,
              busy: _running && _lastAction == localizations.jsRestoreDetect,
              onPressed: () => _run(localizations.jsRestoreDetect, command: 'detect')),
          _actionBtn(
              icon: ToolIcons.verify,
              label: localizations.jsRestoreVerify,
              primary: false,
              busy: _running && _lastAction == localizations.jsRestoreVerify,
              onPressed: () => _run(localizations.jsRestoreVerify, command: 'verify')),
          if (_logs.isNotEmpty)
            TextButton.icon(
              onPressed: () => setState(() => _showLogs = !_showLogs),
              icon: Icon(_showLogs ? Icons.expand_more : Icons.chevron_right, size: 18),
              label: Text(localizations.jsRestoreLogs, style: const TextStyle(fontSize: 12)),
            ),
        ],
      ),
    );
  }

  Widget _buildOutputCard() {
    final cs = Theme.of(context).colorScheme;
    final showLogs = _showLogs && _logs.isNotEmpty;
    return ToolSectionCard(
      expand: true,
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      padding: const EdgeInsets.fromLTRB(10, 4, 10, 10),
      title: showLogs ? localizations.jsRestoreLogs : localizations.jsRestore,
      trailing: SizedBox(
        width: 156,
        child: ToolActionBar(children: [
          ToolActionButton(
            icon: ToolIcons.editor,
            tooltip: localizations.textEditor,
            onPressed: _output.isEmpty ? null : _openInEditor,
          ),
          ToolActionButton(
            icon: ToolIcons.copy,
            tooltip: localizations.jsRestoreCopy,
            onPressed: _output.isEmpty ? null : _copyOutput,
          ),
          ToolActionButton(
            icon: ToolIcons.download,
            tooltip: localizations.jsRestoreSave,
            onPressed: _output.isEmpty ? null : _saveOutput,
          ),
        ]),
      ),
      child: _buildOutputBody(cs, showLogs),
    );
  }

  Widget _buildOutputBody(ColorScheme cs, bool showLogs) {
    if (_running) {
      return Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 12),
          Text(localizations.jsRestoreRunning, style: TextStyle(color: cs.onSurfaceVariant)),
        ]),
      );
    }
    if (showLogs) {
      return Scrollbar(
        controller: _logScroll,
        child: SingleChildScrollView(
          controller: _logScroll,
          padding: const EdgeInsets.all(8),
          child: SelectableText(_logs.join('\n'),
              style: const TextStyle(fontSize: 11.5, height: 1.45, fontFamily: 'monospace'),
              contextMenuBuilder: ui_cm.contextMenu),
        ),
      );
    }
    if (_output.isEmpty) {
      return Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(ToolIcons.restore, size: 44, color: cs.onSurfaceVariant.withValues(alpha: 0.45)),
          const SizedBox(height: 10),
          Text(localizations.jsRestoreNoOutput,
              style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
        ]),
      );
    }
    return Container(
      decoration: BoxDecoration(
        color: cs.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.5)),
      ),
      child: Scrollbar(
        controller: _outputScroll,
        child: SingleChildScrollView(
          controller: _outputScroll,
          padding: const EdgeInsets.all(10),
          child: SelectableText(_output,
              style: const TextStyle(fontSize: 12, height: 1.45, fontFamily: 'monospace'),
              contextMenuBuilder: ui_cm.contextMenu),
        ),
      ),
    );
  }
}
