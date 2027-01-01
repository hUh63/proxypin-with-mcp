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

import 'package:flutter/material.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/native/installed_apps.dart';
import 'package:proxypin/native/vpn.dart';
import 'package:proxypin/network/bin/configuration.dart';
import 'package:proxypin/network/bin/server.dart';
import 'package:proxypin/ui/component/widgets.dart';

/// 应用过滤模式（白名单 / 黑名单共用同一套开关列表与配置应用逻辑）。
enum AppFilterKind { whitelist, blacklist }

/// 纯逻辑：打开/关闭某个应用在名单中的开关。
/// 返回新列表（不修改入参），已经处于目标状态时原样返回。
List<String> toggleAppInFilter(List<String> current, String packageName, bool enabled) {
  final has = current.contains(packageName);
  if (has == enabled) return current;
  final next = List<String>.from(current);
  if (enabled) {
    next.add(packageName);
  } else {
    next.remove(packageName);
  }
  return next;
}

/// 纯逻辑：过滤并按「已开启在前、名称升序」排序。
List<AppInfo> prepareAppFilterList(List<AppInfo> apps, Set<String> selected, String? keyword) {
  final q = (keyword ?? '').trim().toLowerCase();
  final list = apps.where((a) {
    if (q.isEmpty) return true;
    return (a.name?.toLowerCase().contains(q) ?? false) ||
        (a.packageName?.toLowerCase().contains(q) ?? false);
  }).toList();
  list.sort((a, b) {
    final sa = selected.contains(a.packageName) ? 0 : 1;
    final sb = selected.contains(b.packageName) ? 0 : 1;
    if (sa != sb) return sa.compareTo(sb);
    final na = (a.name ?? a.packageName ?? '').toLowerCase();
    final nb = (b.name ?? b.packageName ?? '').toLowerCase();
    return na.compareTo(nb);
  });
  return list;
}

/// 应用白名单（Android）。每个已安装应用一个独立开关，开启即加入白名单，
/// 关闭即移除 —— 无需在「添加 / 删除」二级页之间来回跳转（upstream #1078）。
class AppWhitelist extends StatefulWidget {
  final ProxyServer proxyServer;

  const AppWhitelist({super.key, required this.proxyServer});

  @override
  State<AppWhitelist> createState() => _AppWhitelistState();
}

class _AppWhitelistState extends State<AppWhitelist> {
  @override
  Widget build(BuildContext context) => _AppFilterPage(
        key: const ValueKey('app-filter-whitelist'),
        proxyServer: widget.proxyServer,
        kind: AppFilterKind.whitelist,
      );
}

/// 应用黑名单：与白名单共用同一套开关列表实现。
class AppBlacklist extends StatefulWidget {
  final ProxyServer proxyServer;

  const AppBlacklist({super.key, required this.proxyServer});

  @override
  State<AppBlacklist> createState() => _AppBlacklistState();
}

class _AppBlacklistState extends State<AppBlacklist> {
  @override
  Widget build(BuildContext context) => _AppFilterPage(
        key: const ValueKey('app-filter-blacklist'),
        proxyServer: widget.proxyServer,
        kind: AppFilterKind.blacklist,
      );
}

class _AppFilterPage extends StatefulWidget {
  final ProxyServer proxyServer;
  final AppFilterKind kind;

  const _AppFilterPage({super.key, required this.proxyServer, required this.kind});

  @override
  State<_AppFilterPage> createState() => _AppFilterPageState();
}

class _AppFilterPageState extends State<_AppFilterPage> {
  static final Map<String, Future<AppInfo>> _iconFutureCache = {};

  late final Configuration configuration;
  bool _loading = true;
  bool _includeSystemApps = false;
  String _keyword = '';
  List<AppInfo> _apps = [];
  Timer? _applyTimer;
  bool _pendingApply = false;

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  List<String> get selected => widget.kind == AppFilterKind.whitelist
      ? configuration.appWhitelist
      : (configuration.appBlacklist ??= []);

  @override
  void initState() {
    super.initState();
    configuration = widget.proxyServer.configuration;
    _loadApps();
  }

  Future<void> _loadApps() async {
    setState(() => _loading = true);
    List<AppInfo> installed;
    try {
      installed = await InstalledApps.getInstalledApps(false, includeSystemApps: _includeSystemApps)
          .timeout(const Duration(seconds: 15));
    } catch (_) {
      installed = <AppInfo>[];
    }
    if (!mounted) return;
    // 已卸载但仍留在名单里的包显示为「未知应用」，允许在这里一键关闭移除。
    final known = installed.map((a) => a.packageName).toSet();
    final invalid = selected
        .where((pkg) => !known.contains(pkg))
        .map((pkg) => AppInfo(name: localizations.appFilterUnknownApp, packageName: pkg, inValid: true));
    setState(() {
      _apps = [...installed, ...invalid];
      _loading = false;
    });
  }

  void _apply() {
    _pendingApply = false;
    configuration.flushConfig();
    if (Vpn.isVpnStarted) {
      Vpn.restartVpn('127.0.0.1', widget.proxyServer.port, configuration);
    }
  }

  /// 连续拨动多个开关时合并成一次 VPN 重启，避免每次点击都重建隧道。
  void _scheduleApply() {
    _pendingApply = true;
    _applyTimer?.cancel();
    _applyTimer = Timer(const Duration(milliseconds: 400), () {
      _applyTimer = null;
      if (mounted) _apply();
    });
  }

  void _toggle(String? packageName, bool enabled) {
    if (packageName == null || packageName.isEmpty) return;
    final next = toggleAppInFilter(selected, packageName, enabled);
    if (identical(next, selected)) return;
    setState(() {
      if (widget.kind == AppFilterKind.whitelist) {
        configuration.appWhitelist = next;
      } else {
        configuration.appBlacklist = next;
      }
    });
    _scheduleApply();
  }

  void _clearInvalid() {
    final installed = _apps.where((a) => a.inValid != true).map((a) => a.packageName).toSet();
    final invalid = selected.where((pkg) => !installed.contains(pkg)).toList();
    if (invalid.isEmpty) return;
    final next = List<String>.from(selected)..removeWhere(invalid.contains);
    setState(() {
      if (widget.kind == AppFilterKind.whitelist) {
        configuration.appWhitelist = next;
      } else {
        configuration.appBlacklist = next;
      }
      _apps.removeWhere((a) => a.inValid == true);
    });
    _scheduleApply();
  }

  @override
  void dispose() {
    _applyTimer?.cancel();
    _applyTimer = null;
    if (_pendingApply) _apply();
    super.dispose();
  }

  Widget _buildAppIcon(AppInfo appInfo) {
    final icon = appInfo.icon;
    if (icon != null && icon.isNotEmpty) {
      return Image.memory(icon, width: 32, height: 32);
    }
    final packageName = appInfo.packageName;
    if (packageName == null || packageName.isEmpty) {
      return const Icon(Icons.question_mark);
    }
    final future =
        _iconFutureCache.putIfAbsent(packageName, () => InstalledApps.getAppInfo(packageName));
    return FutureBuilder<AppInfo>(
      future: future,
      builder: (context, snapshot) {
        final loadedIcon = snapshot.data?.icon;
        if (loadedIcon != null && loadedIcon.isNotEmpty) {
          return Image.memory(loadedIcon, width: 32, height: 32);
        }
        if (snapshot.hasError) return const Icon(Icons.question_mark);
        return const SizedBox(
            width: 24, height: 24, child: Center(child: CircularProgressIndicator(strokeWidth: 2)));
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final isWhitelist = widget.kind == AppFilterKind.whitelist;
    final title = isWhitelist ? localizations.appWhitelist : localizations.appBlacklist;
    final sel = selected.toSet();
    final visible = prepareAppFilterList(_apps, sel, _keyword);

    return Scaffold(
      appBar: AppBar(
        title: Text(title, style: const TextStyle(fontSize: 16)),
        actions: [
          IconButton(
            color: _includeSystemApps ? Theme.of(context).colorScheme.primary : null,
            icon: const Icon(Icons.visibility_outlined),
            tooltip: localizations.appFilterShowSystemApps,
            onPressed: () {
              setState(() => _includeSystemApps = !_includeSystemApps);
              _loadApps();
            },
          ),
          IconButton(
            tooltip: localizations.appFilterClearInvalid,
            icon: const Icon(Icons.cleaning_services_outlined),
            onPressed: _clearInvalid,
          ),
        ],
      ),
      body: Column(children: [
        const SizedBox(height: 5),
        if (isWhitelist)
          SwitchWidget(
              value: configuration.appWhitelistEnabled,
              title: localizations.enable,
              subtitle: localizations.appWhitelistDescribe,
              onChanged: (val) {
                configuration.appWhitelistEnabled = val;
                _scheduleApply();
              }),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: TextField(
            decoration: InputDecoration(
              hintText: localizations.appFilterSearchHint,
              prefixIcon: const Icon(Icons.search),
              border: const OutlineInputBorder(),
              isDense: true,
            ),
            onChanged: (value) => setState(() => _keyword = value.toLowerCase()),
          ),
        ),
        const SizedBox(height: 2),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : visible.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 15),
                        child: Text(localizations.appFilterWhitelistHint,
                            style: const TextStyle(color: Colors.grey)),
                      ),
                    )
                  : ListView.builder(
                      itemCount: visible.length,
                      cacheExtent: 300,
                      itemBuilder: (context, index) {
                        final app = visible[index];
                        final pkg = app.packageName;
                        return SwitchListTile(
                          value: sel.contains(pkg),
                          secondary: _buildAppIcon(app),
                          title: Text(app.name ?? ''),
                          subtitle: Text(app.inValid == true
                              ? '${app.packageName ?? ''} · ${localizations.appFilterUnknownApp}'
                              : (app.packageName ?? '')),
                          onChanged: (enabled) => _toggle(pkg, enabled),
                        );
                      },
                    ),
        ),
      ]),
    );
  }
}
