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

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/native/vpn.dart';
import 'package:proxypin/network/bin/configuration.dart';
import 'package:proxypin/network/bin/server.dart';
import 'package:proxypin/network/components/host_filter.dart';
import 'package:proxypin/network/components/manager/request_rewrite_manager.dart';
import 'package:proxypin/network/components/manager/script_manager.dart';
import 'package:proxypin/network/http/http_client.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/ui/component/app_dialog.dart';
import 'package:proxypin/ui/component/qrcode/qr_scan_view.dart';
import 'package:proxypin/ui/component/utils.dart';
import 'package:proxypin/ui/component/widgets.dart';
import 'package:proxypin/utils/ip.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:proxypin/ui/component/utils.dart' as ui_cm;

///远程设备
///Remote device
///@author Hongen Wang
class RemoteModel {
  final bool connect;
  final String? host;
  final int? port;
  final String? os;
  final String? hostname;
  final bool? ipProxy;

  RemoteModel({
    required this.connect,
    this.host,
    this.port,
    this.os,
    this.hostname,
    this.ipProxy,
  });

  factory RemoteModel.fromJson(Map<String, dynamic> json) {
    return RemoteModel(
        connect: json['connect'],
        host: json['host'],
        port: json['port'],
        os: json['os'],
        hostname: json['hostname'],
        ipProxy: json['ipProxy'] == true);
  }

  RemoteModel copyWith({
    bool? connect,
    String? host,
    int? port,
    String? os,
    String? hostname,
    bool? ipProxy,
  }) {
    return RemoteModel(
      connect: connect ?? this.connect,
      host: host ?? this.host,
      port: port ?? this.port,
      os: os ?? this.os,
      hostname: hostname ?? this.hostname,
      ipProxy: ipProxy ?? this.ipProxy,
    );
  }

  String get identification => '$host:$port';

  //host和端口是否相等
  bool equals(RemoteModel remoteModel) {
    return identification == remoteModel.identification;
  }

  Map<String, dynamic> toJson() {
    return {'connect': connect, 'host': host, 'port': port, 'os': os, 'hostname': hostname, 'ipProxy': ipProxy};
  }
}

class RemoteDevicePage extends StatefulWidget {
  final ProxyServer proxyServer;
  final ValueNotifier<RemoteModel> remoteDevice;

  const RemoteDevicePage({super.key, required this.proxyServer, required this.remoteDevice});

  @override
  State<RemoteDevicePage> createState() => _RemoteDevicePageState();
}

class _RemoteDevicePageState extends State<RemoteDevicePage> {
  AppLocalizations get localizations => AppLocalizations.of(context)!;

  bool syncConfig = false;

  /// 设备列表的偏好读取结果缓存一次：`build` 里直接调
  /// `SharedPreferences.getInstance()` 会每次 setState 都新建 Future，
  /// FutureBuilder 整棵子树跟着重建（列表会闪一下）。
  late final Future<SharedPreferences> _prefs = SharedPreferences.getInstance();

  /// 连接保活心跳（上游 #521 假连）：定期 ping 远程设备，连续失败自动置为断开
  Timer? _heartbeatTimer;
  int _heartbeatFailures = 0;

  @override
  void dispose() {
    // 离开页面必须停掉心跳：定时器持有 State，页面关掉后仍会每 10 秒 ping 一次
    // 远程设备（连接一直「在线」的假象），回调里的 setState 也已失效。
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    super.dispose();
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatFailures = 0;
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 10), (timer) async {
      final device = widget.remoteDevice.value;
      if (!device.connect || device.host == null || device.port == null) {
        timer.cancel();
        return;
      }
      try {
        final resp = await HttpClients.get(
          "http://${device.host}:${device.port}/ping",
          timeout: const Duration(milliseconds: 3000),
        );
        if (resp.bodyAsString == "pong") {
          _heartbeatFailures = 0;
        } else {
          _heartbeatFailures++;
        }
      } catch (_) {
        _heartbeatFailures++;
      }
      // 连续 2 次失败判定假连，自动断开并提示
      if (_heartbeatFailures >= 2 && mounted) {
        timer.cancel();
        setState(() {
          widget.remoteDevice.value = RemoteModel(connect: false);
        });
        CustomToast.error(localizations.remoteDeviceDisconnected).show(context);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        centerTitle: true,
        title: Text(localizations.remoteDevice, style: const TextStyle(fontSize: 16)),
        actions: [
          PopupMenuButton(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            elevation: 8,
            color: Theme.of(context).colorScheme.surface,
            icon: const Icon(Icons.add_outlined),
            itemBuilder: (BuildContext context) {
              return <PopupMenuEntry>[
                CustomPopupMenuItem(
                    height: 32,
                    child: ListTile(
                        leading: const Icon(Icons.qr_code_scanner_outlined),
                        dense: true,
                        title: Text(localizations.scanCode),
                        onTap: () {
                          Navigator.maybePop(context);
                          connectRemote();
                        })),
                CustomPopupMenuItem(
                    height: 32,
                    child: ListTile(
                        leading: const Icon(Icons.edit_rounded),
                        dense: true,
                        title: Text(localizations.inputAddress),
                        onTap: () async {
                          Navigator.maybePop(context);
                          inputAddress(await localIp());
                        })),
                PopupMenuItem(
                    height: 32,
                    child: ListTile(
                      dense: true,
                      leading: const Icon(Icons.phone_android),
                      title: Text(localizations.myQRCode),
                      onTap: () async {
                        Navigator.maybePop(context);
                        var ip = await localIp(readCache: false);
                        if (context.mounted) {
                          qrCode(context, ip, widget.proxyServer.port);
                        }
                      },
                    )),
              ];
            },
          ),
          const SizedBox(width: 10),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            remoteDeviceStatus(), //远程设备状态
            const SizedBox(height: 20),
            Text(localizations.remoteDeviceList, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w500)),
            const SizedBox(height: 10),
            Expanded(child: futureWidget(_prefs, rows)), //远程设备列表
          ],
        ),
      ),
    );
  }

  Widget rows(SharedPreferences prefs) {
    var remoteDeviceList = getRemoteDeviceList(prefs);

    return ListView(
      children: remoteDeviceList.map((remoteDevice) {
        return Dismissible(
            key: Key(remoteDevice.identification),
            // 侧滑删除不可恢复，先让用户确认（confirmDismiss 需要 bool，故这里自己弹）
            confirmDismiss: (_) => showDialog<bool>(
                context: context,
                builder: (ctx) => AlertDialog(
                  title: Text(localizations.delete),
                  content: Text(localizations.confirmContent),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(ctx, false),
                        child: Text(localizations.cancel)),
                    TextButton(
                        onPressed: () => Navigator.pop(ctx, true),
                        child: Text(localizations.confirm)),
                  ],
                )),
            onDismissed: (direction) async {
              remoteDeviceList.removeWhere((it) => it.equals(remoteDevice));
              await setRemoteDeviceList(prefs, remoteDeviceList);

              if (!mounted) return;

              setState(() {});
              if (mounted) FlutterToastr.show(localizations.deleteSuccess, context);
            },
            child: ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 5),
              title: Text(remoteDevice.hostname ?? ''),
              subtitle: Text('${remoteDevice.host}:${remoteDevice.port}'),
              trailing: getIcon(remoteDevice.os!),
              onTap: () {
                doConnect(remoteDevice.host!, remoteDevice.port!, ipProxy: remoteDevice.ipProxy);
              },
            ));
      }).toList(),
    );
  }

  Icon getIcon(String os) {
    if (os.contains("windows")) {
      return const Icon(Icons.window_sharp, size: 30);
    } else if (os.contains("linux")) {
      return const Icon(Icons.desktop_windows, size: 30);
    } else if (os.contains("macos") || os.contains("ios")) {
      return const Icon(Icons.apple, size: 30);
    } else if (os == 'android') {
      return const Icon(Icons.android, size: 30);
    } else {
      return const Icon(Icons.devices, size: 30);
    }
  }

  /// 读「一键连电脑」记住的设备列表。
  ///
  /// 这里以前是 `map(jsonDecode)` 一把梭：列表里只要有一条是旧格式或被改坏，
  /// 整个调用就抛 —— 表现是设备列表空空、点「连接电脑」直接报错，而且删不掉
  /// 那条坏记录（要先能读到列表才能删）。改成逐条容错。
  List<RemoteModel> getRemoteDeviceList(SharedPreferences prefs) {
    final raw = prefs.getStringList('remoteDeviceList') ?? const <String>[];
    final out = <RemoteModel>[];
    for (final it in raw) {
      try {
        final decoded = jsonDecode(it);
        if (decoded is Map) {
          out.add(RemoteModel.fromJson(Map<String, dynamic>.from(decoded)));
        }
      } catch (e) {
        logger.w('跳过无效的远程设备记录: $e');
      }
    }
    return out;
  }

  Future<bool> setRemoteDeviceList(SharedPreferences prefs, Iterable<RemoteModel> remoteDeviceList) {
    var list = remoteDeviceList.map((it) => jsonEncode(it.toJson())).toList();
    return prefs.setStringList('remoteDeviceList', list);
  }

  ///远程设备状态
  Widget remoteDeviceStatus() {
    if (widget.remoteDevice.value.connect) {
      return Center(
          child: Column(
        children: [
          const Icon(Icons.check_circle_outline_outlined, size: 55, color: Colors.green),
          const SizedBox(height: 6),
          if (Platform.isIOS)
            Row(
              children: [
                Expanded(
                    child: ListTile(
                        title: Text(localizations.ipLayerProxy), subtitle: Text(localizations.ipLayerProxyDesc))),
                SwitchWidget(
                    value: widget.remoteDevice.value.ipProxy ?? false,
                    scale: 0.85,
                    onChanged: (val) async {
                      widget.remoteDevice.value = widget.remoteDevice.value.copyWith(ipProxy: val);
                      SharedPreferences.getInstance().then((prefs) {
                        var remoteDeviceList = getRemoteDeviceList(prefs);
                        remoteDeviceList.removeWhere((it) => it.equals(widget.remoteDevice.value));
                        remoteDeviceList.insert(0, widget.remoteDevice.value);

                        setRemoteDeviceList(prefs, remoteDeviceList);
                      });

                      if ((await Vpn.isRunning())) {
                        Vpn.stopVpn();
                        Future.delayed(const Duration(milliseconds: 1500), () {
                          Vpn.startVpn(widget.remoteDevice.value.host!, widget.remoteDevice.value.port!,
                              widget.proxyServer.configuration,
                              ipProxy: val);
                        });
                      }
                    }),
              ],
            ),
          const SizedBox(height: 6),
          Text('${localizations.connected}：${widget.remoteDevice.value.hostname}',
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w500)),
          const SizedBox(height: 6),
          Row(mainAxisAlignment: MainAxisAlignment.spaceAround, children: [
            TextButton.icon(
              style: ButtonStyle(
                  shape: WidgetStateProperty.all<RoundedRectangleBorder>(
                      RoundedRectangleBorder(borderRadius: BorderRadius.circular(8.0)))),
              onPressed: pullConfig,
              icon: const Icon(Icons.sync),
              label: Text(localizations.syncConfig),
            ),
            TextButton.icon(
              label: Text(localizations.disconnect),
              style: ButtonStyle(
                shape: WidgetStateProperty.all<RoundedRectangleBorder>(
                    RoundedRectangleBorder(borderRadius: BorderRadius.circular(8.0))),
              ),
              icon: const Icon(Icons.cancel_outlined),
              onPressed: () {
                _heartbeatTimer?.cancel();
                widget.remoteDevice.value = RemoteModel(connect: false);
                setState(() {});
              },
            ),
          ])
        ],
      ));
    }

    return Center(
        child: Column(children: [
      const Icon(Icons.cancel_outlined, size: 55, color: Colors.red),
      const SizedBox(height: 6),
      Text(localizations.notConnected, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w500)),
    ]));
  }

  ///输入地址链接
  void inputAddress(String host) {
    //输入账号密码连接
    host = host.substring(0, host.contains('.') ? host.lastIndexOf('.') + 1 : host.length);
    int? port = 9099;
    if (!context.mounted) return;

    showDialog(
        context: context,
        builder: (context) {
          return AlertDialog(
            title: Text(localizations.inputAddress),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextFormField(
                  initialValue: host,
                  decoration: const InputDecoration(hintText: 'Host'),
                  keyboardType: TextInputType.url,
                  onChanged: (value) => host = value,
                ),
                TextFormField(
                    initialValue: port.toString(),
                    decoration: const InputDecoration(hintText: 'Port'),
                    keyboardType: TextInputType.number,
                    onChanged: (value) {
                      port = value.isEmpty ? null : int.tryParse(value);
                    }),
              ],
            ),
            actions: [
              TextButton(
                  onPressed: () {
                    Navigator.pop(context);
                  },
                  child: Text(localizations.cancel)),
              TextButton(
                  onPressed: () async {
                    if (host.isEmpty || port == null) {
                      FlutterToastr.show(localizations.cannotBeEmpty, context);
                      return;
                    }

                    if ((await doConnect(host, port!)) && context.mounted) {
                      Navigator.pop(context);
                    }
                  },
                  child: Text(localizations.connectRemote)),
            ],
          );
        });
  }

  ///扫码连接
  connectRemote() async {
    AppLocalizations localizations = AppLocalizations.of(context)!;
    String? scanRes = await QrCodeScanner.scan(context);
    if (scanRes == null) return;

    if (scanRes == "-1") {
      if (context.mounted) FlutterToastr.show(localizations.invalidQRCode, context);
      return;
    }

    if (scanRes.startsWith("http")) {
      // 扫到的 URL 可能畸形（二维码残缺 / 手输），Uri.parse 会直接抛。
      final uri = Uri.tryParse(scanRes);
      if (uri != null) {
        try {
          await launchUrl(uri, mode: LaunchMode.externalApplication);
        } catch (e) {
          logger.w('launch scanned url failed', error: e);
        }
      }
      return;
    }

    if (scanRes.startsWith("proxypin://connect")) {
      // host / port 都来自二维码：缺字段或端口非法时 `host!` / `int.parse` 会崩，
      // 这里统一按「无效二维码」处理。
      final uri = Uri.tryParse(scanRes);
      final host = uri?.queryParameters['host'];
      final port = int.tryParse(uri?.queryParameters['port'] ?? '');
      if (uri == null || host == null || host.isEmpty || port == null || port <= 0 || port > 65535) {
        if (mounted) FlutterToastr.show(localizations.invalidQRCode, context);
        return;
      }
      doConnect(host, port);
      return;
    }

    if (mounted) {
      FlutterToastr.show(localizations.invalidQRCode, context);
    }
  }

  ///
  bool doConnecting = false;

  ///连接远程设备
  Future<bool> doConnect(String host, int port, {bool? ipProxy}) async {
    if (doConnecting) return false;
    doConnecting = true;

    try {
      var response = await HttpClients.get("http://$host:$port/ping", timeout: const Duration(milliseconds: 3000));
      if (response.bodyAsString == "pong") {
        widget.remoteDevice.value = RemoteModel(
          connect: true,
          host: host,
          port: port,
          os: response.headers.get("os"),
          hostname: response.headers.get("hostname"),
          ipProxy: ipProxy,
        );

        //去重记录5条连接记录
        SharedPreferences prefs = await SharedPreferences.getInstance();
        var remoteDeviceList = getRemoteDeviceList(prefs);
        remoteDeviceList.removeWhere((it) => it.equals(widget.remoteDevice.value));
        remoteDeviceList.insert(0, widget.remoteDevice.value);

        var list = remoteDeviceList.take(5);
        setRemoteDeviceList(prefs, list).whenComplete(() {
          if (mounted) setState(() {});
        });

        if (mounted) {
          CustomToast.success(
                  "${localizations.connectSuccess}${Vpn.isVpnStarted ? '' : ', ${localizations.remoteConnectSuccessTips}'}")
              .show(context);
        }
        // 连接成功后启动保活心跳，检测假连（上游 #521）
        _startHeartbeat();
      }
      return true;
    } catch (e) {
      logger.e(e);
      if (mounted) {
        CustomToast.error(localizations.remoteConnectFail).show(context, alignment: Alignment.topCenter);
      }
      return false;
    } finally {
      doConnecting = false;
    }
  }

  ///连接二维码
  qrCode(BuildContext context, String host, int port) {
    AppLocalizations localizations = AppLocalizations.of(context)!;

    showDialog(
        context: context,
        builder: (context) {
          return AlertDialog(
            contentPadding: const EdgeInsets.all(15),
            actionsPadding: const EdgeInsets.only(bottom: 10, right: 10),
            title: Text(localizations.remoteConnectForward, style: const TextStyle(fontSize: 16)),
            content: SizedBox(
                height: 280,
                width: 300,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    QrImageView(
                        backgroundColor: Colors.white,
                        data: "proxypin://connect?host=$host&port=${widget.proxyServer.port}",
                        version: QrVersions.auto,
                        size: 200.0),
                    const SizedBox(height: 10),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text('${localizations.localIP}:'),
                        const SizedBox(width: 5),
                        SelectableText('$host:$port', contextMenuBuilder: ui_cm.contextMenu),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Text(localizations.mobileScan),
                  ],
                )),
            actions: [
              TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(localizations.cancel)),
            ],
          );
        });
  }

  //拉取桌面配置
  pullConfig() {
    var desktopModel = widget.remoteDevice.value;
    HttpClients.get('http://${desktopModel.host}:${desktopModel.port}/config').then((response) {
      if (response.status.isSuccessful() && mounted) {
        // 对端可能回的是登录页 / 404 页面而不是 JSON：jsonDecode 抛在 then 回调里，
        // 上面的 onError 接不住（它只管上游 future 的错误），表现为「点了没反应」。
        Map<String, dynamic>? config;
        try {
          final decoded = jsonDecode(response.bodyAsString);
          if (decoded is Map) config = Map<String, dynamic>.from(decoded);
        } catch (e) {
          logger.w('桌面配置不是合法 JSON: $e');
        }
        if (config == null) {
          ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(localizations.pullConfigFail)));
          return;
        }
        syncConfig = true;
        showDialog(
            context: context,
            builder: (context) {
              return ConfigSyncWidget(configuration: widget.proxyServer.configuration, config: config!);
            });
      }
    }).onError((error, stackTrace) {
      logger.e('拉取配置失败', error: error, stackTrace: stackTrace);
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(localizations.pullConfigFail)));
    });
  }
}

class ConfigSyncWidget extends StatefulWidget {
  final Configuration configuration;
  final Map<String, dynamic> config;

  const ConfigSyncWidget({super.key, required this.configuration, required this.config});

  @override
  State<StatefulWidget> createState() {
    return ConfigSyncState();
  }
}

class ConfigSyncState extends State<ConfigSyncWidget> {
  bool syncWhiteList = true;
  bool syncBlackList = true;
  bool syncRewrite = true;
  bool syncScript = true;

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(localizations.syncConfig, style: const TextStyle(fontSize: 16)),
      content: Wrap(children: [
        SwitchWidget(
            title: "${localizations.sync} ${localizations.domainWhitelist}",
            value: syncWhiteList,
            onChanged: (val) {
              setState(() {
                syncWhiteList = val;
              });
            }),
        const SizedBox(height: 5),
        SwitchWidget(
            title: "${localizations.sync} ${localizations.domainBlacklist}",
            value: syncBlackList,
            onChanged: (val) {
              setState(() {
                syncBlackList = val;
              });
            }),
        const SizedBox(height: 5),
        SwitchWidget(
            title: "${localizations.sync} ${localizations.requestRewrite}",
            value: syncRewrite,
            onChanged: (val) {
              setState(() {
                syncRewrite = val;
              });
            }),
        const SizedBox(height: 5),
        SwitchWidget(
            title: "${localizations.sync} ${localizations.script}",
            value: syncScript,
            onChanged: (val) {
              setState(() {
                syncScript = val;
              });
            }),
      ]),
      actions: [
        TextButton(
            child: Text(localizations.cancel),
            onPressed: () {
              Navigator.pop(context);
            }),
        TextButton(
            child: Text('${localizations.start} ${localizations.sync}'),
            onPressed: () async {
              if (syncWhiteList) {
                HostFilter.whitelist.load(widget.config['whitelist']);
              }
              if (syncBlackList) {
                HostFilter.blacklist.load(widget.config['blacklist']);
              }
              widget.configuration.flushConfig();

              if (syncRewrite) {
                var requestRewrites = await RequestRewriteManager.instance;
                await requestRewrites.syncConfig(widget.config['requestRewrites']);
              }

              if (syncScript) {
                var scriptManager = await ScriptManager.instance;
                await scriptManager.clean();
                scriptManager.list.clear();
                for (var item in widget.config['scripts']) {
                  await scriptManager.addScript(ScriptItem.fromJson(item), item['script']);
                }
                await scriptManager.flushConfig();
              }

              if (mounted) {
                Navigator.pop(this.context);
                ScaffoldMessenger.of(this.context)
                    .showSnackBar(SnackBar(content: Text('${localizations.sync}${localizations.success}')));
              }
            }),
      ],
    );
  }
}
