/*
 * Copyright 2023 Hongen Wang All rights reserved.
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
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/network/bin/configuration.dart';
import 'package:proxypin/network/bin/server.dart';
import 'package:proxypin/network/components/manager/hosts_manager.dart';
import 'package:proxypin/network/components/manager/network_condition_manager.dart';
import 'package:proxypin/network/components/manager/request_block_manager.dart';
import 'package:proxypin/network/util/system_proxy.dart';
import 'package:proxypin/ui/component/capture_body_limit.dart';
import 'package:proxypin/ui/component/multi_window.dart';
import 'package:proxypin/ui/component/svg_icon.dart';
import 'package:proxypin/ui/component/proxy_port_setting.dart';
import 'package:proxypin/ui/component/widgets.dart';
import 'package:proxypin/ui/desktop/setting/about.dart';
import 'package:proxypin/ui/desktop/setting/backup_management.dart';
import 'package:proxypin/ui/desktop/setting/config_management.dart';
import 'package:proxypin/ui/desktop/setting/external_proxy.dart';
import 'package:proxypin/ui/desktop/setting/hosts.dart';
import 'package:proxypin/ui/desktop/setting/mcp_connection.dart';
import 'package:proxypin/ui/desktop/setting/request_block.dart';
import 'package:proxypin/ui/desktop/setting/weak_network.dart';

import 'filter.dart';

///设置菜单
/// @author wanghongen
/// 2023/10/8
class Setting extends StatefulWidget {
  final ProxyServer proxyServer;

  const Setting({super.key, required this.proxyServer});

  @override
  State<Setting> createState() => _SettingState();
}

class _SettingState extends State<Setting> {
  late Configuration configuration;

  /// 设置菜单控制器（自建以便在菜单内容里注册 Esc 关闭动作）
  final MenuController _menuController = MenuController();

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  void initState() {
    configuration = widget.proxyServer.configuration;
    super.initState();
  }

  @override
  Widget build(BuildContext context) {
    return MenuAnchor(
      controller: _menuController,
      builder: (context, controller, child) {
        return IconButton(
            // 设计稿 .tbtn：32x32 点击盒
            constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
            padding: EdgeInsets.zero,
            icon: SvgIcon('gear', size: 17, color: Theme.of(context).colorScheme.onSurfaceVariant),
            tooltip: localizations.setting,
            onPressed: () {
              if (controller.isOpen) {
                controller.close();
              } else {
                controller.open();
              }
            });
      },
      // 包一层 Actions 注册 DismissIntent：独立 MenuAnchor 的菜单面板有 Esc→DismissIntent 快捷键，
      // 但 SDK 只为 MenuBar 内的 anchor 注册 DismissMenuAction，独立 anchor 缺了它导致 Esc 关不掉菜单。
      menuChildren: [
        Actions(
            actions: {
              DismissIntent: CallbackAction<DismissIntent>(onInvoke: (intent) {
                _menuController.close();
                return null;
              })
            },
            // 自带 autofocus 焦点节点：菜单打开即获得 Esc 按键事件，不依赖 SDK 是否把焦点移进菜单
            child: Focus(
                autofocus: true,
                onKeyEvent: (node, event) {
                  if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape) {
                    _menuController.close();
                    return KeyEventResult.handled;
                  }
                  return KeyEventResult.ignored;
                },
                child: Column(mainAxisSize: MainAxisSize.min, children: [
          _ProxyMenu(proxyServer: widget.proxyServer),
          item(localizations.domainFilter, onPressed: hostFilter),
          item(localizations.hosts, onPressed: hosts),
          item(localizations.requestBlock, onPressed: showRequestBlock),
          item(localizations.requestRewrite, onPressed: requestRewrite),
          item(localizations.requestMap, onPressed: requestMap),
          item(localizations.requestCrypto, onPressed: showRequestCrypto),
          item(localizations.script,
              onPressed: () => MultiWindow.openWindow(localizations.script, 'ScriptWidget', size: const Size(800, 780))),
          item(localizations.breakpoint, onPressed: requestBreakpoint),
          item(localizations.weakNetwork, onPressed: showWeakNetwork),
          item(localizations.externalProxy, onPressed: setExternalProxy),
          item(localizations.prefCaptureBodyLimit,
              onPressed: () => showCaptureBodyLimitDialog(context, widget.proxyServer.configuration),
              leadingIcon: Icons.data_usage),
          const Divider(),
          item(localizations.mcpService, onPressed: showMcpConnection, leadingIcon: Icons.cloud),
          item(localizations.desktopMcpAutomation, onPressed: showMcpAutomation, leadingIcon: Icons.auto_awesome),
          item(localizations.cfgManagement, onPressed: showConfigManagement, leadingIcon: Icons.settings_suggest),
          item(localizations.desktopBackupManagement, onPressed: showBackupManagement, leadingIcon: Icons.backup),
          item(localizations.desktopThemeSetting, onPressed: showThemeSetting, leadingIcon: Icons.palette),
          const Divider(),
          item(localizations.about, onPressed: showAbout, leadingIcon: Icons.info),
            ]))),
      ],
    );
  }

  Widget item(String text, {VoidCallback? onPressed, IconData? leadingIcon}) {
    return MenuItemButton(
        leadingIcon: leadingIcon != null ? Icon(leadingIcon, size: 18) : null,
        trailingIcon: const Icon(Icons.arrow_right),
        onPressed: onPressed,
        child: Padding(
            padding: const EdgeInsets.only(left: 10, right: 5),
            child: Text(text, style: const TextStyle(fontSize: 14))));
  }

  void showAbout() {
    showDialog(context: context, builder: (context) => DesktopAbout());
  }

  /// 显示 MCP 连接设置
  void showMcpConnection() {
    showDialog(
        barrierDismissible: false,
        context: context,
        builder: (context) {
          return Dialog(
            child: SizedBox(
              width: 800,
              height: 700,
              child: DesktopMcpConnection(configuration: configuration),
            ),
          );
        });
  }

  /// 显示 MCP 自动化设置
  void showMcpAutomation() {
    MultiWindow.openWindow(localizations.desktopMcpAutomation, 'McpAutomationWidget', size: const Size(900, 700));
  }

  /// 显示备份管理
  void showBackupManagement() {
    showDialog(
        barrierDismissible: false,
        context: context,
        builder: (context) {
          return Dialog(
            child: SizedBox(
              width: 700,
              height: 600,
              child: DesktopBackupManagement(configuration: configuration),
            ),
          );
        });
  }

  /// 显示配置管理
  void showConfigManagement() {
    showDialog(
        barrierDismissible: false,
        context: context,
        builder: (context) {
          return Dialog(
            child: SizedBox(
              width: 700,
              height: 600,
              child: DesktopConfigManagement(proxyServer: widget.proxyServer),
            ),
          );
        });
  }

  /// 显示主题设置（在顶部工具栏已有独立入口）
  void showThemeSetting() {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(localizations.setNavThemeTip)),
    );
  }

  ///设置外部代理地址
  void setExternalProxy() {
    showDialog(
        barrierDismissible: false,
        context: context,
        builder: (context) {
          return ExternalProxyDialog(configuration: widget.proxyServer.configuration);
        });
  }

  ///请求重写Dialog
  void requestRewrite() async {
    MultiWindow.openWindow(localizations.requestRewrite, 'RequestRewriteWidget', size: const Size(800, 750));
  }

  void requestBreakpoint() async {
    MultiWindow.openWindow(localizations.breakpoint, 'RequestBreakpointPage', size: const Size(800, 750));
  }

  ///请求本地映射
  void requestMap() async {
    if (!mounted) return;
    MultiWindow.openWindow(localizations.requestMap, 'RequestMapPage', size: const Size(800, 720));
  }

  ///show域名过滤Dialog
  void hostFilter() {
    showDialog(
        barrierDismissible: false, context: context, builder: (context) => FilterDialog(configuration: configuration));
  }

  ///show域名过滤Dialog
  void hosts() async {
    var hosts = await HostsManager.instance;
    if (!mounted) return;
    showDialog(barrierDismissible: false, context: context, builder: (context) => HostsDialog(hostsManager: hosts));
  }

  //请求屏蔽
  void showRequestBlock() async {
    var requestBlockManager = await RequestBlockManager.instance;
    if (!mounted) return;
    showDialog(
        barrierDismissible: false,
        context: context,
        builder: (context) => RequestBlock(requestBlockManager: requestBlockManager));
  }

  void showRequestCrypto() {
    MultiWindow.openWindow(localizations.requestCrypto, 'RequestCryptoPage', size: const Size(820, 750));
  }

  void showWeakNetwork() async {
    var manager = await NetworkConditionManager.instance;
    if (!mounted) return;
    showDialog(
        barrierDismissible: false,
        context: context,
        builder: (context) => WeakNetworkDialog(manager: manager));
  }
}

///代理菜单
class _ProxyMenu extends StatefulWidget {
  final ProxyServer proxyServer;

  const _ProxyMenu({required this.proxyServer});

  @override
  State<StatefulWidget> createState() => _ProxyMenuState();
}

class _ProxyMenuState extends State<_ProxyMenu> {
  var textEditingController = TextEditingController();

  late Configuration configuration;
  bool changed = false;

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  void initState() {
    configuration = widget.proxyServer.configuration;
    textEditingController.text = configuration.proxyPassDomains;
    super.initState();
  }

  @override
  void dispose() {
    if (configuration.proxyPassDomains != textEditingController.text) {
      changed = true;
      configuration.proxyPassDomains = textEditingController.text;
      SystemProxy.setProxyPassDomains(configuration.proxyPassDomains);
    }

    if (changed) {
      configuration.flushConfig();
    }
    textEditingController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SubmenuButton(
      menuChildren: [
        PortWidget(proxyServer: widget.proxyServer, textStyle: const TextStyle(fontSize: 13)),
        const Divider(thickness: 0.3, height: 8),
        setSystemProxy(),
        resetSystemProxy(),
        const Divider(thickness: 0.3, height: 8),
        Row(children: [
          Expanded(
              child: Padding(
                  padding: const EdgeInsets.only(left: 15),
                  child: Text("SOCKS5", style: const TextStyle(fontSize: 14)))),
          SwitchWidget(
              value: configuration.enableSocks5,
              scale: 0.75,
              onChanged: (val) {
                configuration.enableSocks5 = val;
                changed = true;
              }),
          SizedBox(width: 10)
        ]),
        const Divider(thickness: 0.3, height: 8),
        Row(children: [
          Expanded(
              child: Padding(
                  padding: const EdgeInsets.only(left: 15),
                  child: Text(localizations.localOnly, style: const TextStyle(fontSize: 14)))),
          Tooltip(
              message: localizations.localOnlyTip,
              child: SwitchWidget(
                  value: configuration.bindLocalOnly,
                  scale: 0.75,
                  onChanged: (val) async {
                    try {
                      await updateBindLocalOnly(widget.proxyServer, val);
                      setState(() {});
                    } catch (error) {
                      if (!mounted) return;
                      showBindLocalOnlyError(context, error);
                    }
                  })),
          SizedBox(width: 10)
        ]),
        const Divider(thickness: 0.3, height: 8),
        Row(children: [
          Expanded(
              child: Padding(
                  padding: const EdgeInsets.only(left: 15),
                  child: Text(localizations.enabledHTTP2, style: const TextStyle(fontSize: 14)))),
          SwitchWidget(
              value: configuration.enabledHttp2,
              scale: 0.75,
              onChanged: (val) {
                configuration.enabledHttp2 = val;
                changed = true;
              }),
          SizedBox(width: 10)
        ]),
        const Divider(thickness: 0.3, height: 8),
        const SizedBox(height: 3),
        Padding(
            padding: const EdgeInsets.only(left: 15),
            child: Row(children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(localizations.proxyIgnoreDomain, style: const TextStyle(fontSize: 14)),
                  const SizedBox(height: 3),
                  Text(localizations.setNavProxyDomainsHint, style: TextStyle(fontSize: 11, color: Colors.grey.shade600)),
                ],
              ),
              Padding(
                  padding: const EdgeInsets.only(left: 35),
                  child: TextButton(
                    child: Text(localizations.reset),
                    onPressed: () {
                      textEditingController.text = SystemProxy.proxyPassDomains;
                    },
                  ))
            ])),
        const SizedBox(height: 5),
        Padding(
            padding: const EdgeInsets.only(left: 15, right: 5),
            child: TextField(
                textInputAction: TextInputAction.done,
                style: const TextStyle(fontSize: 13),
                controller: textEditingController,
                decoration: const InputDecoration(
                    contentPadding: EdgeInsets.all(10),
                    border: OutlineInputBorder(),
                    constraints: BoxConstraints(minWidth: 190, maxWidth: 190)),
                maxLines: 5,
                minLines: 1)),
        const SizedBox(height: 10),
      ],
      child: Padding(
          padding: const EdgeInsets.only(left: 10),
          child: Text(localizations.proxy, style: const TextStyle(fontSize: 14))),
    );
  }

  ///设置系统代理
  Widget setSystemProxy() {
    return Row(children: [
      Expanded(
          child: Padding(
              padding: const EdgeInsets.only(left: 15, right: 20),
              child: Text(localizations.setAs + localizations.systemProxy, style: const TextStyle(fontSize: 14)))),
      Transform.scale(
          scale: 0.75,
          child: Switch(
              hoverColor: Colors.transparent,
              value: configuration.enableSystemProxy,
              onChanged: (val) {
                widget.proxyServer.setSystemProxyEnable(val);
                configuration.enableSystemProxy = val;
                setState(() {
                  changed = true;
                });
              })),
      SizedBox(width: 10)
    ]);
  }

  /// 网络救援：清除系统代理残留（上游 #886）
  ///
  /// 异常退出/强杀后系统代理可能仍指向已经不存在的本地端口，导致整机断网；
  /// 这里一键把系统代理设置清干净。
  Widget resetSystemProxy() {
    return Row(children: [
      Expanded(
          child: Padding(
              padding: const EdgeInsets.only(left: 15, right: 12),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(localizations.setNavClearProxyResidue, style: const TextStyle(fontSize: 14)),
                Text(localizations.setNavClearProxyResidueDesc,
                    style: TextStyle(fontSize: 11, color: Theme.of(context).hintColor)),
              ]))),
      OutlinedButton.icon(
        onPressed: () async {
          await SystemProxy.resetSystemProxy();
          if (mounted) {
            FlutterToastr.show(localizations.setNavProxyResidueCleared, context, duration: 3);
          }
        },
        icon: const Icon(Icons.build_outlined, size: 16),
        label: Text(localizations.setNavRepair),
      ),
      const SizedBox(width: 10),
    ]);
  }
}
