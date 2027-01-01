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

import 'package:proxypin/ui/component/multi_window_compat.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/ui/component/tool_action_bar.dart';
import 'package:proxypin/utils/lang.dart';
import 'package:proxypin/utils/platform.dart';

import '../component/text_field.dart';

/// Timestamp page
/// @author Hongen Wang
class TimestampPage extends StatefulWidget {
  final String? windowId;

  const TimestampPage({super.key, this.windowId});

  @override
  State<StatefulWidget> createState() {
    return _TimestampPageState();
  }
}

class _TimestampPageState extends State<TimestampPage> {
  AppLocalizations get localizations => AppLocalizations.of(context)!;

  TextEditingController timestamp = TextEditingController();
  TextEditingController dateTime = TextEditingController();

  TextEditingController timestampOut = TextEditingController();
  TextEditingController dateTimeOut = TextEditingController();

  /// 每秒跳动的「当前时间戳」。
  ///
  /// 以前用 TextEditingController 每秒写一次：控制器会通知所有监听者，
  /// 页面里每个依赖它的控件都要重新构建。改成 ValueNotifier 后只有下面
  /// 那个 ValueListenableBuilder 局部重建，其余输入框/结果区完全不动。
  final ValueNotifier<String> _nowTimestamp = ValueNotifier<String>('');

  /// 定时器必须持有引用：原来是 `Timer.periodic(...)` 裸调用，dispose 里没有
  /// 任何机会 cancel，每打开一次页面就永久多一条 1Hz 的定时器（泄漏）。
  Timer? _ticker;

  String _nowSeconds() => (DateTime.now().millisecondsSinceEpoch ~/ 1000).toString();

  @override
  void initState() {
    super.initState();

    _nowTimestamp.value = _nowSeconds();
    timestamp.text = _nowTimestamp.value;
    dateTime.text = DateTime.now().format();

    // 定时器
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      _nowTimestamp.value = _nowSeconds();
    });

    if (Platforms.isDesktop() && widget.windowId != null) {
      HardwareKeyboard.instance.addHandler(onKeyEvent);
    }
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _ticker = null;
    _nowTimestamp.dispose();
    timestamp.dispose();
    dateTime.dispose();
    timestampOut.dispose();
    dateTimeOut.dispose();
    HardwareKeyboard.instance.removeHandler(onKeyEvent);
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

  void _copy(String text, {bool ignoreEmpty = false}) {
    if (ignoreEmpty && text.isEmpty) return;
    Clipboard.setData(ClipboardData(text: text));
    FlutterToastr.show(localizations.copied, context);
  }

  void _clearAll() {
    timestamp.clear();
    dateTime.clear();
    timestampOut.clear();
    dateTimeOut.clear();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(localizations.timestamp, style: const TextStyle(fontSize: 16)), centerTitle: true),
      body: Column(
        children: [
          ToolActionBar(
            children: [
              ToolActionButton(
                icon: ToolIcons.copy,
                tooltip: '${localizations.copy} · ${localizations.nowTimestamp}',
                onPressed: () => _copy(_nowTimestamp.value),
              ),
              ToolActionButton(
                icon: Icons.event_available_outlined,
                tooltip: '${localizations.copy} · ${localizations.time}',
                onPressed: () => _copy(timestampOut.text, ignoreEmpty: true),
              ),
              ToolActionButton(
                icon: Icons.tag_outlined,
                tooltip: '${localizations.copy} · ${localizations.timestamp}',
                onPressed: () => _copy(dateTimeOut.text, ignoreEmpty: true),
              ),
              ToolActionButton(icon: ToolIcons.clear, tooltip: localizations.clear, onPressed: _clearAll),
            ],
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.only(top: 4, bottom: 14),
              children: [
                ToolSectionCard(
                  title: localizations.nowTimestamp,
                  child: ValueListenableBuilder<String>(
                    valueListenable: _nowTimestamp,
                    builder: (context, value, _) => SelectableText(
                      value,
                      style: TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w600,
                        fontFamily: 'monospace',
                        color: cs.primary,
                        letterSpacing: 0.6,
                      ),
                    ),
                  ),
                ),
                ToolSectionCard(
                  title: '${localizations.timestamp} → ${localizations.time}',
                  trailing: ToolActionButton(
                    icon: Icons.play_arrow_rounded,
                    tooltip: localizations.convert,
                    onPressed: () => timestampConvert(timestamp.text),
                  ),
                  child: Column(
                    children: [
                      TextFormField(
                        controller: timestamp,
                        onTapOutside: (event) => FocusManager.instance.primaryFocus?.unfocus(),
                        decoration: decoration(context,
                            hintText: 'timestamp',
                            suffixIcon: IconButton(
                                tooltip: localizations.clear,
                                icon: const Icon(Icons.clear, size: 20),
                                onPressed: () => timestamp.clear())),
                      ),
                      const SizedBox(height: 8),
                      _outputField(timestampOut, localizations.time),
                    ],
                  ),
                ),
                ToolSectionCard(
                  title: '${localizations.time} → ${localizations.timestamp}',
                  trailing: ToolActionButton(
                    icon: Icons.play_arrow_rounded,
                    tooltip: localizations.convert,
                    onPressed: () => timeConvert(dateTime.text),
                  ),
                  child: Column(
                    children: [
                      TextFormField(
                        controller: dateTime,
                        onTapOutside: (event) => FocusManager.instance.primaryFocus?.unfocus(),
                        decoration: decoration(context,
                            hintText: 'yyyy-MM-dd HH:mm:ss',
                            suffixIcon: IconButton(
                                tooltip: localizations.clear,
                                icon: const Icon(Icons.clear, size: 20),
                                onPressed: () => dateTime.clear())),
                      ),
                      const SizedBox(height: 8),
                      _outputField(dateTimeOut, localizations.timestamp),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 等宽只读结果区（圆角 + 主题色，不再散落 InputDecoration(OutlineInputBorder)）
  Widget _outputField(TextEditingController controller, String hintText) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.outlineVariant, width: 1),
      ),
      child: TextFormField(
        controller: controller,
        readOnly: true,
        style: const TextStyle(fontSize: 14, fontFamily: 'monospace'),
        decoration: InputDecoration(
          border: InputBorder.none,
          isDense: true,
          hintText: hintText,
          hintStyle: TextStyle(fontFamily: 'monospace', color: cs.onSurfaceVariant),
        ),
      ),
    );
  }

  timestampConvert(String timestamp) {
    if (timestamp.isEmpty) return;
    try {
      if (timestamp.length == 13) {
        timestampOut.text = DateTime.fromMillisecondsSinceEpoch(int.parse(timestamp)).format();
        return;
      }

      if (timestamp.length == 10) {
        timestampOut.text = DateTime.fromMillisecondsSinceEpoch(int.parse(timestamp) * 1000).format();
        return;
      }
      FlutterToastr.show(localizations.invalidTimestamp, context);
    } catch (e) {
      FlutterToastr.show(localizations.invalidTimestamp, context);
    }
  }

  timeConvert(String dateTime) {
    if (dateTime.isEmpty) return;
    try {
      var date = DateTime.parse(dateTime);
      dateTimeOut.text = (date.millisecondsSinceEpoch ~/ 1000).toString();
    } catch (e) {
      FlutterToastr.show(localizations.invalidDateTime, context);
    }
  }
}
