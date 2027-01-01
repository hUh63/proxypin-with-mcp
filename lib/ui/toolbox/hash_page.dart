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

import 'package:bcrypt/bcrypt.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/ui/component/tool_action_bar.dart';

import '../component/text_field.dart';
import '../../utils/crypto_tools.dart';

/// 哈希 / 消息认证 / 口令散列工具页：Hash、HMAC、Bcrypt。
///
/// 三个子页共用同一套「胶囊切换 + 一条工具条 + 统一卡片」的外壳，
/// 计算 / 复制 / 清空收敛到页面级 [ToolActionBar]，子页只负责画内容。
class HashPage extends StatefulWidget {
  final int initialIndex;

  const HashPage({super.key, this.initialIndex = 0});

  @override
  State<HashPage> createState() => _HashPageState();
}

class _HashPageState extends State<HashPage> {
  static const List<String> _labels = <String>['Hash', 'HMAC', 'Bcrypt'];

  late int _index;

  final GlobalKey<_HashTabState> _hashKey = GlobalKey<_HashTabState>();
  final GlobalKey<_HmacTabState> _hmacKey = GlobalKey<_HmacTabState>();
  final GlobalKey<_BcryptTabState> _bcryptKey = GlobalKey<_BcryptTabState>();

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  void initState() {
    super.initState();
    _index = widget.initialIndex.clamp(0, _labels.length - 1);
  }

  void _compute() {
    switch (_index) {
      case 0:
        _hashKey.currentState?.compute();
      case 1:
        _hmacKey.currentState?.compute();
      case 2:
        _bcryptKey.currentState?.hash();
    }
  }

  void _copyOutput() {
    switch (_index) {
      case 0:
        _hashKey.currentState?.copyOutput();
      case 1:
        _hmacKey.currentState?.copyOutput();
      case 2:
        _bcryptKey.currentState?.copyOutput();
    }
  }

  void _clearInput() {
    switch (_index) {
      case 0:
        _hashKey.currentState?.clearInput();
      case 1:
        _hmacKey.currentState?.clearInput();
      case 2:
        _bcryptKey.currentState?.clearInput();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(localizations.toolboxHash, style: const TextStyle(fontSize: 16)),
        centerTitle: true,
      ),
      body: Column(
        children: [
          ToolPillTabs(labels: _labels, index: _index, onChanged: (i) => setState(() => _index = i)),
          ToolActionBar(
            children: [
              ToolActionButton(
                icon: Icons.play_arrow_rounded,
                tooltip: localizations.commonCompute,
                onPressed: _compute,
              ),
              ToolActionButton(icon: ToolIcons.copy, tooltip: localizations.copy, onPressed: _copyOutput),
              ToolActionButton(icon: ToolIcons.clear, tooltip: localizations.clear, onPressed: _clearInput),
            ],
          ),
          Expanded(
            child: IndexedStack(
              index: _index,
              children: <Widget>[
                _HashTab(key: _hashKey),
                _HmacTab(key: _hmacKey),
                _BcryptTab(key: _bcryptKey),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _HashTab extends StatefulWidget {
  const _HashTab({super.key});

  @override
  State<_HashTab> createState() => _HashTabState();
}

class _HashTabState extends State<_HashTab> {
  final TextEditingController _input = TextEditingController();
  final TextEditingController _output = TextEditingController();
  String _algorithm = 'SHA-256';

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  void dispose() {
    _input.dispose();
    _output.dispose();
    super.dispose();
  }

  void compute() {
    try {
      final bytes = Uint8List.fromList(utf8.encode(_input.text));
      _output.text = HashTools.hex(HashTools.digest(_algorithm, bytes));
    } catch (e) {
      _output.text = '';
      _toastError('$e');
    }
  }

  void copyOutput() {
    if (_output.text.isEmpty) return;
    Clipboard.setData(ClipboardData(text: _output.text));
    FlutterToastr.show(localizations.copied, context);
  }

  void clearInput() {
    _input.clear();
    _output.clear();
  }

  void _toastError(String message) {
    FlutterToastr.show(localizations.commonError(message), context,
        duration: 3, backgroundColor: Theme.of(context).colorScheme.error);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.only(top: 4, bottom: 14),
      children: [
        ToolSectionCard(
          title: 'Hash',
          trailing: DropdownButton<String>(
            value: _algorithm,
            underline: const SizedBox.shrink(),
            style: TextStyle(fontSize: 13, color: cs.primary),
            items: HashTools.algorithms
                .map((a) => DropdownMenuItem<String>(value: a, child: Text(a)))
                .toList(),
            onChanged: (v) => setState(() => _algorithm = v!),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(localizations.commonAlgorithm,
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
              TextField(
                controller: _input,
                maxLines: 6,
                onTapOutside: (event) => FocusManager.instance.primaryFocus?.unfocus(),
                decoration: decoration(context, label: localizations.inputContent),
              ),
            ],
          ),
        ),
        ToolSectionCard(
          title: localizations.output,
          child: _outputBox(context, _output),
        ),
      ],
    );
  }
}

class _HmacTab extends StatefulWidget {
  const _HmacTab({super.key});

  @override
  State<_HmacTab> createState() => _HmacTabState();
}

class _HmacTabState extends State<_HmacTab> {
  final TextEditingController _input = TextEditingController();
  final TextEditingController _key = TextEditingController();
  final TextEditingController _output = TextEditingController();
  String _algorithm = 'SHA-256';

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  static const List<String> _algorithms = <String>[
    'MD5',
    'SHA-1',
    'SHA-224',
    'SHA-256',
    'SHA-384',
    'SHA-512',
  ];

  @override
  void dispose() {
    _input.dispose();
    _key.dispose();
    _output.dispose();
    super.dispose();
  }

  void compute() {
    try {
      final bytes = Uint8List.fromList(utf8.encode(_input.text));
      final key = Uint8List.fromList(utf8.encode(_key.text));
      _output.text = HashTools.hex(HashTools.hmac(_algorithm, key, bytes));
    } catch (e) {
      _output.text = '';
      FlutterToastr.show(localizations.commonError('$e'), context,
          duration: 3, backgroundColor: Theme.of(context).colorScheme.error);
    }
  }

  void copyOutput() {
    if (_output.text.isEmpty) return;
    Clipboard.setData(ClipboardData(text: _output.text));
    FlutterToastr.show(localizations.copied, context);
  }

  void clearInput() {
    _key.clear();
    _input.clear();
    _output.clear();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.only(top: 4, bottom: 14),
      children: [
        ToolSectionCard(
          title: 'HMAC',
          trailing: DropdownButton<String>(
            value: _algorithm,
            underline: const SizedBox.shrink(),
            style: TextStyle(fontSize: 13, color: cs.primary),
            items: _algorithms
                .map((a) => DropdownMenuItem<String>(value: a, child: Text(a)))
                .toList(),
            onChanged: (v) => setState(() => _algorithm = v!),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: _key,
                onTapOutside: (event) => FocusManager.instance.primaryFocus?.unfocus(),
                decoration: decoration(context, label: localizations.commonKey),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _input,
                maxLines: 6,
                onTapOutside: (event) => FocusManager.instance.primaryFocus?.unfocus(),
                decoration: decoration(context, label: localizations.inputContent),
              ),
            ],
          ),
        ),
        ToolSectionCard(
          title: localizations.output,
          child: _outputBox(context, _output),
        ),
      ],
    );
  }
}

class _BcryptTab extends StatefulWidget {
  const _BcryptTab({super.key});

  @override
  State<_BcryptTab> createState() => _BcryptTabState();
}

class _BcryptTabState extends State<_BcryptTab> {
  final TextEditingController _password = TextEditingController();
  final TextEditingController _output = TextEditingController();
  final TextEditingController _verify = TextEditingController();
  String _result = '';

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  void dispose() {
    _password.dispose();
    _output.dispose();
    _verify.dispose();
    super.dispose();
  }

  void hash() {
    try {
      _output.text = BCrypt.hashpw(_password.text, BCrypt.gensalt());
    } catch (e) {
      _output.text = '';
      FlutterToastr.show(localizations.commonError('$e'), context,
          duration: 3, backgroundColor: Theme.of(context).colorScheme.error);
    }
  }

  void copyOutput() {
    if (_output.text.isEmpty) return;
    Clipboard.setData(ClipboardData(text: _output.text));
    FlutterToastr.show(localizations.copied, context);
  }

  void clearInput() {
    _password.clear();
    _verify.clear();
    _output.clear();
    setState(() => _result = '');
  }

  void _check() {
    try {
      final ok = BCrypt.checkpw(_password.text, _verify.text.trim());
      final cs = Theme.of(context).colorScheme;
      setState(() => _result = ok ? localizations.match : localizations.commonNotMatch);
      FlutterToastr.show(ok ? localizations.match : localizations.commonNotMatch, context,
          duration: 2, backgroundColor: ok ? cs.primary : cs.error);
    } catch (e) {
      setState(() => _result = '');
      FlutterToastr.show(localizations.commonError('$e'), context,
          duration: 3, backgroundColor: Theme.of(context).colorScheme.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.only(top: 4, bottom: 14),
      children: [
        ToolSectionCard(
          title: 'Bcrypt',
          child: TextField(
            controller: _password,
            onTapOutside: (event) => FocusManager.instance.primaryFocus?.unfocus(),
            decoration: decoration(context, label: localizations.password),
          ),
        ),
        ToolSectionCard(
          title: 'bcrypt',
          child: _outputBox(context, _output),
        ),
        ToolSectionCard(
          title: localizations.cryptoBcryptHash,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: _verify,
                onTapOutside: (event) => FocusManager.instance.primaryFocus?.unfocus(),
                decoration: decoration(context, label: localizations.cryptoBcryptHash),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  OutlinedButton.icon(
                    onPressed: _check,
                    icon: const Icon(Icons.fact_check_outlined, size: 18),
                    label: Text(localizations.commonVerify),
                  ),
                  const SizedBox(width: 12),
                  if (_result.isNotEmpty)
                    Expanded(
                      child: Text(_result,
                          style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: _result == localizations.match ? cs.primary : cs.error)),
                    ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 统一圆角等宽输出区。
Widget _outputBox(BuildContext context, TextEditingController controller) {
  final cs = Theme.of(context).colorScheme;
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    decoration: BoxDecoration(
      color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: cs.outlineVariant, width: 1),
    ),
    child: TextFormField(
      controller: controller,
      readOnly: true,
      minLines: 3,
      maxLines: 6,
      style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
      decoration: const InputDecoration(border: InputBorder.none, isDense: true),
    ),
  );
}
