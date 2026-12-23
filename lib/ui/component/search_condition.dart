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
import 'package:get/get.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/network/http/content_type.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/utils/lang.dart';
import 'package:proxypin/utils/share_devices.dart';

import 'model/search_model.dart';

/// @author wanghongen
/// 2023/8/6
class SearchConditions extends StatefulWidget {
  final SearchModel searchModel;
  final Function(SearchModel searchModel)? onSearch;
  final VoidCallback? onClose;
  final EdgeInsetsGeometry? padding;

  /// 历史记录没有保存接入客户端地址，因此只在实时抓包搜索中显示应用筛选。
  final bool showAppFilter;

  /// 当前实时请求，用于生成设备和应用选项。
  final Iterable<HttpRequest> requests;

  const SearchConditions(
      {super.key,
      required this.searchModel,
      this.onSearch,
      this.onClose,
      this.padding,
      this.showAppFilter = false,
      this.requests = const []});

  @override
  State<StatefulWidget> createState() {
    return SearchConditionsState();
  }
}

class SearchConditionsState extends State<SearchConditions> {
  final Map<String, ContentType?> requestContentMap = {
    'JSON': ContentType.json,
    'FORM-URL': ContentType.formUrl,
    'FORM-DATA': ContentType.formData,
  };

  final Map<String, ContentType?> responseContentMap = {
    'JSON': ContentType.json,
    'IMAGE': ContentType.image,
    'HTML': ContentType.html,
    'XML': ContentType.xml,
    'JS': ContentType.js,
    'CSS': ContentType.css,
    'TEXT': ContentType.text,
    'SSE': ContentType.sse,
  };

  late SearchModel searchModel;

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  void initState() {
    super.initState();
    searchModel = widget.searchModel.clone();
  }

  void _close() {
    if (widget.onClose != null) {
      widget.onClose!();
    } else {
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    requestContentMap[localizations.all] = null;
    responseContentMap[localizations.all] = null;
    Color primaryColor = ColorScheme.of(context).primary;
    // 响应类型改成多选后 chips 会换行，勾得多时面板比原来高不少；
    // showMenu 的可用高度有限，这里显式限高并让内容自己滚动，
    // 否则底部「搜索 / 重置」按钮会被挤出屏幕。
    final maxPanelHeight = (MediaQuery.of(context).size.height * 0.8).clamp(220.0, 720.0).toDouble();
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxPanelHeight),
      child: SingleChildScrollView(
        child: Container(
      padding: widget.padding,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          // keyword
          TextFormField(
            initialValue: searchModel.keyword,
            onChanged: (val) => searchModel.keyword = val,
            onTapOutside: (event) => FocusManager.instance.primaryFocus?.unfocus(),
            decoration: InputDecoration(
              isCollapsed: true,
              contentPadding: const EdgeInsets.all(10),
              border: const OutlineInputBorder(borderRadius: BorderRadius.all(Radius.circular(12))),
              hintText: localizations.keyword,
              suffixIcon: Obx(() => ToggleButtons(
                    constraints: const BoxConstraints(minWidth: 32, minHeight: 34),
                    borderRadius: BorderRadius.circular(8),
                    renderBorder: false,
                    selectedColor: primaryColor,
                    isSelected: [searchModel.caseSensitive.value, searchModel.isRegExp.value],
                    onPressed: (index) {
                      switch (index) {
                        case 0:
                          searchModel.caseSensitive.value = !searchModel.caseSensitive.value;
                          break;
                        case 1:
                          searchModel.isRegExp.value = !searchModel.isRegExp.value;
                          break;
                      }
                    },
                    children: [
                      Tooltip(message: 'Case Sensitive', child: const Text('Aa')),
                      Tooltip(message: localizations.regExp, child: const Text('.*')),
                    ],
                  )),
            ),
          ),
          // 排序选项 (#843)
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(localizations.sortBy, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500)),
              Row(
                children: [
                  // 排序字段
                  DropdownMenu<String>(
                    initialValue: searchModel.sortBy.name,
                    items: [
                      DropdownMenuEntry(value: 'original', label: localizations.sortOriginal),
                      DropdownMenuEntry(value: 'time', label: localizations.sortTime),
                      DropdownMenuEntry(value: 'duration', label: localizations.duration),
                      DropdownMenuEntry(value: 'statusCode', label: localizations.statusCode),
                    ],
                    onSelected: (val) {
                      setState(() {
                        // 值来自持久化配置/下拉项，万一没有命中别让整页抛 StateError
                        searchModel.sortBy = SortBy.values.firstWhere(
                            (e) => e.name == val,
                            orElse: () => searchModel.sortBy);
                      });
                    },
                  ),
                  const SizedBox(width: 8),
                  // 排序方向
                  DropdownMenu<String>(
                    initialValue: searchModel.sortOrder.name,
                    items: [
                      DropdownMenuEntry(value: 'desc', label: localizations.sortDesc),
                      DropdownMenuEntry(value: 'asc', label: localizations.sortAsc),
                    ],
                    onSelected: (val) {
                      setState(() {
                        searchModel.sortOrder = SortOrder.values.firstWhere(
                            (e) => e.name == val,
                            orElse: () => searchModel.sortOrder);
                      });
                    },
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 10),
          const SizedBox(height: 10),
          // protocol quick selectors placed under the keyword input (very compact)
          protocolsWidget(),
          // 来源设备（上游 #1018）：只有真的收到过快捷分享推送时才出现
          sourceDeviceWidget(),
          // 接入客户端 / 应用筛选（上游 cf331546）：只在实时抓包搜索中有意义
          if (widget.showAppFilter) appFilterWidget(),
          const SizedBox(height: 6),
          // 状态码分组快捷筛选（2xx/3xx/4xx/5xx），一键写入状态码范围，再点一次取消
          statusGroupWidget(),
          const SizedBox(height: 6),
          const SizedBox(height: 10),
          // keyword scope
          Text(localizations.keywordSearchScope),
          const SizedBox(height: 10),
          Wrap(
            children: [
              options('URL', Option.url),
              options(localizations.requestHeader, Option.requestHeader),
              options(localizations.requestBody, Option.requestBody),
              options(localizations.responseHeader, Option.responseHeader),
              options(localizations.responseBody, Option.responseBody),
              options('Client Address', Option.clientHost),
            ],
          ),
          const SizedBox(height: 10),

          // request method
          row(
            Text('${localizations.requestMethod}:'),
            DropdownMenu<String>(
              initialValue: searchModel.requestMethod?.name ?? localizations.all,
              items: [DropdownMenuEntry(value: localizations.all, label: localizations.all), ...HttpMethod.methods().map((e) => DropdownMenuEntry(value: e.name, label: e.name))],
              onSelected: (String value) {
                searchModel.requestMethod = value == localizations.all ? null : HttpMethod.valueOf(value);
              },
            ),
          ),
          const SizedBox(height: 10),
          // request type
          row(
            Text('${localizations.requestType}:'),
            DropdownMenu<String>(
              initialValue: Maps.getKey(requestContentMap, searchModel.requestContentType) ?? localizations.all,
              items: [DropdownMenuEntry(value: localizations.all, label: localizations.all), ...requestContentMap.keys.map((k) => DropdownMenuEntry(value: k, label: k))],
              onSelected: (String value) {
                searchModel.requestContentType = requestContentMap[value];
              },
            ),
          ),

          // response type（多选：点选切换，可同时筛 JSON + HTML 等；不选=不过滤）
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('${localizations.responseType}:', style: const TextStyle(fontSize: 13)),
            const SizedBox(height: 2),
            Wrap(spacing: 6, runSpacing: -6, children: [
              for (final entry in responseContentMap.entries)
                if (entry.value != null)
                  FilterChip(
                    label: Text(entry.key, style: const TextStyle(fontSize: 12)),
                    selected: searchModel.responseContentTypes.contains(entry.value),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    onSelected: (selected) {
                      setState(() {
                        if (selected) {
                          searchModel.responseContentTypes.add(entry.value!);
                        } else {
                          searchModel.responseContentTypes.remove(entry.value);
                        }
                      });
                    },
                  ),
            ]),
          ]),
          const SizedBox(height: 10),

          // status code range
          row(
            Text('${localizations.statusCode}: '),
            Row(children: [
              SizedBox(
                  width: 55,
                  height: 32,
                  child: textField(
                      initialValue: searchModel.statusCodeFrom?.toString(),
                      onChanged: (val) => searchModel.statusCodeFrom = int.tryParse(val))),
              const Padding(padding: EdgeInsets.symmetric(horizontal: 5), child: Text(" - ")),
              SizedBox(
                  width: 55,
                  height: 32,
                  child: textField(
                      initialValue: searchModel.statusCodeTo?.toString(),
                      onChanged: (val) => searchModel.statusCodeTo = int.tryParse(val))),
            ]),
          ),
          const SizedBox(height: 10),

          // duration range (ms)
          row(
            Text('${localizations.duration} (ms): '),
            Row(children: [
              SizedBox(
                  width: 55,
                  height: 32,
                  child: textField(
                      initialValue: searchModel.durationFromMs?.toString(),
                      onChanged: (val) => searchModel.durationFromMs = int.tryParse(val))),
              const Padding(padding: EdgeInsets.symmetric(horizontal: 5), child: Text(" - ")),
              SizedBox(
                  width: 55,
                  height: 32,
                  child: textField(
                      initialValue: searchModel.durationToMs?.toString(),
                      onChanged: (val) => searchModel.durationToMs = int.tryParse(val))),
            ]),
          ),
          const SizedBox(height: 15),

          // action buttons
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: <Widget>[
              TextButton(
                onPressed: () => _close(),
                child: Text(localizations.cancel, style: const TextStyle(fontSize: 14)),
              ),
              TextButton(
                onPressed: () {
                  widget.onSearch?.call(SearchModel());
                  _close();
                },
                child: Text(localizations.clearSearch, style: const TextStyle(fontSize: 14)),
              ),
              TextButton(
                onPressed: () {
                  widget.onSearch?.call(searchModel);
                  _close();
                },
                child: Text(localizations.confirm, style: const TextStyle(fontSize: 14)),
              ),
            ],
          ),
        ],
      ),
    )
      ),
    );
  }

  /// 来源设备筛选（上游 #1018）。没开手机协同的用户完全看不到这一段。
  Widget sourceDeviceWidget() {
    return ValueListenableBuilder<int>(
      valueListenable: ShareDevices.revision,
      builder: (context, _, __) {
        // 已选中的设备也要显示（会话重启后 SharesDevices 是空的，但用户筛选项仍有值）
        final names = <String>{
          ...ShareDevices.all,
          ...searchModel.shareDevices.where((key) => key.isNotEmpty),
        };
        if (names.isEmpty) {
          return const SizedBox.shrink();
        }
        final entries = <MapEntry<String, String>>[
          MapEntry(ShareDevices.localKey, localizations.sourceLocal),
          for (final d in names)
            MapEntry(d, d == ShareDevices.unknownKey ? localizations.sourceUnknown : d),
        ];
        return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const SizedBox(height: 10),
          Text('${localizations.sourceDevice}:', style: const TextStyle(fontSize: 13)),
          const SizedBox(height: 2),
          Wrap(
            spacing: 6,
            runSpacing: -6,
            children: [
              for (final entry in entries)
                FilterChip(
                  label: Text(entry.value, style: const TextStyle(fontSize: 12)),
                  selected: searchModel.shareDevices.contains(entry.key),
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  onSelected: (selected) {
                    setState(() {
                      if (selected) {
                        searchModel.shareDevices.add(entry.key);
                      } else {
                        searchModel.shareDevices.remove(entry.key);
                      }
                    });
                  },
                ),
            ],
          ),
        ]);
      },
    );
  }

  Widget protocolsWidget() {
    Color primaryColor = ColorScheme.of(context).primary;
    return Wrap(
      spacing: 5,
      runSpacing: 2,
      children: <Widget>[
        FilterChip(
          label: const Text('HTTP'),
          selected: searchModel.protocols.contains(Protocol.http),
          showCheckmark: false,
          selectedColor: primaryColor.withValues(alpha: 0.12),
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 0),
          labelStyle: const TextStyle(fontSize: 12),
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: const VisualDensity(horizontal: -3, vertical: -3),
          onSelected: (sel) => setState(() {
            sel ? searchModel.protocols.add(Protocol.http) : searchModel.protocols.remove(Protocol.http);
          }),
        ),
        FilterChip(
          label: const Text('HTTPS'),
          selected: searchModel.protocols.contains(Protocol.https),
          showCheckmark: false,
          selectedColor: primaryColor.withValues(alpha: 0.12),
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 0),
          labelStyle: const TextStyle(fontSize: 12),
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: const VisualDensity(horizontal: -3, vertical: -3),
          onSelected: (sel) => setState(() {
            sel ? searchModel.protocols.add(Protocol.https) : searchModel.protocols.remove(Protocol.https);
          }),
        ),
        FilterChip(
          label: const Text('WS'),
          selected: searchModel.protocols.contains(Protocol.ws),
          showCheckmark: false,
          selectedColor: primaryColor.withValues(alpha: 0.12),
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 0),
          labelStyle: const TextStyle(fontSize: 12),
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: const VisualDensity(horizontal: -3, vertical: -3),
          onSelected: (sel) => setState(() {
            sel ? searchModel.protocols.add(Protocol.ws) : searchModel.protocols.remove(Protocol.ws);
          }),
        ),
        FilterChip(
          label: const Text('SSE'),
          selected: searchModel.protocols.contains(Protocol.sse),
          showCheckmark: false,
          selectedColor: primaryColor.withValues(alpha: 0.12),
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 0),
          labelStyle: const TextStyle(fontSize: 12),
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: const VisualDensity(horizontal: -3, vertical: -3),
          onSelected: (sel) => setState(() {
            sel ? searchModel.protocols.add(Protocol.sse) : searchModel.protocols.remove(Protocol.sse);
          }),
        ),
        FilterChip(
          label: const Text('HTTP/1'),
          selected: searchModel.protocols.contains(Protocol.http1),
          showCheckmark: false,
          selectedColor: primaryColor.withValues(alpha: 0.12),
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 0),
          labelStyle: const TextStyle(fontSize: 12),
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: const VisualDensity(horizontal: -3, vertical: -3),
          onSelected: (sel) => setState(() {
            sel ? searchModel.protocols.add(Protocol.http1) : searchModel.protocols.remove(Protocol.http1);
          }),
        ),
        FilterChip(
          label: const Text('H2'),
          selected: searchModel.protocols.contains(Protocol.h2),
          showCheckmark: false,
          selectedColor: primaryColor.withValues(alpha: 0.12),
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 0),
          labelStyle: const TextStyle(fontSize: 12),
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: const VisualDensity(horizontal: -3, vertical: -3),
          onSelected: (sel) => setState(() {
            sel ? searchModel.protocols.add(Protocol.h2) : searchModel.protocols.remove(Protocol.h2);
          }),
        ),
      ],
    );
  }

  /// 状态码分组快捷筛选：一键按 2xx/3xx/4xx/5xx 过滤，再点一次取消。
  /// 与下方的状态码区间输入框双向一致（写的是同一组 statusCodeFrom/To）。
  Widget statusGroupWidget() {
    Color primaryColor = ColorScheme.of(context).primary;
    const groups = <String, List<int>>{
      '2xx': [200, 299],
      '3xx': [300, 399],
      '4xx': [400, 499],
      '5xx': [500, 599],
    };
    return Wrap(
      spacing: 5,
      runSpacing: 2,
      children: groups.entries.map((e) {
        final from = e.value[0];
        final to = e.value[1];
        final selected = searchModel.statusCodeFrom == from && searchModel.statusCodeTo == to;
        return FilterChip(
          label: Text(e.key),
          selected: selected,
          showCheckmark: false,
          selectedColor: primaryColor.withValues(alpha: 0.12),
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 0),
          labelStyle: const TextStyle(fontSize: 12),
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: const VisualDensity(horizontal: -3, vertical: -3),
          onSelected: (sel) => setState(() {
            if (sel) {
              searchModel.statusCodeFrom = from;
              searchModel.statusCodeTo = to;
            } else {
              searchModel.statusCodeFrom = null;
              searchModel.statusCodeTo = null;
            }
          }),
        );
      }).toList(),
    );
  }

  _AppFilterSelection get _appFilterSelection => _AppFilterSelection(
      source: searchModel.clientSource, host: searchModel.clientHost, appId: searchModel.applicationId);

  String _selectedAppFilterLabel() {
    final appId = searchModel.applicationId;
    String? appName;
    if (appId == SearchModel.unknownApplicationId) {
      appName = localizations.unknownApplication;
    } else if (appId != null) {
      for (final request in widget.requests) {
        if (request.processInfo?.id == appId) {
          appName = request.processInfo?.name;
          break;
        }
      }
      appName ??= appId;
    }

    final device = searchModel.clientHost ??
        switch (searchModel.clientSource) {
          ClientSource.local => localizations.local,
          ClientSource.remote => localizations.remoteDevice,
          ClientSource.all => null,
        };
    if (device == null) return appName ?? localizations.all;
    return appName == null ? device : '$device / $appName';
  }

  Widget appFilterWidget() {
    return Row(children: [
      Text('${localizations.app}:', style: const TextStyle(fontSize: 13)),
      const SizedBox(width: 8),
      Expanded(
        child: Align(
          alignment: Alignment.centerLeft,
          child: PopupMenuButton<_AppFilterSelection>(
            key: const ValueKey('application-filter'),
            tooltip: '',
            initialValue: _appFilterSelection,
            constraints: const BoxConstraints(minWidth: 200),
            onSelected: (selection) {
              setState(() {
                searchModel.clientSource = selection.source;
                searchModel.clientHost = selection.host;
                searchModel.applicationId = selection.appId;
              });
            },
            itemBuilder: _buildAppFilterItems,
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Flexible(
                  child: Text(_selectedAppFilterLabel(),
                      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis)),
              const Icon(Icons.arrow_drop_down, size: 20),
            ]),
          ),
        ),
      ),
    ]);
  }

  List<PopupMenuEntry<_AppFilterSelection>> _buildAppFilterItems(BuildContext context) {
    final localRequests =
        widget.requests.where((request) => SearchModel.isLocalClient(request.remoteHost)).toList();
    final remoteRequests =
        widget.requests.where((request) => SearchModel.isRemoteClient(request.remoteHost)).toList();

    return [
      _appFilterItem(localizations.all, const _AppFilterSelection(source: ClientSource.all)),
      const PopupMenuDivider(height: 6),
      _appFilterItem(localizations.local, const _AppFilterSelection(source: ClientSource.local), bold: true),
      ..._applicationItems(localRequests, ClientSource.local, null, 1),
      _appFilterItem(localizations.remoteDevice, const _AppFilterSelection(source: ClientSource.remote),
          bold: true),
      ..._remoteDeviceItems(remoteRequests),
    ];
  }

  List<PopupMenuEntry<_AppFilterSelection>> _remoteDeviceItems(List<HttpRequest> requests) {
    final hosts = requests.map((request) => request.remoteHost!).toSet().toList()..sort();
    return [
      for (final host in hosts) ...[
        _appFilterItem(host, _AppFilterSelection(source: ClientSource.remote, host: host), level: 1),
        ..._applicationItems(
            requests.where((request) => request.remoteHost == host), ClientSource.remote, host, 2),
      ],
    ];
  }

  List<PopupMenuEntry<_AppFilterSelection>> _applicationItems(
      Iterable<HttpRequest> requests, ClientSource source, String? host, int level) {
    final apps = <String, String>{};
    for (final request in requests) {
      final processInfo = request.processInfo;
      final id = processInfo?.id;
      if (id == null || id.isEmpty) {
        apps[SearchModel.unknownApplicationId] = localizations.unknownApplication;
      } else {
        apps.putIfAbsent(id, () => processInfo!.name);
      }
    }

    return [
      for (final app in apps.entries)
        _appFilterItem(app.value,
            _AppFilterSelection(source: source, host: host, appId: app.key), level: level),
    ];
  }

  PopupMenuItem<_AppFilterSelection> _appFilterItem(String label, _AppFilterSelection selection,
      {int level = 0, bool bold = false}) {
    final selected = _appFilterSelection == selection;
    final primaryColor = Theme.of(context).colorScheme.primary;
    return PopupMenuItem<_AppFilterSelection>(
      value: selection,
      height: 34,
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        SizedBox(
            width: 16,
            child: selected ? Icon(Icons.check, size: 15, color: primaryColor) : null),
        SizedBox(width: level * 14),
        Text(label,
            style: TextStyle(
                fontSize: 12.5,
                fontWeight: bold ? FontWeight.w600 : FontWeight.normal,
                color: selected ? primaryColor : null)),
      ]),
    );
  }

  Widget options(String title, Option option) {
    bool isCN = localizations.localeName == 'zh';
    return Container(
        constraints: BoxConstraints(maxWidth: isCN ? 100 : 132, minWidth: 100, maxHeight: 33),
        child: Row(children: [
          Text(title, style: const TextStyle(fontSize: 12)),
          Checkbox(
              visualDensity: VisualDensity.compact,
              value: searchModel.searchOptions.contains(option),
              onChanged: (val) {
                setState(() {
                  val == true ? searchModel.searchOptions.add(option) : searchModel.searchOptions.remove(option);
                });
              })
        ]));
  }

  Widget row(Widget child, Widget child2) {
    return Row(
        mainAxisAlignment: MainAxisAlignment.end,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [Expanded(flex: 4, child: child), Expanded(flex: 6, child: child2)]);
  }

  Widget textField({String? initialValue, ValueChanged<String>? onChanged, TextStyle? style}) {
    Color color = Theme.of(context).colorScheme.primary;

    return ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 32),
        child: TextFormField(
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          onTapOutside: (event) => FocusManager.instance.primaryFocus?.unfocus(),
          initialValue: initialValue,
          onChanged: onChanged,
          style: style,
          decoration: InputDecoration(
            contentPadding: const EdgeInsets.only(left: 10, right: 10, top: 2, bottom: 2),
            border: OutlineInputBorder(borderSide: BorderSide(width: 1, color: color.withValues(alpha: 0.3))),
          ),
        ));
  }
}

class _AppFilterSelection {
  final ClientSource source;
  final String? host;
  final String? appId;

  const _AppFilterSelection({this.source = ClientSource.all, this.host, this.appId});

  @override
  bool operator ==(Object other) =>
      other is _AppFilterSelection && source == other.source && host == other.host && appId == other.appId;

  @override
  int get hashCode => Object.hash(source, host, appId);
}

class DropdownMenu<T> extends StatefulWidget {
  final T? initialValue;
  final Iterable<DropdownMenuEntry<T>> items;
  final Function(T value) onSelected;

  const DropdownMenu({super.key, this.initialValue, required this.items, required this.onSelected});

  @override
  State<DropdownMenu<T>> createState() {
    return DropdownMenuState<T>();
  }
}

class DropdownMenuState<T> extends State<DropdownMenu<T>> {
  T? selectValue;

  @override
  void initState() {
    super.initState();
    selectValue = widget.initialValue;
  }

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<T>(
      tooltip: '',
      initialValue: selectValue,
      // 菜单宽度下限：保证较长选项（如 FORM-URL / 本地化类型名）在菜单里完整显示
      constraints: const BoxConstraints(minWidth: 200),
      child: Wrap(runAlignment: WrapAlignment.center, children: [
        // 单行省略 + 长按提示：避免长选中值在 Wrap 里换行后被外层固定高度裁切
        Tooltip(
            message: selectValue?.toString() ?? '',
            child: Text(selectValue?.toString() ?? '',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                softWrap: false,
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500))),
        const Icon(Icons.arrow_drop_down, size: 20)
      ]),
      onSelected: (T value) {
        setState(() {
          widget.onSelected.call(value);
          selectValue = value;
        });
      },
      itemBuilder: (BuildContext context) {
        return widget.items
            .map((entry) => PopupMenuItem<T>(
                height: 35,
                value: entry.value,
                child: Text(entry.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    softWrap: false,
                    style: const TextStyle(fontSize: 12))))
            .toList();
      },
    );
  }
}
