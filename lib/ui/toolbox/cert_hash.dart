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

import 'package:proxypin/ui/component/multi_window_compat.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/network/util/cert/x509.dart';
import 'package:proxypin/ui/component/buttons.dart';
import 'package:proxypin/ui/component/tool_action_bar.dart';
import 'package:proxypin/ui/component/text_field.dart';
import 'package:proxypin/utils/platform.dart';

///证书哈希名称查看
///@author Hongen Wang
class CertHashPage extends StatefulWidget {
  final String? windowId;

  const CertHashPage({super.key, this.windowId});

  @override
  State<StatefulWidget> createState() {
    return _CertHashPageState();
  }
}

class _CertHashPageState extends State<CertHashPage> {
  var input = TextEditingController();
  TextEditingController decodeData = TextEditingController();

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  void initState() {
    super.initState();
    if (Platforms.isDesktop() && widget.windowId != null) {
      HardwareKeyboard.instance.addHandler(onKeyEvent);
    }
  }

  @override
  void dispose() {
    input.dispose();
    decodeData.dispose();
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

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
          title: Text(localizations.systemCertName,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w500)),
          centerTitle: true),
      body: Column(children: [
        ToolActionBar(children: [
          ToolActionButton(
              icon: ToolIcons.openFile,
              tooltip: localizations.commonFile,
              onPressed: _pickCert),
          ToolActionButton(
              icon: ToolIcons.clear,
              tooltip: localizations.clear,
              onPressed: input.clear),
          ToolActionButton(
              icon: Icons.play_arrow_rounded,
              tooltip: localizations.commonRun,
              onPressed: () {
                getSubjectName();
                FocusScope.of(context).unfocus();
              }),
        ]),
        Expanded(
            child: Column(children: [
          SizedBox(
              height: 260,
              child: ToolSectionCard(
                  title: localizations.inputContent,
                  child: TextFormField(
                      maxLines: null,
                      expands: true,
                      controller: input,
                      onTapOutside: (event) =>
                          FocusManager.instance.primaryFocus?.unfocus(),
                      keyboardType: TextInputType.text,
                      decoration: decoration(context, label: localizations.inputContent)))),
          Expanded(
              child: ToolSectionCard(
                  expand: true,
                  title: '${localizations.output} · Android ${localizations.systemCertName}',
                  child: TextFormField(
                      maxLines: null,
                      expands: true,
                      readOnly: true,
                      controller: decodeData,
                      decoration: decoration(
                          context, label: 'Android ${localizations.systemCertName}')))),
        ])),
      ]),
    );
  }

  Future<void> _pickCert() async {
    final picked = await FilePicker.pickFile(
        type: FileType.custom, allowedExtensions: ['crt', 'pem', 'cer', 'der']);
    if (picked == null) return;
    File file = File(picked.path!);
    var bytes = await file.readAsBytes();
    // 文件选择器是另一个窗口/Activity，返回时本页可能已被关闭：
    // 对已 dispose 的 controller 赋值会抛异常。
    if (!mounted) return;
    input.text = tryDerFormat(bytes) ?? String.fromCharCodes(bytes);
    getSubjectName();
  }

  void getSubjectName() {
    var content = input.text;
    if (content.isEmpty) return;
    try {
      var caCert = X509Utils.x509CertificateFromPem(content);
      var subject = caCert.subject;
      var subjectHashName = X509Utils.getSubjectHashName(subject);
      decodeData.text = '$subjectHashName.0';
    } catch (e) {
      FlutterToastr.show(localizations.decodeFail, context, duration: 3, backgroundColor: Colors.red);
    }
  }

  String? tryDerFormat(Uint8List data) {
    try {
      final bytes = data.sublist(0, 4);

      // Check if the bytes match the DER format (ASN.1 encoding)
      // DER encoded certificates typically start with 0x30 (SEQUENCE) or 0xA0 (APPLICATION)
      if (bytes[0] == 0x30 || bytes[0] == 0xA0) {
        return X509Utils.crlDerToPem(data);
      }
      return null;
    } catch (e) {
      return null;
    }
  }
}
