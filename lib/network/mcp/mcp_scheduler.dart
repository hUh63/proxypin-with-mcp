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
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/network/util/cron_expression.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/storage/path.dart';
import 'package:proxypin/native/wakelock.dart';
import 'package:proxypin/network/util/serial_file_writer.dart';

/// 无参数无返回值的回调类型
typedef VoidCallback = void Function();

/// 可序列化任务执行器：UI 层启动时注册一次。
/// 把"动作描述"(type+参数) 还原为真实执行，使定时任务可跨重启持久化。
typedef TaskActionExecutor = Future<void> Function(Map<String, dynamic> descriptor);

/// MCP 定时任务调度器
/// 支持一次性任务、每日重复任务和固定间隔任务，可持久化到 mcp_tasks.json
class McpScheduler {
  static final McpScheduler _instance = McpScheduler._internal();
  factory McpScheduler() => _instance;
  McpScheduler._internal();

  final List<ScheduledTask> _tasks = [];
  Timer? _checkTimer;

  /// 是否正在执行一轮检查（防重入，见 [_checkTasks]）
  bool _checking = false;
  TaskActionExecutor? _executor;

  /// 注册动作执行器（UI 层启动时调用一次）
  void setActionExecutor(TaskActionExecutor executor) => _executor = executor;

  /// 添加定时任务
  /// [action] 仅本会话即时触发（闭包不可序列化）；[actionDescriptor] 可持久化，
  /// 重启加载后由 [setActionExecutor] 注册的执行器触发。二者任一非空即可。
  ///
  /// [repeatMode] 重复方式：none 一次性 / daily 每天 / weekly 每周 / interval 固定间隔 / cron 表达式；
  /// [weekdays] weekly 模式选中的星期（1=周一 ... 7=周日）；
  /// [repeatCount] 重复次数，null 表示无限重复。
  void scheduleTask({
    required String name,
    required DateTime executeAt,
    VoidCallback? action,
    Map<String, dynamic>? actionDescriptor,
    List<Map<String, dynamic>>? actions,
    bool repeatDaily = false,
    String repeatMode = 'none',
    int? repeatCount,
    int? intervalMinutes,
    List<int>? weekdays,
    String? cronExpression,
  }) {
    // 上限保护：任务表是整个 JSON 一次性落盘的，没有上限时重复添加
    // （UI 误点 / 脚本循环）会让 mcp_tasks.json 无限增长，每 10 秒一次
    // 全量 jsonEncode + 写盘也跟着变慢。
    if (_tasks.length >= maxTasks) {
      logger.w('定时任务数量已达上限 $maxTasks，忽略新增：$name');
      return;
    }
    // 兼容旧参数：未显式指定 repeatMode 时按 repeatDaily 推断
    final mode = (repeatMode == 'none' && repeatDaily) ? 'daily' : repeatMode;
    final task = ScheduledTask(
      name: name,
      executeAt: executeAt,
      action: action,
      actionDescriptor: actionDescriptor,
      actions: actions,
      repeatMode: mode,
      repeatCount: repeatCount,
      intervalMinutes: intervalMinutes,
      weekdays: weekdays,
      cronExpression: cronExpression,
    );
    _tasks.add(task);
    logger.i('添加定时任务：$name，动作数：${task.actionList.length}，执行时间：$executeAt，'
        '模式：$mode，次数：${repeatCount ?? '无限'}');

    _startCheckTimer();
  }

  /// 任务表条数上限（内存 + mcp_tasks.json 共用）。
  static const int maxTasks = 200;

  /// 启动检查定时器
  void _startCheckTimer() {
    if (_checkTimer != null && _checkTimer!.isActive) return;

    _checkTimer = Timer.periodic(const Duration(seconds: 10), (_) => _checkTasks());
    logger.d('定时任务检查器已启动');
  }

  /// 没有任务时停掉 10 秒周期的检查器。
  ///
  /// 周期定时器一旦启动就再也不会停：任务全部跑完/被取消之后它仍然每 10 秒
  /// 醒一次（手机上就是一次不会停的唤醒），而这个类没有任何别的收尾路径。
  /// 空表时取消；[scheduleTask] / [loadTasks] 会再把它拉起来。
  void _stopCheckTimerIfIdle() {
    if (_tasks.isNotEmpty) return;
    _checkTimer?.cancel();
    _checkTimer = null;
    logger.d('定时任务检查器已停止（无任务）');
  }

  /// 检查并执行到期的任务。
  ///
  /// 必须防重入：`Timer.periodic` 不会等 async 回调结束，而任务的 [executeAt] 要等
  /// 本轮 `await _runTask(...)` 之后才推进 —— 动作耗时超过 10 秒（webhook、导出、
  /// 批量重放、脚本）时，下一轮 tick 会把**同一个任务**再执行一遍：webhook 重复调用、
  /// HAR 重复导出、executedCount 跳变并把还没跑完的重复任务提前结束。
  Future<void> _checkTasks() async {
    if (_checking) {
      return;
    }
    _checking = true;
    try {
      await _runDueTasks();
    } finally {
      _checking = false;
    }
  }

  Future<void> _runDueTasks() async {
    final now = DateTime.now();

    // 遍历期间 await _runTask（可能是一次很长的网络调用）；用户此刻新增/取消任务
    // 会修改同一个 List，直接遍历会抛 ConcurrentModificationError。先取快照。
    for (final task in List.of(_tasks)) {
      if (task.isCancelled) continue;

      if (now.isAfter(task.executeAt) || now.isAtSameMomentAs(task.executeAt)) {
        // 任务到期，执行
        var ok = true;
        try {
          logger.i('执行定时任务：${task.name}');
          await _runTask(task);
        } catch (e) {
          // 动作自己抛异常（闭包里的运行时错误、唤醒锁申请失败等）。
          // **不能**就此跳过下面的「推进调度」：executeAt 会永远留在过去，
          // 10 秒后的下一轮 tick 又判定它到期 → 同一个失败动作每 10 秒重试一次，
          // 永不停止（webhook 把对端打爆、HAR 反复写盘）。
          ok = false;
          logger.e('执行定时任务 ${task.name} 失败', error: e);
        }
        task.lastExecuted = now;
        // 失败不计入 executedCount：repeatCount 是「成功执行 N 次」的语义，
        // 失败会按时钟的下一个周期重试，而不是吃掉配额。
        if (ok) task.executedCount++;

        // 计算下一次执行时间 / 是否结束
        if (task.repeatMode == 'daily') {
          // 设置为明天的同一时间
          task.executeAt = DateTime(
            now.year,
            now.month,
            now.day + 1,
            task.executeAt.hour,
            task.executeAt.minute,
            task.executeAt.second,
          );
          logger.d('定时任务 ${task.name} 下次执行时间：${task.executeAt}');
        } else if (task.repeatMode == 'weekly' && task.weekdays.isNotEmpty) {
          // 从明天开始找第一个选中的星期
          var next = DateTime(now.year, now.month, now.day + 1, task.executeAt.hour, task.executeAt.minute,
              task.executeAt.second);
          for (int i = 0; i < 8; i++) {
            if (task.weekdays.contains(next.weekday)) break;
            next = next.add(const Duration(days: 1));
          }
          task.executeAt = next;
          logger.d('定时任务 ${task.name} 下次执行时间：${task.executeAt}');
        } else if (task.repeatMode == 'interval' && task.intervalMinutes != null && task.intervalMinutes! > 0) {
          task.executeAt = now.add(Duration(minutes: task.intervalMinutes!));
          logger.d('定时任务 ${task.name} 下次执行时间：${task.executeAt}');
        } else if (task.repeatMode == 'cron' && task.cronExpression != null) {
          // Cron 表达式：计算下一个匹配时间；解析失败则结束任务
          final next = CronExpression(task.cronExpression!).next(now);
          if (next == null) {
            task.isCancelled = true;
            logger.w('定时任务 ${task.name} Cron 表达式无效：${task.cronExpression}');
          } else {
            task.executeAt = next;
            logger.d('定时任务 ${task.name} 下次执行时间：${task.executeAt}');
          }
        } else {
          task.isCancelled = true;
          logger.d(ok ? '一次性任务 ${task.name} 已完成' : '一次性任务 ${task.name} 执行失败，不再重试');
        }

        // 达到重复次数上限则结束
        if (!task.isCancelled && task.repeatCount != null && task.executedCount >= task.repeatCount!) {
          task.isCancelled = true;
          logger.i('定时任务 ${task.name} 已完成全部 ${task.repeatCount} 次执行');
        }

        // 两个分支原本都是 await saveTasks()（死代码）。合并成一次：
        // lastExecuted / executedCount / 下一次 executeAt 都需要落盘。
        try {
          await saveTasks();
        } catch (e) {
          logger.e('保存定时任务失败', error: e);
        }
      }
    }

    // 清理已取消的任务
    _tasks.removeWhere((task) => task.isCancelled);
    // 任务表空了就把周期检查器停掉（否则空转的 10 秒唤醒会一直持续到进程退出）
    _stopCheckTimerIfIdle();
  }

  /// 执行单个任务：优先闭包，否则按顺序跑动作列表。
  ///
  /// 多动作时**逐个串行**执行，单个动作失败只记日志、不打断后面的动作 ——
  /// 定时任务里「发通知 + 导出 + 调工具」这类组合不该因为第一步失败就整体停摆。
  Future<void> _runTask(ScheduledTask task) async {
    if (task.action != null) {
      task.action!();
      return;
    }
    final list = task.actionList;
    if (list.isEmpty) return;
    if (_executor == null) {
      logger.w('任务 ${task.name} 有动作描述但未注册执行器，跳过');
      return;
    }
    // 定时任务执行期间持有唤醒锁（issue #1062），结束后释放
    await TaskWakeLock.acquire();
    try {
      for (var i = 0; i < list.length; i++) {
        try {
          await _executor!(list[i]);
        } catch (e, st) {
          logger.e('任务 ${task.name} 的第 ${i + 1}/${list.length} 个动作执行失败', error: e, stackTrace: st);
        }
      }
    } finally {
      await TaskWakeLock.release();
    }
  }

  /// 取消所有任务
  Future<void> cancelAll() async {
    _checkTimer?.cancel();
    _checkTimer = null;
    _tasks.clear();
    // 必须落盘：否则下次启动 loadTasks() 会把已取消的 daily/weekly/interval/cron
    // 任务重新读回来，「取消」形同虚设。
    await saveTasks();
    logger.i('已取消所有定时任务');
  }

  /// 取消单个定时任务（按名称，避免误删全部）
  Future<void> cancelTask(String name) async {
    for (final task in _tasks) {
      if (task.name == name && !task.isCancelled) {
        task.isCancelled = true;
      }
    }
    _tasks.removeWhere((task) => task.isCancelled);
    // 同上：只改内存不落盘，重启后任务会复活。
    await saveTasks();
    logger.i('已取消定时任务：$name');
  }

  /// 获取任务列表
  List<ScheduledTask> get tasks => List.unmodifiable(_tasks);

  /// 持久化（仅持久化带动作描述的任务，闭包无法序列化）
  Future<void> saveTasks() async {
    try {
      final file = await Paths.getPath('mcp_tasks.json');
      final data = _tasks
          .where((t) => t.actionList.isNotEmpty && !t.isCancelled)
          .map((t) => t.toJson())
          .toList();
      await SerialFileWriter.writeString(file, jsonEncode(data));
    } catch (e, st) {
      logger.e('保存定时任务失败', error: e, stackTrace: st);
    }
  }

  /// 启动时加载持久化任务（动作描述 → 由执行器触发）
  Future<void> loadTasks() async {
    try {
      final file = await Paths.getPath('mcp_tasks.json');
      if (!await file.exists()) return;
      final content = await file.readAsString();
      if (content.trim().isEmpty) return;
      final decoded = jsonDecode(content);
      if (decoded is! List) {
        logger.w('定时任务配置不是数组，忽略');
        _startCheckTimer();
        return;
      }
      final now = DateTime.now();
      for (final e in decoded) {
        if (e is! Map) {
          continue;
        }
        final ScheduledTask t;
        try {
          // 一条坏记录不能带走整份任务列表（以前整段 try，一条类型错误就
          // 让后面的任务全部不加载、检查定时器也不启动）
          t = ScheduledTask.fromJson(Map<String, dynamic>.from(e));
        } catch (err) {
          logger.w('跳过无法解析的定时任务: $err');
          continue;
        }
        if (t.isCancelled) continue;
        final isRepeating = t.repeatMode != 'none';
        // 重复任务过期（应用停用一段时间后）推进到下一个执行点，避免永不执行；
        // cron 解析失败或一次性任务过期则丢弃
        if (isRepeating && t.executeAt.isBefore(now)) {
          DateTime? next;
          switch (t.repeatMode) {
            case 'daily':
              next = DateTime(now.year, now.month, now.day, t.executeAt.hour, t.executeAt.minute, t.executeAt.second);
              if (!next.isAfter(now)) next = next.add(const Duration(days: 1));
              break;
            case 'weekly':
              if (t.weekdays.isNotEmpty) {
                next = DateTime(now.year, now.month, now.day, t.executeAt.hour, t.executeAt.minute);
                for (int i = 0; i < 9; i++) {
                  if (t.weekdays.contains(next!.weekday) && next.isAfter(now)) break;
                  next = next.add(const Duration(days: 1));
                }
              }
              break;
            case 'interval':
              next = now.add(Duration(minutes: t.intervalMinutes ?? 30));
              break;
            case 'cron':
              next = t.cronExpression == null ? null : CronExpression(t.cronExpression!).next(now);
              break;
          }
          if (next == null || !next.isAfter(now)) continue;
          t.executeAt = next;
        } else if (!t.repeatDaily && t.executeAt.isBefore(now)) {
          // 一次性任务已过期
          continue;
        }
        _tasks.add(t);
      }
      logger.i('已加载 ${_tasks.length} 个持久化定时任务');
    } catch (e, st) {
      logger.e('加载定时任务失败', error: e, stackTrace: st);
    } finally {
      // 无论加载成功与否都要启动检查器：否则一次读取失败之后所有定时任务永久停摆。
      // 但真的一个任务都没有时不必起（空转的周期唤醒见 [_stopCheckTimerIfIdle]）。
      if (_tasks.isNotEmpty) {
        _startCheckTimer();
      } else {
        _stopCheckTimerIfIdle();
      }
    }
  }
}

/// 定时任务
class ScheduledTask {
  final String name;
  DateTime executeAt;
  final VoidCallback? action; // 本会话闭包（不持久化）
  final Map<String, dynamic>? actionDescriptor; // 可序列化动作描述（单动作，旧字段）

  /// 可序列化的动作列表：一次到期可依次执行多个动作。
  final List<Map<String, dynamic>> actions;

  /// 重复方式：none 一次性 / daily 每天 / weekly 每周 / interval 固定间隔 / cron 表达式
  final String repeatMode;

  /// cron 模式的表达式（分 时 日 月 星期）
  final String? cronExpression;

  /// 重复次数上限，null 表示无限（仅 daily/weekly/interval 模式有效）
  final int? repeatCount;

  /// interval 模式的间隔分钟数
  final int? intervalMinutes;

  /// weekly 模式选中的星期（1=周一 ... 7=周日）
  final List<int> weekdays;

  DateTime? lastExecuted;
  int executedCount = 0;
  bool isCancelled = false;

  /// 兼容旧字段：是否每日重复
  bool get repeatDaily => repeatMode == 'daily';

  ScheduledTask({
    required this.name,
    required this.executeAt,
    this.action,
    this.actionDescriptor,
    List<Map<String, dynamic>>? actions,
    String repeatMode = 'none',
    this.repeatCount,
    this.intervalMinutes,
    List<int>? weekdays,
    this.lastExecuted,
    bool repeatDaily = false,
    this.cronExpression,
  })  : actions = actions ?? const [],
        repeatMode = (repeatMode == 'none' && repeatDaily) ? 'daily' : repeatMode,
        weekdays = weekdays ?? const [];

  /// 本次到期实际要执行的动作序列。
  ///
  /// 新格式优先用 [actions]；只有旧数据（仅带 `action` 字段）才回退成单元素列表。
  List<Map<String, dynamic>> get actionList =>
      actions.isNotEmpty ? actions : (actionDescriptor != null ? [actionDescriptor!] : const []);

  Map<String, dynamic> toJson() => {
        'name': name,
        'executeAt': executeAt.toIso8601String(),
        'repeatMode': repeatMode,
        'repeatDaily': repeatDaily, // 兼容旧版本读取
        if (repeatCount != null) 'repeatCount': repeatCount,
        if (intervalMinutes != null) 'intervalMinutes': intervalMinutes,
        if (weekdays.isNotEmpty) 'weekdays': weekdays,
        if (cronExpression != null) 'cronExpression': cronExpression,
        'executedCount': executedCount,
        if (actions.isNotEmpty) 'actions': actions,
        if (actionDescriptor != null) 'action': actionDescriptor,
        if (lastExecuted != null) 'lastExecuted': lastExecuted!.toIso8601String(),
      };

  factory ScheduledTask.fromJson(Map<String, dynamic> json) {
    // 兼容旧版本：仅 repeatDaily 字段
    final String mode;
    if (json['repeatMode'] is String) {
      mode = json['repeatMode'] as String;
    } else {
      mode = json['repeatDaily'] == true ? 'daily' : 'none';
    }
    final task = ScheduledTask(
      name: json['name'] as String,
      executeAt: DateTime.parse(json['executeAt'] as String),
      actionDescriptor: json['action'] as Map<String, dynamic>?,
      actions: (json['actions'] as List?)
          ?.whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList(growable: false),
      repeatMode: mode,
      repeatCount: json['repeatCount'] is int ? json['repeatCount'] as int : null,
      intervalMinutes: json['intervalMinutes'] is int ? json['intervalMinutes'] as int : null,
      weekdays: (json['weekdays'] as List?)?.whereType<int>().toList(),
      lastExecuted: json['lastExecuted'] == null ? null : DateTime.tryParse(json['lastExecuted'] as String),
      cronExpression: json['cronExpression'] as String?,
    );
    task.executedCount = json['executedCount'] is int ? json['executedCount'] as int : 0;
    return task;
  }

  /// 重复方式描述（供 UI 展示）
  String repeatLabel(AppLocalizations loc) {
    final weekdayNames = {
      1: loc.mcpSchedMon,
      2: loc.mcpSchedTue,
      3: loc.mcpSchedWed,
      4: loc.mcpSchedThu,
      5: loc.mcpSchedFri,
      6: loc.mcpSchedSat,
      7: loc.mcpSchedSun,
    };
    switch (repeatMode) {
      case 'daily':
        final rc = repeatCount;
        return rc == null ? loc.mcpSchedDaily : loc.mcpSchedDailyCount(rc);
      case 'weekly':
        final days = weekdays.map((w) => weekdayNames[w] ?? '$w').join(loc.mcpSchedWeekdaySep);
        final rc = repeatCount;
        return rc == null ? loc.mcpSchedWeekly(days) : loc.mcpSchedWeeklyCount(days, rc);
      case 'interval':
        final m = intervalMinutes ?? 0;
        final rc = repeatCount;
        return rc == null ? loc.mcpSchedInterval(m) : loc.mcpSchedIntervalCount(m, rc);
      case 'cron':
        return 'Cron: ${cronExpression ?? ''}';
      default:
        return loc.mcpSchedOnce;
    }
  }

  @override
  String toString() {
    return 'ScheduledTask(name: $name, executeAt: $executeAt, repeatMode: $repeatMode, weekdays: $weekdays, repeatCount: $repeatCount)';
  }
}
