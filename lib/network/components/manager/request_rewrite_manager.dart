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

import 'dart:convert';
import 'dart:io';

import 'package:proxypin/network/components/manager/rewrite_rule.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/util/file_read.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/network/util/random.dart';
import 'package:proxypin/network/util/serial_file_writer.dart';

/// @author wanghongen
/// 2023/7/26
/// 请求重写
class RequestRewriteManager {
  static String separator = Platform.pathSeparator;

  //重写规则
  final Map<RequestRewriteRule, List<RewriteItem>> rewriteItemsCache = {};

  // 共享初始化 Future，避免并发调用在配置加载完成前创建多个实例。
  static Future<RequestRewriteManager>? _instanceFuture;

  RequestRewriteManager._();

  /// 初始化中的 Future：并发首次访问共用同一次加载
  ///
  /// 「判空 → await 读盘 → 赋值」在并发首访时会各自初始化一遍：后一个实例覆盖
  /// 前一个，而调用方可能已经拿到旧实例 —— 表现为规则列表被清空/重复、刚加的
  /// 规则时有时无（这些 getter 都跑在每条请求的匹配路径上）。
  static Future<RequestRewriteManager>? _loading;

  static Future<RequestRewriteManager> get instance async {
    final cached = _instance;
    if (cached != null) {
      return cached;
    }
    final loading = _loading;
    if (loading != null) {
      return loading;
    }
    final future = _create();
    _loading = future;
    try {
      return await future;
    } finally {
      _loading = null;
    }
  }

  static Future<RequestRewriteManager> _create() async {
    var config = await _loadRequestRewriteConfig();
    final manager = RequestRewriteManager._();
    await manager.reload(config);
    _instance = manager;
    return manager;
  }

  bool enabled = true;
  List<RequestRewriteRule> rules = [];

  //重新加载配置
  Future<void> reload(Map<String, dynamic>? map) async {
    rewriteItemsCache.clear();
    if (map == null) {
      return;
    }

    enabled = map['enabled'] == true;
    List list = map['rules'] ?? [];
    rules.clear();
    for (var element in list) {
      try {
        rules.add(RequestRewriteRule.formJson(element));
      } catch (e) {
        logger.e('加载请求重写配置失败 $element', error: e);
      }
    }
  }

  ///重新加载请求重写
  Future<void> reloadRequestRewrite() async {
    var config = await _loadRequestRewriteConfig();
    reload(config);
  }

  ///同步配置
  Future<void> syncConfig(Map<String, dynamic>? config) async {
    if (config == null) {
      return;
    }

    rewriteItemsCache.clear();
    enabled = config['enabled'] == true;
    List list = config['rules'] ?? [];
    rules.clear();
    for (var element in list) {
      try {
        var rule = RequestRewriteRule.formJson(element);
        List list = element['items'] as List;
        List<RewriteItem> items = list.map((e) => RewriteItem.fromJson(e)).toList();
        await addRule(rule, items);
      } catch (e) {
        logger.e('加载请求重写配置失败 $element', error: e);
      }
    }
    flushRequestRewriteConfig();
  }

  /// 加载请求重写配置文件
  static Future<Map<String, dynamic>?> _loadRequestRewriteConfig() async {
    var home = await FileRead.homeDir();
    var file = File('${home.path}${Platform.pathSeparator}request_rewrite.json');
    var exits = await file.exists();
    if (!exits) {
      return null;
    }

    Map<String, dynamic> config = jsonDecode(await file.readAsString());
    logger.i('加载请求重写配置文件 [$file]');
    return config;
  }

  /// 保存请求重写配置文件
  Future<void> flushRequestRewriteConfig() async {
    var home = await FileRead.homeDir();
    var file = File('${home.path}${Platform.pathSeparator}request_rewrite.json');
    bool exists = await file.exists();
    if (!exists) {
      await file.create(recursive: true);
    }
    var json = jsonEncode(toJson());
    logger.i('刷新请求重写配置文件 ${file.path}');
    await SerialFileWriter.writeString(file, json);
  }

  ///添加规则
  Future<void> addRule(RequestRewriteRule rule, List<RewriteItem> items) async {
    final home = await FileRead.homeDir();

    String rewritePath = "${separator}rewrite$separator${RandomUtil.randomString(16)}.json";
    var file = File(home.path + rewritePath);
    await file.create(recursive: true);
    await SerialFileWriter.writeString(file, jsonEncode(items.map((e) => e.toJson()).toList()));
    rule.rewritePath = rewritePath;

    rules.add(rule);
    rewriteItemsCache[rule] = items;
  }

  ///更新规则
  Future<void> updateRule(int index, RequestRewriteRule rule, List<RewriteItem>? items) async {
    rewriteItemsCache.remove(rules[index]);
    final home = await FileRead.homeDir();
    rule.updatePathReg();
    rules[index] = rule;

    if (items == null) {
      return;
    }
    bool isExist = rule.rewritePath != null;
    if (rule.rewritePath == null) {
      String rewritePath = "${separator}rewrite$separator${RandomUtil.randomString(16)}.json";
      rule.rewritePath = rewritePath;
    }

    File file = File(home.path + rule.rewritePath!);
    if (!isExist) {
      await file.create(recursive: true);
    }

    await SerialFileWriter.writeString(file, jsonEncode(items.map((e) => e.toJson()).toList()));
    rewriteItemsCache[rule] = items;
  }

  Future<void> removeIndex(List<int> indexes) async {
    // 倒序删除：正序删除后，后面元素的下标会整体前移，删到的是错的规则甚至越界
    //（list.removeAt 抛 RangeError）。多选删除时用户会丢错规则。
    final targets = indexes.where((i) => i >= 0 && i < rules.length).toSet().toList()..sort();
    for (var pos = targets.length - 1; pos >= 0; pos--) {
      var rule = rules.removeAt(targets[pos]);
      rewriteItemsCache.remove(rule); //删除缓存
      if (rule.rewritePath != null) {
        File home = await FileRead.homeDir();
        try {
          await File(home.path + rule.rewritePath!).delete();
        } catch (e) {
          logger.e('删除请求重写配置文件失败 ${home.path + rule.rewritePath!}', error: e);
        }
        rule.rewritePath = null;
      }
    }
    // 以前删完不落盘：rules 只在内存里移除，重启后规则全部复活。
    await flushRequestRewriteConfig();
  }

  RequestRewriteRule getRequestRewriteRule(HttpRequest request, RuleType type) {
    var url = request.domainPath;
    for (var rule in rules) {
      if (rule.match(url, type: type, method: request.method) && rule.type == type) {
        return rule;
      }
    }

    return RequestRewriteRule(type: type, url: url);
  }

  RequestRewriteRule? getRewriteRule(String? url, List<RuleType> types) {
    if (url == null || !enabled) {
      return null;
    }
    for (var rule in rules) {
      if (rule.match(url) && types.contains(rule.type)) {
        return rule;
      }
    }
    return null;
  }

  /// 获取重写规则
  Future<List<RewriteItem>?> getRewriteItems(RequestRewriteRule rule) async {
    if (rewriteItemsCache.containsKey(rule)) {
      return rewriteItemsCache[rule]!;
    }
    if (rule.rewritePath == null) {
      return null;
    }

    final home = await FileRead.homeDir();
    List<RewriteItem> items = [];
    try {
      var json = await File(home.path + rule.rewritePath!).readAsString();
      List? list = jsonDecode(json);
      list?.forEach((element) => items.add(RewriteItem.fromJson(element)));
      rewriteItemsCache[rule] = items;
    } catch (e) {
      logger.e('加载请求重写配置文件失败 ${home.path + rule.rewritePath!}', error: e);
    }
    return items;
  }

  // ==================== Mock 场景合集 ====================

  /// 场景名统一归一化：去空白，null / 空 视为未归类
  static String _normalizeScenario(String? scenario) => scenario?.trim() ?? '';

  /// 已配置的 Mock 场景名（去重、按名称排序）
  List<String> get scenarios {
    var names = <String>{};
    for (var rule in rules) {
      var scenario = _normalizeScenario(rule.scenario);
      if (scenario.isNotEmpty) {
        names.add(scenario);
      }
    }
    return names.toList()..sort();
  }

  /// 未归入任何场景的规则数量
  int get unassignedCount => rules.where((rule) => _normalizeScenario(rule.scenario).isEmpty).length;

  /// 场景下的规则总数
  int scenarioTotal(String scenario) {
    return rules.where((rule) => _normalizeScenario(rule.scenario) == scenario).length;
  }

  /// 场景下已启用的规则数量
  int scenarioEnabledCount(String scenario) {
    return rules.where((rule) => _normalizeScenario(rule.scenario) == scenario && rule.enabled).length;
  }

  /// 一键启用 / 停用某个场景下的全部规则
  Future<void> setScenarioEnabled(String scenario, bool enabled) async {
    for (var rule in rules) {
      if (_normalizeScenario(rule.scenario) == scenario) {
        rule.enabled = enabled;
      }
    }
    await flushRequestRewriteConfig();
  }

  /// 只启用某个场景：该场景规则全部启用，其余规则（含未归类）全部停用
  Future<void> soloScenario(String scenario) async {
    enabled = true;
    for (var rule in rules) {
      rule.enabled = _normalizeScenario(rule.scenario) == scenario;
    }
    await flushRequestRewriteConfig();
  }

  /// 场景重命名：把规则从 from 迁移到 to
  Future<void> renameScenario(String from, String to) async {
    for (var rule in rules) {
      if (_normalizeScenario(rule.scenario) == from) {
        rule.scenario = to;
      }
    }
    await flushRequestRewriteConfig();
  }

  /// 移出分组：仅清空场景归属，规则本身保留
  Future<void> clearScenario(String scenario) async {
    for (var rule in rules) {
      if (_normalizeScenario(rule.scenario) == scenario) {
        rule.scenario = null;
      }
    }
    await flushRequestRewriteConfig();
  }

  Map<String, Object> toJson() {
    return {
      'enabled': enabled,
      'rules': rules.map((e) => e.toJson()).toList(),
    };
  }

  Future<Map<String, dynamic>> toFullJson() async {
    var rulesJson = [];
    for (var rule in rules) {
      var json = rule.toJson();
      json['items'] = await getRewriteItems(rule);
      rulesJson.add(json);
    }

    return {
      'enabled': enabled,
      'rules': rulesJson,
    };
  }
}
