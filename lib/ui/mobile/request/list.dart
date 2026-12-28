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
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/network/bin/server.dart';
import 'package:proxypin/network/channel/channel.dart';
import 'package:proxypin/network/channel/channel_context.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/ui/component/memory_cleanup.dart';
import 'package:proxypin/network/mcp/mcp_server.dart';
import 'package:proxypin/ui/component/multi_select_controller.dart';
import 'package:proxypin/ui/configuration.dart';
import 'package:proxypin/ui/mobile/request/domians.dart';
import 'package:proxypin/ui/mobile/request/request.dart';
import 'package:proxypin/ui/mobile/request/request_sequence.dart';
import 'package:proxypin/utils/export_request.dart';
import 'package:proxypin/utils/listenable_list.dart';

import '../../component/model/search_model.dart';

/// 请求列表
/// @author wanghongen
class RequestListWidget extends StatefulWidget {
  final ProxyServer proxyServer;
  final ListenableList<HttpRequest>? list;
  final MultiSelectController selectionController;

  const RequestListWidget({
    super.key,
    required this.proxyServer,
    this.list,
    required this.selectionController,
  });

  @override
  State<StatefulWidget> createState() {
    return RequestListState();
  }
}

class RequestListState extends State<RequestListWidget> {
  final GlobalKey<RequestSequenceState> requestSequenceKey =
      GlobalKey<RequestSequenceState>();
  final GlobalKey<DomainListState> domainListKey = GlobalKey<DomainListState>();

  //请求列表容器
  ListenableList<HttpRequest> container = ListenableList();

  //当前搜索模型
  SearchModel? _currentSearchModel;

  /// 当前生效的搜索/筛选条件。
  /// 小窗等外部视图需要据此展示与主列表一致的结果（上游 #783 第 4 条）。
  SearchModel? get currentSearchModel => _currentSearchModel;

  /// 当前实时抓包列表的请求（搜索面板用来生成设备 / 应用筛选项，上游 cf331546）。
  Iterable<HttpRequest> get requestsSource => container.source;

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  void initState() {
    super.initState();
    if (widget.list != null) {
      container = widget.list!;
    }
  }

  @override
  void dispose() {
    RequestRowState.removeAutoReadByIds(
      container.map((request) => request.requestId),
    );
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    List<Widget> tabs = [
      Tab(child: Text(localizations.sequence)),
      Tab(child: Text(localizations.domainList)),
    ];

    //double click scroll to top
    var tabClickHandles = [
      DoubleClickHandle(
        handle: () => requestSequenceKey.currentState?.scrollToTop(),
      ),
      DoubleClickHandle(
        handle: () => domainListKey.currentState?.scrollToTop(),
      ),
    ];

    return DefaultTabController(
      length: tabs.length,
      child: Scaffold(
        appBar: AppBar(
          title: TabBar(
            tabs: tabs,
            onTap: (index) => tabClickHandles[index].call(),
          ),
          automaticallyImplyLeading: false,
        ),
        body: TabBarView(
          children: [
            RequestSequence(
              key: requestSequenceKey,
              container: container,
              proxyServer: widget.proxyServer,
              onRemove: sequenceRemove,
              selectionController: widget.selectionController,
            ),
            DomainList(
              key: domainListKey,
              list: container,
              proxyServer: widget.proxyServer,
              onRemove: domainListRemove,
              onInitialized: () {
                if (_currentSearchModel != null &&
                    _currentSearchModel!.isNotEmpty) {
                  domainListKey.currentState?.search(_currentSearchModel!);
                }
              },
            ),
          ],
        ),
      ),
    );
  }

  ///添加请求
  void add(Channel channel, HttpRequest request) {
    container.add(request);
    requestSequenceKey.currentState?.add(request);
    domainListKey.currentState?.add(request);

    // 数量上限：超出自动丢弃最旧请求，防止长时间抓包内存无限增长
    final maxCount = AppConfiguration.current?.maxRequestCount ?? 0;
    if (maxCount > 0 && container.length > maxCount) {
      final overflow = container.length - maxCount;
      final removed = container.removeRange(0, overflow);
      // 上游 #839 Bug 3：这里必须用增量 remove，不能用 clean()。
      // clean() 会清空并全量重建域名分组/请求列表（O(n)），而一旦到达上限，
      // 之后**每个**新请求都会再触发一次全量重建 —— 高流量下这就是卡顿主因。
      // remove() 只摘掉被丢弃的条目，同时还保住了用户的筛选与选中状态。
      domainListKey.currentState?.remove(removed);
      requestSequenceKey.currentState?.remove(removed);
      RequestRowState.removeAutoReadByIds(
        removed.map((request) => request.requestId),
      );
      // 上游 #899：超限丢弃的请求同样释放字节数据
      MemoryCleanupMonitor.releaseAll(removed);
      // 选中集合必须同步收缩：被丢弃的 id 若不 prune，ActionBar 仍显示
      // 「N 选中」，删除/导出却查不到对象（桌面端三处都有 prune，移动端漏了）。
      widget.selectionController.prune(container.map((request) => request.requestId));
    }
  }

  ///添加响应
  void addResponse(ChannelContext channelContext, HttpResponse response) {
    requestSequenceKey.currentState?.addResponse(response);
    domainListKey.currentState?.addResponse(response);
  }

  ///移除
  void domainListRemove(List<HttpRequest> list) {
    container.removeWhere((element) => list.contains(element));
    requestSequenceKey.currentState?.remove(list);
    RequestRowState.removeAutoReadByIds(
      list.map((request) => request.requestId),
    );
  }

  ///全部请求删除
  void sequenceRemove(List<HttpRequest> list) {
    container.removeWhere((element) => list.contains(element));
    domainListKey.currentState?.remove(list);
    RequestRowState.removeAutoReadByIds(
      list.map((request) => request.requestId),
    );
  }

  void search(SearchModel searchModel) {
    _currentSearchModel = searchModel; // 保存当前搜索状态
    requestSequenceKey.currentState?.search(searchModel);
    domainListKey.currentState?.search(searchModel);
  }

  Iterable<HttpRequest>? currentView() {
    return requestSequenceKey.currentState?.currentView();
  }

  ///清理
  void clean() {
    final removed = container.source.toList();
    setState(() {
      RequestRowState.removeAutoReadByIds(
        container.map((request) => request.requestId),
      );
      container.clear();
      domainListKey.currentState?.clean();
      requestSequenceKey.currentState?.clean();
    });
    // 上游 #899：清空后立即释放字节数据，而不是等 GC 慢慢回收
    MemoryCleanupMonitor.releaseAll(removed);
    widget.selectionController.clear();
  }

  ///清理早期数据
  void cleanupEarlyData(int retain) {
    var list = container.source;
    if (list.length <= retain) {
      return;
    }

    var removeRange = container.removeRange(0, list.length - retain);

    // 上游 #839 Bug 3：同 add() 超限分支，增量移除而不是全量重建
    domainListKey.currentState?.remove(removeRange);
    requestSequenceKey.currentState?.remove(removeRange);
    RequestRowState.removeAutoReadByIds(
      removeRange.map((request) => request.requestId),
    );
    // 上游 #899：被清理的请求立刻释放字节数据；MCP 侧的 FlowStore（默认 1000 条含 body）
    // 与界面列表是两份缓存，也要一起裁到 retain，否则内存不会真正降下来。
    MemoryCleanupMonitor.releaseAll(removeRange);
    try {
      McpServer().trimFlowStore(retain);
    } catch (_) {}
    widget.selectionController.prune(container.map((request) => request.requestId));
  }

  //导出har或文件夹
  Future<void> export(BuildContext context, String title) async {
    var view = currentView()!;
    var folderName = '${title.contains("ProxyPin") ? '' : 'ProxyPin'}$title'
        .replaceAll(" ", "_")
        .replaceAll(":", "_");

    showExportDialog(context, view.toList(), folderName,
        onImport: (imported) => container.addAll(imported));
  }

  void sort(bool sortDesc) {
    requestSequenceKey.currentState?.sort(sortDesc);
    domainListKey.currentState?.sort(sortDesc);
  }
}

class DoubleClickHandle {
  int tabClickTime = 0;
  final Function()? handle;

  DoubleClickHandle({this.handle});

  void call() {
    if (handle == null) {
      return;
    }

    if (DateTime.now().millisecondsSinceEpoch - tabClickTime < 500) {
      handle?.call();
    }
    tabClickTime = DateTime.now().millisecondsSinceEpoch;
  }
}
