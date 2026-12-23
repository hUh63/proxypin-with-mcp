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
import 'package:proxypin/network/http/content_type.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/ui/component/search_condition.dart';
import 'package:proxypin/ui/component/search_history.dart';
import 'package:proxypin/ui/configuration.dart';

import '../../component/model/search_model.dart';

/// @author wanghongen
/// 2023/10/8
class Search extends StatefulWidget {
  final Function(SearchModel searchModel)? onSearch;

  /// 历史记录没有保存接入客户端地址，因此只在实时抓包列表显示应用筛选。
  final Iterable<HttpRequest> Function()? requestsProvider;

  const Search({super.key, this.onSearch, this.requestsProvider});

  @override
  State<StatefulWidget> createState() {
    return SearchState();
  }
}

class SearchState extends State<Search> {
  SearchModel searchModel = SearchModel();
  bool searched = false;
  TextEditingController keywordController = TextEditingController();
  bool changing = false;

  /// 搜索历史。桌面端此前完全没有接 SearchHistory（只有移动端接了），
  /// 于是同一个应用在两端行为不一致：手机有历史、桌面没有。
  List<String> _history = const [];

  @override
  void initState() {
    super.initState();
    _loadHistory();
    _restoreSaved();
  }

  /// 恢复上次搜索条件（上游 v1.4.2，设置里可关）。
  void _restoreSaved() {
    final saved = AppConfiguration.current?.trafficSearch;
    if (saved == null || saved.isEmpty) return;
    searchModel = saved;
    searched = true;
    keywordController.text = saved.keyword ?? '';
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      widget.onSearch?.call(searchModel);
      setState(() {});
    });
  }

  void _remember() {
    AppConfiguration.current?.saveTrafficSearch(searchModel).catchError((Object e) {
      debugPrint('save traffic search failed: $e');
    });
  }

  @override
  void dispose() {
    keywordController.dispose();
    super.dispose();
  }

  Future<void> _loadHistory() async {
    final list = await SearchHistory.load();
    if (mounted && list != _history) {
      setState(() => _history = list);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 32,
      width: 300,
      decoration: BoxDecoration(
        color: Theme.of(context).hoverColor,
        borderRadius: BorderRadius.circular(20),
        boxShadow: [
          BoxShadow(
            color: Theme.of(context).shadowColor.withValues(alpha: 0.05),
            blurRadius: 6,
            offset: const Offset(0, 1),
          )
        ],
      ),
      child: TextField(
        cursorHeight: 22,
        controller: keywordController,
        onChanged: (val) async {
          searchModel.keyword = val;

          if (!changing) {
            changing = true;
            Future.delayed(const Duration(milliseconds: 500), () {
              changing = false;
              if (!searched) {
                searchModel.searchOptions = {Option.url, Option.method, Option.requestHeader, Option.requestBody, Option.responseBody};
              }
              widget.onSearch?.call(searchModel);
            });
          }
        },
        decoration: InputDecoration(
          contentPadding: const EdgeInsets.all(0),
          enabledBorder: OutlineInputBorder(
              borderSide: BorderSide(color: Colors.grey.shade400, width: 0.5), borderRadius: BorderRadius.circular(15)),
          border: OutlineInputBorder(
              borderSide: BorderSide(color: Colors.grey.shade400, width: 0.5), borderRadius: BorderRadius.circular(15)),
          prefixIcon: InkWell(
              child: Icon(Icons.search, color: searched ? Colors.green : Theme.of(context).colorScheme.primary),
              onTapDown: (details) {
                searchDialog(details);
              }),
          hintText: 'Search',
          suffixIcon: ContentTypeSelect(onSelected: (contentType) {
            searchModel.responseContentTypes = contentType == null ? {} : {contentType};
            widget.onSearch?.call(searchModel);
          }),
        ),
      ),
    );
  }

  void searchDialog([TapDownDetails? details]) {
    if (!searched) {
      searchModel.searchOptions = {Option.url};
    }
    // 搜索框在列表底部，条件面板需按底边锚定向上展开；与内部菜单使用同一 Navigator，避免菜单被面板遮挡。
    var theme = Theme.of(context);
    var box = context.findRenderObject() as RenderBox;
    var overlay = Navigator.of(context).overlay!.context.findRenderObject() as RenderBox;
    var offset = box.localToGlobal(Offset.zero, ancestor: overlay);
    var width = (box.size.width - 24).clamp(260.0, 330.0);

    showGeneralDialog<void>(
        context: context,
        useRootNavigator: false,
        barrierDismissible: true,
        barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
        barrierColor: Colors.transparent,
        transitionDuration: const Duration(milliseconds: 120),
        pageBuilder: (dialogContext, animation, secondaryAnimation) {
          return Stack(children: [
            Positioned(
                left: offset.dx + 12,
                bottom: overlay.size.height - offset.dy + 4,
                width: width,
                child: Material(
                    elevation: 8,
                    borderRadius: BorderRadius.circular(8),
                    clipBehavior: Clip.antiAlias,
                    color: theme.cardColor,
                    shadowColor: theme.shadowColor,
                    child: ConstrainedBox(
                        constraints: BoxConstraints(maxHeight: offset.dy - 16),
                        child: SingleChildScrollView(
                            child: Padding(
                                padding: const EdgeInsets.only(left: 15, right: 15, top: 10, bottom: 5),
                                child: DefaultTextStyle.merge(
                                    style: theme.textTheme.bodyMedium?.copyWith(fontSize: 14),
                                    child: SearchConditions(
                                        searchModel: searchModel,
                                        showAppFilter: widget.requestsProvider != null,
                                        requests: widget.requestsProvider?.call() ?? const [],
                                        onClose: () => Navigator.of(dialogContext).pop(),
                                        onSearch: (val) {
                                          setState(() {
                                            searchModel = val;
                                            searched = searchModel.isNotEmpty;
                                            keywordController.text = searchModel.keyword ?? '';
                                            widget.onSearch?.call(searchModel);
                                            _remember();
                                          });
                                        }))))))),
          ]);
        });
  }
}

class ContentTypeSelect extends StatefulWidget {
  final Function(ContentType? contentType) onSelected;

  const ContentTypeSelect({super.key, required this.onSelected});

  @override
  State<StatefulWidget> createState() {
    return ContentTypeState();
  }
}

class ContentTypeState extends State<ContentTypeSelect> {
  AppLocalizations get localizations => AppLocalizations.of(context)!;

  String? value;
  List<String>? types;

  @override
  void initState() {
    super.initState();
  }

  @override
  Widget build(BuildContext context) {
    value ??= localizations.all;
    types ??= ["JSON", "IMAGE", "HTML", "XML", "JS", "CSS", "TEXT",  localizations.all];

    return PopupMenuButton(
      initialValue: value,
      offset: Offset(-10, (types!.length - types!.indexOf(value!)) * -30.0 - 10),
      tooltip: localizations.responseType,
      constraints: const BoxConstraints(maxWidth: 75),
      child: Wrap(runAlignment: WrapAlignment.center, children: [
        Text(value!, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500)),
        const Icon(Icons.arrow_drop_up, size: 20)
      ]),
      onSelected: (String value) {
        if (this.value == value) {
          return;
        }
        setState(() {
          this.value = value;
        });
        widget.onSelected(value == localizations.all ? null : ContentType.valueOf(value));
      },
      itemBuilder: (BuildContext context) {
        return types!.map(item).toList();
      },
    );
  }

  PopupMenuItem<String> item(String value) {
    return PopupMenuItem(
      height: 30,
      value: value,
      child: Text(value, style: const TextStyle(fontSize: 12)),
    );
  }
}
