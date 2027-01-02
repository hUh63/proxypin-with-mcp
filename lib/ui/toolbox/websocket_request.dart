import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:file_picker/file_picker.dart';

import '../../utils/platform.dart';
import 'package:proxypin/ui/component/tool_action_bar.dart';
import '../component/app_dialog.dart';
import '../component/json/json_text.dart';
import '../component/json/json_viewer.dart';
import '../component/json/theme.dart';
import 'package:proxypin/ui/component/utils.dart' as ui_cm;

/// Simple WebSocket request page: connect to ws/wss URL, send text, view messages
class WebSocketRequestPage extends StatefulWidget {
  final String? windowId; // optional for desktop multi-window
  const WebSocketRequestPage({super.key, this.windowId});

  @override
  State<WebSocketRequestPage> createState() => _WebSocketRequestPageState();
}

class _WebSocketRequestPageState extends State<WebSocketRequestPage> {
  final ScrollController _scrollController = ScrollController();
  bool _scrollScheduled = false;

  // whether the view is considered near the bottom. If false, auto-scroll is disabled
  bool _isNearBottom = true;
  static const double _autoScrollThreshold = 150.0;

  // key for the currently last message widget so we can ensureVisible it
  final GlobalKey _lastMessageKey = GlobalKey();

  // key for the input bar so we can position the jump button just above it
  final GlobalKey _inputBarKey = GlobalKey();
  final TextEditingController _urlController = TextEditingController(text: 'ws://');
  final TextEditingController _sendController = TextEditingController();
  final List<_WsMessage> _messages = [];

  WebSocket? _socket;
  StreamSubscription? _sub;
  bool _connecting = false;
  bool _connected = false;

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  void initState() {
    super.initState();
    // listen to scroll changes to determine whether we should auto-scroll
    _scrollController.addListener(() {
      if (!_scrollController.hasClients) return;
      final max = _scrollController.position.maxScrollExtent;
      final offset = _scrollController.offset;
      final near = (max - offset) <= _autoScrollThreshold;
      if (near != _isNearBottom) {
        setState(() {
          _isNearBottom = near;
        });
      }
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    _socket?.close();
    _scrollController.dispose();
    _urlController.dispose();
    _sendController.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    final url = _urlController.text.trim();
    if (url.isEmpty || !(url.startsWith('ws://') || url.startsWith('wss://'))) {
      CustomToast.error(localizations.wsInvalidUrl).show(context);
      return;
    }
    setState(() {
      _connecting = true;
    });
    try {
      final socket = await WebSocket.connect(url);
      // 连接是异步的：等待期间用户可能已经退出了本页。此时必须把刚建立的 socket
      // 关掉，否则它会逃过 dispose（dispose 只能关当时已知的 _socket）。
      if (!mounted) {
        await socket.close();
        return;
      }
      _socket = socket;
      _connected = true;
      _connecting = false;
      _listen();
      setState(() {});
      _addSys(localizations.connected);
    } catch (e) {
      if (!mounted) return;
      _connecting = false;
      _connected = false;
      setState(() {});
      _addSys(localizations.wsConnectFailed('$e'));
    }
  }

  void _listen() {
    _sub?.cancel();
    _sub = _socket?.listen((data) {
      if (!mounted) return;
      // data can be String or List<int>
      if (data is String) {
        _messages.add(_WsMessage(false, utf8.encode(data), false, time: DateTime.now()));
      } else if (data is List<int>) {
        _messages.add(_WsMessage(false, List<int>.from(data), true, time: DateTime.now()));
      } else {
        _messages.add(_WsMessage(false, utf8.encode('$data'), false, time: DateTime.now()));
      }
      setState(() {});
      _scheduleScroll();
    }, onError: (error) {
      if (!mounted) return;
      _addSys(localizations.commonError('$error'));
    }, onDone: () {
      if (!mounted) return;
      _connected = false;
      setState(() {});
      _addSys(localizations.wsClosed);
    });
  }

  Future<void> _disconnect() async {
    try {
      await _socket?.close();
    } catch (_) {}
    if (!mounted) return;
    _connected = false;
    setState(() {});
    _addSys(localizations.wsDisconnected);
  }

  void _sendText() {
    final text = _sendController.text.trim();
    if (!_connected || text.isEmpty) return;
    _socket?.add(text);
    _messages.add(_WsMessage(true, utf8.encode(text), false, time: DateTime.now()));
    _sendController.clear();
    setState(() {});
    _scheduleScroll();
  }

  Future<void> _sendFile() async {
    if (!_connected) return;
    try {
      String? path;
      if (Platforms.isMobile()) {
        final file = await FilePicker.pickFile();
        if (file == null) return;
        path = file.path;
      } else {
        final file = await FilePicker.pickFile();
        path = file?.path;
      }
      if (path == null) return;
      final file = File(path);
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) return;
      _socket?.add(bytes);
      _messages.add(_WsMessage(true, bytes.toList(), true, time: DateTime.now()));
      if (!mounted) return;
      setState(() {});
      _scheduleScroll();
      if (mounted) {
        CustomToast.success(AppLocalizations.of(context)!.send).show(context);
      }
    } catch (e) {
      if (mounted) {
        CustomToast.error(localizations.wsSendFileFailed('$e')).show(context);
      }
    }
  }

  void _addSys(String msg) {
    _messages.add(_WsMessage.system(msg));
    setState(() {});
    _scheduleScroll();
  }

  void _clearMessages() {
    if (_messages.isEmpty) return;
    setState(() {
      _messages.clear();
    });
  }

  String _formatTime(DateTime dt) {
    final d = dt.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(d.hour)}:${two(d.minute)}:${two(d.second)}';
  }

  String _formatSize(int bytes) {
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    double size = bytes.toDouble();
    int unitIndex = 0;
    while (size >= 1024 && unitIndex < units.length - 1) {
      size /= 1024;
      unitIndex++;
    }
    return '${size.toStringAsFixed(size < 10 ? 2 : 1)} ${units[unitIndex]}';
  }

  void _scheduleScroll() {
    // only auto-scroll when the user is already near the bottom
    if (!_isNearBottom) return;
    if (_scrollScheduled) return;
    _scrollScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      _scrollScheduled = false;
      // give layout a bit more time to settle (helps when many messages are added quickly)
      await Future.delayed(const Duration(milliseconds: 120));
      // prefer Scrollable.ensureVisible on the last message for more natural behavior
      try {
        final ctx = _lastMessageKey.currentContext;
        if (ctx != null && ctx.mounted) {
          // use alignment slightly above bottom to avoid being hidden by input controls
          await Scrollable.ensureVisible(ctx,
              duration: const Duration(milliseconds: 350), curve: Curves.easeInOut, alignment: 0.9);
          return;
        }
      } catch (_) {}
      await _animateToBottom();
    });
  }

  Future<void> _animateToBottom() async {
    if (!_scrollController.hasClients) return;
    final max = _scrollController.position.maxScrollExtent;
    try {
      await _scrollController.animateTo(max - 10, duration: Duration(milliseconds: 350), curve: Curves.easeInOut);
    } catch (_) {
      try {
        _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
      } catch (_) {}
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // Use a Stack so we can place a custom-styled "jump to latest" button
    return Scaffold(
      appBar: AppBar(
          title: Text('WebSocket', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w500)),
          centerTitle: true),
      body: Stack(children: [
        // main content
        Column(children: [
          ToolActionBar(children: [
            ToolActionButton(
              icon: ToolIcons.clear,
              tooltip: localizations.wsClearMessages,
              onPressed: _messages.isEmpty ? null : _clearMessages,
            ),
          ]),
          ToolSectionCard(
            child: Row(children: [
              Expanded(
                child: TextField(
                  controller: _urlController,
                  decoration: InputDecoration(
                      labelText: 'ws(s)://', border: const OutlineInputBorder(), isDense: true),
                ),
              ),
              const SizedBox(width: 8),
              if (_connected)
                OutlinedButton.icon(
                  onPressed: _connecting ? null : _disconnect,
                  icon: const Icon(Icons.link_off_outlined, size: 17),
                  label: Text(localizations.disconnect, style: const TextStyle(fontSize: 12.5)),
                  style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      minimumSize: const Size(0, 40)),
                )
              else
                FilledButton.icon(
                  onPressed: _connecting ? null : _connect,
                  icon: _connecting
                      ? const SizedBox(
                          width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.link_outlined, size: 17),
                  label: Text(localizations.connect, style: const TextStyle(fontSize: 12.5)),
                  style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      minimumSize: const Size(0, 40)),
                ),
            ]),
          ),
          Expanded(child: _messageList()),
          ToolSectionCard(
            key: _inputBarKey,
            margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
            child: Row(children: [
              ToolActionButton(
                icon: Icons.attach_file_outlined,
                tooltip: localizations.commonFile,
                onPressed: _connected ? _sendFile : null,
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Shortcuts(
                  shortcuts: {
                    // Enter sends
                    SingleActivator(LogicalKeyboardKey.enter): const _SendIntent(),
                    // Ctrl+Enter inserts newline (also meta/cmd on macOS)
                    SingleActivator(LogicalKeyboardKey.enter, control: true): const _InsertNewlineIntent(),
                    SingleActivator(LogicalKeyboardKey.enter, meta: true): const _InsertNewlineIntent(),
                  },
                  child: Actions(
                    actions: {
                      _SendIntent: CallbackAction<_SendIntent>(onInvoke: (intent) {
                        if (_connected) _sendText();
                        return null;
                      }),
                      _InsertNewlineIntent: CallbackAction<_InsertNewlineIntent>(onInvoke: (intent) {
                        // Insert a newline at the current cursor position
                        final controller = _sendController;
                        final text = controller.text;
                        final sel = controller.selection;
                        final start = sel.start >= 0 ? sel.start : text.length;
                        final end = sel.end >= 0 ? sel.end : text.length;
                        final newText = text.replaceRange(start, end, '\n');
                        controller.value = TextEditingValue(
                          text: newText,
                          selection: TextSelection.collapsed(offset: start + 1),
                        );
                        return null;
                      }),
                    },
                    child: TextField(
                      controller: _sendController,
                      minLines: 1,
                      maxLines: 4,
                      keyboardType: TextInputType.multiline,
                      textInputAction: TextInputAction.newline,
                      decoration: InputDecoration(
                        labelText: localizations.requestBody,
                        border: const OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              // circular send button
              Tooltip(
                message: localizations.send,
                child: Opacity(
                  opacity: _connected ? 1.0 : 0.5,
                  child: InkWell(
                    onTap: _connected ? _sendText : null,
                    borderRadius: BorderRadius.circular(20),
                    child: Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: cs.primary,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(Icons.send_outlined, color: cs.onPrimary, size: 20),
                    ),
                  ),
                ),
              ),
            ]),
          )
        ]),
        // positioned jump-to-latest button (custom style). It is placed above the input area and above
        // the keyboard by using MediaQuery.viewInsets.bottom as extra offset.
        if (!_isNearBottom)
          // pill-shaped jump button placed just above the input bar, aligned to the right
          Positioned(
            right: 16,
            bottom: () {
              final inputContext = _inputBarKey.currentContext;
              final viewInsets = MediaQuery.of(context).viewInsets.bottom;
              if (inputContext != null) {
                final renderBox = inputContext.findRenderObject() as RenderBox?;
                if (renderBox != null) {
                  final h = renderBox.size.height;
                  return (h + 12.0 + viewInsets);
                }
              }
              return 80.0 + viewInsets;
            }(),
            child: AnimatedOpacity(
              duration: const Duration(milliseconds: 220),
              opacity: !_isNearBottom ? 1.0 : 0.0,
              child: Semantics(
                label: localizations.wsJumpLatest,
                button: true,
                child: Material(
                  elevation: 0,
                  color: Colors.transparent,
                  child: InkWell(
                    onTap: () async {
                      await _animateToBottom();
                      if (!mounted) return;
                      if (!_isNearBottom) {
                        setState(() {
                          _isNearBottom = true;
                        });
                      }
                    },
                    borderRadius: BorderRadius.circular(20.0),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      decoration: BoxDecoration(
                        color: cs.primary,
                        borderRadius: BorderRadius.circular(20.0),
                      ),
                      child: Icon(Icons.arrow_downward, color: cs.onPrimary, size: 18),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ]),
    );
  }

  Widget _messageList() {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    // Add extra bottom padding when the jump button is visible to avoid covering content
    double baseBottom = 10;
    double extraBottom = 0;
    if (!_isNearBottom) {
      final inputContext = _inputBarKey.currentContext;
      if (inputContext != null) {
        final renderBox = inputContext.findRenderObject() as RenderBox?;
        if (renderBox != null) {
          // button height ~ 32 (pill) + margin 16; ensure some extra spacing for safe area
          extraBottom = 48; // conservative spacing
        }
      } else {
        extraBottom = 48;
      }
    }
    return ListView.separated(
      controller: _scrollController,
      padding: EdgeInsets.fromLTRB(10, 10, 10, baseBottom + extraBottom),
      itemBuilder: (context, index) {
        final m = _messages[index];
        if (m.isSystem) {
          return Center(
              child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SelectionContainer.disabled(
                  child: Text(_formatTime(m.time), style: textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant))),
              const SizedBox(height: 4),
              Text(m.textPreview(), style: textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
            ],
          ));
        }
        final displayOnLeft = !m.isClient;
        final avatar = CircleAvatar(
          backgroundColor: m.isClient ? cs.secondary : cs.primary,
          child: Text(m.isClient ? 'C' : 'S',
              style: TextStyle(color: m.isClient ? cs.onSecondary : cs.onPrimary)),
        );
        final bubbleText = m.isBinary ? '[binary ${_formatSize(m.bytes.length)}]' : m.textPreview();
        final bubble = Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: displayOnLeft ? cs.secondaryContainer : cs.primaryContainer,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.5)),
          ),
          child: SelectableText(bubbleText, contextMenuBuilder: ui_cm.contextMenu),
        );
        final previewButton = IconButton(
          onPressed: () {
            showDialog(context: context, builder: (context) => _PreviewDialog(bytes: m.bytes));
          },
          icon: Icon(Icons.expand_more, color: cs.primary),
        );
        // attach key to the last message so we can ensureVisible it
        final widgetKey = index == _messages.length - 1 ? _lastMessageKey : null;
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          key: widgetKey,
          child: Row(
            mainAxisAlignment: displayOnLeft ? MainAxisAlignment.start : MainAxisAlignment.end,
            children: [
              if (displayOnLeft) avatar,
              const SizedBox(width: 8),
              Flexible(
                child: Column(
                  crossAxisAlignment: displayOnLeft ? CrossAxisAlignment.start : CrossAxisAlignment.end,
                  children: [
                    SelectionContainer.disabled(
                        child: Text(_formatTime(m.time),
                            style: textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant))),
                    const SizedBox(height: 4),
                    Row(mainAxisSize: MainAxisSize.min, children: [
                      if (!displayOnLeft) previewButton,
                      Flexible(child: bubble),
                      if (displayOnLeft) previewButton,
                    ]),
                  ],
                ),
              ),
              if (!displayOnLeft) const SizedBox(width: 8),
              if (!displayOnLeft) avatar,
            ],
          ),
        );
      },
      separatorBuilder: (context, index) => const SizedBox(height: 8),
      itemCount: _messages.length,
    );
  }
}

class _WsMessage {
  final bool isClient;
  final List<int> bytes;
  final bool isBinary;
  final DateTime time;

  _WsMessage(this.isClient, this.bytes, this.isBinary, {DateTime? time}) : time = time ?? DateTime.now();

  bool get isSystem => bytes.isEmpty;

  String textPreview() {
    // 文本帧理论上都是合法 UTF-8，但对端发畸形帧时 utf8.decode 会抛 FormatException，
    // 而这里是在 build 里调的 —— 一抛就是整页红屏。退化用 allowMalformed 兜住。
    return utf8.decode(bytes, allowMalformed: true);
  }

  @override
  String toString() {
    return 'Message(isClient: $isClient, bytes: $bytes, isBinary: $isBinary, time: $time)';
  }

  factory _WsMessage.system(String text) {
    return _WsMessage(false, utf8.encode(text), false);
  }
}

class _PreviewDialog extends StatefulWidget {
  final List<int> bytes;

  const _PreviewDialog({required this.bytes});

  @override
  State<_PreviewDialog> createState() => _PreviewDialogState();
}

class _PreviewDialogState extends State<_PreviewDialog> {
  int tabIndex = 0; // 0: HEX, 1: TEXT

  /// 预览内容按「这一份 bytes」缓存。
  ///
  /// 旧实现每次 build 都重新 utf8.decode + json.decode（jsonView 里还解了两遍），
  /// 切页签/重建就整份重算一遍：几十 KB 的帧在切页签时会明显掉帧。
  /// 这里解一次就好，字节换了（同一个 State 被复用到别的消息）才失效。
  List<int>? _cacheFor;
  bool _isJson = false;
  String _textCache = '';
  String _safePreviewCache = '';
  String _hexCache = '';
  dynamic _jsonValue;
  bool _jsonParsed = false;

  void _ensureCache() {
    final bytes = widget.bytes;
    if (identical(_cacheFor, bytes)) return;
    _cacheFor = bytes;
    _isJson = _isJsonBytes(bytes);
    try {
      _textCache = utf8.decode(bytes, allowMalformed: true);
    } catch (_) {
      _textCache = String.fromCharCodes(bytes);
    }
    _safePreviewCache = _safeTextPreview(bytes);
    _hexCache = bytes.map(_intToHex).join(' ');
    _jsonParsed = false;
    _jsonValue = null;
    if (_isJson) {
      try {
        _jsonValue = json.decode(_textCache);
        _jsonParsed = true;
      } catch (_) {
        // 首字节像 JSON 但整体不是合法 JSON：按纯文本降级显示
        _jsonParsed = false;
        _jsonValue = null;
      }
    }
  }

  List<String> get _tabLabels {
    return [
      if (_isJson) 'JSON Text',
      if (_isJson) 'JSON',
      'TEXT',
      'HEX',
    ];
  }

  @override
  Widget build(BuildContext context) {
    _ensureCache();
    final labels = _tabLabels;
    final index = tabIndex < labels.length ? tabIndex : 0;
    final Widget body;
    switch (labels[index]) {
      case 'JSON Text':
        body = SingleChildScrollView(padding: const EdgeInsets.all(8), child: jsonText());
      case 'JSON':
        body = SingleChildScrollView(padding: const EdgeInsets.all(8), child: jsonView());
      case 'HEX':
        body = SingleChildScrollView(
          padding: const EdgeInsets.all(8),
          child: SelectableText(_hexCache, contextMenuBuilder: ui_cm.contextMenu),
        );
      default:
        body = SingleChildScrollView(
          padding: const EdgeInsets.all(8),
          child: SelectableText(_safePreviewCache, contextMenuBuilder: ui_cm.contextMenu),
        );
    }
    return AlertDialog(
      content: SizedBox(
        width: MediaQuery.of(context).size.width * 0.8,
        height: MediaQuery.of(context).size.height * 0.6,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ToolPillTabs(
            labels: labels,
            index: index,
            onChanged: (i) => setState(() => tabIndex = i),
            margin: EdgeInsets.zero,
          ),
          Expanded(child: body),
        ]),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(MaterialLocalizations.of(context).closeButtonLabel))
      ],
    );
  }

  Widget jsonText() {
    final jsonData = _jsonParsed ? _jsonValue : null;
    if (jsonData == null) {
      return SelectableText(_safePreviewCache, contextMenuBuilder: ui_cm.contextMenu);
    }

    return JsonText(json: jsonData, indent: '    ', colorTheme: ColorTheme.of(context));
  }

  Widget jsonView() {
    final jsonData = _jsonParsed ? _jsonValue : null;
    if (jsonData == null) {
      return SelectableText(_safePreviewCache, contextMenuBuilder: ui_cm.contextMenu);
    }

    return JsonViewer(jsonData, colorTheme: ColorTheme.of(context));
  }

  //判断是否是json格式
  bool _isJsonBytes(List<int> bytes) {
    return bytes.isNotEmpty && (bytes[0] == 0x7B || bytes[0] == 0x5B);
  }

  String _intToHex(int b) => b.toRadixString(16).padLeft(2, '0');

  /// Decode bytes to string, non-printable as '.'
  String _safeTextPreview(List<int> bytes) {
    try {
      return utf8.decode(bytes);
    } catch (_) {
      return bytes.map((b) => b >= 32 && b <= 126 ? String.fromCharCode(b) : '.').join();
    }
  }
}

class _SendIntent extends Intent {
  const _SendIntent();
}

class _InsertNewlineIntent extends Intent {
  const _InsertNewlineIntent();
}
