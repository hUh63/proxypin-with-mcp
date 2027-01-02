import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:get/get.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/network/bin/server.dart';
import 'package:proxypin/network/components/repeat_task_manager.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/http/http_client.dart';
import 'package:proxypin/ui/component/multi_select_controller.dart';
import 'package:proxypin/ui/component/request_compare_page.dart';
import 'package:proxypin/ui/component/selection_action_bar.dart';
import 'package:proxypin/ui/component/utils.dart';
import 'package:proxypin/ui/desktop/request/request.dart';
import 'package:proxypin/ui/mobile/request/request.dart';
import 'package:proxypin/utils/export_request.dart';
import 'package:proxypin/utils/keyword_highlight.dart';
import 'package:proxypin/utils/listenable_list.dart';

import '../../../network/channel/host_port.dart' show ProxyInfo;
import '../../../utils/lang.dart';
import '../../component/model/search_model.dart';

///请求序列 列表
///@author wanghongen
class RequestSequence extends StatefulWidget {
  final ListenableList<HttpRequest> container;
  final ProxyServer proxyServer;
  final bool displayDomain;
  final bool? sortDesc;
  final Function(List<HttpRequest>)? onRemove;
  final MultiSelectController selectionController;

  const RequestSequence(
      {super.key,
      required this.container,
      required this.proxyServer,
      this.displayDomain = true,
      this.onRemove,
      this.sortDesc,
      required this.selectionController});

  @override
  State<StatefulWidget> createState() {
    return RequestSequenceState();
  }
}

class RequestSequenceState extends State<RequestSequence> with AutomaticKeepAliveClientMixin {
  late final MultiSelectListener<String> selectionListener;

  ///显示的请求列表 最新的在前面
  Queue<HttpRequest> view = Queue();

  /// 请求 ID → 「未搜索时」的序号（1 起）。
  ///
  /// 搜索会把结果重新排序（#843）：如果序号还按过滤后的下标算，同一个请求在
  /// 搜索前后会显示两个编号，用户就没法用序号定位「它在全量列表里的位置」。
  /// 这里在进入搜索态时把全量列表的位置记下来，渲染时优先用它。
  Map<String, int>? _seqMap;
  bool changing = false;

  ///请求id对应的响应刷新回调
  final Map<String, VoidCallback> responseCallbacks = {};

  bool sortDesc = true;

  //搜索的内容
  SearchModel? searchModel;

  //关键词高亮监听
  late VoidCallback highlightListener;

  MultiSelectController get selectionController => widget.selectionController;

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  void initState() {
    super.initState();
    sortDesc = widget.sortDesc ?? true;
    view.addAll(widget.container.source.reversed);
    selectionListener = MultiSelectListener((items) {
      if (!mounted) {
        return;
      }
      setState(() {});
    });

    widget.selectionController.selectedIds.addListener(selectionListener);
    highlightListener = () {
      //回调时机在高亮设置页面dispose之后。所以需要在下一帧刷新，否则会报错
      WidgetsBinding.instance.addPostFrameCallback((timeStamp) {
        // 到下一帧时本页可能已经被销毁（返回上一页 / 切换设备），此时 setState 会抛。
        if (!mounted) return;
        setState(() {});
      });
    };
    KeywordHighlights.addListener(highlightListener);
  }

  @override
  void dispose() {
    widget.selectionController.selectedIds.removeListener(selectionListener);
    KeywordHighlights.removeListener(highlightListener);
    super.dispose();
  }

  ///添加请求
  void add(HttpRequest request) {
    ///过滤
    if (searchModel?.isNotEmpty == true && !searchModel!.filter(request, request.response)) {
      return;
    }

    if (sortDesc) {
      view.addFirst(request);
    } else {
      view.addLast(request);
    }

    changeState();
  }

  ///添加响应
  void addResponse(HttpResponse response) {
    final callback = responseCallbacks.remove(response.request?.requestId);
    callback?.call();

    if (searchModel == null || searchModel!.isEmpty || response.request == null) {
      return;
    }

    //搜索视图
    if (searchModel?.filter(response.request!, response) == true && callback == null) {
      if (!view.contains(response.request)) {
        view.addFirst(response.request!);
        changeState();
      }
    }
  }

  void clean() {
    widget.selectionController.clear();
    setState(() {
      view.clear();
      responseCallbacks.clear();
      _seqMap = null;

      view.addAll(widget.container.source.reversed);
    });
  }

  void remove(List<HttpRequest> list) {
    final removedRequestIds = list.map((request) => request.requestId).toList();
    setState(() {
      view.removeWhere((element) => list.contains(element));
      for (final requestId in removedRequestIds) {
        responseCallbacks.remove(requestId);
      }
    });
    selectionController.prune(view.map((request) => request.requestId));
  }

  ///过滤
  void search(SearchModel searchModel) {
    this.searchModel = searchModel;
    if (searchModel.isEmpty) {
      view = Queue.of(widget.container.source.reversed);
    } else {
      // 先过滤，再排序，最后反转
      var filtered = widget.container.where((it) => searchModel.filter(it, it.response)).toList();
      searchModel.sortResults(filtered);
      view = Queue.of(filtered.reversed);
      // 记录「未搜索时」的序号（上游 #843）：container 的原始顺序就是列表默认顺序。
      final src = widget.container.source;
      _seqMap = {for (var i = 0; i < src.length; i++) src[i].requestId: i + 1};
    }
    selectionController.prune(view.map((request) => request.requestId));
    changeState();
  }

  Iterable<HttpRequest> currentView() {
    return view;
  }

  void deleteSelected() {
    final selected = selectedRequests();
    if (selected.isEmpty) {
      return;
    }
    showConfirmDialog(context, content: '${localizations.delete} ${selected.length} ${localizations.request}?',
        onConfirm: () {
      final removedRequestIds = selected.map((request) => request.requestId).toSet();
      setState(() {
        view.removeWhere((request) => removedRequestIds.contains(request.requestId));
        responseCallbacks.removeWhere((requestId, _) => removedRequestIds.contains(requestId));
        selectionController.clear();
        widget.onRemove?.call(selected);
      });

      if (mounted) {
        FlutterToastr.show(localizations.deleteSuccess, context);
      }
    });
  }

  List<HttpRequest> selectedRequests() {
    final selectedIds = selectionController.selectedIds.toSet();
    if (selectedIds.isEmpty) {
      return [];
    }

    return view.where((request) => selectedIds.contains(request.requestId)).toList();
  }

  /// 请求对比：选中恰好两条时可用（复用已实现的请求对比分析页）
  void compareSelected() {
    final selected = selectedRequests();
    if (selected.length != 2) {
      FlutterToastr.show(localizations.compareNeedTwo, context);
      return;
    }
    RequestCompareUtils.showCompare(context, selected[0], selected[1],
        responseA: selected[0].response, responseB: selected[1].response);
  }

  ///全选/取消全选当前视图（含搜索过滤结果）
  void toggleSelectAll() {
    selectionController.toggleSelectAll(view.map((request) => request.requestId));
  }

  void changeState() {
    //防止频繁刷新
    if (!changing) {
      changing = true;
      Future.delayed(const Duration(milliseconds: 350), () {
        // 500ms 内可能已经离开这一页：没有这个守卫就是 setState after dispose
        if (!mounted) return;
        setState(() {
          changing = false;
        });
      });
    }
  }

  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);

    return Obx(() {
      final selectionMode = selectionController.isSelectionMode;
      // `view` 是 Queue，`elementAt(i)` 是 O(i)：builder 每个可见 item 取一次的话
      // 滚动成本是 O(n × 可见数)。一次 toList 后按下标取，O(1)。
      final items = view.toList(growable: false);

      return Column(children: [
        if (selectionMode)
          SelectionActionBar(
              selectionController: selectionController,
              onRepeat: repeatSelected,
              onCompare: compareSelected,
              onExport: exportSelected,
              onDelete: deleteSelected,
              onSelectAll: toggleSelectAll,
              visibleCount: () => view.length),
        Expanded(
            child: Scrollbar(
                controller: PrimaryScrollController.maybeOf(context),
                child: ListView.separated(
                    controller: PrimaryScrollController.maybeOf(context),
                    scrollCacheExtent: ScrollCacheExtent.viewport(2.0),
                    separatorBuilder: (context, index) =>
                        Divider(thickness: 0.2, height: 0, color: Theme.of(context).dividerColor),
                    itemCount: items.length,
                    itemBuilder: (context, index) {
                      // 安全边界检查：防止数据变化时索引越界
                      if (index >= items.length) {
                        return const SizedBox.shrink();
                      }
                      final request = items[index];
                      final requestId = request.requestId;

                      return RequestRow(
                          key: ValueKey(requestId),
                          index: _seqMap?[requestId] ??
                              (sortDesc ? items.length - index : index),
                          request: request,
                          proxyServer: widget.proxyServer,
                          displayDomain: widget.displayDomain,
                          selectionController: selectionController,
                          selectionHandlers: RequestSelectionHandlers(
                              onDeleteSelected: deleteSelected,
                              onExportSelected: exportSelected,
                              onRepeatSelected: repeatSelected),
                          onMount: (callback) => responseCallbacks[requestId] = callback,
                          onUnmount: () => responseCallbacks.remove(requestId),
                          onRemove: (item) {
                            setState(() {
                              view.remove(item);
                              responseCallbacks.remove(requestId);
                            });
                            selectionController.remove(item.requestId);
                            widget.onRemove?.call([item]);
                          });
                    })))
      ]);
    });
  }

  void scrollToTop() {
    PrimaryScrollController.maybeOf(context)
        ?.animateTo(0, duration: const Duration(milliseconds: 300), curve: Curves.ease);
  }

  ///排序
  void sort(bool desc) {
    if (sortDesc == desc) {
      return;
    }

    sortDesc = desc;
    setState(() {
      view = Queue.of(view.toList().reversed);
    });
  }

  void exportSelected() {
    final selected = selectedRequests();
    if (selected.isEmpty) {
      return;
    }

    final folderName = 'proxypin_export_${DateTime.now().dateFormat()}';
    showExportDialog(context, selected, folderName, onExportSuccess: () {
      selectionController.clear();
    }, onImport: (imported) => widget.container.addAll(imported));
  }

  void repeatSelected() {
    final selected = selectedRequests();
    if (selected.isEmpty) {
      return;
    }

    _repeatRequests(selected);
  }

  Future<void> _repeatRequests(List<HttpRequest> requests) async {
    final proxyServer = widget.proxyServer;
    selectionController.clear();

    // 上游 #715/#401：批量重放同样登记到「发送队列」，可查看进度与待发送清单
    final task = RepeatTaskManager.instance.create(
      title: localizations.repeatBatchCount(requests.length),
      total: requests.length,
      pending: requests.map((r) => '${r.methodLabel} ${r.domainPath}').toList(),
    );
    RepeatTaskManager.instance.markRunning(task);

    for (final request in requests) {
      if (task.status == RepeatTaskStatus.canceled) break;
      final httpRequest = request.copy(uri: request.requestUrl);
      final proxyInfo = proxyServer.isRunning ? ProxyInfo.of('127.0.0.1', proxyServer.port) : null;
      try {
        // 上游 #892：批量重放原来只给 3 秒超时，稍慢的接口会成批失败（用户报“100 次只成功 70 次”）
        await HttpClients.proxyRequest(httpRequest, proxyInfo: proxyInfo, timeout: const Duration(seconds: 10));
        RepeatTaskManager.instance.record(task, ok: true);
        if (mounted) {
          FlutterToastr.show(localizations.reSendRequest, rootNavigator: true, context);
        }
      } catch (e) {
        RepeatTaskManager.instance.record(task, ok: false, error: e.toString());
        if (mounted) {
          FlutterToastr.show('${localizations.fail} $e', rootNavigator: true, context);
        }
      }
    }
    RepeatTaskManager.instance.markCompleted(task);
  }
}
