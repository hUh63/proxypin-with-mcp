/*
 * Copyright 2023 Hongen Wang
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
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:proxypin/network/util/calc_engine.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/ui/component/tool_action_bar.dart';
import 'package:proxypin/ui/component/utils.dart' as ui_cm;

/// 计算与编解码工具箱：进制/补码、位运算、字节序、IEEE754、CRC 与哈希。
///
/// 与 MCP 的 `calculator` 工具共用同一个引擎（[CalcEngine]），
/// 所以界面上算出来的结果和让 AI 算出来的结果是同一套实现，不会互相打架。
class CalculatorPage extends StatefulWidget {
  const CalculatorPage({super.key});

  @override
  State<CalculatorPage> createState() => _CalculatorPageState();
}

class _CalculatorPageState extends State<CalculatorPage> {
  int _tabIndex = 0;

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(title: Text(loc.calcTitle)),
      body: Column(children: [
        ToolPillTabs(
          labels: [
            loc.calcTabIntConvert.split('/').first.trim(),
            _shortTab(loc.calcTabBitwise, 'BIT'),
            _shortTab(loc.calcTabEndian, 'END'),
            'IEEE754',
            loc.calcTabCrcHash.split('/').first.trim(),
          ],
          index: _tabIndex,
          onChanged: (i) => setState(() => _tabIndex = i),
          dense: true,
        ),
        Expanded(
          child: IndexedStack(
            index: _tabIndex,
            children: const [
              _IntConvertTab(),
              _BitwiseTab(),
              _EndianTab(),
              _Ieee754Tab(),
              _CrcHashTab(),
            ],
          ),
        ),
      ]),
    );
  }
}

// 顶部分段标签空间有限：优先用本地化短名，过长时退回紧凑缩写，避免窄屏溢出。
String _shortTab(String localized, String compact) =>
    localized.length <= 6 ? localized : compact;

// ==================== 通用小部件 ====================

class _Field extends StatelessWidget {
  final String label;
  final TextEditingController controller;
  final String? hint;
  final int lines;

  const _Field({
    required this.label,
    required this.controller,
    this.hint,
    this.lines = 1,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: TextField(
        controller: controller,
        maxLines: lines,
        style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          isDense: true,
          border: const OutlineInputBorder(),
        ),
      ),
    );
  }
}

class _Dropdown<T> extends StatelessWidget {
  final String label;
  final T value;
  final List<T> items;
  final String Function(T) labelOf;
  final ValueChanged<T> onChanged;

  const _Dropdown({
    required this.label,
    required this.value,
    required this.items,
    required this.labelOf,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: DropdownButtonFormField<T>(
        initialValue: value,
        isDense: true,
        decoration: InputDecoration(
          labelText: label,
          isDense: true,
          border: const OutlineInputBorder(),
        ),
        items: items
            .map((item) => DropdownMenuItem<T>(value: item, child: Text(labelOf(item))))
            .toList(),
        onChanged: (v) {
          if (v != null) onChanged(v);
        },
      ),
    );
  }
}

/// 结果展示：把引擎返回的 Map 逐行列出，点一下即可复制该行取值。
class _ResultView extends StatelessWidget {
  final Map<String, dynamic>? data;

  const _ResultView({this.data});

  @override
  Widget build(BuildContext context) {
    final result = data;
    final cs = Theme.of(context).colorScheme;
    if (result == null) {
      return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Text(AppLocalizations.of(context)!.calcEmptyHint,
            style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12)),
      );
    }
    if (result.containsKey('error')) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: cs.errorContainer,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: cs.outlineVariant),
        ),
        child: Text('${result['error']}',
            style: TextStyle(color: cs.onErrorContainer, fontSize: 13, fontFamily: 'monospace')),
      );
    }
    final rows = result.entries.where((e) => !e.key.startsWith('_')).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: rows.map((e) {
        final text = e.value is List ? e.value.join(', ') : '${e.value}';
        return InkWell(
          onTap: () {
            Clipboard.setData(ClipboardData(text: text));
            ScaffoldMessenger.of(context)
                .showSnackBar(SnackBar(content: Text(AppLocalizations.of(context)!.calcCopiedKey(e.key)),
                    duration: const Duration(seconds: 1)));
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 120,
                  child: Text(e.key,
                      style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                      overflow: TextOverflow.ellipsis),
                ),
                Expanded(
                  child: SelectableText(
                    text,
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                    contextMenuBuilder: ui_cm.contextMenu,
                    ),
                ),
              ],
            ),
          ),
        );
      }).toList(),
    );
  }
}

class _RunButton extends StatelessWidget {
  final VoidCallback onPressed;

  const _RunButton({required this.onPressed});

  @override
  Widget build(BuildContext context) {
    return ToolSectionCard(
      padding: EdgeInsets.zero,
      child: ToolActionBar(alignEnd: false, children: [
        FilledButton.icon(
            onPressed: onPressed,
            icon: const Icon(Icons.play_arrow_rounded, size: 17),
            label: Text(AppLocalizations.of(context)!.calcCompute,
                style: const TextStyle(fontSize: 12.5))),
      ]),
    );
  }
}

// ==================== 1. 进制与补码 ====================

class _IntConvertTab extends StatefulWidget {
  const _IntConvertTab();

  @override
  State<_IntConvertTab> createState() => _IntConvertTabState();
}

class _IntConvertTabState extends State<_IntConvertTab> {
  final _value = TextEditingController(text: '0xFFFF');
  int _width = 16;
  Map<String, dynamic>? _result;

  @override
  void initState() {
    super.initState();
    _compute();
  }

  @override
  void dispose() {
    _value.dispose();
    super.dispose();
  }

  void _compute() {
    setState(() {
      _result = CalcEngine.run('int_convert', {'value': _value.text, 'width': _width});
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        ToolSectionCard(child: Column(children: [
        _Field(
          label: AppLocalizations.of(context)!.calcLabelValue,
          controller: _value,
          hint: AppLocalizations.of(context)!.calcIntValueHint,
        ),
        _Dropdown<int>(
          label: AppLocalizations.of(context)!.calcLabelWidth,
          value: _width,
          items: const [8, 16, 32, 64, 128],
          labelOf: (v) => AppLocalizations.of(context)!.calcNBits(v),
          onChanged: (v) => setState(() => _width = v),
        ),
        ])),
        _RunButton(onPressed: _compute),
        ToolSectionCard(child: _ResultView(data: _result)),
      ],
    );
  }
}

// ==================== 2. 位运算 ====================

class _BitwiseTab extends StatefulWidget {
  const _BitwiseTab();

  @override
  State<_BitwiseTab> createState() => _BitwiseTabState();
}

class _BitwiseTabState extends State<_BitwiseTab> {
  final _a = TextEditingController(text: '0xF0F0');
  final _b = TextEditingController(text: '0x0FF0');
  String _operation = 'and';
  int _width = 32;
  Map<String, dynamic>? _result;

  static const _ops = ['and', 'or', 'xor', 'not', 'shl', 'shr', 'sar', 'rol', 'ror'];
  static const _shiftOps = {'shl', 'shr', 'sar', 'rol', 'ror'};

  bool get _isShift => _shiftOps.contains(_operation);

  @override
  void initState() {
    super.initState();
    _compute();
  }

  @override
  void dispose() {
    _a.dispose();
    _b.dispose();
    super.dispose();
  }

  void _compute() {
    final args = <String, dynamic>{
      'operation': _operation,
      'a': _a.text,
      'width': _width,
    };
    if (_isShift) {
      // 位移量按十进制传，避免「0x0FF0」被当成位移 4080 位
      args['shift'] = _b.text;
    } else if (_operation != 'not') {
      args['b'] = _b.text;
    }
    setState(() => _result = CalcEngine.run('bitwise', args));
  }

  @override
  Widget build(BuildContext context) {
    final needsB = _operation != 'not';
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        ToolSectionCard(child: Column(children: [
        _Dropdown<String>(
          label: AppLocalizations.of(context)!.calcLabelOperation,
          value: _operation,
          items: _ops,
          labelOf: (v) => v,
          onChanged: (v) => setState(() => _operation = v),
        ),
        _Field(label: AppLocalizations.of(context)!.calcLabelOperandA, controller: _a),
        if (needsB)
          _Field(
            label: _isShift
                ? AppLocalizations.of(context)!.calcLabelShiftAmount
                : AppLocalizations.of(context)!.calcLabelOperandB,
            controller: _b,
            hint: _isShift
                ? AppLocalizations.of(context)!.calcHintShiftExample
                : AppLocalizations.of(context)!.calcHintOperandBExample,
          ),
        _Dropdown<int>(
          label: AppLocalizations.of(context)!.calcLabelWidth,
          value: _width,
          items: const [8, 16, 32, 64],
          labelOf: (v) => AppLocalizations.of(context)!.calcNBits(v),
          onChanged: (v) => setState(() => _width = v),
        ),
        ])),
        _RunButton(onPressed: _compute),
        ToolSectionCard(child: _ResultView(data: _result)),
      ],
    );
  }
}

// ==================== 3. 字节序 ====================

class _EndianTab extends StatefulWidget {
  const _EndianTab();

  @override
  State<_EndianTab> createState() => _EndianTabState();
}

class _EndianTabState extends State<_EndianTab> {
  final _value = TextEditingController(text: '0x78563412');
  int? _widthBytes;
  Map<String, dynamic>? _result;

  @override
  void initState() {
    super.initState();
    _compute();
  }

  @override
  void dispose() {
    _value.dispose();
    super.dispose();
  }

  void _compute() {
    final args = <String, dynamic>{'value': _value.text};
    if (_widthBytes != null) args['widthBytes'] = _widthBytes;
    setState(() => _result = CalcEngine.run('endian_swap', args));
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        ToolSectionCard(child: Column(children: [
        _Field(
            label: AppLocalizations.of(context)!.calcLabelHexData,
            controller: _value,
            hint: AppLocalizations.of(context)!.calcHintHexDataExample),
        _Dropdown<int>(
          label: AppLocalizations.of(context)!.calcLabelByteWidth,
          value: _widthBytes ?? 0,
          items: const [0, 2, 4, 8, 16],
          labelOf: (v) => v == 0
              ? AppLocalizations.of(context)!.calcByteWidthAuto
              : AppLocalizations.of(context)!.calcNBytes(v),
          onChanged: (v) => setState(() => _widthBytes = v == 0 ? null : v),
        ),
        ])),
        _RunButton(onPressed: _compute),
        ToolSectionCard(child: _ResultView(data: _result)),
      ],
    );
  }
}

// ==================== 4. IEEE 754 ====================

class _Ieee754Tab extends StatefulWidget {
  const _Ieee754Tab();

  @override
  State<_Ieee754Tab> createState() => _Ieee754TabState();
}

class _Ieee754TabState extends State<_Ieee754Tab> {
  final _value = TextEditingController(text: '0x3f800000');
  String _precision = 'float32';
  Map<String, dynamic>? _result;

  @override
  void initState() {
    super.initState();
    _compute();
  }

  @override
  void dispose() {
    _value.dispose();
    super.dispose();
  }

  void _compute() {
    setState(() {
      _result = CalcEngine.run('ieee754', {'value': _value.text, 'precision': _precision});
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        ToolSectionCard(child: Column(children: [
        _Field(
          label: AppLocalizations.of(context)!.calcLabelMachineOrValue,
          controller: _value,
          hint: AppLocalizations.of(context)!.calcIeeeHint,
        ),
        _Dropdown<String>(
          label: AppLocalizations.of(context)!.calcLabelPrecision,
          value: _precision,
          items: const ['float32', 'float64'],
          labelOf: (v) => v,
          onChanged: (v) => setState(() => _precision = v),
        ),
        ])),
        _RunButton(onPressed: _compute),
        ToolSectionCard(child: _ResultView(data: _result)),
      ],
    );
  }
}

// ==================== 5. CRC 与哈希 ====================

class _CrcHashTab extends StatefulWidget {
  const _CrcHashTab();

  @override
  State<_CrcHashTab> createState() => _CrcHashTabState();
}

class _CrcHashTabState extends State<_CrcHashTab> {
  final _data = TextEditingController(text: '31 32 33 34 35 36 37 38 39');
  final _key = TextEditingController();
  String _kind = 'crc32';
  String _inputFormat = 'hex';
  Map<String, dynamic>? _result;

  static const _crcAlgorithms = ['crc32', 'crc16_ccitt', 'crc16_modbus', 'crc16_xmodem', 'crc16_ibm'];
  static const _hashAlgorithms = ['md5', 'sha1', 'sha256', 'sha384', 'sha512'];
  static const _hmacAlgorithms = [
    'hmac-md5',
    'hmac-sha1',
    'hmac-sha256',
    'hmac-sha384',
    'hmac-sha512',
  ];

  bool get _isCrc => _kind.startsWith('crc');
  bool get _isHmac => _kind.startsWith('hmac-');

  @override
  void initState() {
    super.initState();
    _compute();
  }

  @override
  void dispose() {
    _data.dispose();
    _key.dispose();
    super.dispose();
  }

  void _compute() {
    setState(() {
      if (_isHmac) {
        // 走 calculate-mcp 的 crypto_calc 分流：action=hmac + 算法名去掉前缀。
        _result = CalcEngine.run('crypto', {
          'action': 'hmac',
          'algorithm': _kind.substring('hmac-'.length),
          'key': _key.text,
          'data': _data.text,
          'inputFormat': _inputFormat,
        });
      } else if (_isCrc) {
        _result = CalcEngine.run('crc', {
          'algorithm': _kind,
          'data': _data.text,
          'inputFormat': _inputFormat,
        });
      } else {
        _result = CalcEngine.run('hash', {
          'algorithm': _kind,
          'data': _data.text,
          'inputFormat': _inputFormat,
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        ToolSectionCard(child: Column(children: [
        _Dropdown<String>(
          label: AppLocalizations.of(context)!.calcLabelAlgorithm,
          value: _kind,
          items: [..._crcAlgorithms, ..._hashAlgorithms, ..._hmacAlgorithms],
          labelOf: (v) => v,
          onChanged: (v) => setState(() => _kind = v),
        ),
        _Dropdown<String>(
          label: AppLocalizations.of(context)!.calcLabelInputFormat,
          value: _inputFormat,
          items: const ['hex', 'utf8', 'base64'],
          labelOf: (v) => v,
          onChanged: (v) => setState(() => _inputFormat = v),
        ),
        if (_isHmac)
          _Field(
            label: AppLocalizations.of(context)!.calcLabelHmacKey,
            controller: _key,
            hint: 'secret',
          ),
        _Field(label: AppLocalizations.of(context)!.calcLabelData, controller: _data, lines: 3),
        ])),
        _RunButton(onPressed: _compute),
        ToolSectionCard(child: _ResultView(data: _result)),
      ],
    );
  }
}
