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

import 'dart:io';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:flutter_qr_reader_plus/flutter_qr_reader.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:image_pickers/image_pickers.dart';
import 'package:proxypin/ui/component/app_dialog.dart';
import 'package:proxypin/ui/component/qrcode/qr_scan_view.dart';
import 'package:proxypin/ui/component/text_field.dart';
import 'package:proxypin/ui/component/tool_action_bar.dart';
import 'package:proxypin/utils/platform.dart';
import 'package:qr_flutter/qr_flutter.dart';

///二维码
///@author Hongen Wang
class QrCodePage extends StatefulWidget {
  final String? windowId;

  const QrCodePage({super.key, this.windowId});

  @override
  State<StatefulWidget> createState() {
    return _QrCodePageState();
  }
}

class _QrCodePageState extends State<QrCodePage> {
  int _tabIndex = 0;

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  Widget build(BuildContext context) {
    if (Platforms.isDesktop()) {
      return Scaffold(
          appBar: AppBar(title: Text(localizations.qrCode, style: const TextStyle(fontSize: 16)), centerTitle: true),
          body: _QrEncode(windowId: widget.windowId));
    }

    return Scaffold(
        appBar: AppBar(
            title: Text(localizations.qrCode, style: const TextStyle(fontSize: 16)),
            centerTitle: true),
        resizeToAvoidBottomInset: false,
        body: Column(children: [
          ToolPillTabs(
            labels: [localizations.encode, localizations.decode],
            index: _tabIndex,
            onChanged: (i) => setState(() => _tabIndex = i),
          ),
          Expanded(
            child: IndexedStack(
              index: _tabIndex,
              children: [_QrEncode(windowId: widget.windowId), _QrDecode(windowId: widget.windowId)],
            ),
          ),
        ]));
  }
}

class _QrDecode extends StatefulWidget {
  final String? windowId;

  const _QrDecode({this.windowId});

  @override
  State<StatefulWidget> createState() {
    return _QrDecodeState();
  }
}

class _QrDecodeState extends State<_QrDecode> with AutomaticKeepAliveClientMixin {
  TextEditingController decodeData = TextEditingController();

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  void dispose() {
    decodeData.dispose();
    super.dispose();
  }

  @override
  bool get wantKeepAlive => true;

  Future<void> _pickImage() async {
    final path = await selectImage();
    if (path == null) return;
    var result = await FlutterQrReader.imgScan(path);
    if (result == null) {
      if (context.mounted) FlutterToastr.show(localizations.decodeFail, context, duration: 2);
      return;
    }
    decodeData.text = result;
  }

  Future<void> _scan() async {
    var scanRes = await QrCodeScanner.scan(context);
    if (scanRes == null) return;
    if (scanRes == "-1") {
      if (context.mounted) FlutterToastr.show(localizations.invalidQRCode, context, duration: 2);
      return;
    }
    decodeData.text = scanRes;
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final cs = Theme.of(context).colorScheme;
    return ListView(children: [
      ToolSectionCard(
        child: Wrap(spacing: 8, runSpacing: 6, children: [
          FilledButton.icon(
              onPressed: _pickImage,
              icon: const Icon(Icons.photo_outlined, size: 17),
              label: Text(localizations.selectImage, style: const TextStyle(fontSize: 12.5)),
              style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  minimumSize: const Size(0, 36))),
          if (Platforms.isMobile())
            OutlinedButton.icon(
                onPressed: _scan,
                icon: const Icon(Icons.qr_code_scanner_outlined, size: 17),
                label: Text(localizations.scanQrCode, style: const TextStyle(fontSize: 12.5)),
                style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    minimumSize: const Size(0, 36))),
        ]),
      ),
      ToolSectionCard(
        title: localizations.encodeResult,
        trailing: SizedBox(
          width: 52,
          child: ToolActionBar(children: [
            ToolActionButton(
              icon: ToolIcons.copy,
              tooltip: localizations.copy,
              onPressed: decodeData.text.isEmpty
                  ? null
                  : () {
                      Clipboard.setData(ClipboardData(text: decodeData.text));
                      FlutterToastr.show(localizations.copied, context);
                    },
            ),
          ]),
        ),
        child: TextField(
          controller: decodeData,
          maxLines: 7,
          minLines: 7,
          readOnly: true,
          decoration: decoration(context,
              hintText: localizations.decode,
              filled: true,
              fillColor: cs.surfaceContainerLowest),
        ),
      ),
    ]);
  }

  //选择照片
  Future<String?> selectImage() async {
    if (Platforms.isMobile()) {
      final file = await FilePicker.pickFile(type: FileType.image);
      if (file == null) return null;
      return file.path;
    }

    if (Platforms.isDesktop()) {
      final file = await FilePicker.pickFile(type: FileType.image);
      return file?.path;
    }

    return null;
  }
}

class _QrEncode extends StatefulWidget {
  final String? windowId;

  const _QrEncode({this.windowId});

  @override
  State<StatefulWidget> createState() => _QrEncodeState();
}

//生成二维码
class _QrEncodeState extends State<_QrEncode> with AutomaticKeepAliveClientMixin {
  var errorCorrectLevel = QrErrorCorrectLevel.M;
  String? data;
  TextEditingController inputData = TextEditingController();
  final GlobalKey imageKey = GlobalKey();

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  void dispose() {
    inputData.dispose();
    super.dispose();
  }

  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final cs = Theme.of(context).colorScheme;
    return ListView(children: [
      ToolSectionCard(
        title: localizations.inputContent,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          TextField(
              controller: inputData,
              minLines: 4,
              maxLines: 8,
              onTapOutside: (event) => FocusManager.instance.primaryFocus?.unfocus(),
              decoration: decoration(context)),
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
            Row(mainAxisSize: MainAxisSize.min, children: [
              Text("${localizations.errorCorrectLevel}: ",
                  style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant)),
              DropdownButton<int>(
                  value: errorCorrectLevel,
                  items: QrErrorCorrectLevel.levels
                      .map((e) => DropdownMenuItem<int>(value: e, child: Text(QrErrorCorrectLevel.getName(e))))
                      .toList(),
                  onChanged: (value) {
                    setState(() {
                      errorCorrectLevel = value!;
                    });
                  }),
            ]),
            FilledButton.icon(
                onPressed: () => setState(() => data = inputData.text),
                icon: const Icon(Icons.qr_code, size: 17),
                label: Text(localizations.generateQrCode, style: const TextStyle(fontSize: 12.5)),
                style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    minimumSize: const Size(0, 36))),
          ]),
        ]),
      ),
      if (data != null && data!.isNotEmpty)
        ToolSectionCard(
          title: localizations.generateQrCode,
          trailing: ToolActionBar(children: [
            ToolActionButton(
              icon: ToolIcons.download,
              tooltip: localizations.saveImage,
              onPressed: saveImage,
            ),
          ]),
          child: Center(
              child: RepaintBoundary(
                  key: imageKey,
                  child: QrImageView(
                      size: 300,
                      data: data!,
                      backgroundColor: cs.surfaceContainerLowest,
                      foregroundColor: cs.onSurface,
                      errorCorrectionLevel: errorCorrectLevel))),
        ),
    ]);
  }

  //保存相册
  Future<void> saveImage() async {
    if (data == null || data!.isEmpty) {
      return;
    }

    if (Platform.isIOS) {
      var imageBytes = await toImageBytes();
      if (imageBytes == null) return;
      String? path = await ImagePickers.saveByteDataImageToGallery(imageBytes);
      if (path != null && mounted) {
        FlutterToastr.show(localizations.saveSuccess, context, duration: 2, rootNavigator: true);
      }
      return;
    }
    var imageBytes = await toImageBytes();
    if (imageBytes == null) return;

    final saved = await FilePicker.saveFile(fileName: "qrcode.png", bytes: imageBytes, type: FileType.image);
    if (saved == null) return;
    if (mounted) {
      CustomToast.success(localizations.saveSuccess).show(context);
    }
  }

  Future<Uint8List?> toImageBytes() async {
    final ctx = imageKey.currentContext;
    if (ctx == null) return null;
    final render = ctx.findRenderObject();
    if (render is! RenderRepaintBoundary) return null;
    // toImage() 出来的位图必须 dispose —— 不释放的话每导出一次就多占一份
    // native 位图内存（几百 KB 到几 MB），连续导出几次手机上能明显感到吃内存。
    ui.Image? image;
    try {
      image = await render.toImage();
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      if (byteData == null) return null;
      return byteData.buffer.asUint8List(byteData.offsetInBytes, byteData.lengthInBytes);
    } finally {
      image?.dispose();
    }
  }
}
