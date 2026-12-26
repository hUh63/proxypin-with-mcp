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
import 'dart:convert';
import 'dart:io';

import 'package:date_format/date_format.dart';
import 'package:proxypin/ui/component/ai_analysis.dart';
import 'package:proxypin/ui/component/multi_window_compat.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:proxypin/ui/component/context_menu.dart';
import 'package:proxypin/ui/component/context_menu_region.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/network/bin/server.dart';
import 'package:proxypin/network/components/manager/script_manager.dart';
import 'package:proxypin/network/channel/host_port.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/http/http_client.dart';
import 'package:proxypin/network/util/cache.dart';
import 'package:proxypin/storage/favorites.dart';
import 'package:proxypin/ui/component/multi_select_controller.dart';
import 'package:proxypin/ui/component/multi_window.dart';
import 'package:proxypin/ui/component/request_actions_dialog.dart';
import 'package:proxypin/ui/component/utils.dart';
import 'package:proxypin/ui/component/widgets.dart';
import 'package:proxypin/ui/configuration.dart';
import 'package:proxypin/ui/content/panel.dart';
import 'package:proxypin/ui/desktop/request/repeat.dart';
import 'package:proxypin/ui/desktop/setting/request_map.dart';
import 'package:proxypin/ui/desktop/setting/script.dart';
import 'package:proxypin/ui/desktop/widgets/highlight.dart';
import 'package:proxypin/utils/curl.dart';
import 'package:proxypin/utils/keyword_highlight.dart';
import 'package:proxypin/utils/lang.dart';
import 'package:proxypin/utils/python.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import '../../../utils/export_request.dart';
import '../common.dart';

/// 请求 URI
/// @author wanghongen
/// 2023/10/8
// ignore: must_be_immutable
class RequestWidget extends StatefulWidget {
  final int index;
  final HttpRequest request;
  final ValueWrap<HttpResponse> response = ValueWrap();
  final bool displayDomain;

  final ProxyServer proxyServer;
  final Function(RequestWidget)? remove;
  final Widget? trailing;
  final MultiSelectController multiSelectController;
  final RequestSelectionHandlers selectionHandlers;
  final Function(VoidCallback refresh)? onMount;
  final VoidCallback? onUnmount;

  VoidCallback? _refresh;

  RequestWidget(this.request,
      {super.key,
      required this.proxyServer,
      this.remove,
      this.displayDomain = true,
      this.trailing,
      required this.selectionHandlers,
      required this.index,
      required this.multiSelectController,
      this.onMount,
      this.onUnmount});

  @override
  State<RequestWidget> createState() => _RequestWidgetState();

  void setResponse(HttpResponse response) {
    this.response.set(response);
    _refresh?.call();
  }

  void changeState() {
    _refresh?.call();
  }

  static void removeAutoReadByIds(Iterable<String> requestIds) {
    _RequestWidgetState.removeAutoReadByIds(requestIds);
  }

  /// 清理行的全部共享状态（已读 + 手动高亮），请求从容器删除/清空时调用
  static void removeRowStatesByIds(Iterable<String> requestIds) {
    _RequestWidgetState.removeAutoReadByIds(requestIds);
    _RequestWidgetState.removeManualHighlightByIds(requestIds);
  }

  /// 清除当前选中的请求（列表切 Tab / 清空 / 销毁时调）。
  ///
  /// 选中态是静态的，不清就会残留到下一次列表重建，表现为「一进来就有一行是选中的」。
  static void clearSelection() {
    _RequestWidgetState.selectedRequestId.value = null;
  }
}

class _RequestWidgetState extends State<RequestWidget> {
  //当前选中的请求ID。使用ID而非State保存，避免列表项在新增请求或回收重建后选中状态丢失
  static final ValueNotifier<String?> selectedRequestId = ValueNotifier<String?>(null);

  /// 上游 #915: 以 requestId 记录单击选中行。
  /// 选中状态此前存在 State 实例字段里，列表头部插入新请求会触发
  /// ListView 元素回收/重建，State 销毁后选中高亮即丢失。

  static LruCacheSet<String> autoReadRequests = LruCacheSet<String>(5000);

  static bool markAutoRead(String requestId) {
    return autoReadRequests.add(requestId);
  }

  static void removeAutoReadByIds(Iterable<String> requestIds) {
    autoReadRequests.removeAll(requestIds);
  }

  static void removeManualHighlightByIds(Iterable<String> requestIds) {
    for (final id in requestIds) {
      manualHighlights.remove(id);
    }
  }

  /// 关键字（URL 规则）命中的高亮色：由请求内容决定，实例内缓存即可。
  Color? _keywordHighlight;

  /// 右键手动标记的高亮色，按 requestId 共享存储。
  ///
  /// 以前存在 State 实例字段上：行被回收、域名收起/展开、滚出屏幕重建后
  /// 高亮就丢了（用户标了颜色再滚动一下全没了）。上游 v1.4.0 的修法。
  static final LruCache<String, Color> manualHighlights = LruCache<String, Color>(1000);

  Color? get highlightColor => manualHighlights.get(widget.request.requestId);

  set highlightColor(Color? color) {
    final id = widget.request.requestId;
    if (color == null) {
      manualHighlights.remove(id);
    } else {
      manualHighlights.set(id, color);
    }
  }

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  bool get selectionMode => widget.multiSelectController.isSelectionMode;

  int get selectionCount => widget.multiSelectController.selectedCount;

  bool _selected = false;

  @override
  void initState() {
    super.initState();
    //列表项可能在新增请求或回收后重建，选中状态需从共享ID恢复
    _selected = selectedRequestId.value == widget.request.requestId;
    selectedRequestId.addListener(_onSelectionChanged);
    widget._refresh = () => setState(() {});
    widget.onMount?.call(widget.changeState);
  }

  @override
  void dispose() {
    widget.onUnmount?.call();
    selectedRequestId.removeListener(_onSelectionChanged);
    widget._refresh = null;
    super.dispose();
  }

  ///仅在自身选中状态变化时刷新，避免选中切换时全量重建列表
  void _onSelectionChanged() {
    if (!mounted) {
      return;
    }
    final isSelected = selectedRequestId.value == widget.request.requestId;
    if (isSelected == _selected) {
      return;
    }
    setState(() {
      _selected = isSelected;
    });
  }

  @override
  Widget build(BuildContext context) {
    var theme = Theme.of(context);
    var request = widget.request;
    var response = widget.response.get() ?? request.response;
    var operationName = request.graphqlOperationName;
    String path = widget.displayDomain ? request.domainPath : request.path;

    var time = formatTimeOfDay(request.requestTime);
    String contentType = response?.contentType.name.toUpperCase() ?? '';
    var packagesSize = getPackagesSize(request, response);

    var requestColor = color(path);
    bool selectedInSelectionMode = widget.multiSelectController.contains(request.requestId);
    bool selected = _selected || selectedInSelectionMode;

    // 内容沿用旧版（类型图标 + 「METHOD path」标题 + 「#编号 时间 - [状态] 类型 大小 耗时」副行 + 右侧 app 图标）。
    // Material+InkWell：hover/水波纹由组件自身处理，不触发整行 setState 重建
    //（之前 MouseRegion+setState 会让图片缩略图每次 hover 都重新解码，闪烁且费性能）。
    return ContextMenuRegion(
        // 长按留给「进多选」：组件只接管桌面右键（移动端长按仍由下面 InkWell 处理）。
        enableLongPress: false,
        menuBuilder: _showRowMenu,
        child: Material(
        color: selected ? primarySoftBg(theme) : Colors.transparent,
        child: InkWell(
            onTap: onClick,
            // 桌面端也保留长按进多选（触屏/触控板长按），与移动端一致
            onLongPress: () {
              if (!widget.multiSelectController.isSelectionMode) {
                widget.multiSelectController.enterSelectionMode(widget.request.requestId);
              }
            },
            hoverColor: rowHoverColor(theme),
            child: Container(
                padding: EdgeInsets.only(
                    left: selectedInSelectionMode ? 6 : (widget.displayDomain ? 12 : 26), right: 10, top: 7, bottom: 7),
                child: Row(children: [
                  if (selectedInSelectionMode) ...[
                    Icon(Icons.check_box_outlined, size: 18, color: theme.colorScheme.primary),
                    const SizedBox(width: 4),
                  ],
                  getIcon(response, color: requestColor),
                  const SizedBox(width: 10),
                  Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text.rich(
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        TextSpan(children: [
                          TextSpan(text: '${request.methodLabel} '),
                          TextSpan(text: path.fixAutoLines()),
                          if (operationName != null) graphqlOperationSpan(request, fixAutoLines: true)!,
                        ]),
                        style: TextStyle(fontSize: 13, height: 1.25, color: requestColor)),
                    const SizedBox(height: 3),
                    Text.rich(
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        TextSpan(children: [
                          TextSpan(text: '#${widget.index} ', style: const TextStyle(fontSize: 11, color: Colors.teal)),
                          TextSpan(text: '$time - ', style: TextStyle(fontSize: 11, color: text3Color(theme))),
                          TextSpan(
                              text: '[${response?.status.code ?? ''}]',
                              style: TextStyle(fontSize: 11, color: text3Color(theme))),
                          TextSpan(
                              text: '  $contentType $packagesSize ${response?.costTime() ?? ''}',
                              style: TextStyle(fontSize: 11, color: text3Color(theme))),
                        ])),
                  ])),
                  if (widget.trailing != null) ...[const SizedBox(width: 8), widget.trailing!],
                ])))));
  }

  Color? color(String url) {
    // 手动标记优先；关键字高亮单独缓存，避免「清除高亮」把关键字色一起写进
    // 手动标记表（也会让重算逻辑依赖实例状态）。
    final manual = highlightColor;
    if (manual != null) {
      return manual;
    }

    final keyword = _keywordHighlight ??= KeywordHighlights.getHighlightColor(url);
    if (keyword != null) {
      return keyword;
    }

    return autoReadRequests.contains(widget.request.requestId) ? Colors.grey : null;
  }

  /// 在给定位置弹出行菜单（右键走 [ContextMenuRegion]，旧调用点走 [contextualMenu]）。
  void _showRowMenu(Offset globalPosition) {
    var menu = selectionMode && selectionCount > 1 ? _batchMenu() : _requestMenu();
    showCustomContextMenu(context, globalPosition, menu);
  }

  void contextualMenu(TapDownDetails details) => _showRowMenu(details.globalPosition);

  List<ContextMenuItem> _batchMenu() {
    return [
      _menuAction(localizations.repeat, _RequestMenuAction.batchRepeat),
      _menuAction(localizations.export, _RequestMenuAction.batchExport),
      ContextMenuItem.separator(),
      _menuAction(localizations.delete, _RequestMenuAction.batchDelete),
      ContextMenuItem.separator(),
      _menuAction(localizations.cancel, _RequestMenuAction.batchCancel),
    ];
  }

  List<ContextMenuItem> _requestMenu() {
    return [
      _menuAction(localizations.copyCurl, _RequestMenuAction.copyCurl),
      ContextMenuItem.submenu(label: localizations.copy, submenu: _copySubmenu()),
      ContextMenuItem.separator(),
      _menuAction(localizations.openNewWindow, _RequestMenuAction.openNewWindow),
      ContextMenuItem.separator(),
      ContextMenuItem.submenu(label: localizations.export, submenu: _exportSubmenu()),
      ContextMenuItem.separator(),
      _menuAction(localizations.repeat, _RequestMenuAction.repeat),
      _menuAction(localizations.customRepeat, _RequestMenuAction.customRepeat),
      _menuAction(localizations.editRequest, _RequestMenuAction.editRequest),
      ContextMenuItem.separator(),
      _menuAction(localizations.requestRewrite, _RequestMenuAction.requestRewrite),
      _menuAction(localizations.requestMap, _RequestMenuAction.requestMap),
      _menuAction(localizations.requestAction, _RequestMenuAction.requestAction),
      _menuAction(localizations.script, _RequestMenuAction.script),
      _menuAction(localizations.aiTitle, _RequestMenuAction.aiAnalysis),
      ContextMenuItem.separator(),
      _menuAction(localizations.favorite, _RequestMenuAction.favorite),
      ContextMenuItem.submenu(label: localizations.highlight, submenu: highlightMenu()),
      ContextMenuItem.separator(),
      _menuAction(localizations.select, _RequestMenuAction.select),
      ContextMenuItem.separator(),
      _menuAction(localizations.delete, _RequestMenuAction.delete),
    ];
  }

  List<ContextMenuItem> _copySubmenu() {
    return [
      _copyMenuAction(localizations.copyUrl, _RequestCopyMenuAction.copyUrl),
      _copyMenuAction(localizations.copyRawRequest, _RequestCopyMenuAction.rawRequest),
      _copyMenuAction(localizations.copyRawResponse, _RequestCopyMenuAction.rawResponse),
      _copyMenuAction(localizations.copyRequestResponse, _RequestCopyMenuAction.requestResponse),
      _copyMenuAction(localizations.copyAsPythonRequests, _RequestCopyMenuAction.pythonRequests),
      _copyMenuAction(localizations.copyAsFetch, _RequestCopyMenuAction.fetch),
    ];
  }

  List<ContextMenuItem> _exportSubmenu() {
    return [
      _exportMenuAction(localizations.request, _RequestExportMenuAction.request),
      _exportMenuAction(localizations.requestBody, _RequestExportMenuAction.requestBody),
      ContextMenuItem.separator(),
      _exportMenuAction(localizations.response, _RequestExportMenuAction.response),
      _exportMenuAction(localizations.responseBody, _RequestExportMenuAction.responseBody),
      ContextMenuItem.separator(),
      _exportMenuAction('HAR', _RequestExportMenuAction.har),
    ];
  }

  ContextMenuItem _menuAction(String label, _RequestMenuAction action) {
    return ContextMenuItem.normal(label: label, onClick: () => _onMenuAction(action));
  }

  ContextMenuItem _copyMenuAction(String label, _RequestCopyMenuAction action) {
    return ContextMenuItem.normal(label: label, onClick: () => _onCopyMenuAction(action));
  }

  ContextMenuItem _exportMenuAction(String label, _RequestExportMenuAction action) {
    return ContextMenuItem.normal(label: label, onClick: () => _onExportMenuAction(action));
  }

  Future<void> _onMenuAction(_RequestMenuAction action) async {
    switch (action) {
      case _RequestMenuAction.copyCurl:
        await _copyText(curlRequest(widget.request));
        break;
      case _RequestMenuAction.openNewWindow:
        openDetailInNewWindow();
        break;
      case _RequestMenuAction.repeat:
        onRepeat(widget.request);
        break;
      case _RequestMenuAction.customRepeat:
        await showCustomRepeat(widget.request);
        break;
      case _RequestMenuAction.editRequest:
        WidgetsBinding.instance.addPostFrameCallback((_) {
          requestEdit();
        });
        break;
      case _RequestMenuAction.requestRewrite:
        showRequestRewriteDialog(context, widget.request);
        break;
      case _RequestMenuAction.requestMap:
        showDialog(
            context: context,
            builder: (context) =>
                RequestMapEdit(url: widget.request.domainPath, title: widget.request.hostAndPort?.host));
        break;
      case _RequestMenuAction.requestAction:
        showRequestActionPicker(context, widget.request);
        break;
      case _RequestMenuAction.script:
        await _openScriptDialog();
        break;
      case _RequestMenuAction.aiAnalysis:
        if (!mounted) break;
        Navigator.of(context).push(MaterialPageRoute(
            builder: (context) => AiChatPage(initialRequest: widget.request)));
        break;
      case _RequestMenuAction.favorite:
        FavoriteStorage.addFavorite(widget.request);
        FlutterToastr.show(localizations.operationSuccess, context, rootNavigator: true);
        break;
      case _RequestMenuAction.select:
        widget.multiSelectController.selectOnly(widget.request.requestId);
        break;
      case _RequestMenuAction.delete:
        showConfirmDialog(context,
            title: localizations.delete,
            content: localizations.confirmContent,
            onConfirm: () => widget.remove?.call(widget));
        break;
      case _RequestMenuAction.batchRepeat:
        widget.selectionHandlers.onRepeatSelected?.call();
        break;
      case _RequestMenuAction.batchExport:
        widget.selectionHandlers.onExportSelected?.call();
        break;
      case _RequestMenuAction.batchDelete:
        widget.selectionHandlers.onDeleteSelected?.call();
        break;
      case _RequestMenuAction.batchCancel:
        widget.multiSelectController.clear();
        break;
    }
  }

  Future<void> _onCopyMenuAction(_RequestCopyMenuAction action) async {
    switch (action) {
      case _RequestCopyMenuAction.copyUrl:
        await _copyText(widget.request.requestUrl);
        break;
      case _RequestCopyMenuAction.rawRequest:
        await _copyText(copyRawRequest(widget.request));
        break;
      case _RequestCopyMenuAction.rawResponse:
        final resp = widget.response.get() ?? widget.request.response;
        if (resp == null) {
          if (mounted) FlutterToastr.show(localizations.fail, rootNavigator: true, context);
        } else {
          await _copyText(await copyRawResponse(resp));
        }
        break;
      case _RequestCopyMenuAction.requestResponse:
        await _copyText(copyRequest(widget.request, widget.response.get()));
        break;
      case _RequestCopyMenuAction.pythonRequests:
        await _copyText(copyAsPythonRequests(widget.request));
        break;
      case _RequestCopyMenuAction.fetch:
        await _copyText(copyAsFetch(widget.request));
        break;
    }
  }

  void _onExportMenuAction(_RequestExportMenuAction action) {
    switch (action) {
      case _RequestExportMenuAction.request:
        exportRequest(widget.request);
        break;
      case _RequestExportMenuAction.requestBody:
        exportRequestBody(widget.request);
        break;
      case _RequestExportMenuAction.response:
        exportResponse(widget.response.get() ?? widget.request.response);
        break;
      case _RequestExportMenuAction.responseBody:
        exportResponseBody(widget.response.get() ?? widget.request.response);
        break;
      case _RequestExportMenuAction.har:
        exportHar(widget.request);
        break;
    }
  }

  Future<void> _openScriptDialog() async {
    var scriptManager = await ScriptManager.instance;
    var url = widget.request.domainPath;
    var scriptItem = scriptManager.list.firstWhereOrNull((it) => it.urls.contains(url));
    String? script = scriptItem == null ? null : await scriptManager.getScript(scriptItem);
    if (!mounted) {
      return;
    }
    showDialog(
        context: context,
        builder: (context) =>
            ScriptEdit(scriptItem: scriptItem, script: script, url: url, title: widget.request.hostAndPort?.host));
  }

  Future<void> _copyText(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) {
      FlutterToastr.show(localizations.copied, rootNavigator: true, context);
    }
  }

  ///高亮
  List<ContextMenuItem> highlightMenu() {
    return [
      ContextMenuItem.normal(
          label: localizations.red,
          onClick: () {
            setState(() {
              highlightColor = Colors.red;
            });
          }),
      ContextMenuItem.normal(
          label: localizations.yellow,
          onClick: () {
            setState(() {
              highlightColor = Colors.yellow.shade600;
            });
          }),
      ContextMenuItem.normal(
          label: localizations.blue,
          onClick: () {
            setState(() {
              highlightColor = Colors.blue;
            });
          }),
      ContextMenuItem.normal(
          label: localizations.green,
          onClick: () {
            setState(() {
              highlightColor = Colors.green;
            });
          }),
      ContextMenuItem.normal(
          label: localizations.gray,
          onClick: () {
            setState(() {
              highlightColor = Colors.grey;
            });
          }),
      ContextMenuItem.separator(),
      ContextMenuItem.checkbox(
          label: localizations.autoRead,
          checked: AppConfiguration.current?.autoReadEnabled ?? false,
          onClick: () {
            setState(() {
              AppConfiguration.current?.autoReadEnabled = !AppConfiguration.current!.autoReadEnabled;
            });
          }),
      ContextMenuItem.separator(),
      ContextMenuItem.normal(
          label: localizations.reset,
          onClick: () {
            setState(() {
              highlightColor = null;
              autoReadRequests.clear();
            });
          }),
      ContextMenuItem.normal(
          label: localizations.keyword,
          onClick: () {
            showDialog(context: context, builder: (BuildContext context) => const DesktopKeywordHighlight());
          }),
    ];
  }

  //显示高级重发
  Future<void> showCustomRepeat(HttpRequest request) async {
    var prefs = await SharedPreferences.getInstance();
    if (!mounted) return;

    showDialog(
        context: context,
        builder: (BuildContext context) {
          return CustomRepeatDialog(
              onRepeat: () => onRepeat(request),
              prefs: prefs,
              taskTitle: '${request.methodLabel} ${request.domainPath}',
              pendingItems: ['${request.methodLabel} ${request.domainPath}']);
        });
  }

  // 返回重放响应：自定义重放的「收到指定状态码自动停止」靠它拿状态码（upstream #1071）。
  Future<HttpResponse> onRepeat(HttpRequest httpRequest) {
    var request = httpRequest.copy(uri: httpRequest.requestUrl);
    var proxyInfo = widget.proxyServer.isRunning ? ProxyInfo.of("127.0.0.1", widget.proxyServer.port) : null;
    final future = HttpClients.proxyRequest(request, proxyInfo: proxyInfo);
    FlutterToastr.show(localizations.reSendRequest, context, rootNavigator: true);
    return future;
  }

  PopupMenuItem popupItem(String text, {VoidCallback? onTap}) {
    return CustomPopupMenuItem(height: 32, onTap: onTap, child: Text(text, style: const TextStyle(fontSize: 13)));
  }

  ///请求编辑
  Future<void> requestEdit() async {
    var size = MediaQuery.of(context).size;
    var ratio = 1.0;
    if (Platform.isWindows) {
      ratio = WindowManager.instance.getDevicePixelRatio();
    }

    final window = await DesktopMultiWindow.createWindow(jsonEncode(
      {'name': 'RequestEditor', 'request': widget.request, 'proxyPort': widget.proxyServer.port},
    ));

    window.setTitle(localizations.requestEdit);
    window
      ..setSize(Size(960 * ratio, size.height * ratio))
      ..center()
      ..show();
  }

  // 新窗口打开详情
  void openDetailInNewWindow() async {
    MultiWindow.openWindow(
      localizations.captureDetail,
      'RequestDetailPage',
      args: {
        'request': widget.request,
        'response': widget.request.response ?? widget.response.get(),
      },
      size: Size(850, 900),
    );
  }

  //点击事件
  void onClick() {
    final keyboard = HardwareKeyboard.instance;
    final useToggleSelection = keyboard.isMetaPressed || keyboard.isControlPressed;
    final useRangeSelection = keyboard.isShiftPressed;

    if (useRangeSelection) {
      widget.selectionHandlers.onRangeSelection?.call(widget.request);
      return;
    }

    if (selectionMode || useToggleSelection) {
      setState(() {
        widget.multiSelectController.toggle(widget.request.requestId);
      });
      return;
    }

    //切换选中的节点（按请求ID记录，列表项重建后仍能保持选中）
    selectedRequestId.value = widget.request.requestId;

    if (AppConfiguration.current?.autoReadEnabled == true) {
      markAutoRead(widget.request.requestId);
    }

    NetworkTabController.current?.change(widget.request, widget.response.get() ?? widget.request.response);
  }
}

class RequestSelectionHandlers {
  final Function(HttpRequest request)? onRangeSelection;
  final VoidCallback? onDeleteSelected;
  final VoidCallback? onRepeatSelected;
  final VoidCallback? onExportSelected;

  const RequestSelectionHandlers({
    this.onRangeSelection,
    this.onDeleteSelected,
    this.onRepeatSelected,
    this.onExportSelected,
  });
}

enum _RequestMenuAction {
  copyCurl,
  openNewWindow,
  repeat,
  customRepeat,
  editRequest,
  requestRewrite,
  requestMap,
  requestAction,
  script,
  aiAnalysis,
  favorite,
  select,
  delete,
  batchRepeat,
  batchExport,
  batchDelete,
  batchCancel,
}

enum _RequestCopyMenuAction { copyUrl, rawRequest, rawResponse, requestResponse, pythonRequests, fetch }

enum _RequestExportMenuAction { request, requestBody, response, responseBody, har }
