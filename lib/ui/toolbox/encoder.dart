import 'dart:convert';
import 'dart:io' show gzip, zlib;

import 'package:crypto/crypto.dart';
import 'package:proxypin/ui/component/multi_window_compat.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/ui/component/tool_action_bar.dart';

///编码类型
enum EncoderType {
  url,
  base64,
  base32,
  hex,
  unicode,
  html,
  gzip,
  deflate,
  urlParams,
  md5;

  static EncoderType nameOf(String name) {
    for (var value in values) {
      if (value.name == name) {
        return value;
      }
    }
    return url;
  }
}

class EncoderWidget extends StatefulWidget {
  final EncoderType type;
  final WindowController? windowController;
  final String? text;

  const EncoderWidget({super.key, required this.type, this.windowController, this.text});

  @override
  State<EncoderWidget> createState() => _EncoderState();
}

class _EncoderState extends State<EncoderWidget> {
  List<String> _labels(AppLocalizations l) => [
        'URL',
        'Base64',
        'Base32',
        'Hex',
        'Unicode',
        'HTML',
        'GZip',
        'Deflate',
        l.encoderParams,
        'MD5',
      ];

  late EncoderType type;

  /// 选中的编码类型下标（用 ToolPillTabs 的整块胶囊切换，不再用老的手写页签）。
  int _index = 0;

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  String inputText = '';
  final TextEditingController inputTextController = TextEditingController();
  TextEditingController outputTextController = TextEditingController();

  @override
  void initState() {
    super.initState();
    type = widget.type;
    _index = type.index;
    inputText = widget.text ?? '';
    inputTextController.text = inputText;
    HardwareKeyboard.instance.addHandler(onKeyEvent);
  }

  @override
  void dispose() {
    inputTextController.dispose();
    // outputTextController 之前从未释放：反复打开编码/解码页（含桌面多窗口子窗口）
    // 每次都泄漏一个 controller 及其监听器。
    outputTextController.dispose();
    HardwareKeyboard.instance.removeHandler(onKeyEvent);
    super.dispose();
  }

  bool onKeyEvent(KeyEvent event) {
    if ((HardwareKeyboard.instance.isMetaPressed || HardwareKeyboard.instance.isControlPressed) &&
        event.logicalKey == LogicalKeyboardKey.keyW) {
      HardwareKeyboard.instance.removeHandler(onKeyEvent);
      widget.windowController?.close();
      return true;
    }

    return false;
  }

  void _selectType(int index) {
    setState(() {
      _index = index;
      type = EncoderType.values[index];
      outputTextController.clear();
    });
  }

  void _setInput(String text) {
    inputTextController.text = text;
    inputText = text;
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text ?? '';
    if (text.isEmpty) return;
    // 读剪贴板是异步的，回来时页面可能已经 dispose。
    if (!mounted) return;
    setState(() => _setInput(text));
  }

  void _copyOutput() {
    final text = outputTextController.text;
    if (text.isEmpty) return;
    Clipboard.setData(ClipboardData(text: text));
    FlutterToastr.show(localizations.copied, context);
  }

  /// 交换输入/输出：把上一步结果再丢回输入区，方便连续编解码。
  void _swap() {
    final out = outputTextController.text;
    if (out.isEmpty) return;
    setState(() {
      _setInput(out);
      outputTextController.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final labels = _labels(localizations);
    return Scaffold(
      resizeToAvoidBottomInset: true,
      appBar: AppBar(
        title: Text('${type.name.toUpperCase()}${localizations.encode}', style: const TextStyle(fontSize: 16)),
        centerTitle: true,
      ),
      body: Column(
        children: [
          _pillTabs(labels),
          ToolActionBar(
            children: [
              ToolActionButton(icon: ToolIcons.paste, tooltip: localizations.paste, onPressed: _paste),
              ToolActionButton(icon: ToolIcons.copy, tooltip: localizations.copy, onPressed: _copyOutput),
              ToolActionButton(
                icon: ToolIcons.clear,
                tooltip: localizations.clear,
                onPressed: () => setState(() {
                  _setInput('');
                  outputTextController.clear();
                }),
              ),
              ToolActionButton(
                icon: Icons.swap_vert_outlined,
                tooltip: localizations.encodeResult,
                onPressed: _swap,
              ),
            ],
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.only(top: 4, bottom: 14),
              children: [
                ToolSectionCard(
                  title: localizations.encodeInput,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TextFormField(
                        controller: inputTextController,
                        minLines: 5,
                        maxLines: 10,
                        onTapOutside: (event) => FocusManager.instance.primaryFocus?.unfocus(),
                        onChanged: (text) => inputText = text,
                        decoration: const InputDecoration(border: OutlineInputBorder()),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 12,
                        runSpacing: 8,
                        children: [
                          FilledButton.icon(
                            icon: const Icon(Icons.play_arrow_rounded, size: 18),
                            onPressed: encode,
                            label: Text('${type.name.toUpperCase()}${localizations.encode}'),
                          ),
                          if (type != EncoderType.md5)
                            OutlinedButton.icon(
                              icon: const Icon(Icons.arrow_downward_rounded, size: 18),
                              onPressed: decode,
                              label: Text('${type.name.toUpperCase()}${localizations.decode}'),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
                ToolSectionCard(
                  title: localizations.encodeResult,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: cs.outlineVariant, width: 1),
                    ),
                    child: TextFormField(
                      controller: outputTextController,
                      readOnly: true,
                      minLines: 4,
                      maxLines: 10,
                      style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
                      decoration: const InputDecoration(border: InputBorder.none, isDense: true),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 10 个编码类型的横向滚动胶囊条。
  ///
  /// [ToolPillTabs] 在 expand=false 时按 Row + Flexible 均分宽度，直接塞进
  /// 横向 SingleChildScrollView 会得到无界宽度而报错，因此这里按“标签数 × 单
  /// 个最小宽度”给一个有界宽度，超出屏幕时整体横向滚动滚动。
  Widget _pillTabs(List<String> labels) {
    return LayoutBuilder(builder: (context, constraints) {
      const double minTabWidth = 78;
      final double need = labels.length * minTabWidth;
      if (need <= constraints.maxWidth) {
        return ToolPillTabs(labels: labels, index: _index, onChanged: _selectType, dense: true);
      }
      return SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: SizedBox(
          width: need,
          child: ToolPillTabs(
            labels: labels,
            index: _index,
            onChanged: _selectType,
            expand: false,
            dense: true,
            margin: const EdgeInsets.fromLTRB(8, 6, 8, 6),
          ),
        ),
      );
    });
  }

  ///编码
  void encode() {
    var result = '';
    try {
      switch (type) {
        case EncoderType.url:
          result = Uri.encodeFull(inputText);
        case EncoderType.base64:
          result = base64.encode(utf8.encode(inputText));
        case EncoderType.md5:
          result = md5.convert(utf8.encode(inputText)).toString();
        case EncoderType.hex:
          result = utf8.encode(inputText).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
        case EncoderType.unicode:
          result = encodeToUnicode(inputText);
        case EncoderType.base32:
          result = encodeBase32(utf8.encode(inputText));
        case EncoderType.html:
          result = htmlEscape.convert(inputText);
        case EncoderType.gzip:
          result = gzipEncode(inputText);
        case EncoderType.deflate:
          result = zlibEncode(inputText);
        case EncoderType.urlParams:
          result = encodeQuery(inputText);
      }
    } catch (e) {
      FlutterToastr.show(localizations.encodeFail, context);
    }
    outputTextController.text = result;
  }

  ///解码
  void decode() {
    var result = '';
    try {
      switch (type) {
        case EncoderType.url:
          result = Uri.decodeFull(inputText);
        case EncoderType.base64:
          // 不再静默删除 '.'：旧实现想兼容 JWT，却把 a.b.c 三段拼起来按 4 取整
          // 补 '='，长度常常恰好合法 → 解出二进制垃圾而不是报错。
          var text = inputText.replaceAll(RegExp(r'\s'), '');
          if (text.length % 4 != 0) {
            text = text.padRight(text.length + (4 - text.length % 4), '=');
          }
          Uint8List compressed = base64.decode(text);
          try {
            result = utf8.decode(compressed);
          } catch (e) {
            result = String.fromCharCodes(compressed);
          }
        case EncoderType.hex:
          var hexText = inputText.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
          if (hexText.length.isOdd) hexText = '0$hexText';
          final bytes = <int>[];
          for (var i = 0; i < hexText.length; i += 2) {
            bytes.add(int.parse(hexText.substring(i, i + 2), radix: 16));
          }
          try {
            result = utf8.decode(bytes);
          } catch (e) {
            result = String.fromCharCodes(bytes);
          }
        case EncoderType.md5:
        case EncoderType.unicode:
          result = decodeFromUnicode(inputText);
        case EncoderType.base32:
          result = utf8.decode(decodeBase32(inputText), allowMalformed: true);
        case EncoderType.html:
          result = unescapeHtml(inputText);
        case EncoderType.gzip:
          result = gzipDecode(inputText);
        case EncoderType.deflate:
          result = zlibDecode(inputText);
        case EncoderType.urlParams:
          result = decodeQuery(inputText);
      }
    } catch (e, t) {
      logger.e("$e", error: e, stackTrace: t);
      FlutterToastr.show(localizations.decodeFail, context);
    }
    outputTextController.text = result;
  }

  String encodeToUnicode(String input) {
    final sb = StringBuffer();
    for (final rune in input.runes) {
      if (rune <= 0xFFFF) {
        sb.write('\\u${rune.toRadixString(16).padLeft(4, '0')}');
      } else {
        // BMP 之外（emoji / CJK 扩展 B 人名用字）必须写成代理对。
        // 旧实现直接输出 5 位的 \u1f600，而解码端只吃 4 位 → 解出 \u1f60 加一个
        // 残留字符 "0"，emoji 静默损坏。
        final v = rune - 0x10000;
        final high = 0xD800 + (v >> 10);
        final low = 0xDC00 + (v & 0x3FF);
        sb.write('\\u${high.toRadixString(16).padLeft(4, '0')}');
        sb.write('\\u${low.toRadixString(16).padLeft(4, '0')}');
      }
    }
    return sb.toString();
  }

  String decodeFromUnicode(String input) {
    final sb = StringBuffer();
    var i = 0;
    while (i < input.length) {
      if (input[i] != '\\' || i + 1 >= input.length || input[i + 1] != 'u') {
        sb.write(input[i]);
        i++;
        continue;
      }
      // \u{1F600}
      if (i + 2 < input.length && input[i + 2] == '{') {
        final end = input.indexOf('}', i + 3);
        if (end > 0) {
          final cp = int.tryParse(input.substring(i + 3, end), radix: 16);
          if (cp != null && cp <= 0x10FFFF) {
            sb.write(String.fromCharCodes([cp]));
            i = end + 1;
            continue;
          }
        }
      }
      // \uXXXX，以及连续的代理对 \uD83D\uDE00
      if (i + 6 <= input.length) {
        final first = int.tryParse(input.substring(i + 2, i + 6), radix: 16);
        if (first != null) {
          if (first >= 0xD800 && first <= 0xDBFF && i + 12 <= input.length && input[i + 6] == '\\' && input[i + 7] == 'u') {
            final second = int.tryParse(input.substring(i + 8, i + 12), radix: 16);
            if (second != null && second >= 0xDC00 && second <= 0xDFFF) {
              sb.write(String.fromCharCodes([0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)]));
              i += 12;
              continue;
            }
          }
          sb.write(String.fromCharCodes([first]));
          i += 6;
          continue;
        }
      }
      sb.write(input[i]);
      i++;
    }
    return sb.toString();
  }

  static const String _base32Alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';

  String encodeBase32(List<int> bytes) {
    final out = StringBuffer();
    var buffer = 0;
    var bits = 0;
    for (final b in bytes) {
      buffer = (buffer << 8) | (b & 0xff);
      bits += 8;
      while (bits >= 5) {
        out.write(_base32Alphabet[(buffer >> (bits - 5)) & 31]);
        bits -= 5;
      }
    }
    if (bits > 0) {
      out.write(_base32Alphabet[(buffer << (5 - bits)) & 31]);
    }
    while (out.length % 8 != 0) {
      out.write('=');
    }
    return out.toString();
  }

  List<int> decodeBase32(String input) {
    final clean = input.toUpperCase().replaceAll(RegExp(r'[^A-Z2-7]'), '');
    final out = <int>[];
    var buffer = 0;
    var bits = 0;
    for (var i = 0; i < clean.length; i++) {
      final v = _base32Alphabet.indexOf(clean[i]);
      if (v < 0) continue;
      buffer = (buffer << 5) | v;
      bits += 5;
      if (bits >= 8) {
        out.add((buffer >> (bits - 8)) & 0xff);
        bits -= 8;
      }
    }
    return out;
  }

  String unescapeHtml(String input) {
    var result = input
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&apos;', "'")
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&');
    result = result.replaceAllMapped(
        RegExp(r'&#x([0-9a-fA-F]+);'), (m) => String.fromCharCode(int.parse(m.group(1)!, radix: 16)));
    result = result.replaceAllMapped(
        RegExp(r'&#(\d+);'), (m) => String.fromCharCode(int.parse(m.group(1)!)));
    return result;
  }

  String gzipEncode(String input) {
    return base64.encode(gzip.encode(utf8.encode(input)));
  }

  String gzipDecode(String input) {
    return utf8.decode(gzip.decode(base64.decode(input.trim())), allowMalformed: true);
  }

  String zlibEncode(String input) {
    return base64.encode(zlib.encode(utf8.encode(input)));
  }

  String zlibDecode(String input) {
    return utf8.decode(zlib.decode(base64.decode(input.trim())), allowMalformed: true);
  }

  String encodeQuery(String input) {
    final params = <String, String>{};
    for (final line in input.split('\n')) {
      final t = line.trim();
      if (t.isEmpty) continue;
      final idx = t.indexOf('=');
      if (idx < 0) {
        params[t] = '';
      } else {
        params[t.substring(0, idx).trim()] = t.substring(idx + 1).trim();
      }
    }
    return params.entries
        .map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
        .join('&');
  }

  String decodeQuery(String input) {
    final out = <String>[];
    for (final pair in input.split('&')) {
      if (pair.trim().isEmpty) continue;
      final idx = pair.indexOf('=');
      if (idx < 0) {
        out.add(Uri.decodeQueryComponent(pair.trim()));
      } else {
        out.add('${Uri.decodeQueryComponent(pair.substring(0, idx).trim())} = '
            '${Uri.decodeQueryComponent(pair.substring(idx + 1).trim())}');
      }
    }
    return out.join('\n');
  }
}
