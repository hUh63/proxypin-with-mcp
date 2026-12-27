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
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/ui/component/boringfail_setting.dart';
import 'package:proxypin/ui/component/legacy_chain_tile.dart';
import 'package:proxypin/native/native_method.dart';
import 'package:proxypin/network/bin/server.dart';
import 'package:proxypin/network/util/cert/cert_data.dart';
import 'package:proxypin/network/util/crts.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/network/util/system_ca.dart';
import 'package:proxypin/storage/local_storage.dart';
import 'package:proxypin/storage/shared_preference_keys.dart';
import 'package:proxypin/ui/component/utils.dart';
import 'package:proxypin/ui/mobile/menu/drawer.dart';
import 'package:proxypin/ui/mobile/setting/client_cert.dart';
import 'package:proxypin/utils/lang.dart';
import 'package:proxypin/utils/net_image.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:proxypin/ui/component/utils.dart' as ui_cm;

class MobileSslWidget extends StatefulWidget {
  final ProxyServer proxyServer;

  const MobileSslWidget({super.key, required this.proxyServer});

  @override
  State<MobileSslWidget> createState() => _MobileSslState();
}

class _MobileSslState extends State<MobileSslWidget> {
  // iOS CA status
  bool _loading = false;
  static bool _installed = false;
  static bool _trusted = false;

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  void initState() {
    super.initState();
    if (Platform.isIOS && _trusted != true) {
      _refreshStatus();
    }
  }

  Future<void> _refreshStatus() async {
    setState(() => _loading = true);
    try {
      final caPem = await CertificateManager.certificatePem();
      if (Platform.isIOS) {
        final installedByKeychain = await NativeMethod.isCaInstalled(caPem);
        _trusted = await evaluateChainTrusted(caPem);
        _installed = installedByKeychain || _trusted;

        logger.d('[HTTPS] iOS CA status: installed=$_installed keychain=$installedByKeychain trusted=$_trusted');
      }
    } catch (e, st) {
      logger.e('[HTTPS] iOS CA status check error', error: e, stackTrace: st);
      _installed = false;
      _trusted = false;
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  void dispose() {
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final localizations = AppLocalizations.of(context)!;
    final borderColor = Theme.of(context).dividerColor.withValues(alpha: 0.13);
    final dividerColor = Theme.of(context).dividerColor.withValues(alpha: 0.22);

    Widget section(List<Widget> tiles) => Card(
          color: Colors.transparent,
          elevation: 0,
          shape: RoundedRectangleBorder(side: BorderSide(color: borderColor), borderRadius: BorderRadius.circular(10)),
          child: Column(children: tiles),
        );

    return Scaffold(
        appBar: AppBar(
          title: Text(localizations.httpsProxy, style: const TextStyle(fontSize: 16)),
          centerTitle: true,
        ),
        body: ListView(padding: const EdgeInsets.all(12), children: [
          if (Platform.isIOS)
            (_loading)
                ? const Padding(padding: EdgeInsets.all(16), child: Center(child: CircularProgressIndicator()))
                : CertStatusCard(installed: _installed, trusted: _trusted, proxyServer: widget.proxyServer),
          // SSL toggle and install
          section([
            SwitchListTile(
                hoverColor: Colors.transparent,
                title: Text(localizations.enabledHttps),
                value: widget.proxyServer.enableSsl,
                onChanged: (val) {
                  widget.proxyServer.enableSsl = val;
                  CertificateManager.cleanCache();
                  setState(() {
                    widget.proxyServer.configuration.flushConfig();
                  });
                }),
            Divider(height: 0, thickness: 0.3, color: dividerColor),
            ListTile(
                title: Text(localizations.installRootCa),
                trailing: const Icon(Icons.keyboard_arrow_right),
                onTap: () async {
                  Navigator.push(
                      context,
                      MaterialPageRoute(
                          builder: (_) => Platform.isIOS
                              ? IosCaInstall(proxyServer: widget.proxyServer)
                              : const AndroidCaInstall())).whenComplete(() {
                    if (Platform.isIOS && !_trusted) _refreshStatus();
                  });
                }),
            Divider(height: 0, thickness: 0.3, color: dividerColor),
            // 客户端证书 (mTLS)
            ListTile(
                title: Text(localizations.clientCertificate),
                trailing: const Icon(Icons.keyboard_arrow_right),
                onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const MobileClientCertPage()))),
            Divider(height: 0, thickness: 0.3, color: dividerColor),
            // 旧客户端兼容链（上游 v1.4.2，默认关）
            LegacyChainTile(
                configuration: widget.proxyServer.configuration,
                onChanged: () {
                  if (mounted) setState(() {});
                }),
            Divider(height: 0, thickness: 0.3, color: dividerColor),
            BoringfailSetting(configuration: widget.proxyServer.configuration),
          ]),
          const SizedBox(height: 12),
          // Export options
          section([
            ListTile(
                title: Text(localizations.exportCA),
                onTap: () async {
                  final file = await CertificateManager.certificateFile();
                  _exportFile("ProxyPinCA.crt", file: file);
                }),
            Divider(height: 0, thickness: 0.3, color: dividerColor),
            ListTile(title: Text(localizations.exportCaP12), onTap: exportP12),
            Divider(height: 0, thickness: 0.3, color: dividerColor),
            ListTile(
                title: Text(localizations.exportPrivateKey),
                onTap: () async {
                  final file = await CertificateManager.privateKeyFile();
                  _exportFile("ProxyPinKey.pem", file: file);
                }),
          ]),
          const SizedBox(height: 12),
          // Import and generate/reset
          section([
            ListTile(title: Text(localizations.importCaP12), onTap: importPk12),
            Divider(height: 0, thickness: 0.3, color: dividerColor),
            ListTile(
                title: Text(localizations.generateCA),
                onTap: () async {
                  showConfirmDialog(context, title: localizations.generateCA, content: localizations.generateCADescribe,
                      onConfirm: () async {
                    await CertificateManager.generateNewRootCA();
                    await widget.proxyServer.configuration.clearLegacyChain();
                    if (context.mounted) FlutterToastr.show(localizations.success, context);
                    if (Platform.isIOS) _refreshStatus();
                  });
                }),
            Divider(height: 0, thickness: 0.3, color: dividerColor),
            ListTile(
                title: Text(localizations.resetDefaultCA),
                onTap: () async {
                  showConfirmDialog(context,
                      title: localizations.resetDefaultCA,
                      content: localizations.resetDefaultCADescribe, onConfirm: () async {
                    await CertificateManager.resetDefaultRootCA();
                    await widget.proxyServer.configuration.clearLegacyChain();
                    if (context.mounted) FlutterToastr.show(localizations.success, context);
                    if (Platform.isIOS) _refreshStatus();
                  });
                }),
          ]),
        ]));
  }

  void importPk12() async {
    final file = await FilePicker.pickFile(type: FileType.custom, allowedExtensions: ['p12', 'pfx']);
    if (file == null || !mounted) return;
    //entry password
    showDialog(
        context: context,
        builder: (BuildContext context) {
          String? password;
          return SimpleDialog(title: Text(localizations.importCaP12, style: const TextStyle(fontSize: 16)), children: [
            Padding(
              padding: const EdgeInsets.all(10),
              child: TextField(
                decoration: const InputDecoration(
                  hintText: "Enter the password of the p12 file",
                  border: OutlineInputBorder(),
                ),
                onChanged: (val) => password = val,
              ),
            ),
            Row(mainAxisAlignment: MainAxisAlignment.end, children: [
              TextButton(onPressed: () => Navigator.pop(context), child: Text(localizations.cancel)),
              TextButton(
                onPressed: () async {
                  var bytes = await file.xFile.readAsBytes();
                  try {
                    if (bytes.isEmpty) {
                      throw Exception(localizations.sslP12FileEmpty);
                    }
                    await CertificateManager.importPkcs12(bytes, password?.isNotEmpty == true ? password : null);
                    await widget.proxyServer.configuration.clearLegacyChain();
                    if (context.mounted) {
                      FlutterToastr.show(localizations.success, context);
                      Navigator.pop(context);
                    }
                  } catch (e, stackTrace) {
                    logger.e('import p12 error', error: e, stackTrace: stackTrace);
                    // 上游 #850：把失败原因显示出来（密码不对 / 文件损坏 / 读取失败），
                    // 只提示"导入失败"的话用户无从判断下一步该做什么。
                    var reason = e.toString().replaceFirst('Exception: ', '');
                    if (reason.length > 120) reason = reason.substring(0, 120);
                    if (context.mounted) {
                      FlutterToastr.show('${localizations.importFailed}: $reason', context, duration: 4);
                    }
                  }
                },
                child: Text(localizations.import),
              )
            ])
          ]);
        });
  }

  void exportP12() async {
    showDialog(
        context: context,
        builder: (BuildContext context) {
          String? password;
          return SimpleDialog(title: Text(localizations.exportCaP12, style: const TextStyle(fontSize: 16)), children: [
            Padding(
              padding: const EdgeInsets.all(10),
              child: TextField(
                decoration: const InputDecoration(
                  hintStyle: TextStyle(color: Colors.grey),
                  hintText: "Enter a password to protect p12 file",
                  border: OutlineInputBorder(),
                ),
                onChanged: (val) => password = val,
              ),
            ),
            Row(mainAxisAlignment: MainAxisAlignment.end, children: [
              TextButton(onPressed: () => Navigator.pop(context), child: Text(localizations.cancel)),
              TextButton(
                onPressed: () async {
                  var p12Bytes =
                      await CertificateManager.generatePkcs12(password?.isNotEmpty == true ? password : null);
                  _exportFile("ProxyPinPkcs12.p12", bytes: p12Bytes);

                  if (context.mounted) Navigator.pop(context);
                },
                child: Text(localizations.export),
              )
            ])
          ]);
        });
  }

  void _exportFile(String name, {File? file, Uint8List? bytes}) async {
    if (Platform.isIOS) {
      await widget.proxyServer.retryBind();
      final url = Uri.parse("http://127.0.0.1:${widget.proxyServer.port}/ssl");
      launchUrl(url, mode: LaunchMode.externalApplication);
      return;
    }

    bytes ??= await file!.readAsBytes();

    final outputFile =
        await FilePicker.saveFile(dialogTitle: 'Please select the path to save:', fileName: name, bytes: bytes);

    if (!mounted) return;
    AppLocalizations localizations = AppLocalizations.of(context)!;
    if (outputFile != null) {
      FlutterToastr.show(localizations.success, context);
    } else {
      // 原实现只在成功时提示，取消或保存失败时毫无反馈，
      // 用户看到的现象就是"点了导出，但根本没有根证书文件"
      logger.d('[HTTPS] export cancelled or failed: $name');
      FlutterToastr.show(localizations.exportFailed, context);
    }
  }
}

class AndroidCaInstall extends StatefulWidget {
  const AndroidCaInstall({super.key});

  @override
  State<StatefulWidget> createState() => _AndroidCaInstallState();
}

class _AndroidCaInstallState extends State<AndroidCaInstall> with SingleTickerProviderStateMixin {
  late TabController _tabController;

  /// 模块是否已装（null=还没查出来）。以前这个状态对用户完全不可见：
  /// 装过一次之后，没人知道它还在不在、有没有被系统清掉。
  bool? _moduleInstalled;

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    unawaited(_refreshModuleState());
  }

  Future<void> _refreshModuleState() async {
    if (!SystemCa.supported) return;
    final v = await SystemCa.isModuleInstalled();
    if (!mounted || v == _moduleInstalled) return;
    setState(() => _moduleInstalled = v);
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
        appBar: AppBar(
            centerTitle: true,
            title: Text(localizations.installRootCa, style: const TextStyle(fontSize: 16)),
            bottom: TabBar(
                controller: _tabController,
                labelPadding: const EdgeInsets.symmetric(horizontal: 5),
                tabs: <Widget>[
                  Tab(text: localizations.androidRoot),
                  Tab(text: localizations.androidUserCA),
                ])),
        body: TabBarView(controller: _tabController, children: [rootCA(), userCA()]));
  }

  ListView rootCA() {
    bool isCN = localizations.localeName == 'zh';
    return ListView(padding: const EdgeInsets.all(10), children: [
      Text(localizations.androidRootMagisk),
      TextButton(
          child: Text("https://${isCN ? 'gitee' : 'github'}.com/wanghongenpin/Magisk-ProxyPinCA/releases"),
          onPressed: () {
            launchUrl(Uri.parse("https://${isCN ? 'gitee' : 'github'}.com/wanghongenpin/Magisk-ProxyPinCA/releases"));
          }),
      const SizedBox(height: 15),
      futureWidget(
          CertificateManager.systemCertificateName(),
          (name) => SelectableText(localizations.androidRootRename(name),
              style: const TextStyle(fontWeight: FontWeight.w500), contextMenuBuilder: ui_cm.contextMenu)),
      const SizedBox(height: 10),
      FilledButton(
          onPressed: () async => _downloadCert(await CertificateManager.systemCertificateName()),
          child: Text(localizations.androidRootCADownload)),
      const SizedBox(height: 10),
      Text(
        localizations.sslAutoInstallHint,
        style: const TextStyle(color: Colors.red, fontWeight: FontWeight.bold),
      ),
      FilledButton(
        onPressed: _autoInstallCert,
        child: Text(localizations.sslAutoInstallToSystem),
      ),
      const SizedBox(height: 6),
      OutlinedButton(
        onPressed: () => showConfirmDialog(context,
            title: localizations.sslRemoveSystemCA,
            content: localizations.sslRemoveSystemCAConfirm,
            onConfirm: _removeSystemCert),
        child: Text(localizations.sslRemoveInstalledSystemCA),
      ),
      const SizedBox(height: 6),
      if (_moduleInstalled != null)
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(_moduleInstalled! ? Icons.check_circle : Icons.remove_circle_outline,
                size: 15,
                color: _moduleInstalled! ? Colors.green : Theme.of(context).colorScheme.outline),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                _moduleInstalled!
                    ? localizations.sslModuleActive
                    : localizations.sslModuleInactive,
                style: TextStyle(
                    fontSize: 12,
                    color: _moduleInstalled!
                        ? Colors.green
                        : Theme.of(context).colorScheme.onSurfaceVariant),
              ),
            ),
          ],
        ),
      const SizedBox(height: 16),
      const Divider(),
      Text(
        localizations.sslNoModuleManager,
        style: const TextStyle(fontWeight: FontWeight.w500),
      ),
      const SizedBox(height: 4),
      Text(
        localizations.sslRuntimeMountDesc,
        style: const TextStyle(fontSize: 12, color: Colors.grey),
      ),
      const SizedBox(height: 8),
      FilledButton.tonal(
        onPressed: _mountSystemCaRuntime,
        child: Text(localizations.sslMountToTrustStore),
      ),
      const SizedBox(height: 6),
      OutlinedButton(
        onPressed: () => showConfirmDialog(context,
            title: localizations.sslUnmountRuntimeCA,
            content: localizations.sslUnmountRuntimeCAConfirm,
            onConfirm: _unmountSystemCaRuntime),
        child: Text(localizations.sslUnmountRuntimeCA),
      ),
      const SizedBox(height: 4),
      TextButton(
        onPressed: _restartZygote,
        child: Text(localizations.sslRestartZygote),
      ),
      const SizedBox(height: 10),
      Text(localizations.sslAndroid13MountHint.fixAutoLines()),
      const SizedBox(height: 5),
      Text(localizations.sslAndroid14MountHint.fixAutoLines()),
      const SizedBox(height: 5),
      Text(localizations.sslAndroidCaInstallNote.fixAutoLines()),
      const SizedBox(height: 5),
      ClipRRect(
          child: Align(
              alignment: Alignment.topCenter,
              child: NetImage("https://foruda.gitee.com/images/1710181660282752846/cb520c0b_1073801.png",
                height: 460,
              )))
    ]);
  }

  ListView userCA() {
    bool isCN = localizations.localeName == 'zh';

    return ListView(padding: const EdgeInsets.all(10), children: [
      Text(localizations.androidUserCATips, style: const TextStyle(fontWeight: FontWeight.w500)),
      const SizedBox(height: 5),
      TextButton(
        style: const ButtonStyle(alignment: Alignment.centerLeft),
        onPressed: () {},
        child: Text("1. ${localizations.downloadRootCa} ", textAlign: TextAlign.left),
      ),
      FilledButton(onPressed: () => _downloadCert('ProxyPinCA.crt'), child: Text(localizations.downloadRootCa)),
      const SizedBox(height: 5),
      TextButton(onPressed: () {}, child: Text("2. ${localizations.androidUserCAInstall}")),
      TextButton(
          onPressed: () {
            launchUrl(Uri.parse(isCN
                ? "https://gitee.com/wanghongenpin/proxypin/wikis/%E5%AE%89%E5%8D%93%E6%97%A0ROOT%E4%BD%BF%E7%94%A8Xposed%E6%A8%A1%E5%9D%97%E6%8A%93%E5%8C%85"
                : "https://github.com/wanghongenpin/proxypin/wiki/Android-without-ROOT-uses-Xposed-module-to-capture-packets"));
          },
          child: Text(localizations.androidUserXposed)),
      ClipRRect(
          child: Align(
              alignment: Alignment.topCenter,
              heightFactor: .7,
              child: NetImage(
                "https://foruda.gitee.com/images/1689352695624941051/74e3bed6_1073801.png",
                height: 680,
              )))
    ]);
  }

  void _downloadCert(String name) async {
    var caFile = await CertificateManager.certificateFile();
    final outputFile = await FilePicker.saveFile(
        dialogTitle: 'Please select the path to save:', fileName: name, bytes: await caFile.readAsBytes());

    if (!mounted) return;
    AppLocalizations localizations = AppLocalizations.of(context)!;
    if (outputFile != null) {
      FlutterToastr.show(localizations.success, context);
    } else {
      // 同上：保存对话框取消/失败时给出反馈，否则用户会以为"根本没有根证书文件"
      logger.d('[HTTPS] download cert cancelled or failed: $name');
      FlutterToastr.show(localizations.exportFailed, context);
    }
  }

  /// 用 root 把 CA 装进系统信任库（上游 #833 / #652 / #741 / #727）。
  ///
  /// 为什么不再直接 cp 到 /system 或 /apex：现代 Android 上这两处都是**只读**的
  /// （dm-verity / APEX），直接写必然失败——这正是“手上明明有 root 却装不上证书”的真正原因。
  ///
  /// 可靠做法是落成 Magisk 模块，由 Magisk 在开机时挂载；KernelSU / APatch 同样兼容
  /// `/data/adb/modules` 这个目录。Android 14+ 的 CA 目录在 APEX 里（不是普通文件夹），
  /// 所以模块再带一个 post-fs-data.sh，把证书并进 /apex/com.android.conscrypt/cacerts。
  /// 把 CA 装成模块管理器（Magisk / KernelSU / APatch）的模块。
  ///
  /// 之前这里内嵌了一段 shell，用 `post-fs-data.sh` 在启动早期直接
  /// `mount -t tmpfs` 覆盖 Conscrypt APEX。实测有两个坑：
  ///   1) post-fs-data 阶段 APEX 在部分机型上还没就绪，覆盖上去等于把
  ///      系统信任库换成一个空目录 → 全设备 HTTPS 全部报证书错误；
  ///   2) 只挂一个目标、不做数量校验，出错时没有任何兜底。
  /// 现在统一走 [SystemCa.installModule]：开机完成后注入、合并层做健康检查、
  /// 只对「看不到证书」的进程命名空间补挂（denylist 里的 App 也能生效）。
  Future<void> _autoInstallCert() async {
    try {
      final r = await SystemCa.installModule();
      if (!mounted) return;
      if (r.$1) {
        FlutterToastr.show(
          localizations.sslModuleInstalled,
          context,
          rootNavigator: true,
          duration: 6,
        );
        unawaited(_refreshModuleState());
        return;
      }
      final msg = r.$2;
      FlutterToastr.show(
        msg.contains('ERR_NO_MODDIR')
            ? localizations.sslNoModuleDirMsg
            : localizations.sslInstallFailedRoot(msg),
        context,
        rootNavigator: true,
        duration: 6,
      );
    } catch (e) {
      logger.d('auto install cert error：$e');
      if (!mounted) return;
      FlutterToastr.show(
          localizations.sslAutoInstallFailedRoot('$e'),
          context,
          rootNavigator: true,
          duration: 5);
    }
  }

  /// 移除本工具安装的系统证书（删掉模块目录，重启后生效）。
  Future<void> _removeSystemCert() async {
    try {
      final r = await SystemCa.uninstallModule();
      if (!mounted) return;
      FlutterToastr.show(
        r.$1 ? localizations.sslRemovedReboot : localizations.sslRemoveFailedRoot,
        context,
        rootNavigator: true,
        duration: 5,
      );
      if (r.$1) unawaited(_refreshModuleState());
    } catch (e) {
      logger.d('remove system cert error：$e');
      if (!mounted) return;
      FlutterToastr.show(
          localizations.sslRemoveFailedError('$e'),
          context,
          rootNavigator: true,
          duration: 5);
    }
  }

  /// 没有 Magisk 时的兜底：用 root 运行时把 CA 直挂进系统信任库。
  ///
  /// 设备和证书都不出问题的话，装完重启目标应用就能抓到该应用的 HTTPS；
  /// 想立刻让所有应用生效，再点「重启 zygote」。
  Future<void> _mountSystemCaRuntime() async {
    FlutterToastr.show(
        localizations.sslMountingGrantRoot,
        context,
        rootNavigator: true,
        duration: 3);
    final result = await SystemCa.mountRuntime();
    if (!mounted) return;
    final ok = result.$1;
    final msg = result.$2;
    FlutterToastr.show(
      ok ? localizations.sslMountedTrustStore : localizations.sslMountFailed(msg),
      context,
      rootNavigator: true,
      duration: 7,
    );
    if (mounted) {
      setState(() {});
    }
  }

  /// 卸载直挂，系统信任库恢复原状。
  Future<void> _unmountSystemCaRuntime() async {
    final result = await SystemCa.unmountRuntime();
    if (!mounted) return;
    final ok = result.$1;
    final msg = result.$2;
    FlutterToastr.show(
      ok ? localizations.sslUnmountedRestored : localizations.sslUnmountFailed(msg),
      context,
      rootNavigator: true,
      duration: 5,
    );
    if (mounted) {
      setState(() {});
    }
  }

  /// 重启 zygote：让已启动的应用立刻感知新证书（界面会闪一下，属预期）。
  Future<void> _restartZygote() async {
    final result = await SystemCa.restartZygote();
    if (!mounted) return;
    final ok = result.$1;
    final msg = result.$2;
    FlutterToastr.show(
      ok ? localizations.sslZygoteRestarted : localizations.sslZygoteRestartFailed(msg),
      context,
      rootNavigator: true,
      duration: 5,
    );
  }
}

Future<bool> evaluateChainTrusted(String caPem) async {
  const host = 'example.com';
  final leafPem = await CertificateManager.generateLeafCertificatePem(host);
  return await NativeMethod.evaluateChainTrusted(leafPem, caPem, host: host);
}

class IOSCertChecker {
  static bool checked = false;

  static void check(BuildContext context) async {
    if (checked || !Platform.isIOS) {
      return;
    }
    logger.d("[IosCertChecker] checking iOS CA status");
    checked = true;

    if (ProxyServer.current?.enableSsl != true) {
      return;
    }
    if ((await LocalStorage.getBool(SharedPreferenceKeys.CERT_INSTALL_SKIP)) == true) {
      return;
    }
    final caPem = await CertificateManager.certificatePem();
    bool installed = await NativeMethod.isCaInstalled(caPem);
    bool trusted = false;
    if (installed) {
      trusted = await evaluateChainTrusted(caPem);
    }

    if ((!installed || !trusted) && context.mounted) {
      showDialog(
          context: context,
          builder: (context) {
            final localizations = AppLocalizations.of(context)!;
            return AlertDialog(
              titlePadding: EdgeInsets.zero,
              contentPadding: EdgeInsets.zero,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              content: Container(
                  constraints: const BoxConstraints(maxHeight: 185),
                  child: CertStatusCard(
                      installed: installed,
                      trusted: trusted,
                      margin: EdgeInsets.zero,
                      proxyServer: ProxyServer.current!)),
              actions: <Widget>[
                TextButton(
                  onPressed: () {
                    LocalStorage.setBool(SharedPreferenceKeys.CERT_INSTALL_SKIP, true);
                    Navigator.pop(context);
                  },
                  child: Text(localizations.appUpdateIgnoreBtnTxt),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text(localizations.cancel),
                ),
              ],
            );
          });
    }
  }
}

class CertStatusCard extends StatelessWidget {
  final bool installed;
  final bool trusted;
  final ProxyServer proxyServer;
  final EdgeInsetsGeometry? margin;

  const CertStatusCard({
    super.key,
    required this.installed,
    required this.trusted,
    required this.proxyServer,
    this.margin = const EdgeInsets.all(12),
  });

  @override
  Widget build(BuildContext context) {
    Color color;
    IconData icon;
    String title;
    String subtitle;

    if (!installed) {
      color = Colors.red;
      icon = Icons.error_outline;
      title = AppLocalizations.of(context)!.sslCertNotInstalled;
      subtitle = AppLocalizations.of(context)!.sslTapInstallRootCA;
    } else if (!trusted) {
      color = Colors.orange;
      icon = Icons.warning_amber_rounded;
      title = AppLocalizations.of(context)!.sslCertNotTrusted;
      subtitle = AppLocalizations.of(context)!.trustCaDescribe;
    } else {
      return SizedBox();
    }

    return Card(
      margin: margin,
      elevation: 2,
      child: Padding(
        padding: const EdgeInsets.only(top: 16, left: 16, right: 16, bottom: 6),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(icon, color: color, size: 28),
            const SizedBox(width: 8),
            Expanded(child: Text(title, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: color))),
          ]),
          TextButton(
              onPressed: () {
                navigator(context, IosCaInstall(proxyServer: proxyServer));
              },
              child: Text(subtitle)),
        ]),
      ),
    );
  }
}

class IosCaInstall extends StatefulWidget {
  final ProxyServer proxyServer;

  const IosCaInstall({super.key, required this.proxyServer});

  @override
  State<IosCaInstall> createState() => _IosCaInstallState();
}

class _IosCaInstallState extends State<IosCaInstall> {
  bool loading = true;
  bool _hasLoaded = false;
  bool installed = false;
  bool trusted = false;
  X509CertificateData? certDetails;

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  void initState() {
    super.initState();
    _refreshStatus();
  }

  Future<void> _refreshStatus() async {
    // 已有内容时静默刷新，避免整页 loading 卸载 ListView 导致滚动位置丢失。
    if (!_hasLoaded) setState(() => loading = true);
    try {
      certDetails = CertificateManager.caCert ?? await CertificateManager.getCertificateDetails();
      final caPem = await CertificateManager.certificatePem();
      if (Platform.isIOS) {
        trusted = await evaluateChainTrusted(caPem);
        // Installation check: best-effort keychain lookup; if chain trusted, consider installed
        final installedByKeychain = await NativeMethod.isCaInstalled(caPem);
        installed = installedByKeychain || trusted;
      } else {
        installed = false;
        trusted = false;
      }
    } catch (e, st) {
      logger.e('iOS CA status check error', error: e, stackTrace: st);
      installed = false;
      trusted = false;
    } finally {
      if (mounted) {
        setState(() {
          loading = false;
          _hasLoaded = true;
        });
      }
    }
  }

  void _downloadCert() async {
    logger.d('[IosCaInstall] user tapped download cert');
    CertificateManager.cleanCache();
    await widget.proxyServer.retryBind();
    final url = Uri.parse("http://127.0.0.1:${widget.proxyServer.port}/ssl");
    launchUrl(url, mode: LaunchMode.externalApplication);
  }

  void _copyProxyLink() async {
    CertificateManager.cleanCache();
    await widget.proxyServer.retryBind();
    var urlStr = Uri.parse("http://127.0.0.1:${widget.proxyServer.port}/ssl").toString();
    Clipboard.setData(ClipboardData(text: urlStr)).then((_) {
      if (!mounted) {
        return;
      }
      FlutterToastr.show(localizations.copied, context);
    });
  }

  @override
  Widget build(BuildContext context) {
    final isCN = Localizations.localeOf(context) == const Locale.fromSubtags(languageCode: 'zh');

    return Scaffold(
      appBar: AppBar(
        title: Text(localizations.installRootCa, style: const TextStyle(fontSize: 16)),
        actions: [IconButton(tooltip: localizations.refresh, onPressed: _refreshStatus, icon: const Icon(Icons.refresh))],
      ),
      body: loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(padding: const EdgeInsets.all(12), children: [
              _statusCard(isCN),
              // const SizedBox(height: 12),
              // _actionSection(isCN),
              const SizedBox(height: 24),
              _guideSection(isCN),
            ]),
    );
  }

  Widget _statusCard(bool isCN) {
    Color color;
    IconData icon;
    String title;
    String? subtitle;

    if (!installed) {
      color = Colors.red;
      icon = Icons.error_outline;
      title = AppLocalizations.of(context)!.sslCertNotInstalled;
      subtitle = '${localizations.download} & ${localizations.installCaDescribe}';
    } else if (!trusted) {
      color = Colors.orange;
      icon = Icons.warning_amber_rounded;
      title = AppLocalizations.of(context)!.sslCertNotTrusted;
      subtitle = localizations.trustCaDescribe;
    } else {
      color = Colors.green;
      icon = Icons.verified_rounded;
      title = AppLocalizations.of(context)!.sslCertInstalledTrusted;
    }

    return Card(
      elevation: 2,
      child: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(icon, color: color, size: 28),
            const SizedBox(width: 8),
            Expanded(child: Text(title, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: color))),
          ]),
          const SizedBox(height: 8),
          if (subtitle != null) Text(subtitle),
          const SizedBox(height: 12),
          if (!installed) ...[
            Padding(
                padding: EdgeInsets.symmetric(horizontal: 24),
                child: FilledButton.icon(
                    style: FilledButton.styleFrom(
                        minimumSize: const Size.fromHeight(40), // Make button full width
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8))),
                    onPressed: _downloadCert,
                    icon: const Icon(Icons.download),
                    label: Text(localizations.downloadRootCa))),
            TextButton.icon(
                onPressed: _copyProxyLink, icon: const Icon(Icons.link), label: Text(localizations.downloadRootCaNote))
          ],
          if (trusted && certDetails != null) ...[const Divider(height: 12), _certDetails(certDetails!)]
        ]),
      ),
    );
  }

  Widget _certDetails(X509CertificateData details) {
    final infoLabelStyle = Theme.of(context).textTheme.bodySmall?.copyWith(color: Colors.grey[600]);
    final infoValueStyle = Theme.of(context).textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w500);

    return Column(children: [
      const SizedBox(height: 6),
      _kv('Name', details.subject['2.5.4.3'] ?? 'ProxyPin CA', infoLabelStyle, infoValueStyle),
      const SizedBox(height: 6),
      _kv('Expires', details.validity.notAfter.toLocal().toString().split(' ').first, infoLabelStyle, infoValueStyle),
      // const SizedBox(height: 6),
      // _kv('Fingerprint', details.sha1Thumbprint ?? '-', infoLabelStyle, infoValueStyle),
    ]);
  }

  Widget _kv(String k, String v, TextStyle? ks, TextStyle? vs) {
    return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(k, style: ks),
      const Spacer(),
      Expanded(
          child: SelectableText(
        v,
        style: vs,
        textAlign: TextAlign.right,
        maxLines: 2,
        minLines: 1,
        contextMenuBuilder: ui_cm.contextMenu,
        ))
    ]);
  }

  Widget _guideSection(bool isCN) {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(localizations.sslGuide, style: const TextStyle(fontWeight: FontWeight.w600)),
      const SizedBox(height: 6),
      TextButton(onPressed: () => _downloadCert(), child: Text("1. ${localizations.downloadRootCa}")),
      TextButton(onPressed: _copyProxyLink, child: Text(localizations.downloadRootCaNote)),
      TextButton(onPressed: () {}, child: Text("2. ${localizations.installRootCa} -> ${localizations.trustCa}")),
      TextButton(onPressed: () {}, child: Text("2.1 ${localizations.installCaDescribe}")),
      Padding(
          padding: const EdgeInsets.only(left: 15),
          child:
              NetImage("https://foruda.gitee.com/images/1689346516243774963/c56bc546_1073801.png", height: 400)),
      TextButton(onPressed: () {}, child: Text("2.2 ${localizations.trustCaDescribe}")),
      Padding(
          padding: const EdgeInsets.only(left: 15),
          child:
              NetImage("https://foruda.gitee.com/images/1689346614916658100/fd9b9e41_1073801.png", height: 270)),
    ]);
  }
}
