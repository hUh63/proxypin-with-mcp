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
import 'dart:io';

import 'package:proxypin/network/components/manager/script_manager.dart';
import 'package:proxypin/network/mcp/mcp_server.dart';
import 'package:proxypin/network/mcp/script_workflow_engine.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/native/vd_script.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 定时任务动作的**公共执行器**。
///
/// 之前这份逻辑只写在「MCP 自动化」页面的 `_executeTaskDescriptor` 里，
/// 并且靠页面 `initState` 才注册给 [McpScheduler]。后果是：重启 App 后
/// 若用户没进过那个设置页，调度器里的任务到期时找不到执行器，
/// `_runTask` 一行 `logger.w` 就把任务跳过——**定时任务静默不执行**，
/// 而列表里任务还好好躺着。
///
/// 所以执行逻辑下沉到网络层，App 启动即注册，与 UI 是否打开无关。
class McpTaskExecutor {
  McpTaskExecutor._();

  /// 注册到 [McpScheduler]（幂等，重复调用无副作用）。
  static void install() => _installed = true;

  static bool _installed = false;

  static bool get installed => _installed;

  /// 执行一条动作描述（`mcp_tasks.json` 里持久化的结构）：
  /// `{type: 0 脚本 / 1 工具 / 2 工作流 / 3 Webhook / 4 虚拟屏脚本, name, script|tool|workflow|webhookUrl|vdScript}`
  static Future<void> run(Map<String, dynamic> desc) async {
    final type = desc['type'] is int ? desc['type'] as int : int.tryParse('${desc['type']}') ?? 1;
    final taskName = '${desc['name'] ?? ''}';
    try {
      switch (type) {
        case 0:
          await _runScript(taskName, '${desc['script'] ?? ''}');
        case 1:
          await _runTool(taskName, '${desc['tool'] ?? ''}');
        case 2:
          await _runWorkflow(taskName, desc['workflow']);
        case 3:
          await _postWebhook(taskName, '${desc['webhookUrl'] ?? ''}');
        case 4:
          // 虚拟屏自动化：后台把 App 投到隐藏屏上按脚本点/输入，手机前台不受影响
          await _runVirtualDisplayScript(taskName, '${desc['vdScript'] ?? ''}');
        default:
          logger.w('[$taskName] 未知的动作类型：$type');
          return;
      }
      logger.i('[$taskName] 定时任务动作执行完成 (type=$type)');
    } catch (e, s) {
      // 单个动作失败不能中断同任务里的后续动作（调度器循环里还有一层保护，
      // 这里再兜一次，避免异常冒到 Timer 回调里变成未捕获错误）。
      logger.e('[$taskName] 定时任务动作执行失败 (type=$type)', error: e, stackTrace: s);
    }
  }

  static Future<void> _runScript(String taskName, String name) async {
    if (name.isEmpty) return;
    final mgr = await ScriptManager.instance;
    for (final s in mgr.list) {
      if (s.name == name) {
        await mgr.runStandalone(s);
        return;
      }
    }
    logger.w('[$taskName] 脚本不存在：$name');
  }

  /// 跑一个已保存的虚拟屏脚本（名字来自「虚拟屏 → 自动化」里保存的列表）
  static Future<void> _runVirtualDisplayScript(String taskName, String scriptName) async {
    if (scriptName.isEmpty) {
      logger.w('[$taskName] 未指定虚拟屏脚本名');
      return;
    }
    String? body;
    try {
      final raw = await SharedPreferencesAsync().getString(VdScriptStore.key);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          final value = decoded[scriptName];
          body = value?.toString();
        }
      }
    } catch (e) {
      logger.w('[$taskName] 读取虚拟屏脚本失败', error: e);
    }
    if (body == null || body.trim().isEmpty) {
      logger.w('[$taskName] 虚拟屏脚本不存在：$scriptName');
      return;
    }
    final parsed = VdScript.parse(body);
    if (!parsed.ok) {
      logger.w('[$taskName] 虚拟屏脚本解析失败：${parsed.error}');
      return;
    }
    final result = await VdScriptRunner.run(parsed.steps);
    if (result.ok) {
      logger.i('[$taskName] 虚拟屏脚本 "$scriptName" 完成（${result.steps.length} 步）');
    } else {
      logger.w('[$taskName] 虚拟屏脚本 "$scriptName" 失败：${result.error}');
    }
  }

  static Future<void> _runTool(String taskName, String name) async {
    if (name.isEmpty) return;
    final res = await McpServer().executeTool(name, {});
    logger.i('[$taskName] 工具 $name 返回：$res');
  }

  static Future<void> _runWorkflow(String taskName, dynamic raw) async {
    if (raw is! Map) return;
    final wf = Map<String, dynamic>.from(raw);
    final name = '${wf['name'] ?? ''}';
    final wfId = '${wf['id'] ?? (name.isEmpty ? 'wf_${DateTime.now().millisecondsSinceEpoch}' : name)}';
    final engine = ScriptWorkflowEngine.instance;
    var registered = false;
    try {
      var target = engine.getWorkflow(wfId);
      if (target == null && name.isNotEmpty) {
        for (final w in engine.getWorkflows()) {
          if (w.name == name) {
            target = w;
            break;
          }
        }
      }
      if (target == null) {
        // 引擎的内存表只在「在页面上点过一次执行」时才有内容；
        // 定时任务重启后跑在后台，必须自己按持久化的定义注册一份。
        final nodes = (wf['nodes'] as List?)?.cast<Map<String, dynamic>>() ?? const [];
        if (nodes.isEmpty) {
          logger.w('[$taskName] 工作流没有节点，跳过：$name');
          return;
        }
        final built = ScriptWorkflow(
          id: wfId,
          name: name.isEmpty ? wfId : name,
          description: '${wf['description'] ?? ''}',
          nodes: nodes
              .map((n) => WorkflowNode(
                    id: '${n['id'] ?? ''}',
                    scriptId: '${n['scriptId'] ?? n['name'] ?? ''}',
                    scriptContent: '',
                    scriptType: '${n['scriptType'] ?? 'javascript'}',
                    dependencies: (n['dependencies'] as List?)?.map((e) => '$e').toList() ?? const [],
                    maxRetries: (n['maxRetries'] as num?)?.toInt() ?? 0,
                    continueOnError: n['continueOnError'] == true,
                  ))
              .where((n) => n.id.isNotEmpty)
              .toList(),
        );
        engine.registerWorkflow(built);
        registered = true;
        target = built;
      }
      if (!target.enabled) {
        logger.w('[$taskName] 工作流已禁用：${target.name}');
        return;
      }
      final ctx = await engine.executeWorkflow(target.id);
      logger.i('[$taskName] 工作流 ${target.name} 成功 ${ctx.successCount} 个节点');
    } finally {
      if (registered) engine.unregisterWorkflow(wfId);
    }
  }

  static Future<void> _postWebhook(String taskName, String url) async {
    if (!url.startsWith('http')) return;
    // App 自己就是代理：这里的 HttpClient 必须绕过自身代理链，
    // 否则开 VPN 抓包时 webhook 会被自己的代理拦下来（AI 分析也踩过同样的坑）。
    final client = HttpClient()..findProxy = ((_) => 'DIRECT');
    try {
      client.connectionTimeout = const Duration(seconds: 15);
      // 每一段都必须有超时：McpScheduler 的 _checkTasks 有防重入标记
      // （_checking），只要有一次 await 永远不回，这个标记就永远是 true，
      // **所有定时任务从此不再触发**，直到重启 App。
      final req = await client
          .postUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 15));
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({
        'task': taskName,
        'timestamp': DateTime.now().toIso8601String(),
      }));
      final res = await req.close().timeout(const Duration(seconds: 20));
      // drain 以前没有超时：对端回 chunked 又不结束（长轮询 / 隧道）时
      // 这里永远挂着，直接把调度器锁死。超时就当「响应读不完」，直接放弃。
      try {
        await res.drain<void>().timeout(const Duration(seconds: 5));
      } on TimeoutException {
        logger.w('[$taskName] Webhook 响应体读取超时，放弃等待');
      }
      logger.i('[$taskName] Webhook 响应：${res.statusCode}');
    } finally {
      client.close(force: true);
    }
  }
}
