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

import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;
import '../../event/event_bus.dart';
import '../mcp/mcp_bridge.dart';
import '../http/http.dart';
import '../util/logger.dart';
import 'package:path_provider/path_provider.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import '../components/manager/script_manager.dart';
import 'package:proxypin/network/util/serial_file_writer.dart';

/// MCP 自动化任务触发器类型
enum AutomationTriggerType {
  onRequest,      // 当请求匹配条件时触发
  onResponse,    // 当响应匹配条件时触发
  onInterval,    // 按固定间隔触发
  onProxyStart,  // 代理启动时触发
  onProxyStop,   // 代理停止时触发
  manual;        // 手动触发

  String label(AppLocalizations loc) => switch (this) {
        AutomationTriggerType.onRequest => loc.mcpAutoTriggerRequestMatch,
        AutomationTriggerType.onResponse => loc.mcpAutoTriggerResponseMatch,
        AutomationTriggerType.onInterval => loc.mcpAutoTriggerInterval,
        AutomationTriggerType.onProxyStart => loc.mcpAutoTriggerProxyStart,
        AutomationTriggerType.onProxyStop => loc.mcpAutoTriggerProxyStop,
        AutomationTriggerType.manual => loc.mcpAutoTriggerManual,
      };
}

/// MCP 自动化任务动作类型
enum AutomationActionType {
  modifyRequest,      // 修改请求头/体
  modifyResponse,    // 修改响应头/体
  blockRequest,      // 拦截/阻止请求
  replayRequest,     // 重新发送请求
  exportData,        // 导出 HAR/JSON
  runScript,         // 执行 JavaScript/Dart 脚本
  sendNotification,  // 发送系统通知
  callWebhook;   // 调用外部 Webhook

  String label(AppLocalizations loc) => switch (this) {
        AutomationActionType.modifyRequest => loc.mcpAutoActionModifyRequest,
        AutomationActionType.modifyResponse => loc.mcpAutoActionModifyResponse,
        AutomationActionType.blockRequest => loc.mcpAutoActionBlockRequest,
        AutomationActionType.replayRequest => loc.mcpAutoActionReplayRequest,
        AutomationActionType.exportData => loc.mcpAutoActExportData,
        AutomationActionType.runScript => loc.mcpAutoActionScript,
        AutomationActionType.sendNotification => loc.mcpAutoActionSendNotification,
        AutomationActionType.callWebhook => loc.mcpAutoActionWebhook,
      };
}

/// MCP 自动化任务模型
class MCPAutomationTask {
  final String id;
  final String name;
  final String description;
  final AutomationTriggerType triggerType;
  final List<AutomationActionType> actions;
  final Map<String, dynamic> conditions;  // 触发条件
  final Map<String, dynamic> actionParams; // 动作参数
  final bool enabled;
  final int executionCount;
  final DateTime? lastExecutedAt;
  final DateTime createdAt;
  final DateTime updatedAt;

  MCPAutomationTask({
    required this.id,
    required this.name,
    this.description = '',
    required this.triggerType,
    required this.actions,
    this.conditions = const {},
    this.actionParams = const {},
    this.enabled = true,
    this.executionCount = 0,
    this.lastExecutedAt,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) : createdAt = createdAt ?? DateTime.now(),
       updatedAt = updatedAt ?? DateTime.now();

  /// 检查请求是否匹配条件
  ///
  /// 条件值来自 MCP 工具入参 / 持久化 JSON，类型并不可靠（用户可能写成 "80" 字符串、
  /// 或把 methods 写成逗号分隔字符串）。这里全部**宽容解析**，解析不出的条件按
  /// 「不匹配」处理 —— 不能用 `as String` / `as List` 强转：强转会在转发热路径上抛
  /// TypeError，外层 catch 只打一条日志，规则就此静默失效且没有任何提示。
  bool matchesRequest(Map<String, dynamic> request) {
    if (triggerType != AutomationTriggerType.onRequest) return false;

    // URL 匹配（子串匹配，空串视为不过滤）
    final urlCondition = conditions['urlPattern'];
    if (urlCondition != null) {
      final pattern = '$urlCondition'.trim();
      final url = request['url'];
      if (pattern.isNotEmpty && (url == null || !'$url'.contains(pattern))) return false;
    }

    // 方法匹配（支持 List，也兼容 "GET,POST" 这种写法）
    final methodsCondition = conditions['methods'];
    if (methodsCondition != null) {
      final List<String> allowed;
      if (methodsCondition is List) {
        allowed = methodsCondition.map((e) => '$e'.trim().toUpperCase()).toList();
      } else if (methodsCondition is String) {
        allowed = methodsCondition.split(',').map((e) => e.trim().toUpperCase()).toList();
      } else {
        // 配置本身坏掉时宁可不命中：若当成「不过滤」，用户写错一次条件就会
        // 意外拦下（或改写）全部请求。
        return false;
      }
      final method = request['method'];
      if (method == null || !allowed.contains('$method'.trim().toUpperCase())) return false;
    }

    // Header 匹配（头名大小写不敏感 —— HTTP 头本来就不区分大小写）
    final headersCondition = conditions['headers'];
    if (headersCondition != null) {
      if (headersCondition is! Map) return false;
      final reqHeaders = request['headers'];
      if (reqHeaders is! Map) return false;
      for (final entry in headersCondition.entries) {
        final actual = _headerValue(reqHeaders, '${entry.key}');
        if (actual == null || actual != '${entry.value}') return false;
      }
    }

    return true;
  }

  /// 取头部值：忽略大小写（先直接命中，再线性兜底）。
  static String? _headerValue(Map headers, String name) {
    final direct = headers[name];
    if (direct != null) return '$direct';
    final lower = name.toLowerCase();
    for (final entry in headers.entries) {
      if ('${entry.key}'.toLowerCase() == lower) return '${entry.value}';
    }
    return null;
  }

  /// 把任意条件值解析成 int；解析不出返回 null。
  static int? _asInt(dynamic value) {
    if (value is num) return value.toInt();
    return int.tryParse('$value'.trim());
  }

  /// 检查响应是否匹配条件（同样宽容解析，见 [matchesRequest] 的说明）
  bool matchesResponse(Map<String, dynamic> response) {
    if (triggerType != AutomationTriggerType.onResponse) return false;

    // 状态码匹配
    final statusCondition = conditions['statusCode'];
    if (statusCondition != null) {
      final expected = _asInt(statusCondition);
      if (expected != null && _asInt(response['statusCode']) != expected) return false;
    }

    // URL 匹配
    final urlCondition = conditions['urlPattern'];
    if (urlCondition != null) {
      final pattern = '$urlCondition'.trim();
      final url = response['url'];
      if (pattern.isNotEmpty && (url == null || !'$url'.contains(pattern))) return false;
    }

    return true;
  }

  MCPAutomationTask copyWith({
    String? name,
    String? description,
    AutomationTriggerType? triggerType,
    List<AutomationActionType>? actions,
    Map<String, dynamic>? conditions,
    Map<String, dynamic>? actionParams,
    bool? enabled,
    int? executionCount,
    DateTime? lastExecutedAt,
  }) {
    return MCPAutomationTask(
      id: id,
      name: name ?? this.name,
      description: description ?? this.description,
      triggerType: triggerType ?? this.triggerType,
      actions: actions ?? this.actions,
      conditions: conditions ?? this.conditions,
      actionParams: actionParams ?? this.actionParams,
      enabled: enabled ?? this.enabled,
      executionCount: executionCount ?? this.executionCount,
      lastExecutedAt: lastExecutedAt ?? this.lastExecutedAt,
      createdAt: createdAt,
      updatedAt: DateTime.now(),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'name': name,
      'description': description,
      'triggerType': triggerType.name,
      'actions': actions.map((a) => a.name).toList(),
      'conditions': conditions,
      'actionParams': actionParams,
      'enabled': enabled,
      'executionCount': executionCount,
      'lastExecutedAt': lastExecutedAt?.toIso8601String(),
      'createdAt': createdAt.toIso8601String(),
      'updatedAt': updatedAt.toIso8601String(),
    };
  }

  factory MCPAutomationTask.fromJson(Map<String, dynamic> json) {
    return MCPAutomationTask(
      id: json['id'] as String,
      name: json['name'] as String,
      description: json['description'] as String? ?? '',
      triggerType: AutomationTriggerType.values.firstWhere(
        (e) => e.name == json['triggerType'],
        orElse: () => AutomationTriggerType.manual,
      ),
      // 旧版本数据可能没有 actions 字段：用 `as List` 强转会直接抛异常，
      // 而 _loadTasks 的 catch 会 clear 全部任务 —— 一条坏数据清空整表。
      actions: ((json['actions'] as List?) ?? const [])
          .map((a) => AutomationActionType.values.firstWhere(
                (e) => e.name == a,
                orElse: () => AutomationActionType.runScript,
              ))
          .toList(),
      conditions: Map<String, dynamic>.from(json['conditions'] ?? {}),
      actionParams: Map<String, dynamic>.from(json['actionParams'] ?? {}),
      enabled: json['enabled'] as bool? ?? true,
      executionCount: json['executionCount'] as int? ?? 0,
      lastExecutedAt: json['lastExecutedAt'] != null
          ? DateTime.parse(json['lastExecutedAt'] as String)
          : null,
      createdAt: DateTime.parse(json['createdAt'] as String),
      updatedAt: DateTime.parse(json['updatedAt'] as String),
    );
  }
}

/// MCP 自动化任务管理器
class MCPAutomationManager {
  static final MCPAutomationManager _instance = MCPAutomationManager._internal();
  factory MCPAutomationManager() => _instance;
  MCPAutomationManager._internal();

  static const String _tasksKey = 'mcp_automation_tasks';

  final List<MCPAutomationTask> _tasks = [];
  bool _initialized = false;
  /// 任务表是否已从磁盘加载过（与 _initialized 区分：它不涉及 interval timer）
  bool _loaded = false;
  Timer? _intervalTimer;
  final Map<String, int> _taskLastExecuted = {}; // taskId -> lastExecutedTimestamp

  /// 初始化 - 从 SharedPreferences 加载任务
  Future<void> init() async {
    if (_initialized) {
      // 页面每次打开都会调 init()，离开时调 dispose() 停掉 interval timer。
      // 旧实现在这里直接 return：第二次打开任务页之后，interval 定时任务
      // 永久不再触发（只有重启 App 才会好）—— 任务列表看着还在，却再也不执行。
      // _startIntervalTimer() 自带 cancel，重复调用无副作用。
      _startIntervalTimer();
      return;
    }

    // SharedPreferences 在无 UI 环境（单测、后台 isolate）可能拿不到；
    // 加载失败不应该让调用方（请求转发链路）跟着炸。
    try {
      final prefs = await SharedPreferences.getInstance();
      await _loadTasks(prefs);
      _loaded = true;
    } catch (e) {
      logger.e('[MCP Automation] 加载任务失败', error: e);
    }
    _startIntervalTimer();
    _initialized = true;
  }

  /// 只加载任务表，不启动 interval timer。
  ///
  /// 事件入口（onRequest/onResponse/代理启停）用它做懒加载：冷启动后用户即使
  /// 没打开过「MCP 自动化任务」页，规则也应该生效。但定时轮询的 timer 仍由
  /// init()（页面打开时）负责，避免在无 UI 场景留下 pending timer。
  Future<void> _ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await _loadTasks(prefs);
    } catch (e) {
      // 保持 _loaded = true：否则每个请求都会重试一次失败的平台调用（刷日志 + 开销）。
      // 真正需要重试的场景由 init()（用户打开自动化页）负责。
      logger.e('[MCP Automation] 懒加载任务失败', error: e);
    }
  }

  /// 从 SharedPreferences 加载任务
  Future<void> _loadTasks(SharedPreferences prefs) async {
    final tasksJson = prefs.getString(_tasksKey);
    if (tasksJson != null && tasksJson.isNotEmpty) {
      try {
        final List<dynamic> decoded = jsonDecode(tasksJson);
        // 逐条解析：单条坏数据只跳过它，不要因为一条脏记录把整张任务表清空。
        final loaded = <MCPAutomationTask>[];
        for (final e in decoded) {
          try {
            loaded.add(MCPAutomationTask.fromJson(e as Map<String, dynamic>));
          } catch (err) {
            logger.w('[MCP Automation] 跳过无法解析的任务: $err');
          }
        }
        _tasks.clear();
        _tasks.addAll(loaded);
      } catch (e) {
        logger.e('[MCP Automation] 任务表解析失败，本次不加载（保留原内存数据）', error: e);
      }
    }
  }

  /// 保存任务到 SharedPreferences
  Future<void> _saveTasks(SharedPreferences prefs) async {
    final tasksJson = jsonEncode(_tasks.map((t) => t.toJson()).toList());
    await prefs.setString(_tasksKey, tasksJson);
  }

  /// 执行计数的落盘节流句柄（见 [_scheduleSaveTasks]）。
  Timer? _saveTasksDebounce;

  /// 把「执行次数 + 最后执行时间」的落盘合并成最多每 3 秒一次。
  ///
  /// 旧实现每次任务执行完都 `SharedPreferences.getInstance()` + 整表
  /// jsonEncode + 写盘。onRequest 类任务命中高频接口时（每秒几十次请求）
  /// 这等于每个请求都重写一遍任务表，转发链路被磁盘 IO 拖慢。
  /// 内存里的计数仍然立即更新，丢的只是最多 3 秒的统计。
  void _scheduleSaveTasks() {
    if (_saveTasksDebounce?.isActive == true) return;
    _saveTasksDebounce = Timer(const Duration(seconds: 3), () {
      _saveTasksDebounce = null;
      unawaited(_saveTasksNow());
    });
  }

  Future<void> _saveTasksNow() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await _saveTasks(prefs);
    } catch (e) {
      logger.w('[MCP Automation] 保存任务表失败', error: e);
    }
  }

  /// 立即落盘挂起的执行计数（如 App 进入后台时调用）。
  Future<void> flushPendingSave() async {
    if (_saveTasksDebounce?.isActive == true) {
      _saveTasksDebounce?.cancel();
      _saveTasksDebounce = null;
      await _saveTasksNow();
    }
  }

  /// 上一轮 tick 是否仍在执行：Timer.periodic 不会等上一轮结束，
  /// 慢任务会让检查叠加，同一任务被并发重复触发。
  bool _tickBusy = false;

  /// 正在执行的定时任务 id，跳过在飞任务（跨 tick 的重入保护）。
  final Set<String> _runningIntervalTasks = {};

  /// 启动定时任务检查器
  void _startIntervalTimer() {
    _intervalTimer?.cancel();
    _intervalTimer = Timer.periodic(const Duration(seconds: 10), (_) async {
      if (_tickBusy) return;
      _tickBusy = true;
      try {
        await _checkIntervalTasks();
      } finally {
        _tickBusy = false;
      }
    });
  }

  /// 从任务参数读取执行间隔。
  /// 旧实现是 `as int?`：持久化 JSON / 表单里若存成 "60" 或 60.0，
  /// 每次都抛 TypeError → 整轮检查中断，且排在它后面的 interval 任务
  /// 永远不会被执行（异常落在 Timer 回调里无人捕获）。
  int _intervalSecondsOf(MCPAutomationTask task) {
    final raw = task.actionParams['intervalSeconds'];
    final parsed = raw is num ? raw.toInt() : int.tryParse('$raw') ?? 60;
    if (parsed < 10) return 10;
    if (parsed > 86400) return 86400;
    return parsed;
  }

  /// 检查定时任务 - 实现定时任务逻辑
  Future<void> _checkIntervalTasks() async {
    final now = DateTime.now();
    // 先取快照：await _executeTask 期间用户可能 addTask/deleteTask，
    // 惰性迭代 _tasks 会抛 ConcurrentModificationError。
    final pending = _tasks
        .where((t) => t.enabled && t.triggerType == AutomationTriggerType.onInterval)
        .toList();
    for (final task in pending) {
      if (_runningIntervalTasks.contains(task.id)) continue;

      final intervalSeconds = _intervalSecondsOf(task);
      final lastExecuted = _taskLastExecuted[task.id] ?? 0;
      final elapsedSeconds = now.millisecondsSinceEpoch ~/ 1000 - lastExecuted;

      if (elapsedSeconds >= intervalSeconds) {
        logger.i('[MCP Automation] Executing interval task: ${task.name}');
        // 先记账再执行：写入放在 await 之后时，执行超过 10s 的任务
        // 在下一 tick 仍被判为「已到期」，会被重复执行。
        _taskLastExecuted[task.id] = now.millisecondsSinceEpoch ~/ 1000;
        _runningIntervalTasks.add(task.id);
        try {
          await _executeTask(task, {'interval': true, 'timestamp': now.millisecondsSinceEpoch});
        } finally {
          _runningIntervalTasks.remove(task.id);
        }
      }
    }
  }

  /// 获取所有任务
  List<MCPAutomationTask> get tasks => List.unmodifiable(_tasks);

  /// 获取启用的任务
  List<MCPAutomationTask> get enabledTasks => 
      _tasks.where((t) => t.enabled).toList();

  /// 添加任务
  Future<MCPAutomationTask> addTask({
    required String name,
    String description = '',
    required AutomationTriggerType triggerType,
    required List<AutomationActionType> actions,
    Map<String, dynamic> conditions = const {},
    Map<String, dynamic> actionParams = const {},
  }) async {
    final task = MCPAutomationTask(
      id: 'task_${DateTime.now().millisecondsSinceEpoch}',
      name: name,
      description: description,
      triggerType: triggerType,
      actions: actions,
      conditions: conditions,
      actionParams: actionParams,
    );
    
    _tasks.add(task);
    final prefs = await SharedPreferences.getInstance();
    await _saveTasks(prefs);
    
    return task;
  }

  /// 更新任务
  Future<bool> updateTask(String taskId, MCPAutomationTask updatedTask) async {
    final index = _tasks.indexWhere((t) => t.id == taskId);
    if (index == -1) return false;
    
    _tasks[index] = updatedTask;
    final prefs = await SharedPreferences.getInstance();
    await _saveTasks(prefs);
    
    return true;
  }

  /// 删除任务
  Future<bool> deleteTask(String taskId) async {
    final index = _tasks.indexWhere((t) => t.id == taskId);
    if (index == -1) return false;
    
    _tasks.removeAt(index);
    // 一并清掉「上次执行时间」，否则同 id 的任务被重建后会立刻触发一次。
    _taskLastExecuted.remove(taskId);
    final prefs = await SharedPreferences.getInstance();
    await _saveTasks(prefs);
    
    return true;
  }

  /// 切换任务启用状态
  Future<bool> toggleTask(String taskId) async {
    final index = _tasks.indexWhere((t) => t.id == taskId);
    if (index == -1) return false;
    
    final task = _tasks[index];
    _tasks[index] = task.copyWith(enabled: !task.enabled);
    final prefs = await SharedPreferences.getInstance();
    await _saveTasks(prefs);
    
    return true;
  }

  /// 手动执行任务
  Future<bool> executeTask(String taskId) async {
    final index = _tasks.indexWhere((t) => t.id == taskId);
    if (index == -1) return false;
    
    final task = _tasks[index];
    await _executeTask(task, {'manual': true});
    return true;
  }

  /// 重放请求复用的 HttpClient（原来每次 new 一个且不 close，fd 与连接持续泄漏）。
  io.HttpClient? _replayClient;
  static const Duration _replayTimeout = Duration(seconds: 15);

  io.HttpClient _getReplayClient() =>
      _replayClient ??= io.HttpClient()..idleTimeout = _replayTimeout;

  /// 检查请求匹配并执行自动化任务
  Future<List<String>> onRequest(Map<String, dynamic> request) async {
    // 冷启动后若用户没打开过「MCP 自动化任务」页，_tasks 一直是空的，规则不触发。
    // 这里发起一次后台懒加载 —— 但**绝不 await**：本方法在代理转发的关键路径上
    // （shouldBlockRequest 更是逐请求 await），同步等磁盘/平台通道会把整条链路卡住。
    // 代价只是最早的一两个请求看不到规则，之后即生效。
    unawaited(_ensureLoaded());
    final executedActions = <String>[];

    // 先取快照：_executeTask 里 await 期间用户可能增删改任务，
    // 直接迭代 _tasks 会抛 ConcurrentModificationError。
    for (final task in List<MCPAutomationTask>.from(_tasks)) {
      if (!task.enabled) continue;
      if (task.matchesRequest(request)) {
        await _executeTask(task, {'request': request});
        executedActions.add(task.id);
      }
    }

    return executedActions;
  }

  /// 检查是否存在命中该请求的「拦截请求」任务（onRequest 触发器 + blockRequest 动作）。
  /// 由转发管道在真实发出请求前调用，命中则短路返回拦截响应。
  Future<bool> shouldBlockRequest(Map<String, dynamic> request) async {
    // 后台懒加载，不等（转发链路上同步等 IO 会卡住所有请求）
    unawaited(_ensureLoaded());
    for (final task in List<MCPAutomationTask>.from(_tasks)) {
      if (!task.enabled) continue;
      if (task.triggerType != AutomationTriggerType.onRequest) continue;
      if (!task.actions.contains(AutomationActionType.blockRequest)) continue;
      if (task.matchesRequest(request)) return true;
    }
    return false;
  }

  /// 检查响应匹配并执行自动化任务
  Future<List<String>> onResponse(Map<String, dynamic> response) async {
    unawaited(_ensureLoaded());
    final executedActions = <String>[];

    for (final task in List<MCPAutomationTask>.from(_tasks)) {
      if (!task.enabled) continue;
      if (task.matchesResponse(response)) {
        await _executeTask(task, {'response': response});
        executedActions.add(task.id);
      }
    }
    
    return executedActions;
  }

  /// 代理启动时触发（onProxyStart 触发器）
  Future<List<String>> onProxyStart() async {
    return _triggerByType(AutomationTriggerType.onProxyStart, {'proxyStart': true});
  }

  /// 代理停止时触发（onProxyStop 触发器）
  Future<List<String>> onProxyStop() async {
    return _triggerByType(AutomationTriggerType.onProxyStop, {'proxyStop': true});
  }

  /// 按触发器类型执行任务
  Future<List<String>> _triggerByType(AutomationTriggerType type, Map<String, dynamic> context) async {
    // 代理启动/停止事件同样不依赖用户打开过自动化页，这里后台懒加载。
    unawaited(_ensureLoaded());
    final executedActions = <String>[];
    for (final task in enabledTasks) {
      if (task.triggerType == type) {
        await _executeTask(task, context);
        executedActions.add(task.id);
      }
    }
    return executedActions;
  }

  /// 执行任务
  Future<void> _executeTask(
    MCPAutomationTask task,
    Map<String, dynamic> context,
  ) async {
    for (final action in task.actions) {
      try {
        switch (action) {
          case AutomationActionType.modifyRequest:
            await _modifyRequest(task, context);
            break;
          case AutomationActionType.modifyResponse:
            await _modifyResponse(task, context);
            break;
          case AutomationActionType.blockRequest:
            await _blockRequest(task, context);
            break;
          case AutomationActionType.replayRequest:
            await _replayRequest(task, context);
            break;
          case AutomationActionType.exportData:
            await _exportData(task, context);
            break;
          case AutomationActionType.runScript:
            await _runScript(task, context);
            break;
          case AutomationActionType.sendNotification:
            await _sendNotification(task, context);
            break;
          case AutomationActionType.callWebhook:
            await _callWebhook(task, context);
            break;
        }
      } catch (e) {
        logger.e('[MCP Automation] Error executing action ${action.name} for task ${task.name}: $e');
      }
    }
    
    // 更新执行计数（内存立即生效，落盘走节流）
    final index = _tasks.indexWhere((t) => t.id == task.id);
    if (index != -1) {
      _tasks[index] = _tasks[index].copyWith(
        executionCount: _tasks[index].executionCount + 1,
        lastExecutedAt: DateTime.now(),
      );
      _scheduleSaveTasks();
    }
  }

  /// 实现修改请求逻辑
  Future<void> _modifyRequest(MCPAutomationTask task, Map<String, dynamic> context) async {
    final params = task.actionParams;
    final request = context['request'] as Map<String, dynamic>?;
    
    if (request == null) {
      logger.w('[MCP Automation] No request context for modifyRequest');
      return;
    }
    
    // 兼容两种键名（model 早先只用 id，转发管道现在传 requestId）
    final rawRequestId = request['requestId'] ?? request['id'];
    final requestId = rawRequestId == null ? '' : '$rawRequestId';
    if (requestId.isEmpty) return;
    
    final bridge = McpBridge();
    final httpRequest = bridge.getRequestById(requestId);
    if (httpRequest == null) {
      logger.w('[MCP Automation] Request not found: $requestId');
      return;
    }
    
    // 修改请求头（actionParams 来自工具入参/持久化 JSON，类型不可靠）
    final reqHeaderParams = params['headers'];
    if (reqHeaderParams is Map) {
      for (final entry in reqHeaderParams.entries) {
        httpRequest.headers.set('${entry.key}', '${entry.value}');
      }
      logger.i('[MCP Automation] Modified request headers for task: ${task.name}');
    }
    
    // 修改请求体
    final bodyParam = params['body'];
    if (bodyParam != null) {
      httpRequest.body = utf8.encode(bodyParam is String ? bodyParam : '$bodyParam');
      logger.i('[MCP Automation] Modified request body for task: ${task.name}');
    }
  }

  /// 实现修改响应逻辑
  Future<void> _modifyResponse(MCPAutomationTask task, Map<String, dynamic> context) async {
    final params = task.actionParams;
    final response = context['response'] as Map<String, dynamic>?;
    
    if (response == null) {
      logger.w('[MCP Automation] No response context for modifyResponse');
      return;
    }
    
    final rawRequestId = response['requestId'] ?? response['id'];
    final requestId = rawRequestId == null ? '' : '$rawRequestId';
    if (requestId.isEmpty) return;
    
    final bridge = McpBridge();
    final httpRequest = bridge.getRequestById(requestId);
    if (httpRequest?.response == null) {
      logger.w('[MCP Automation] Response not found for request: $requestId');
      return;
    }
    
    final httpResponse = httpRequest!.response!;
    
    // 修改响应头（同样宽容解析）
    final respHeaderParams = params['headers'];
    if (respHeaderParams is Map) {
      for (final entry in respHeaderParams.entries) {
        httpResponse.headers.set('${entry.key}', '${entry.value}');
      }
      logger.i('[MCP Automation] Modified response headers for task: ${task.name}');
    }
    
    // 修改响应体
    // 不用 `as String`：actionParams 来自工具入参/持久化 JSON，body 写成数字、
    // 对象（比如直接给一段 JSON 模板）时强转会抛 TypeError，被 _executeTask 的
    // 兜底 catch 吞成一条日志 —— 动作静默失效，用户以为「改了但没生效」。
    if (params.containsKey('body')) {
      final rawBody = params['body'];
      if (rawBody != null) {
        final body = rawBody is String ? rawBody : '$rawBody';
        httpResponse.body = utf8.encode(body);
        logger.i('[MCP Automation] Modified response body for task: ${task.name}');
      }
    }
    
    // 修改状态码（真实修改，此前写入占位值 custom 且丢弃了用户传入的 statusCode）
    if (params.containsKey('statusCode')) {
      final raw = params['statusCode'];
      final code = raw is int ? raw : int.tryParse(raw?.toString() ?? '');
      if (code != null && code >= 100 && code <= 599) {
        httpResponse.status = HttpStatus.newStatus(code, null);
        logger.i('[MCP Automation] Modified response status to $code for task: ${task.name}');
      } else {
        logger.w('[MCP Automation] Invalid statusCode: $raw');
      }
    }
  }

  /// 实现拦截请求逻辑
  Future<void> _blockRequest(MCPAutomationTask task, Map<String, dynamic> context) async {
    final request = context['request'] as Map<String, dynamic>?;
    
    if (request == null) {
      logger.w('[MCP Automation] No request context for blockRequest');
      return;
    }
    
    // 兼容两种键名（model 早先只用 id，转发管道现在传 requestId）
    final rawRequestId = request['requestId'] ?? request['id'];
    final requestId = rawRequestId == null ? '' : '$rawRequestId';
    if (requestId.isEmpty) return;
    
    final bridge = McpBridge();
    final httpRequest = bridge.getRequestById(requestId);
    if (httpRequest == null) {
      logger.w('[MCP Automation] Request not found: $requestId');
      return;
    }
    
    // 标记请求为已阻止
    httpRequest.attributes['blocked'] = true;
    httpRequest.attributes['blockedBy'] = task.name;
    logger.i('[MCP Automation] Blocked request for task: ${task.name}');
  }

  /// 实现重放请求逻辑
  Future<void> _replayRequest(MCPAutomationTask task, Map<String, dynamic> context) async {
    final request = context['request'] as Map<String, dynamic>?;
    
    if (request == null) {
      logger.w('[MCP Automation] No request context for replayRequest');
      return;
    }
    
    // 兼容两种键名（model 早先只用 id，转发管道现在传 requestId）
    final rawRequestId = request['requestId'] ?? request['id'];
    final requestId = rawRequestId == null ? '' : '$rawRequestId';
    if (requestId.isEmpty) return;
    
    final bridge = McpBridge();
    final httpRequest = bridge.getRequestById(requestId);
    if (httpRequest == null) {
      logger.w('[MCP Automation] Request not found: $requestId');
      return;
    }
    
    try {
      // 复用单例 HttpClient，并设置超时 + 排空响应体，避免连接与 fd 泄漏
      final client = _getReplayClient();
      final uri = Uri.parse(httpRequest.requestUrl);

      Future<void> doReplay() async {
        var ioRequest = await client.openUrl(httpRequest.methodLabel, uri);

        // 复制请求头
        httpRequest.headers.toMap().forEach((key, value) {
          ioRequest.headers.set(key, value);
        });

        // 设置请求体
        if (httpRequest.body != null && httpRequest.body!.isNotEmpty) {
          ioRequest.add(httpRequest.body!);
        }

        final response = await ioRequest.close();
        // drain 让连接回到 Keep-Alive 池，否则单例客户端会堆住未消费的响应
        await response.drain<void>();
        logger.i('[MCP Automation] Replayed request for task: ${task.name}, status: ${response.statusCode}');
      }

      await doReplay().timeout(_replayTimeout);
    } catch (e) {
      logger.e('[MCP Automation] Failed to replay request: $e');
    }
  }

  /// 实现导出数据逻辑
  Future<void> _exportData(MCPAutomationTask task, Map<String, dynamic> context) async {
    final params = task.actionParams;
    final rawFormat = params['format'];
    final exportFormat = rawFormat == null ? 'json' : '$rawFormat';
    final rawPath = params['path'];
    final exportPath = rawPath == null ? null : '$rawPath';
    
    final bridge = McpBridge();
    final requests = bridge.source;
    
    try {
      String content;
      String extension;
      
      if (exportFormat == 'har') {
        // 导出为 HAR 格式
        final harData = _generateHAR(requests);
        content = jsonEncode(harData);
        extension = 'har';
      } else {
        // 导出为 JSON 格式
        final jsonData = requests.map((req) => _requestToJson(req)).toList();
        content = jsonEncode(jsonData);
        extension = 'json';
      }
      
      // 保存到文件
      String filePath;
      if (exportPath != null && exportPath.isNotEmpty) {
        filePath = exportPath;
      } else {
        final dir = await getApplicationDocumentsDirectory();
        filePath = '${dir.path}/mcp_automation_export_${DateTime.now().millisecondsSinceEpoch}.$extension';
      }
      
      await SerialFileWriter.writeString(io.File(filePath), content);
      logger.i('[MCP Automation] Exported data to: $filePath for task: ${task.name}');
    } catch (e) {
      logger.e('[MCP Automation] Failed to export data: $e');
    }
  }

  /// 生成 HAR 格式数据
  Map<String, dynamic> _generateHAR(List<HttpRequest> requests) {
    return {
      'log': {
        'version': '1.2',
        'creator': {
          'name': 'ProxyPin MCP Automation',
          'version': '1.12.0',
        },
        'entries': requests.map((req) => _requestToHAREntry(req)).toList(),
      },
    };
  }

  /// 转换请求为 HAR 条目
  Map<String, dynamic> _requestToHAREntry(HttpRequest request) {
    return {
      'startedDateTime': request.requestTime.toIso8601String(),
      'time': request.response != null
          ? request.response!.responseTime.difference(request.requestTime).inMilliseconds
          : 0,
      'request': {
        'method': request.methodLabel.toUpperCase(),
        'url': request.requestUrl,
        'httpVersion': 'HTTP/1.1',
        'headers': request.headers.toMap().entries.map((e) => {
          'name': e.key,
          'value': e.value,
        }).toList(),
        'bodySize': request.body?.length ?? 0,
      },
      'response': request.response != null
          ? {
              'status': request.response!.status.code,
              'statusText': request.response!.status.reasonPhrase,
              'httpVersion': 'HTTP/1.1',
              'headers': request.response!.headers.toMap().entries.map((e) => {
                'name': e.key,
                'value': e.value,
              }).toList(),
              'bodySize': request.response!.body?.length ?? 0,
            }
          : {},
    };
  }

  /// 转换请求为 JSON
  Map<String, dynamic> _requestToJson(HttpRequest request) {
    return {
      'id': request.requestId,
      'url': request.requestUrl,
      'method': request.methodLabel.toUpperCase(),
      'statusCode': request.response?.status.code,
      'requestTime': request.requestTime.toIso8601String(),
      'responseTime': request.response?.responseTime.toIso8601String(),
    };
  }

  /// 实现执行脚本逻辑（通过 ScriptManager 真实执行）
  Future<void> _runScript(MCPAutomationTask task, Map<String, dynamic> context) async {
    final params = task.actionParams;
    final scriptType = params['scriptType'] as String? ?? 'javascript';
    final scriptCode = params['scriptCode'] as String?;
    final scriptPath = params['scriptPath'] as String?;
    final scriptName = params['scriptName'] as String?;

    if (scriptCode == null && scriptPath == null && scriptName == null) {
      logger.w('[MCP Automation] No script code, path or name provided');
      return;
    }

    try {
      // 优先按名称匹配 ScriptManager 注册脚本
      if (scriptName != null) {
        final mgr = await ScriptManager.instance;
        for (final s in mgr.list) {
          if (s.name == scriptName) {
            await mgr.runStandalone(s);
            logger.i('[MCP Automation] 通过 ScriptManager 执行脚本: $scriptName');
            return;
          }
        }
      }

      // 文件路径或内联代码
      String code;
      if (scriptCode != null && scriptCode.isNotEmpty) {
        code = scriptCode;
      } else if (scriptPath != null) {
        code = await io.File(scriptPath).readAsString();
      } else {
        return;
      }

      logger.i('[MCP Automation] Executing script for task: ${task.name}');

      // 根据脚本类型执行
      if (scriptType == 'dart') {
        // 项目无 Dart 运行时，内联 Dart 脚本无法执行：明确告知用户，避免静默失败
        logger.w('[MCP Automation] Dart 内联脚本不支持自动执行（无 Dart 运行时），请改用 JavaScript 或按名称引用已注册脚本');
        try {
          EventBus().publish(GenericEvent('notification', data: {
            'title': 'MCP Automation',
            'message': 'Dart 内联脚本不支持自动执行，请改用 JavaScript 脚本',
          }));
        } catch (_) {}
      } else {
        // JavaScript 脚本：通过 flutterJs 引擎执行
        await ScriptManager.flutterJsPool.run((flutterJs) async {
          await flutterJs.evaluateAsync(
            'var context = ${jsonEncode(context)}; $code\n  onRequest(context, {})');
          logger.i('[MCP Automation] JavaScript 脚本执行完成');
        });
      }
    } catch (e) {
      logger.e('[MCP Automation] Failed to run script: $e');
    }
  }

  /// 实现发送通知逻辑
  Future<void> _sendNotification(MCPAutomationTask task, Map<String, dynamic> context) async {
    final params = task.actionParams;
    final title = params['title'] as String? ?? 'MCP Automation';
    final message = params['message'] as String? ?? '任务执行完成：${task.name}';

    logger.i('[MCP Automation] Sending notification: $title - $message');

    // 通过 EventBus 发布通知事件，由桌面/移动端主界面订阅后展示 toast 通知。
    // 未订阅（如后台无界面）时仅记录日志，不抛异常。
    try {
      EventBus().publish(GenericEvent('notification', data: {'title': title, 'message': message}));
    } catch (e) {
      logger.e('[MCP Automation] Failed to send notification: $e');
    }
  }

  /// 实现调用 Webhook 逻辑
  /// Webhook 超时上限：没有超时的 http 请求会一直挂着，
  /// 让 onRequest/onResponse 的后续动作永远不执行（interval 任务还会一直占着在飞名额）。
  static const Duration _webhookTimeout = Duration(seconds: 15);

  Future<void> _callWebhook(MCPAutomationTask task, Map<String, dynamic> context) async {
    final params = task.actionParams;
    final rawUrl = params['webhookUrl'];
    final url = rawUrl == null ? '' : '$rawUrl'.trim();
    // method 之前声明了却完全没用，永远发 POST
    final rawMethod = params['method'];
    final method = (rawMethod == null ? 'POST' : '$rawMethod').trim().toUpperCase();
    final rawHeaders = params['headers'];
    final body = params['body'];

    if (url.isEmpty) {
      logger.w('[MCP Automation] No webhook URL provided');
      return;
    }

    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme) {
      logger.w('[MCP Automation] Invalid webhook URL: $url');
      return;
    }

    try {
      logger.i('[MCP Automation] Calling webhook: $url for task: ${task.name}');

      // 准备请求体
      String? bodyData;
      if (body is Map) {
        // 添加上下文信息
        final enrichedBody = Map<String, dynamic>.from(body);
        enrichedBody['taskName'] = task.name;
        enrichedBody['taskId'] = task.id;
        enrichedBody['timestamp'] = DateTime.now().toIso8601String();

        if (context.containsKey('request')) {
          enrichedBody['request'] = context['request'];
        }
        if (context.containsKey('response')) {
          enrichedBody['response'] = context['response'];
        }

        bodyData = jsonEncode(enrichedBody);
      } else if (body is String && body.isNotEmpty) {
        // 字符串 / 模板型 body 以前被整段丢掉（只认 Map），配置里写好的
        // 报文根本发不出去，而且没有任何日志。
        bodyData = body;
      } else if (body != null && body is! Map) {
        bodyData = '$body';
      }

      final request = http.Request(method, uri);
      // 只有「补过上下文的 Map 体」才一定是 JSON；字符串体（模板报文）不该被
      // 硬标成 application/json，用户仍可用 headers 覆盖。
      request.headers['Content-Type'] =
          body is Map ? 'application/json' : 'text/plain; charset=utf-8';
      if (rawHeaders is Map) {
        for (final entry in rawHeaders.entries) {
          request.headers['${entry.key}'] = '${entry.value}';
        }
      }
      if (bodyData != null) request.body = bodyData;

      final streamed = await request.send().timeout(_webhookTimeout);
      final response = await http.Response.fromStream(streamed).timeout(_webhookTimeout);
      logger.i('[MCP Automation] Webhook response: ${response.statusCode}');
    } catch (e) {
      logger.e('[MCP Automation] Failed to call webhook: $e');
    }
  }

  /// 清空所有任务
  Future<void> clearAllTasks() async {
    _tasks.clear();
    _taskLastExecuted.clear();
    final prefs = await SharedPreferences.getInstance();
    await _saveTasks(prefs);
  }

  /// 导出任务为 JSON
  Future<String> exportTasks() async {
    return jsonEncode(_tasks.map((t) => t.toJson()).toList());
  }

  /// 从 JSON 导入任务。
  ///
  /// 两处修正（原来都可能把用户的任务表弄丢）：
  /// 1. **先全部解析成功再替换**。以前是 `_tasks.clear()` 之后才逐条 `fromJson`，
  ///    一条坏数据抛异常 → 现有任务已经被清空、新任务又没进来，等于全丢；
  /// 2. 逐条容错：坏的那条跳过并记日志，其余照常导入。
  Future<bool> importTasks(String jsonStr) async {
    final parsed = <MCPAutomationTask>[];
    try {
      final decoded = jsonDecode(jsonStr);
      if (decoded is! List) return false;
      for (final e in decoded) {
        if (e is! Map) continue;
        try {
          parsed.add(MCPAutomationTask.fromJson(Map<String, dynamic>.from(e)));
        } catch (err) {
          logger.w('[MCP Automation] 跳过无效任务: $err');
        }
      }
    } catch (e) {
      logger.w('[MCP Automation] 任务 JSON 解析失败: $e');
      return false;
    }
    if (parsed.isEmpty) return false;
    _tasks
      ..clear()
      ..addAll(parsed);
    _taskLastExecuted.clear();
    final prefs = await SharedPreferences.getInstance();
    await _saveTasks(prefs);
    return true;
  }

  void dispose() {
    _intervalTimer?.cancel();
    // 页面关闭时把「执行计数落盘」的节流定时器一并收掉，否则它会在页面
    // 已经 dispose 之后再触发一次写盘（还钉着整个 manager 实例）。
    _saveTasksDebounce?.cancel();
    _saveTasksDebounce = null;
  }
}
