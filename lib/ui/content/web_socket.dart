import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:proxypin/ui/component/utils.dart';
import 'package:proxypin/utils/lang.dart';

import '../../l10n/app_localizations.dart';
import '../../network/http/http.dart';
import '../../network/http/websocket.dart';
import '../../network/util/ws_payload_decoder.dart';
import '../../utils/platform.dart';
import '../component/app_dialog.dart';
import '../component/json/json_text.dart';
import '../component/json/json_viewer.dart';
import '../component/json/theme.dart';
import 'package:proxypin/ui/component/utils.dart' as ui_cm;

///以聊天对话框样式展示websocket消息
class Websocket extends StatefulWidget {
  final ValueWrap<HttpRequest> request;
  final ValueWrap<HttpResponse> response;

  const Websocket(this.request, this.response, {super.key});

  @override
  State<Websocket> createState() => _WebsocketState();
}

class _WebsocketState extends State<Websocket> {
  List<WebSocketFrame> _merged = const <WebSocketFrame>[];
  String _mergedKey = '';

  /// 合并两侧的帧并按时间排序，结果按「帧数 + 最后一帧时间」缓存。
  ///
  /// 原来直接在 build 里 `List.from` + `addAll` + `sort()`：长连接（每秒几百帧、
  /// 单侧上限 2 万帧）时每来一帧都要复制 4 万个元素再全量排序，主 isolate 会被
  /// 一直占着 —— 表现就是「点开 WebSocket 请求后界面很卡」。
  List<WebSocketFrame> _mergeMessages(HttpRequest? req, HttpResponse? resp) {
    final reqFrames = req?.messages ?? const <WebSocketFrame>[];
    final respFrames = resp?.messages ?? const <WebSocketFrame>[];
    final key = '${reqFrames.length}|${respFrames.length}|'
        '${reqFrames.isEmpty ? 0 : reqFrames.last.time.millisecondsSinceEpoch}|'
        '${respFrames.isEmpty ? 0 : respFrames.last.time.millisecondsSinceEpoch}';
    if (key == _mergedKey) return _merged;
    _mergedKey = key;
    // 两侧各自按时间追加（近似有序），这里仍做一次排序保证交错顺序正确。
    _merged = <WebSocketFrame>[...reqFrames, ...respFrames]
      ..sort((a, b) => a.time.compareTo(b.time));
    return _merged;
  }

  @override
  Widget build(BuildContext context) {
    AppLocalizations localizations = AppLocalizations.of(context)!;

    final request = widget.request.get();
    if (request == null) {
      return const SizedBox();
    }
    final messages = _mergeMessages(request, widget.response.get());

    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 15),
      itemCount: messages.length,
      itemBuilder: (context, index) {
        var message = messages[index];
        var avatar = SelectionContainer.disabled(
            child: CircleAvatar(
                backgroundColor: message.isFromClient ? Colors.green : Colors.blue,
                child:
                    Text(message.isFromClient ? 'C' : 'S', style: const TextStyle(fontSize: 18, color: Colors.white))));

        var previewButton = IconButton(
          tooltip: "Preview",
          onPressed: () {
            showDialog(context: context, builder: (context) => PacketPreviewDialog(bytes: message.payloadData));
          },
          icon: Icon(Icons.expand_more, color: ColorScheme.of(context).primary),
        );

        return Padding(
            padding: const EdgeInsets.only(bottom: 5),
            child: Row(
              mainAxisAlignment: message.isFromClient ? MainAxisAlignment.start : MainAxisAlignment.end,
              children: [
                if (message.isFromClient) avatar,
                const SizedBox(width: 8),
                Flexible(
                  child: Column(
                      crossAxisAlignment: message.isFromClient ? CrossAxisAlignment.start : CrossAxisAlignment.end,
                      children: [
                        SelectionContainer.disabled(
                            child:
                                Text(message.time.format(), style: const TextStyle(fontSize: 12, color: Colors.grey))),
                        Row(mainAxisSize: MainAxisSize.min, children: [
                          if (!message.isFromClient) previewButton,
                          Flexible(
                            child: Container(
                                padding: const EdgeInsets.all(8),
                                decoration: BoxDecoration(
                                  color: message.isFromClient
                                      ? Colors.green.withValues(alpha: 0.26)
                                      : Colors.blue.withValues(alpha: 0.3),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: SelectableText(
                                  _bubbleText(message, AppLocalizations.of(context)!),
                                  maxLines: 3,
                                  minLines: 1,
                                  contextMenuBuilder: (context, editableTextState) =>
                                      contextMenu(context, editableTextState,
                                          customItem: ContextMenuButtonItem(
                                            label: localizations.download,
                                            onPressed: () => _savePayload(context, message.payloadData),
                                            type: ContextMenuButtonType.custom,
                                          )),
                                )),
                          ),
                          if (message.isFromClient) previewButton,
                        ])
                      ]),
                ),
                const SizedBox(width: 8),
                if (!message.isFromClient) avatar,
              ],
            ));
      },
    );
  }

  /// 列表气泡展示文本：二进制帧先自动解码，尽量给出可读内容（上游 #623）
  static String _bubbleText(WebSocketFrame message, AppLocalizations loc) {
    if (!message.isBinary) {
      return message.payloadDataAsString;
    }
    final decoded = WsPayloadDecoder.decode(message.payloadData, loc);
    if (decoded.kind == WsPayloadKind.text || decoded.kind == WsPayloadKind.json) {
      return decoded.text ?? decoded.label;
    }
    // 图片 / 压缩 / 未知二进制：展示识别出的类型标签，点开预览可进一步查看
    return '[${decoded.label}]';
  }
}

class PacketPreviewDialog extends StatefulWidget {
  final List<int> bytes;

  const PacketPreviewDialog({super.key, required this.bytes});

  @override
  State<PacketPreviewDialog> createState() => _PacketPreviewDialogState();
}

class _PacketPreviewDialogState extends State<PacketPreviewDialog> {
  int tabIndex = 0; // 当前选中的 tab（含动态 tab 时用于保持位置）

  /// 每次打开对话框解码一次（字节不变）
  late final WsDecodedPayload _decoded =
      WsPayloadDecoder.decode(Uint8List.fromList(widget.bytes), AppLocalizations.of(context)!);
  late final bool _isJson = _decoded.text != null && WsPayloadDecoder.looksJson(_decoded.text!);

  /// JSON 解析结果只算一次：`jsonText()` 与 `jsonView()` 以前每次 build 都各自
  /// `json.decode` 一遍（切页签、主题变化会重建整个 Dialog → 大帧每次重解析两遍）。
  bool _jsonParsed = false;
  dynamic _parsedJson;

  dynamic get _jsonOrNull {
    if (!_jsonParsed) {
      _jsonParsed = true;
      final body = _decoded.text ?? safeTextPreview(widget.bytes);
      try {
        _parsedJson = json.decode(body);
      } catch (_) {
        _parsedJson = null;
      }
    }
    return _parsedJson;
  }

  @override
  Widget build(BuildContext context) {
    final tabs = <Tab>[];
    final views = <Widget>[];

    // 图片：直接渲染（上游 #623）
    if (_decoded.hasImage) {
      tabs.add(const Tab(text: 'IMAGE'));
      views.add(_scroll(imageView()));
    }
    // 压缩解压出的文本
    if (_decoded.kind == WsPayloadKind.compressed && _decoded.text != null) {
      tabs.add(const Tab(text: 'DECOMPRESSED'));
      views.add(_scroll(SelectableText(_decoded.text!, contextMenuBuilder: ui_cm.contextMenu)));
    }
    // JSON（文本或解压后）
    if (_isJson) {
      tabs.add(const Tab(text: 'JSON Text'));
      views.add(_scroll(jsonText()));
      tabs.add(const Tab(text: 'JSON'));
      views.add(_scroll(jsonView()));
    }
    // 始终提供 TEXT / HEX
    tabs.add(const Tab(text: 'TEXT'));
    views.add(_scroll(SelectableText(safeTextPreview(widget.bytes), contextMenuBuilder: ui_cm.contextMenu)));
    tabs.add(const Tab(text: 'HEX'));
    views.add(_scroll(SelectableText(_hexDump(widget.bytes), contextMenuBuilder: ui_cm.contextMenu)));

    final initial = tabIndex < tabs.length ? tabIndex : 0;

    return AlertDialog(
      content: SizedBox(
        width: min(MediaQuery.of(context).size.width * 0.8, 700),
        height: min(MediaQuery.of(context).size.height * 0.6, 650),
        child: DefaultTabController(
          length: tabs.length,
          initialIndex: initial,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            TabBar(
              isScrollable: true,
              tabs: tabs,
              onTap: (index) {
                setState(() {
                  tabIndex = index;
                });
              },
            ),
            Expanded(child: TabBarView(children: views)),
          ]),
        ),
      ),
      actions: [
        TextButton(onPressed: () => _savePayload(context, widget.bytes), child: Text(AppLocalizations.of(context)!.save)),
        TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(MaterialLocalizations.of(context).closeButtonLabel))
      ],
    );
  }

  Widget _scroll(Widget child) =>
      SingleChildScrollView(padding: const EdgeInsets.all(8.0), child: child);

  /// 标准 hex dump：偏移 + 每 8 字节一组 + 右侧 ASCII。
  ///
  /// 以前是「所有字节用空格连成一整行」—— 几十 KB 的帧在 SelectableText 里
  /// 是一行超长文本，既滚动不动也读不出结构。超过 64KB 只显示前 64KB：
  /// 二进制帧的可读价值主要在开头（协议头），全量渲染反而卡。
  static String _hexDump(List<int> bytes) {
    const maxBytes = 64 * 1024;
    final shown = bytes.length > maxBytes ? bytes.sublist(0, maxBytes) : bytes;
    final sb = StringBuffer();
    for (var i = 0; i < shown.length; i += 16) {
      final end = (i + 16 < shown.length) ? i + 16 : shown.length;
      final offset = i.toRadixString(16).padLeft(8, '0');
      final hex = StringBuffer();
      final ascii = StringBuffer();
      for (var j = i; j < i + 16; j++) {
        if (j < end) {
          final b = shown[j] > 255 ? 255 : (shown[j] < 0 ? 0 : shown[j]);
          hex.write(b.toRadixString(16).padLeft(2, '0'));
          ascii.write(b >= 32 && b < 127 ? String.fromCharCode(b) : '.');
        } else {
          hex.write('  ');
        }
        hex.write(j == i + 7 ? '  ' : ' ');
      }
      sb.writeln('$offset  $hex |$ascii|');
    }
    if (bytes.length > maxBytes) {
      sb.writeln('… (${bytes.length - maxBytes} more bytes not shown)');
    }
    return sb.toString();
  }

  /// 图片视图（上游 #623）
  Widget imageView() {
    final bytes = _decoded.imageBytes;
    if (bytes == null) return const SizedBox();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(_decoded.label, style: const TextStyle(fontSize: 12)),
        const SizedBox(height: 8),
        Image.memory(
          bytes,
          fit: BoxFit.contain,
          errorBuilder: (context, error, stack) => Text(AppLocalizations.of(context)!.imageRenderFailed('$error')),
        ),
      ],
    );
  }

  Widget jsonText() {
    final jsonData = _jsonOrNull;
    if (jsonData == null) {
      return SelectableText(safeTextPreview(widget.bytes), contextMenuBuilder: ui_cm.contextMenu);
    }

    return JsonText(json: jsonData, indent: Platforms.isDesktop() ? '    ' : '  ', colorTheme: ColorTheme.of(context));
  }

  Widget jsonView() {
    final jsonData = _jsonOrNull;
    if (jsonData == null) {
      return SelectableText(safeTextPreview(widget.bytes), contextMenuBuilder: ui_cm.contextMenu);
    }
    return JsonViewer(jsonData, colorTheme: ColorTheme.of(context));
  }

  /// Decode bytes to string, non-printable as '.'
  String safeTextPreview(List<int> bytes) {
    try {
      return utf8.decode(bytes);
    } catch (_) {
      return bytes.map((b) => b >= 32 && b <= 126 ? String.fromCharCode(b) : '.').join();
    }
  }
}

/// 保存 WebSocket 载荷为文件。
///
/// 桌面端统一走 [Platforms.saveFileAdaptive] 拿路径后自行写盘——`FilePicker.saveFile`
/// 在桌面端不保证写出 bytes（上游 #902 同款问题）。文件扩展名按识别结果给出，
/// 图片存成对应图片格式，文本/JSON 存成 .txt，其余存 .bin。
Future<void> _savePayload(BuildContext context, List<int> bytes) async {
  final decoded = WsPayloadDecoder.decode(Uint8List.fromList(bytes), AppLocalizations.of(context)!);
  final ext = decoded.imageFormat ??
      ((decoded.kind == WsPayloadKind.text || decoded.kind == WsPayloadKind.json) ? 'txt' : 'bin');
  final String? path = await Platforms.saveFileAdaptive(fileName: 'websocket.$ext');
  if (path == null) return;
  await File(path).writeAsBytes(bytes);
  if (context.mounted) {
    CustomToast.success(AppLocalizations.of(context)!.saveSuccess).show(context);
  }
}
