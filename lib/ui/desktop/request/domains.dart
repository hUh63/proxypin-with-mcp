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

import 'dart:collection';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:proxypin/ui/component/context_menu.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/network/bin/configuration.dart';
import 'package:proxypin/network/bin/server.dart';
import 'package:proxypin/network/channel/channel.dart';
import 'package:proxypin/network/channel/channel_context.dart';
import 'package:proxypin/network/channel/host_port.dart';
import 'package:proxypin/network/components/host_filter.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/http/http_client.dart';
import 'package:proxypin/ui/component/multi_select_controller.dart';
import 'package:proxypin/ui/component/transition.dart';
import 'package:proxypin/ui/component/utils.dart';
import 'package:proxypin/ui/content/panel.dart';
import 'package:proxypin/ui/desktop/request/request.dart';
import 'package:proxypin/utils/har.dart';
import 'package:proxypin/utils/keyword_highlight.dart';
import 'package:proxypin/utils/lang.dart';
import 'package:proxypin/utils/listenable_list.dart';
import 'package:proxypin/utils/platform.dart';

import '../../component/model/search_model.dart';

/// 左侧域名
/// @author wanghongen
/// 2023/10/8
class DomainList extends StatefulWidget {
  final ProxyServer proxyServer;
  final NetworkTabController panel;

  final ListenableList<HttpRequest> list;
  final bool shrinkWrap;
  final Function(List<HttpRequest>)? onRemove;
  final MultiSelectController selectionController;
  final RequestSelectionHandlers selectionHandlers;

  const DomainList(
      {super.key,
      required this.proxyServer,
      required this.list,
      this.shrinkWrap = true,
      required this.panel,
      this.onRemove,
      required this.selectionController,
      required this.selectionHandlers});

  @override
  State<StatefulWidget> createState() {
    return DomainWidgetState();
  }
}

class DomainWidgetState extends State<DomainList> with AutomaticKeepAliveClientMixin {
  //域名和对应请求列表的映射
  final LinkedHashMap<String, DomainRequests> containerMap = LinkedHashMap<String, DomainRequests>();

  //搜索视图
  LinkedHashMap<String, DomainRequests> searchView = LinkedHashMap<String, DomainRequests>();

  //搜索的内容
  SearchModel? searchModel;
  bool changing = false; //是否存在刷新任务
  //关键词高亮监听
  late VoidCallback highlightListener;
  late MultiSelectListener<String> selectionListener;

  bool sortDesc = true;

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  MultiSelectController get selectionController => widget.selectionController;

  void changeState() {
    if (!changing) {
      changing = true;
      Future.delayed(const Duration(milliseconds: 500), () {
        // 500ms 内可能已经离开这一页：没有这个守卫就是 setState after dispose
        if (!mounted) return;
        setState(() {
          changing = false;
        });
      });
    }
  }

  @override
  void initState() {
    super.initState();
    var container = widget.list;
    var position = 0;
    for (var request in container.source) {
      DomainRequests domainRequests = getDomainRequests(request);
      domainRequests.addRequest(request.requestId, request, sortDesc, index: position++);
    }
    highlightListener = () {
      //回调时机在高亮设置页面dispose之后。所以需要在下一帧刷新，否则会报错
      WidgetsBinding.instance.addPostFrameCallback((timeStamp) {
        highlightHandler();
      });
    };
    KeywordHighlights.addListener(highlightListener);

    selectionListener = MultiSelectListener((items) {
      if (!mounted) {
        return;
      }
      _refreshRequestSelection(items);
    });
    selectionController.selectedIds.addListener(selectionListener);
  }

  @override
  void dispose() {
    selectionController.selectedIds.removeListener(selectionListener);
    KeywordHighlights.removeListener(highlightListener);
    super.dispose();
  }

  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    var list = containerMap.values;

    //根究搜素文本过滤
    if (searchModel?.isNotEmpty == true) {
      searchView = searchFilter(searchModel!);
      list = searchView.values;
    } else {
      searchView.clear();
    }

    // 先落成一个 List 再交给 builder：`containerMap.values` / `searchView.values`
    // 的 `elementAt(i)` 是 O(n)，而 builder 每个可见 item 都会取一次 —— 域名下
    // 几千条请求时滚动是 O(n × 可见数)。一次性 toList 后按下标取是 O(1)。
    final items = list.toList(growable: false);
    return widget.shrinkWrap
        ? SingleChildScrollView(child: Column(children: items))
        : ListView.builder(itemCount: items.length, itemBuilder: (_, index) => items[index]);
  }

  ///搜索
  void search(SearchModel? val) {
    setState(() {
      searchModel = val;
    });
    // 上游 #915：收敛选中集合的动作放在这里，不能放在 build 里——
    // build 会被任意次触发（新请求进来、列表刷新），每次都按当前视图 prune，
    // 会把用户在其它视图里选好的项一并清掉，表现为"选取状态莫名消失"。
    if (val != null && val.isNotEmpty) {
      final visible = searchFilter(val)
          .values
          .expand((e) => e.body)
          .map((e) => e.request.requestId)
          .toSet();
      selectionController.prune(visible);
    }
  }

  ///搜索过滤
  LinkedHashMap<String, DomainRequests> searchFilter(SearchModel searchModel) {
    LinkedHashMap<String, DomainRequests> result = LinkedHashMap<String, DomainRequests>();

    containerMap.forEach((key, domainRequests) {
      var body = domainRequests.search(searchModel);
      if (body.isNotEmpty) {
        result[key] = domainRequests.copy(body: body);
      }
    });

    return result;
  }

  ///高亮处理
  void highlightHandler() {
    //获取所有请求Widget
    List<RequestWidget> requests = containerMap.values.map((e) => e.body).expand((element) => element).toList();
    for (RequestWidget request in requests) {
      request.changeState();
    }
  }

  ///添加请求
  ///
  /// [index] 该请求在整份抓包列表里的位置（由列表侧传入），用于 `#N` 序号。
  void add(Channel channel, HttpRequest request, {int? index}) {
    String? host = request.remoteDomain();
    if (host == null) {
      return;
    }

    //按照域名分类
    DomainRequests domainRequests = getDomainRequests(request);
    var isNew = domainRequests.body.isEmpty;

    domainRequests.addRequest(request.requestId, request, sortDesc, index: index);
    //搜索视图
    if (searchModel?.isNotEmpty == true && searchModel?.filter(request, null) == true) {
      // 该域名此前没有命中项时 searchView 里没有条目，以前直接 `?.` 跳过 ——
      // 搜索态下新到达的请求（尤其按状态码/大小之类只有响应到达才成立的
      // 条件）就永远不显示。这里补建一个空 body 的条目。
      if (!searchView.containsKey(host)) {
        searchView[host] = domainRequests.copy(body: const <RequestWidget>[]);
        setState(() {});
      }
      searchView[host]?.addRequest(request.requestId, request, sortDesc, index: index);
    }

    if (isNew) {
      setState(() {
        containerMap[host] = domainRequests;
      });
    }
  }

  DomainRequests getDomainRequests(HttpRequest request) {
    // 不能强解包：hostAndPort 为空的请求（异常链路、MQTT/WS 容器、h2 早到的
    // 响应）真实存在，clean() 会遍历全量请求调用这里，一条这样的记录就抛异常，
    // 让整个分组表重建中断（只重建了一半，列表看起来"缺了一截"）。
    var host = request.remoteDomain() ?? 'unknown';
    DomainRequests? domainRequests = containerMap[host];
    if (domainRequests == null) {
      domainRequests = DomainRequests(
        host,
        proxyServer: widget.proxyServer,
        trailing: appIcon(request),
        onDelete: deleteHost,
        onExportHar: exportDomainHar,
        onRequestRemove: (req) {
          widget.onRemove?.call([req]);
          changeState();
        },
        selectionController: selectionController,
        selectionHandlers: widget.selectionHandlers,
      );
      containerMap[host] = domainRequests;
    }

    return domainRequests;
  }

  Widget? appIcon(HttpRequest request) {
    var processInfo = request.processInfo;
    if (processInfo == null) {
      return null;
    }

    return futureWidget(
        processInfo.getIcon(),
        (data) =>
            data.isEmpty ? const SizedBox() : Image.memory(data, width: 23, height: Platform.isWindows ? 16 : null));
  }

  ///移除域名
  void deleteHost(String host) {
    DomainRequests? domainRequests = containerMap.remove(host);
    if (domainRequests == null) {
      return;
    }
    setState(() {});

    widget.onRemove?.call(domainRequests.body.map((e) => e.request).toList());
  }

  ///添加响应
  void addResponse(ChannelContext channelContext, HttpResponse response) {
    // channelContext.host 在异常链路（连接未建立就失败）上可能为 null，
    // 这里以前是强解包，会直接抛空指针把整个响应处理打断。
    String? domain = response.request?.hostAndPort?.domain ?? channelContext.host?.domain;
    if (domain == null) {
      return;
    }
    DomainRequests? domainRequests = containerMap[domain];
    var pathRow = domainRequests?.getRequest(response);
    pathRow?.setResponse(response);
    if (pathRow == null) {
      return;
    }

    //搜索视图
    if (searchModel?.isNotEmpty == true && searchModel?.filter(pathRow.request, response) == true) {
      // 同 add：域名此前没命中过时条目不存在，响应到达后才成立的条件
      // （状态码/大小/耗时）必须能把请求补进搜索结果里。
      var requests = searchView[domain];
      if (requests == null) {
        requests = domainRequests!.copy(body: const <RequestWidget>[]);
        searchView[domain] = requests;
        setState(() {});
      }
      if (requests.getRequest(response) == null) {
        requests.addRequest(response.requestId, pathRow.request, sortDesc);
      }
      requests.getRequest(response)?.setResponse(response);
    }
  }

  void remove(List<HttpRequest> list) {
    for (var request in list) {
      String? host = request.remoteDomain();
      containerMap[host]?._removeRequest(request);
    }
  }

  ///清理
  void clean() {
    setState(() {
      containerMap.clear();
      searchView.clear();

      var container = widget.list;
      for (var request in container.source) {
        DomainRequests domainRequests = getDomainRequests(request);
        domainRequests.addRequest(request.requestId, request, sortDesc);
      }
    });
  }

  List<HttpRequest> currentView() {
    var container = containerMap.values;
    if (searchModel?.isNotEmpty == true) {
      container = searchView.values;
    }
    return container.expand((list) => list.body.map((it) => it.request)).toList();
  }

  Future<void> exportDomainHar(String domain) async {
    var requests = containerMap[domain]?.body.map((it) => it.request).toList() ?? [];
    if (requests.isEmpty) {
      if (mounted) FlutterToastr.show(localizations.emptyData, context);
      return;
    }

    var fileName = _domainHarFileName(domain);
    try {
      var path = await Platforms.saveFileAdaptive(fileName: fileName);
      if (path == null) {
        return;
      }
      var file = await File(path).create(recursive: true);
      await Har.writeFile(requests, file, title: fileName);
      if (mounted) FlutterToastr.show(localizations.exportSuccess, context);
    } catch (e) {
      if (mounted) FlutterToastr.show('${localizations.exportFailed} $e', context);
    }
  }

  String _domainHarFileName(String domain) {
    var uri = Uri.tryParse(domain);
    var host = (uri?.host.isNotEmpty == true) ? uri!.host : domain;
    var suffix = uri?.hasPort == true ? '_${uri!.port}' : '';
    var safeDomain = '$host$suffix'.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    if (safeDomain.isEmpty) {
      safeDomain = 'domain';
    }
    return 'ProxyPin_${safeDomain}_${DateTime.now().dateFormat()}.har';
  }

  ///排序
  void sort(bool desc) {
    sortDesc = desc;
    containerMap.forEach((key, request) {
      var reversed = request.body.toList().reversed;
      request.body.clear();
      request.body.addAll(reversed);
      request.changeState();
    });
  }

  List<HttpRequest> selectedRequests() {
    final selectedIds = selectionController.selectedIds;
    if (selectedIds.isEmpty) {
      return [];
    }
    return currentView().where((request) => selectedIds.contains(request.requestId)).toList();
  }

  void selectRange(HttpRequest request) {
    final currentIds = currentView().map((item) => item.requestId).toList();
    if (currentIds.isEmpty) {
      return;
    }

    selectionController.selectRange(currentIds, request.requestId);
  }

  void _refreshRequestSelection(List<String> selectedIds) {
    var container = containerMap.values;
    if (searchModel?.isNotEmpty == true) {
      container = searchView.values;
    }
    for (var domain in container) {
      for (var requestWidget in domain.body) {
        if (selectedIds.contains(requestWidget.request.requestId)) {
          requestWidget.changeState();
        }
      }
    }
  }
}

/// 域名分组头部的共享状态（展开/折叠 + 右侧 trailing）。
///
/// 搜索态下渲染的是 [DomainRequests.copy] 生成的副本，主对象并不在 widget 树上。
/// 早先靠「副本复用同一个 GlobalKey」让 `selected` / `changeState()` 作用到挂树实例上，
/// 一旦两份同时挂载就是 duplicate GlobalKey 崩溃，且切换视图时 State 生命周期很难捉摸。
/// 现在改成共享这个纯数据对象：主对象与副本读写同一份展开状态，
/// 需要重建时通过 [onChange]（= 当前挂树实例的 changeState）回调。
class DomainHeaderState {
  bool selected;
  Widget? trailing;
  VoidCallback? onChange;

  DomainHeaderState({this.selected = false, this.trailing});
}

///标题和内容布局 标题是域名 内容是域名下请求
class DomainRequests extends StatefulWidget {
  //请求ID和请求的映射
  final Map<String, RequestWidget> requestMap = HashMap<String, RequestWidget>();

  final String domain;
  final ProxyServer proxyServer;
  final Widget? trailing;

  //请求列表
  final Queue<RequestWidget> body = Queue();

  //头部共享状态（展开/折叠 + trailing），搜索视图副本与主对象共用同一份
  final DomainHeaderState headerState;

  //移除回调
  final Function(String host)? onDelete;
  final Function(String host)? onExportHar;
  final Function(HttpRequest request)? onRequestRemove;
  final RequestSelectionHandlers selectionHandlers;
  final MultiSelectController selectionController;

  DomainRequests(this.domain,
      {super.key,
      bool selected = false,
      DomainHeaderState? headerState,
      this.onDelete,
      this.onExportHar,
      required this.proxyServer,
      this.onRequestRemove,
      required this.selectionHandlers,
      this.trailing,
      required this.selectionController})
      : headerState = headerState ?? DomainHeaderState(selected: selected, trailing: trailing);

  ///添加请求
  ///
  /// [index] 是「该请求在整份抓包列表里的位置」（创建时固定），用于列表里的 `#N` 序号。
  /// 不传时退化为域名内序号——只有回填旧数据且拿不到全局位置时才会走到。
  void addRequest(String? requestId, HttpRequest request, bool sortDesc, {int? index}) {
    if (requestMap.containsKey(requestId)) return;

    var requestWidget = RequestWidget(request,
        key: ValueKey(request.requestId),
        index: index ?? body.length,
        proxyServer: proxyServer,
        displayDomain: false,
        multiSelectController: selectionController,
        selectionHandlers: selectionHandlers,
        remove: (it) => _remove(it));
    sortDesc ? body.addFirst(requestWidget) : body.addLast(requestWidget);

    if (requestId == null) {
      return;
    }

    requestMap[requestId] = requestWidget;
    changeState();
  }

  RequestWidget? getRequest(HttpResponse response) {
    return requestMap[response.request?.requestId ?? response.requestId];
  }

  void setTrailing(Widget? trailing) {
    if (identical(headerState.trailing, trailing)) return;
    headerState.trailing = trailing;
    // 挂树实例存在时立刻重建；不在树上（搜索态下的主对象）只改数据，下次挂树生效
    headerState.onChange?.call();
  }

  void _remove(RequestWidget requestWidget) {
    if (body.remove(requestWidget)) {
      onRequestRemove?.call(requestWidget.request);
      changeState();
    }
  }

  void _removeRequest(HttpRequest request) {
    var requestWidget = requestMap.remove(request.requestId);
    if (requestWidget != null) {
      _remove(requestWidget);
    }
  }

  ///根据文本过滤
  Iterable<RequestWidget> search(SearchModel searchModel) {
    var filtered = body
        .where((element) => searchModel.filter(element.request, element.response.get() ?? element.request.response))
        .toList();
    // 原始顺序（上游 #843）：保持既有次序，不做重排（搜索结果的序号与未搜索时一致）
    if (searchModel.sortBy == SortBy.original) {
      return filtered;
    }
    // 对搜索结果进行排序
    filtered.sort((a, b) {
      int comparison = 0;
      switch (searchModel.sortBy) {
        case SortBy.time:
          comparison = a.request.requestTime.compareTo(b.request.requestTime);
          break;
        case SortBy.duration:
          int durationA = a.response.get()?.responseTime.difference(a.request.requestTime).inMilliseconds ?? 0;
          int durationB = b.response.get()?.responseTime.difference(b.request.requestTime).inMilliseconds ?? 0;
          comparison = durationA.compareTo(durationB);
          break;
        case SortBy.statusCode:
          int codeA = a.response.get()?.status.code ?? 0;
          int codeB = b.response.get()?.status.code ?? 0;
          comparison = codeA.compareTo(codeB);
          break;
        case SortBy.relevance:
          // 相关性排序已在 search_model.dart 的 sortResults 中处理，此处默认按时间降序
          comparison = b.request.requestTime.compareTo(a.request.requestTime);
          break;
        case SortBy.original:
          // 原始顺序：保持既有次序（上游 #843）
          comparison = 0;
          break;
      }
      return searchModel.sortOrder == SortOrder.asc ? comparison : -comparison;
    });
    return filtered;
  }

  ///复制
  DomainRequests copy({Iterable<RequestWidget>? body, DomainHeaderState? headerState}) {
    var headerBody = DomainRequests(domain,
        // 默认与主对象共用同一份头部状态：搜索态下展开/折叠不会丢失
        headerState: headerState ?? this.headerState,
        trailing: trailing,
        onDelete: onDelete,
        onExportHar: onExportHar,
        onRequestRemove: onRequestRemove,
        selectionController: selectionController,
        selectionHandlers: selectionHandlers,
        proxyServer: proxyServer);
    if (body != null) {
      headerBody.body.addAll(body);
    }
    return headerBody;
  }

  bool get currentSelected => headerState.selected;

  void changeState() => headerState.onChange?.call();

  @override
  State<StatefulWidget> createState() {
    return _DomainRequestsState();
  }
}

class _DomainRequestsState extends State<DomainRequests> {
  final GlobalKey<ColorTransitionState> transitionState = GlobalKey<ColorTransitionState>();
  late Configuration configuration;
  bool changing = false;

  /// 展开/折叠与 trailing 都存在共享的 [DomainHeaderState] 上：
  /// 搜索视图的副本与主对象读写同一份，切换视图时状态自然延续。
  bool get selected => widget.headerState.selected;

  set selected(bool value) => widget.headerState.selected = value;

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  void initState() {
    super.initState();
    configuration = widget.proxyServer.configuration;
    widget.headerState.trailing ??= widget.trailing;
    // 本实例是当前挂树的那份，changeState 指向自己；离开树时（dispose）再让位
    widget.headerState.onChange = changeState;
  }

  @override
  void dispose() {
    // 只有回调仍指向自己时才清空：paint 顺序切换时新实例可能已经先接管
    if (widget.headerState.onChange == changeState) {
      widget.headerState.onChange = null;
    }
    super.dispose();
  }

  void changeState() {
    //防止频繁刷新
    if (!changing) {
      changing = true;
      Future.delayed(const Duration(milliseconds: 500), () {
        if (mounted) {
          setState(() {
            changing = false;
          });
          transitionState.currentState?.show();
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(children: [
      _hostWidget(widget.domain),
      Offstage(offstage: !selected, child: Column(children: widget.body.toList()))
    ]);
  }

  //domain title
  Widget _hostWidget(String title) {
    var host = GestureDetector(
        onSecondaryTapDown: (details) => menu(details),
        child: ListTile(
            minLeadingWidth: 25,
            leading: Icon(selected ? Icons.arrow_drop_down : Icons.arrow_right, size: 18),
            trailing: widget.headerState.trailing,
            dense: true,
            horizontalTitleGap: 0,
            contentPadding: const EdgeInsets.only(left: 3, right: 8),
            visualDensity: const VisualDensity(vertical: -3.6),
            title: Text(title,
                textAlign: TextAlign.left,
                style: const TextStyle(fontSize: 14),
                maxLines: 1,
                overflow: TextOverflow.ellipsis),
            onTap: () {
              setState(() {
                selected = !selected;
              });
            }));

    return ColorTransition(
        key: transitionState,
        duration: const Duration(milliseconds: 1800),
        begin: Theme.of(context).focusColor,
        startAnimation: false,
        child: host);
  }

  //域名右键菜单
  void menu(TapDownDetails details) {
    showCustomContextMenu(context, details.globalPosition, [
      ContextMenuItem.normal(
          label: localizations.copyHost,
          onClick: () {
            Clipboard.setData(ClipboardData(text: Uri.parse(widget.domain).host));
            FlutterToastr.show(localizations.copied, context);
          }),
      ContextMenuItem.separator(),
      ContextMenuItem.submenu(label: localizations.domainFilter, submenu: hostFilterMenu()),
      ContextMenuItem.separator(),
      ContextMenuItem.normal(label: localizations.exportDomainHar, onClick: () => exportDomainHar()),
      ContextMenuItem.separator(),
      ContextMenuItem.normal(label: localizations.repeatDomainRequests, onClick: () => repeatDomainRequests()),
      ContextMenuItem.separator(),
      ContextMenuItem.normal(label: localizations.delete, onClick: () => _delete()),
    ]);
  }

  //重复域名下请求
  void repeatDomainRequests() async {
    var list = widget.body.toList().reversed;
    for (var requestWidget in list) {
      var request = requestWidget.request.copy(uri: requestWidget.request.requestUrl);
      var proxyInfo = widget.proxyServer.isRunning ? ProxyInfo.of("127.0.0.1", widget.proxyServer.port) : null;
      try {
        await HttpClients.proxyRequest(request, proxyInfo: proxyInfo, timeout: const Duration(seconds: 3));
        if (mounted) FlutterToastr.show(localizations.reSendRequest, rootNavigator: true, context);
      } catch (e) {
        if (mounted) FlutterToastr.show('${localizations.fail}$e', rootNavigator: true, context);
      }
    }
  }

  void exportDomainHar() {
    widget.onExportHar?.call(widget.domain);
  }

  List<ContextMenuItem> hostFilterMenu() {
    return [
      ContextMenuItem.normal(
          label: localizations.domainBlacklist,
          onClick: () {
            HostFilter.blacklist.add(Uri.parse(widget.domain).host);
            configuration.flushConfig();
            FlutterToastr.show(localizations.addSuccess, context);
          }),
      ContextMenuItem.normal(
          label: localizations.domainWhitelist,
          onClick: () {
            HostFilter.whitelist.add(Uri.parse(widget.domain).host);
            configuration.flushConfig();
            FlutterToastr.show(localizations.addSuccess, context);
          }),
      ContextMenuItem.normal(
          label: localizations.deleteWhitelist,
          onClick: () {
            HostFilter.whitelist.remove(Uri.parse(widget.domain).host);
            configuration.flushConfig();
            FlutterToastr.show(localizations.deleteSuccess, context);
          }),
    ];
  }

  void _delete() {
    widget.onDelete?.call(widget.domain);
    widget.requestMap.clear();
    widget.body.clear();
    FlutterToastr.show(localizations.deleteSuccess, context);
  }
}

class HostWidget extends StatelessWidget {
  final String host;
  final Function()? onMenu;

  const HostWidget(this.host, {super.key, this.onMenu});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
        onSecondaryTap: onMenu,
        child: ListTile(
            minLeadingWidth: 25,
            leading: const Icon(Icons.arrow_right, size: 18),
            dense: true,
            horizontalTitleGap: 0,
            contentPadding: const EdgeInsets.only(left: 3, right: 8),
            visualDensity: const VisualDensity(vertical: -3.6),
            title: Text(host,
                textAlign: TextAlign.left,
                style: const TextStyle(fontSize: 14),
                maxLines: 1,
                overflow: TextOverflow.ellipsis)));
  }
}
