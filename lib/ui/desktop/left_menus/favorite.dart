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
import 'dart:convert';
import 'dart:io';

import 'package:date_format/date_format.dart';
import 'package:proxypin/ui/component/multi_window_compat.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/network/channel/host_port.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/http/http_client.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/storage/favorites.dart';
import 'package:proxypin/ui/component/app_dialog.dart';
import 'package:proxypin/ui/component/utils.dart';
import 'package:proxypin/ui/component/widgets.dart';
import 'package:proxypin/ui/content/panel.dart';
import 'package:proxypin/ui/desktop/request/repeat.dart';
import 'package:proxypin/utils/curl.dart';
import 'package:proxypin/utils/lang.dart';
import 'package:proxypin/utils/platform.dart';
import 'package:proxypin/utils/python.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import '../common.dart';

/// @author wanghongen
/// 2023/10/8
class Favorites extends StatefulWidget {
  final NetworkTabController panel;

  const Favorites({super.key, required this.panel});

  @override
  State<StatefulWidget> createState() {
    return _FavoritesState();
  }
}

class _FavoritesState extends State<Favorites> {
  AppLocalizations get localizations => AppLocalizations.of(context)!;

  /// 保存闭包引用，dispose 时把它从静态槽位上摘掉。
  /// 之前这里直接给静态字段赋值、且整个 State 没有 dispose()：页面销毁后只要发生
  /// 一次「添加收藏 / 导入收藏」（FavoriteStorage.addFavorite → addNotifier?.call()），
  /// 就会对已 unmount 的 State 调 setState 并抛 Null check operator used on a null value。
  Function()? _notifier;

  @override
  void initState() {
    super.initState();
    _notifier = () {
      if (mounted) setState(() {});
    };
    FavoriteStorage.addNotifier = _notifier;
  }

  @override
  void dispose() {
    // 只在仍指向自己时清空，避免把后来者的回调误清。
    if (identical(FavoriteStorage.addNotifier, _notifier)) {
      FavoriteStorage.addNotifier = null;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder(
        future: FavoriteStorage.favorites,
        builder: (BuildContext context, AsyncSnapshot<Queue<Favorite>> snapshot) {
          if (snapshot.hasData) {
            var favorites = snapshot.data ?? Queue();
            if (favorites.isEmpty) {
              return Center(child: Text(localizations.emptyFavorite));
            }

            return ListView.separated(
              itemCount: favorites.length + 1,
              itemBuilder: (_, index) {
                if (index == 0) {
                  return _FavoritesActions(onChanged: () => setState(() {}));
                }
                var request = favorites.elementAt(index - 1);
                return _FavoriteItem(
                  request,
                  index: index - 1,
                  panel: widget.panel,
                  onRemove: (Favorite favorite) {
                    // 单条删除也要确认：收藏删掉要重新找回来
                    showConfirmDialog(context,
                        title: localizations.delete,
                        content: localizations.confirmContent,
                        onConfirm: () {
                          FavoriteStorage.removeFavorite(favorite);
                          CustomToast.success(localizations.deleteFavoriteSuccess).show(context);
                          setState(() {});
                        });
                  },
                );
              },
              separatorBuilder: (_, idx) =>
                  idx == 0 ? const SizedBox(height: 4) : const Divider(height: 1, thickness: 0.3),
            );
          } else {
            return const SizedBox();
          }
        });
  }
}

class _FavoriteItem extends StatefulWidget {
  final int index;
  final Favorite favorite;
  final NetworkTabController panel;
  final Function(Favorite favorite)? onRemove;

  const _FavoriteItem(this.favorite, {required this.panel, required this.onRemove, required this.index});

  @override
  State<_FavoriteItem> createState() => _FavoriteItemState();
}

class _FavoriteItemState extends State<_FavoriteItem> {
  //选择的节点
  static _FavoriteItemState? selectedState;

  bool selected = false;

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  Widget build(BuildContext context) {
    var request = widget.favorite.request;

    var response = widget.favorite.response;
    var operationName = request.graphqlOperationName;
    var title = '${request.methodLabel} ${request.requestUrl}'.fixAutoLines();
    var time = formatDate(request.requestTime, [mm, '-', d, ' ', HH, ':', nn, ':', ss]);

    return GestureDetector(
        onSecondaryLongPressDown: (details) => menu(details, request),
        child: ListTile(
            minLeadingWidth: 25,
            leading: getIcon(response),
            title: widget.favorite.name != null
                ? Text(widget.favorite.name!, overflow: TextOverflow.ellipsis, maxLines: 2)
                : Text.rich(
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    TextSpan(children: [
                      TextSpan(text: title),
                      if (operationName != null) graphqlOperationSpan(request, fixAutoLines: true)!,
                    ])),
            trailing: request.isWebSocket
                ? Text(
                    'WS',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                  )
                : null,
            subtitle: Text.rich(
                style: const TextStyle(fontSize: 12),
                maxLines: 1,
                TextSpan(children: [
                  TextSpan(text: '#${widget.index} ', style: const TextStyle(color: Colors.teal)),
                  TextSpan(
                      text:
                          '$time - [${response?.status.code ?? ''}]  ${response?.contentType.name.toUpperCase() ?? ''} ${response?.costTime() ?? ''} '),
                ])),
            selected: selected,
            dense: true,
            onTap: () => onClick(request)));
  }

  ///右键菜单
  void menu(LongPressDownDetails details, HttpRequest request) {
    showContextMenu(
      context,
      details.globalPosition,
      items: <PopupMenuEntry>[
        popupItem(localizations.copyUrl, onTap: () {
          var requestUrl = request.requestUrl;
          Clipboard.setData(ClipboardData(text: requestUrl))
              // 剪贴板写入是异步的，回调触发时右键菜单可能已经关掉、页面也可能没了
              .then((value) {
            if (mounted) FlutterToastr.show(localizations.copied, context);
          });
        }),
        popupItem(localizations.copyRequestResponse, onTap: () {
          Clipboard.setData(ClipboardData(text: copyRequest(request, request.response)))
              // 剪贴板写入是异步的，回调触发时右键菜单可能已经关掉、页面也可能没了
              .then((value) {
            if (mounted) FlutterToastr.show(localizations.copied, context);
          });
        }),
        popupItem(localizations.copyCurl, onTap: () {
          Clipboard.setData(ClipboardData(text: curlRequest(request)))
              // 剪贴板写入是异步的，回调触发时右键菜单可能已经关掉、页面也可能没了
              .then((value) {
            if (mounted) FlutterToastr.show(localizations.copied, context);
          });
        }),
        popupItem(localizations.copyAsPythonRequests, onTap: () {
          Clipboard.setData(ClipboardData(text: copyAsPythonRequests(request)))
              // 剪贴板写入是异步的，回调触发时右键菜单可能已经关掉、页面也可能没了
              .then((value) {
            if (mounted) FlutterToastr.show(localizations.copied, context);
          });
        }),
        const PopupMenuDivider(height: 0.3),
        popupItem(localizations.repeat, onTap: () => onRepeat(request)),
        popupItem(localizations.customRepeat, onTap: () => showCustomRepeat(request)),
        popupItem(localizations.editRequest, onTap: () {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            requestEdit(request);
          });
        }),
        popupItem(localizations.requestRewrite, onTap: () => showRequestRewriteDialog(context, request)),
        const PopupMenuDivider(height: 0.3),
        popupItem(localizations.rename, onTap: () => rename(widget.favorite)),
        popupItem(localizations.deleteFavorite, onTap: () {
          widget.onRemove?.call(widget.favorite);
        })
      ],
    );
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
  Future<HttpResponse?> onRepeat(HttpRequest request) {
    var httpRequest = request.copy(uri: request.requestUrl);
    if (widget.panel.proxyServer == null) {
      return Future.value(null);
    }

    var proxyInfo =
        widget.panel.proxyServer!.isRunning ? ProxyInfo.of("127.0.0.1", widget.panel.proxyServer!.port) : null;
    final future = HttpClients.proxyRequest(httpRequest, proxyInfo: proxyInfo);

    if (mounted) {
      FlutterToastr.show(localizations.reSendRequest, context);
    }
    return future;
  }

  PopupMenuItem popupItem(String text, {VoidCallback? onTap}) {
    return CustomPopupMenuItem(height: 35, onTap: onTap, child: Text(text, style: const TextStyle(fontSize: 13)));
  }

  //重命名
  void rename(Favorite item) {
    String? name = item.name;
    showDialog(
        context: context,
        builder: (context) {
          return AlertDialog(
            content: TextFormField(
              initialValue: name,
              decoration: InputDecoration(label: Text(localizations.name)),
              onChanged: (val) => name = val,
            ),
            actions: <Widget>[
              TextButton(onPressed: () => Navigator.pop(context), child: Text(localizations.cancel)),
              TextButton(
                child: Text(localizations.save),
                onPressed: () {
                  Navigator.maybePop(context);
                  setState(() {
                    item.name = name?.isEmpty == true ? null : name;
                    FavoriteStorage.flushConfig();
                  });
                },
              ),
            ],
          );
        });
  }

  ///请求编辑
  Future<void> requestEdit(HttpRequest request) async {
    var size = MediaQuery.of(context).size;
    var ratio = 1.0;
    if (Platform.isWindows) {
      ratio = WindowManager.instance.getDevicePixelRatio();
    }

    final window = await DesktopMultiWindow.createWindow(jsonEncode(
      {'name': 'RequestEditor', 'request': request},
    ));
    window.setTitle(localizations.requestEdit);
    window
      ..setSize(Size(960 * ratio, size.height * ratio))
      ..center()
      ..show();
  }

  //点击事件
  void onClick(HttpRequest request) {
    if (selected) {
      return;
    }
    setState(() {
      selected = true;
    });

    //切换选中的节点
    if (selectedState?.mounted == true && selectedState != this) {
      selectedState?.setState(() {
        selectedState?.selected = false;
      });
    }
    selectedState = this;
    widget.panel.change(request, request.response);
  }
}

class _FavoritesActions extends StatelessWidget {
  final VoidCallback onChanged;

  const _FavoritesActions({required this.onChanged});

  @override
  Widget build(BuildContext context) {
    final localizations = AppLocalizations.of(context)!;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          height: 36,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Row(
              children: [
                Text(
                  localizations.favorites,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: Theme.of(context).textTheme.bodyMedium?.color?.withValues(alpha: 0.82),
                  ),
                ),
                const Spacer(),
                IconButton(
                  tooltip: '${localizations.export} HAR',
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                  icon: const Icon(Icons.upload, size: 18),
                  onPressed: () async {
                    final path = await Platforms.saveFileAdaptive(fileName: 'favorites.har');
                    if (path == null) return;
                    await FavoriteStorage.exportToHarFile(path, title: localizations.favorites);
                    if (context.mounted) CustomToast.success(localizations.exportSuccess).show(context);
                    onChanged();
                  },
                ),
                IconButton(
                  tooltip: localizations.export,
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                  icon: const Icon(Icons.upload_file, size: 18),
                  onPressed: () async {
                    final path = await Platforms.saveFileAdaptive(fileName: 'favorites.json');
                    if (path == null) return;
                    await FavoriteStorage.exportToFile(path);
                    if (context.mounted) CustomToast.success(localizations.exportSuccess).show(context);
                    onChanged();
                  },
                ),
                const SizedBox(width: 3),
                IconButton(
                  tooltip: localizations.import,
                  constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                  icon: const Icon(Icons.download_for_offline_outlined, size: 18),
                  onPressed: () async {
                    final file = await FilePicker.pickFile(
                        type: FileType.custom, allowedExtensions: ['json', 'har']);
                    if (file?.path == null) return;

                    try {
                      await FavoriteStorage.importFromFile(file!.path!);
                      if (context.mounted) CustomToast.success(localizations.importSuccess).show(context);
                      onChanged();
                    } catch (e) {
                      logger.e('Import favorites failed: $e');
                      if (context.mounted) CustomToast.error('${localizations.importFailed}: $e').show(context);
                    }
                  },
                ),
              ],
            ),
          ),
        ),
        const Divider(height: 1, thickness: 0.4),
      ],
    );
  }
}
