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

import 'package:proxypin/network/bin/configuration.dart';
import 'package:proxypin/ui/component/multi_window_compat.dart';
import 'package:proxypin/ui/component/capture_plan_page.dart';
import 'package:proxypin/ui/component/log_viewer_page.dart';
import 'package:proxypin/ui/toolbox/js_restore_page.dart';
import 'package:proxypin/ui/toolbox/cert_check_page.dart';
import 'package:proxypin/ui/component/quic_sessions_page.dart';
import 'package:proxypin/ui/component/repeat_queue_page.dart';
import 'package:flutter/material.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/network/bin/server.dart';
import 'package:proxypin/network/components/manager/request_crypto_manager.dart';
import 'package:proxypin/network/components/manager/request_breakpoint_manager.dart';
import 'package:proxypin/network/components/manager/request_map_manager.dart';
import 'package:proxypin/network/components/manager/request_rewrite_manager.dart';
import 'package:proxypin/network/components/manager/rewrite_rule.dart';
import 'package:proxypin/network/components/manager/script_manager.dart';
import 'package:proxypin/network/http/connection_pool.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/mcp/mcp_rule_engine.dart';
import 'package:proxypin/network/mcp/mcp_server.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/ui/component/performance_dashboard.dart';
import 'package:proxypin/ui/desktop/setting/mcp_automation.dart';
import 'package:proxypin/network/components/request_breakpoint.dart';
import 'package:proxypin/ui/component/utils.dart';
import 'package:proxypin/ui/content/body.dart';
import 'package:proxypin/ui/content/panel.dart';
import 'package:proxypin/ui/desktop/debug/breakpoint_executor.dart';
import 'package:proxypin/ui/desktop/request/request_editor.dart';
import 'package:proxypin/ui/desktop/setting/request_rewrite.dart';
import 'package:proxypin/ui/desktop/setting/script.dart';
import 'package:proxypin/ui/toolbox/aes_page.dart';
import 'package:proxypin/utils/platform.dart';
import 'package:window_manager/window_manager.dart';

import '../desktop/setting/request_breakpoint.dart';
import '../desktop/setting/request_crypto.dart';
import '../desktop/setting/request_map.dart';
import '../mobile/setting/mcp_connection.dart';
import '../toolbox/cert_hash.dart';
import '../toolbox/encoder.dart';
import '../toolbox/js_run.dart';
import '../toolbox/json_viewer.dart';
import '../toolbox/qr_code_page.dart';
import '../toolbox/dir_diff_page.dart';
import '../toolbox/text_diff.dart';
import '../toolbox/text_editor.dart';
import '../toolbox/xml_viewer.dart';
import '../toolbox/regexp.dart';
import '../toolbox/timestamp.dart';
import '../toolbox/network_diagnostics.dart';
import '../toolbox/websocket_request.dart';

bool isMultiWindow = false;

///多窗口
Widget multiWindow(String windowId, Map<dynamic, dynamic> argument) {
  isMultiWindow = true;
  //请求编辑器
  if (argument['name'] == 'RequestEditor') {
    return RequestEditor(
        windowController: WindowController.fromWindowId(windowId),
        request: argument['request'] == null ? null : HttpRequest.fromJson(argument['request']));
  }

  //请求详情
  if (argument['name'] == 'RequestDetailPage') {
    return NetworkTabController(
      windowId: windowId,
      httpRequest: argument['request'] == null ? null : HttpRequest.fromJson(argument['request']),
      httpResponse: argument['response'] == null ? null : HttpResponse.fromJson(argument['response']),
    );
  }

  //请求体
  if (argument['name'] == 'HttpBodyWidget') {
    return HttpBodyWidget(
        windowController: WindowController.fromWindowId(windowId),
        httpMessage: HttpMessage.fromJson(argument['httpMessage']),
        inNewWindow: true,
        hideRequestRewrite: true);
  }
  //编码
  if (argument['name'] == 'EncoderWidget') {
    return EncoderWidget(
        type: EncoderType.nameOf(argument['type']),
        text: argument['text'],
        windowController: WindowController.fromWindowId(windowId));
  }
  //脚本
  if (argument['name'] == 'ScriptWidget') {
    return ScriptWidget(windowId: windowId);
  }
  //请求重写
  if (argument['name'] == 'RequestRewriteWidget') {
    return futureWidget(
        RequestRewriteManager.instance, (data) => RequestRewriteWidget(windowId: windowId, requestRewrites: data));
  }

  // 请求加密
  if (argument['name'] == 'RequestCryptoPage') {
    return futureWidget(RequestCryptoManager.instance, (data) => RequestCryptoPage(windowId: windowId, manager: data));
  }
  // 请求映射
  if (argument['name'] == 'RequestMapPage') {
    return RequestMapPage(windowId: windowId);
  }

  // 请求拦截
  if (argument['name'] == 'RequestBreakpointPage') {
    return futureWidget(
        RequestBreakpointManager.instance, (manager) => RequestBreakpointPage(windowId: windowId, manager: manager));
  }

  if (argument['name'] == 'QrCodePage') {
    return QrCodePage(windowId: windowId);
  }

  if (argument['name'] == 'JsonViewerPage') {
    return JsonViewerPage(windowId: windowId);
  }

  if (argument['name'] == 'XmlViewerPage') {
    return XmlViewerPage(windowId: windowId);
  }

  if (argument['name'] == 'TextDiffPage') {
    return TextDiffPage(windowId: windowId);
  }

  if (argument['name'] == 'DirDiffPage') {
    return DirDiffPage(windowId: windowId);
  }

  if (argument['name'] == 'TextEditorPage') {
    return TextEditorPage(windowId: windowId);
  }

  if (argument['name'] == 'CertHashPage') {
    return CertHashPage(windowId: windowId);
  }

  if (argument['name'] == 'JavaScript') {
    return JavaScript(windowId: windowId);
  }

  if (argument['name'] == 'RegExpPage') {
    return RegExpPage(windowId: windowId);
  }
  if (argument['name'] == 'TimestampPage') {
    return TimestampPage(windowId: windowId);
  }

  // QUIC 连接元数据（#489）
  if (argument['name'] == 'QuicSessionsPage') {
    return const QuicSessionsPage();
  }

  // 发送队列 / 重放任务（#715/#401）
  if (argument['name'] == 'RepeatQueuePage') {
    return const RepeatQueuePage();
  }

  // 网络诊断 / 连接自检
  if (argument['name'] == 'NetworkDiagnosticsPage') {
    return const NetworkDiagnosticsPage();
  }

  // 证书风险检测（弱 CA / 已知被攻破的 CA）
  if (argument['name'] == 'CertCheckPage') {
    return const CertCheckPage();
  }

  // 日志查看
  if (argument['name'] == 'LogViewerPage') {
    return const LogViewerPage();
  }

  // JS 还原（内置 jsrestore）
  if (argument['name'] == 'JsRestorePage') {
    return const JsRestorePage();
  }

  if (argument['name'] == 'CapturePlanPage') {
    return const CapturePlanPage();
  }

  if (argument['name'] == 'McpConnectionPage') {
    return const McpConnectionPage();
  }

  //性能监控
  if (argument['name'] == 'PerformanceDashboard') {
    return const PerformanceDashboard();
  }

  //MCP 自动化
  if (argument['name'] == 'McpAutomationWidget') {
    return const DesktopMcpAutomation();
  }

  if (argument['name'] == 'AesPage') {
    return AesPage(text: argument['text']);
  }

  //脚本日志
  if (argument['name'] == 'ScriptConsoleWidget') {
    return ScriptConsoleWidget(windowId: windowId);
  }

  if (argument['name'] == 'WebSocketRequestPage') {
    return WebSocketRequestPage(windowId: windowId);
  }

  if (argument['name'] == 'BreakpointExecutor') {
    return BreakpointExecutor(
      windowId: windowId,
      request: HttpRequest.fromJson(argument['request']),
      response: argument['response'] == null ? null : HttpResponse.fromJson(argument['response']),
      isResponse: argument['type'] == 'response',
      requestId: argument['requestId'],
    );
  }

  return const SizedBox();
}

enum Operation {
  add,
  update,
  delete,
  enabled,
  refresh,
  reorder;

  static Operation of(String name) {
    // name 来自跨窗口 IPC 参数，版本升级删改枚举值后旧窗口可能传来未知名字，
    // firstWhere 无 orElse 会抛 Bad state 并中断整条消息处理。
    return values.firstWhere((element) => element.name == name, orElse: () => refresh);
  }
}

class MultiWindow {
  static Function(String widgetName, Map<String, dynamic>? args)? onOpenWindow;

  /// 刷新请求重写
  static Future<void> invokeRefreshRewrite(Operation operation,
      {int? index, RequestRewriteRule? rule, List<RewriteItem>? items, bool? enabled, List<int>? order}) async {
    await DesktopMultiWindow.invokeMainWindowMethod("refreshRequestRewrite", {
      "enabled": enabled,
      "operation": operation.name,
      'index': index,
      'rule': rule?.toJson(),
      'items': items?.map((e) => e.toJson()).toList(),
      'order': order
    });
  }

  /// 只允许开一个实例的子窗口：已存在时聚焦而不是再开一个（上游 v1.4.0）。
  static const Set<String> _singletonWidgets = {
    'RequestRewriteWidget',
    'RequestMapPage',
    'RequestCryptoPage',
    'ScriptWidget',
    'RequestBreakpointPage',
    'ScriptConsoleWidget',
  };

  /// 正在创建中的单例窗口：createWindow 要启动新 engine，耗时数百毫秒，
  /// 期间原生窗口注册表里还查不到，连点会重复开。
  static final Set<String> _openingWidgets = {};

  /// 查找已存在的单例子窗口并前置。
  ///
  /// 窗口销毁后原生注册表可能短暂残留已注销 channel 的条目：focus 失败时跳过
  /// 继续扫描（异常中断循环会让已存在的单例窗口被重复创建），整体异常返回 null
  /// 由调用方回落到新建。
  static Future<WindowController?> _focusSingletonWindow(String widgetName) async {
    try {
      for (var window in await WindowController.getAll()) {
        String? name;
        try {
          var decoded = jsonDecode(window.arguments);
          if (decoded is Map<String, dynamic>) {
            name = decoded['name'] as String?;
          }
        } catch (_) {
          continue; // 主窗口等无 JSON 参数的窗口
        }
        if (name != widgetName) continue;
        try {
          // 用 show() 把已有窗口重新显示/前置（WindowController 无跨平台 focus()，
          // 原生侧也没实现 window_focus 方法）。
          await window.show();
          return window;
        } catch (e) {
          logger.d('skip focusing stale window ${window.windowId} (likely closed): $e');
          continue;
        }
      }
    } catch (e) {
      logger.w('focus singleton window $widgetName failed, fallback to create new: $e');
    }
    return null;
  }

  static Future<WindowController> openWindow(String title, String widgetName,
      {Size size = const Size(800, 680), Map<String, dynamic>? args}) async {
    if (Platform.isAndroid || Platform.isIOS) {
      onOpenWindow?.call(widgetName, args);
      return WindowController.fromWindowId('0'); // Dummy controller
    }

    // 单例子窗口：已存在则聚焦，正在创建则忽略本次点击
    if (_singletonWidgets.contains(widgetName)) {
      final existing = await _focusSingletonWindow(widgetName);
      if (existing != null) return existing;
      if (!_openingWidgets.add(widgetName)) {
        return WindowController.fromWindowId('0');
      }
    }

    var ratio = 1.0;
    if (Platform.isWindows) {
      ratio = WindowManager.instance.getDevicePixelRatio();
    }
    registerMethodHandler();
    final window = await DesktopMultiWindow.createWindow(jsonEncode(
      {'name': widgetName, ...?args},
    ));

    if (!Platform.isMacOS) {
      window.setTitle(title);
    }
    try {
      // 顺序很重要：先定尺寸再居中。反过来的话窗口按旧尺寸居中，尺寸一变
      // 就偏到右下角（Windows 高 DPI 下尤其明显，因为 ratio 让尺寸差一倍）。
      await window.setSize(Size(size.width * ratio, size.height * ratio));
      await window.center();
      await window.show();
    } finally {
      _openingWidgets.remove(widgetName);
    }

    return window;
  }

  static bool _refreshRewrite = false;

  static Future<void> _handleRefreshRewrite(Operation operation, Map<dynamic, dynamic> arguments) async {
    RequestRewriteManager requestRewrites = await RequestRewriteManager.instance;

    switch (operation) {
      case Operation.add:
      case Operation.update:
        var rule = RequestRewriteRule.formJson(arguments['rule']);
        List<dynamic>? list = arguments['items'] as List<dynamic>?;
        List<RewriteItem>? items = list?.map((e) => RewriteItem.fromJson(e)).toList();

        if (operation == Operation.add) {
          await requestRewrites.addRule(rule, items!);
        } else {
          await requestRewrites.updateRule(arguments['index'], rule, items);
        }
        break;
      case Operation.delete:
        var rule = requestRewrites.rules.removeAt(arguments['index']);
        requestRewrites.rewriteItemsCache.remove(rule); //删除缓存
        break;
      case Operation.enabled:
        requestRewrites.enabled = arguments['enabled'];
        break;
      case Operation.reorder:
        //order 为新的顺序：每个元素是规则在原列表中的下标
        var newOrder = (arguments['order'] as List<dynamic>).map((e) => e as int).toList();
        var oldRules = requestRewrites.rules;
        var reordered = newOrder.map((i) => oldRules[i]).toList();
        requestRewrites.rules
          ..clear()
          ..addAll(reordered);
        break;
      default:
        break;
    }

    if (_refreshRewrite) return;
    _refreshRewrite = true;
    Future.delayed(const Duration(milliseconds: 1000), () async {
      _refreshRewrite = false;
      requestRewrites.flushRequestRewriteConfig();
    });
  }
}

bool _registerHandler = false;

/// 主窗口管理器状态版本号：子窗口经 invokeMainWindowMethod 触发主窗口 reload 后递增，
/// 观察者（如工具栏快捷图标的启用态高亮）据此刷新（上游 v1.4.0）。
final ValueNotifier<int> managerStateVersion = ValueNotifier<int>(0);

/// 桌面端多窗口 注册方法处理器
void registerMethodHandler() {
  if (_registerHandler) {
    return;
  }
  _registerHandler = true;
  DesktopMultiWindow.setMethodHandler((call, fromWindowId) async {
    logger.d('${call.method} $fromWindowId');

    if (call.method == 'getProxyInfo') {
      return ProxyServer.current?.isRunning == true ? {'host': '127.0.0.1', 'port': ProxyServer.current!.port} : null;
    }

    // 供性能监控子窗口拉取主窗口的连接池统计（子窗口为独立 isolate，不共享单例）
    if (call.method == 'getPerformanceStats') {
      final stats = ConnectionPool.instance.getStats();
      stats['proxyRunning'] = ProxyServer.current?.isRunning == true;
      stats['proxyPort'] = ProxyServer.current?.port ?? 0;
      return stats;
    }

    // 供 MCP 自动化子窗口拉取主窗口 MCP 服务运行状态
    if (call.method == 'getMcpStatus') {
      final server = McpServer();
      return {'running': server.isRunning, 'port': server.port};
    }

    // 供 MCP 自动化子窗口开关主窗口 MCP 服务（子窗口为独立 isolate，其单例未运行）
    if (call.method == 'startMcp') {
      // 自动化页启动视为用户主动启用，先解锁 mcpEnabled，避免被总开关守护拒绝
      try {
        var config = await Configuration.instance;
        config.mcpEnabled = true;
      } catch (_) {}
      await McpServer().start();
      return {'running': McpServer().isRunning};
    }
    if (call.method == 'stopMcp') {
      await McpServer().stop();
      return {'running': McpServer().isRunning};
    }

    // 供 MCP 自动化子窗口将 MCP 协议请求代理到主窗口运行中的 McpServer
    //（子窗口为独立 isolate，其 McpServer 单例未运行）
    if (call.method == 'mcpSendRequest') {
      final method = call.arguments['method'] as String?;
      if (method == null) return null;
      final params = call.arguments['params'];
      return await McpServer()
          .sendRequest(method, params is Map ? Map<String, dynamic>.from(params) : null);
    }

    // 供 MCP 自动化子窗口通知主窗口重载已持久化的规则（使桌面端即时生效）
    if (call.method == 'refreshMcpRules') {
      await McpRuleEngine().loadRules();
      managerStateVersion.value++;
      return 'done';
    }

    // 供 MCP 自动化子窗口同步自定义 Roots 到主窗口 MCP 服务（roots/list 即时生效）
    if (call.method == 'refreshMcpRoots') {
      final roots = call.arguments?['roots'];
      if (roots is List) {
        McpServer().setRoots(roots.map((e) => Map<String, dynamic>.from(e as Map)).toList());
      }
      return 'done';
    }
    if (call.method == 'refreshRequestRewrite') {
      await MultiWindow._handleRefreshRewrite(Operation.of(call.arguments['operation']), call.arguments);
      managerStateVersion.value++;
      return 'done';
    }

    if (call.method == 'refreshScript') {
      await ScriptManager.instance.then((value) {
        return value.reloadScript();
      });
      managerStateVersion.value++;
      return 'done';
    }

    if (call.method == 'refreshRequestMap') {
      await RequestMapManager.instance.then((value) {
        return value.reloadConfig();
      });
      managerStateVersion.value++;
      return 'done';
    }

    if (call.method == 'refreshRequestCrypto') {
      await RequestCryptoManager.instance.then((value) {
        return value.reloadConfig();
      });
      managerStateVersion.value++;
      return 'done';
    }

    if (call.method == 'refreshRequestBreakpoint') {
      await RequestBreakpointManager.instance.then((value) {
        return value.load();
      });
      managerStateVersion.value++;
      return 'done';
    }

    if (call.method == 'registerConsoleLog') {
      ScriptManager.registerConsoleLog(fromWindowId);
      return "done";
    }

    if (call.method == 'resumeRequest') {
      var request = call.arguments['request'] == null
          ? null
          : HttpRequest.fromJson(jsonDecode(jsonEncode(call.arguments['request'])));
      RequestBreakpointInterceptor.instance.resumeRequest(call.arguments['requestId'], request);
      return 'done';
    }

    if (call.method == 'resumeResponse') {
      var response = call.arguments['response'] == null
          ? null
          : HttpResponse.fromJson(jsonDecode(jsonEncode(call.arguments['response'])));
      if (response != null) {
        response.requestId = call.arguments['requestId'];
      }
      RequestBreakpointInterceptor.instance.resumeResponse(call.arguments['requestId'], response);
      return 'done';
    }

    return 'done';
  });
}

///打开编码窗口
Future<void> encodeWindow(EncoderType type, BuildContext context, [String? text]) async {
  if (Platforms.isMobile()) {
    Navigator.of(context).push(MaterialPageRoute(builder: (context) => EncoderWidget(type: type, text: text)));
    return;
  }

  var ratio = 1.0;
  if (Platform.isWindows) {
    ratio = WindowManager.instance.getDevicePixelRatio();
  }
  final window = await DesktopMultiWindow.createWindow(jsonEncode(
    {'name': 'EncoderWidget', 'type': type.name, 'text': text},
  ));
  if (!context.mounted) return;
  await window.setTitle(AppLocalizations.of(context)!.encode);
  await window.setSize(Size(900 * ratio, 600 * ratio));
  await window.center();
  await window.show();
}

///打开 AES 窗口
Future<void> openAesWindow(BuildContext context, String text) async {
  if (Platforms.isMobile()) {
    Navigator.of(context).push(MaterialPageRoute(builder: (context) => AesPage(text: text)));
    return;
  }

  var ratio = 1.0;
  if (Platform.isWindows) {
    ratio = WindowManager.instance.getDevicePixelRatio();
  }
  final window = await DesktopMultiWindow.createWindow(jsonEncode(
    {'name': 'AesPage', 'text': text},
  ));
  await window.setTitle('AES');
  await window.setSize(Size(700 * ratio, 672 * ratio));
  await window.center();
  await window.show();
}

Future<void> openScriptConsoleWindow() async {
  var ratio = 1.0;
  if (Platform.isWindows) {
    ratio = WindowManager.instance.getDevicePixelRatio();
  }
  final window = await DesktopMultiWindow.createWindow(jsonEncode(
    {'name': 'ScriptConsoleWidget'},
  ));
  await window.setTitle('Script Console');
  await window.setSize(Size(900 * ratio, 650 * ratio));
  await window.center();
  await window.show();
}
