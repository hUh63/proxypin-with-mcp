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
import 'dart:io';
import 'dart:typed_data';

import 'package:proxypin/network/bin/configuration.dart';
import 'package:proxypin/network/util/root_proxy.dart';
import 'package:proxypin/network/components/hosts.dart';
import 'package:proxypin/network/components/interceptor.dart';
import 'package:proxypin/network/components/network_condition.dart';
import 'package:proxypin/network/components/report_server_interceptor.dart';
import 'package:proxypin/network/components/anti_cache_interceptor.dart';
import 'package:proxypin/network/components/request_block.dart';
import 'package:proxypin/network/components/request_rewrite.dart';
import 'package:proxypin/network/components/script.dart';
import 'package:proxypin/network/components/ws_traffic_server.dart';
import 'package:proxypin/network/handle/http_proxy_handle.dart';
import 'package:proxypin/network/mcp/mcp_automation_manager.dart';
import 'package:proxypin/network/util/quic/quic_probe.dart';
import 'package:proxypin/network/mcp/mcp_event_automation.dart';
import 'package:proxypin/network/mcp/mcp_scheduler.dart';
import 'package:proxypin/network/mcp/mcp_task_executor.dart';
import 'package:proxypin/network/mcp/mcp_rule_engine.dart';
import 'package:proxypin/network/mcp/script_workflow_engine.dart';
import 'package:proxypin/network/reverse/reverse_proxy.dart';
import 'package:proxypin/network/reverse/reverse_proxy_server.dart';
import 'package:proxypin/network/components/manager/client_cert_manager.dart';
import 'package:proxypin/network/components/manager/script_manager.dart';
import 'package:proxypin/network/components/js/script_engine.dart';
import 'package:proxypin/network/util/crts.dart';
import 'package:proxypin/utils/platform.dart';
import 'package:proxypin/utils/share_devices.dart';

import '../components/request_map.dart';
import '../http/codec.dart';
import '../channel/network.dart';
import '../util/capture_body_limiter.dart';
import '../util/logger.dart';
import '../util/system_proxy.dart';
import '../util/windows_takeover.dart';
import 'listener.dart';
import 'package:proxypin/network/mcp/mcp_bridge.dart';
import 'package:proxypin/network/components/request_breakpoint.dart';

Future<void> main() async {
  var configuration = await Configuration.instance;
  ProxyServer(configuration).start();
}

/// 代理服务器
class ProxyServer {
  static ProxyServer? current;

  //socket服务
  Server? server;

  /// QUIC 元数据探测监听（VPN 层经本机 TCP 抄送 UDP:443 首包到此，见 QuicProbe）
  ServerSocket? _quicProbeSocket;

  /// 当前生效的事件闸（停止抓包时置 stopped，闸住残留事件；上游 #674）
  CombinedEventListener? _combinedListener;

  //请求事件监听
  List<EventListener> listeners = [];

  //配置
  final Configuration configuration;

  /// 生命周期串行链：start / stop / restart / retryBind 全部排队执行。
  ///
  /// 连点开关、MCP 的 start_proxy 与界面同时操作、停止时恢复系统代理，这些调用
  /// 都会在 await 之间同时通过 `isRunning` 检查，于是出现「两次 bind 同一端口」
  /// 或「停止没执行完就又启动」——表现就是上游 #1039 的「点了停止还在抓、
  /// 端口 9099 没释放、再开说端口被占用」。串行化之后每个操作看到的前置状态
  /// 一定是上一个操作完成后的真实状态。
  Future<void> _lifecycle = Future<void>.value();

  Future<T> _serialize<T>(Future<T> Function() action) {
    final result = _lifecycle.then((_) => action());
    _lifecycle = result.then<void>((_) {}, onError: (Object error, StackTrace stack) {
      logger.e('proxy lifecycle step failed', error: error, stackTrace: stack);
    });
    return result;
  }

  /// 系统代理当前是否由本进程设置过（只有设置过才在停止时恢复，
  /// 否则用户自己配的代理会被我们「顺手关掉」）。
  bool _systemProxyActive = false;

  ProxyServer(this.configuration) {
    current = this;
  }

  //是否启动
  bool get isRunning => server?.isRunning ?? false;

  ///是否启用https抓包
  bool get enableSsl => configuration.enableSsl;

  int get port => configuration.port;

  set enableSsl(bool enableSsl) {
    configuration.enableSsl = enableSsl;
    if (!isRunning) return;
    if (!configuration.enableSystemProxy && !_systemProxyActive) return;
    // 系统代理的 HTTPS 开关不是同步 API，且某些平台（非 macOS）改这个会直接把
    // 代理状态改坏；放到串行链里、失败只记日志，不影响抓包本体。
    unawaited(_serialize(() async {
      try {
        SystemProxy.setSslProxyEnable(enableSsl, port);
      } catch (e, s) {
        logger.w('切换系统代理 HTTPS 失败（已跳过）', error: e, stackTrace: s);
      }
    }));
  }

  /// 在飞的那次启动（并发调用共享同一次）。
  Future<Server>? _startFuture;

  /// 启动代理服务（幂等）。
  ///
  /// 连点开关、或者 MCP 的 start_proxy 和界面同时调，会 bind 两次同一个端口：
  /// 第二次必然 EADDRINUSE，用户看到的就是一句英文错误，状态还可能停在「已启动」。
  /// 这里让并发调用共享同一次启动结果。
  Future<Server> start() => _serialize(_startOnce);

  /// 实际启动（只在 _serialize 链内调用）。
  Future<Server> _startOnce() {
    if (isRunning) return Future.value(server!);
    final inflight = _startFuture;
    if (inflight != null) return inflight;
    final fut = _startServer();
    _startFuture = fut;
    return fut.whenComplete(() {
      if (identical(_startFuture, fut)) _startFuture = null;
    });
  }

  Future<Server> _startServer() async {
    // 预热本机设备名：快捷分享推送带上它做来源标识（上游 #1018）
    unawaited(ShareDevices.warmUp());
    // 启动 QUIC 元数据探测监听（VPN 层会将 UDP:443 首包抄送到本机端口）
    unawaited(_startQuicProbeListener());
    // 启动 WebSocket 流量推送服务（上游 #756）
    if (configuration.wsTrafficEnabled) {
      _startWsTrafficServer().ignore();
    }
    // 同一份事件闸同时供给「服务器」与「代理处理器」，停止时可一次性闸住所有回调
    final combinedListener = CombinedEventListener(listeners);
    _combinedListener = combinedListener;
    // 反向代理复用同一条事件链，这样反代流量也会出现在抓包列表
    ReverseProxyServer.listener = combinedListener;
    Server server = Server(configuration, listener: combinedListener);

    List<Interceptor> interceptors = [
      Hosts(),
      RequestMapInterceptor.instance,
      RequestRewriteInterceptor.instance,
      ScriptInterceptor(),
      RequestBlockInterceptor(),
      RequestBreakpointInterceptor.instance, // Register the interceptor
      NetworkConditionInterceptor.instance,
      if (configuration.antiCacheEnabled) AntiCacheInterceptor(),
      ReportServerInterceptor()
    ];

    interceptors.sort((a, b) => a.priority.compareTo(b.priority));

    server.initChannel((channel) {
      channel.dispatcher.handle(
        HttpRequestCodec(),
        HttpResponseCodec(),
        HttpProxyChannelHandler(listener: combinedListener, interceptors: interceptors),
      );
    });

    return server.bind(port).timeout(const Duration(seconds: 8)).then((serverSocket) async {
      logger.i("listen on $port");
      this.server = server;
      // 反向代理（可选）：独立端口，按路径规则转发到配置的上游。
      // 启动链路里任何一步都不能无限等待：否则 start 的 future 不完成，
      // 生命周期串行链被堵死，随后的 stop 永远排不上（上游 #931 停止卡死）。
      try {
        await _startReverseProxy().timeout(const Duration(seconds: 3));
      } catch (e, s) {
        logger.w('启动反向代理失败或超时（已跳过）', error: e, stackTrace: s);
      }
      if (configuration.enableSystemProxy) {
        try {
          // 注意：这里是 _serialize 链内，必须调私有的 `_setSystemProxyNow`，
          // 调公共 setSystemProxyEnable 会等同一把锁 → 自锁。
          await _setSystemProxyNow(true).timeout(const Duration(seconds: 4));
        } catch (e, s) {
          logger.w('启用系统代理失败（代理仍继续运行）', error: e, stackTrace: s);
        }
      }

      //初始化证书
      CertificateManager.initCAConfig();

      // 预热客户端证书（mTLS）管理器，避免首个请求命中时才做磁盘 IO（上游 v1.4.0）
      try {
        await ClientCertManager.preload().timeout(const Duration(seconds: 3));
      } catch (e, s) {
        logger.e('预加载客户端证书失败', error: e, stackTrace: s);
      }
      // 加载已持久化的 MCP 规则 + 触发代理启动事件
      try {
        await McpRuleEngine().loadRules().timeout(const Duration(seconds: 3));
      } catch (e, s) {
        logger.e('加载 MCP 规则失败', error: e, stackTrace: s);
      }
      // 接线工作流引擎：ScriptWorkflowEngine 的 DAG 执行器 → ScriptManager 真实脚本执行
      try {
        ScriptWorkflowEngine.instance.setExecutor((
          String scriptId,
          String scriptContent,
          String scriptType,
          Map<String, dynamic> parameters,
          Duration? timeout,
        ) async {
          // 按名查找 ScriptManager 中的脚本，走 runStandalone 路径（含 env 副作用）
          final mgr = await ScriptManager.instance;
          final scriptItem = mgr.list.cast<ScriptItem?>().firstWhere(
            (s) => s?.name == scriptId || s?.name == parameters['scriptName'],
            orElse: () => null,
          );
          if (scriptItem != null) {
            return await mgr.runStandalone(scriptItem);
          }
          // 找不到已注册脚本时，尝试直接执行 JavaScript 内容
          if (scriptType == 'javascript' && scriptContent.isNotEmpty) {
            return await ScriptManager.flutterJsPool.run((flutterJs) async {
              final jsResult = await flutterJs.evaluateAsync(
                'var context = ${parameters.toString()}; $scriptContent\n  onRequest(context, {})');
              return await JavaScriptEngine.jsResultResolve(flutterJs, jsResult);
            });
          }
          logger.w('工作流节点 $scriptId 找不到匹配脚本，跳过');
          return null;
        });
        logger.i('ScriptWorkflowEngine 执行器已接线');
      } catch (e, s) {
        logger.e('接线 ScriptWorkflowEngine 执行器失败', error: e, stackTrace: s);
      }
      try {
        McpEventAutomation().triggerProxyStatusChange(ProxyStatus.started);
      } catch (e, s) {
        logger.e('触发代理启动事件失败', error: e, stackTrace: s);
      }
      // 触发 MCP 自动化任务（onProxyStart 触发器）
      try {
        // catchError 的 handler 必须返回 Future 的元素类型（List<String>），
        // 否则新的 TypeError 会从 catchError 逃逸成未捕获异步错误。
        unawaited(MCPAutomationManager().onProxyStart().catchError((e, s) {
          logger.e('MCP 自动化 onProxyStart 触发失败', error: e, stackTrace: s);
          return <String>[];
        }));
      } catch (_) {}
      // 代理启动时也评估规则引擎（proxyStatus 条件）
      try {
        unawaited(McpRuleEngine().evaluate({
          'type': 'proxyStatus',
          'status': 'started',
          'timestamp': DateTime.now().toIso8601String(),
        }).catchError((e, s) {
          logger.e('代理启动规则评估失败', error: e, stackTrace: s);
        }));
      } catch (_) {}
      // 注册定时任务的动作执行器。
      // 以前这行只写在「MCP 自动化」页面的 initState 里，重启后没进过那个
      // 页面的用户，到期的任务会因为「执行器未注册」被静默跳过。
      try {
        McpScheduler().setActionExecutor(McpTaskExecutor.run);
        McpTaskExecutor.install();
      } catch (e, s) {
        logger.e('注册定时任务执行器失败', error: e, stackTrace: s);
      }
      // 「抓包开始」事件：MCP 自动化里配置的 capture_start 监听器靠这里才活得起来
      // （之前只有 http_request 一条链路被触发，其余几类事件配了永远不会响）。
      try {
        McpEventAutomation().triggerCaptureStart();
      } catch (e, s) {
        logger.e('触发抓包开始事件失败', error: e, stackTrace: s);
      }
      return server;
    });
  }

  /// 停止代理服务（串行化；并发调用排队，不会与启动交错）
  Future<Server?> stop() => _serialize(_stopNow);

  /// 停止流程里的单步保护：任何一步超时/异常都只记日志，不阻塞整体停止。
  Future<void> _safeStop(String label, FutureOr<void> Function() action, Duration limit) async {
    try {
      await Future<void>.sync(action).timeout(limit);
    } catch (e) {
      logger.w('$label 停止超时或失败（已跳过）', error: e);
    }
  }

  Future<Server?> _stopNow() async {
    _stopQuicProbeListener();
    // 闸住事件回调：停止后到达的残留读事件不再更新界面（上游 #674）
    _combinedListener?.stopped = true;
    _combinedListener = null;
    final wasRunning = isRunning;
    final current = server;

    // 上游 #931：以前这些步骤逐个 await（5s+5s+5s+5s+10s 串起来最长 30 秒），
    // 任一上游连接不收尾就会让「停止抓包」看起来彻底卡死、按钮无法复位。
    // 现在彼此独立的步骤并发执行、各自限时，整体最坏也在几秒内结束。
    final steps = <Future<void>>[];
    steps.add(_safeStop('反向代理服务', () async { await ReverseProxyServer.current?.stop(); }, const Duration(seconds: 3)));
    steps.add(_safeStop('WebSocket 流量推送服务', () async { await WsTrafficServer.instance.stop(); }, const Duration(seconds: 3)));
    if (configuration.enableSystemProxy || _systemProxyActive) {
      steps.add(_safeStop('关闭系统代理', () async { await _setSystemProxyNow(false); }, const Duration(seconds: 4)));
    }
    _systemProxyActive = false;
    if (Platform.isWindows && configuration.winTakeoverEnabled) {
      steps.add(_safeStop('还原 Windows 增强接管', () async { await WindowsTakeover.disableLayered(); }, const Duration(seconds: 3)));
    }
    if (current != null) {
      steps.add(_safeStop('关闭代理服务器', () async { await current.stop(); }, const Duration(seconds: 5)));
    }
    await Future.wait(steps);

    if (!wasRunning) {
      return server;
    }
    logger.i("stop on $port");
    // 上游 #839 FR2：关掉代理时同步撤掉 root 模式的 iptables 重定向。
    // 否则重定向还在、监听没了，设备会表现为“连着网但所有 App 上不了网”。
    try {
      if (await RootProxy.wasActive()) {
        await RootProxy.stop().timeout(const Duration(seconds: 5));
      }
    } catch (e) {
      logger.w('撤销 root 模式重定向失败（继续停止流程）', error: e);
    }
    // 停止抓包：按用户设置的「内容上限」统一裁剪列表里已抓消息体，及时释放驻留内存（上游 #674）。
    // 未设置上限（默认不限）时为空操作，行为与旧版一致。
    try {
      CaptureBodyLimiter.limitAll(McpBridge().sourceView);
    } catch (e) {
      logger.w('停止后统一裁剪消息体失败（已跳过）', error: e);
    }
    try {
      McpEventAutomation().triggerProxyStatusChange(ProxyStatus.stopped);
    } catch (e, s) {
      logger.e('触发代理停止事件失败', error: e, stackTrace: s);
    }
    try {
      McpEventAutomation().triggerCaptureStop();
    } catch (e, s) {
      logger.e('触发抓包停止事件失败', error: e, stackTrace: s);
    }
    // 触发 MCP 自动化任务（onProxyStop 触发器）
    try {
      unawaited(MCPAutomationManager().onProxyStop().catchError((e, s) {
        logger.e('MCP 自动化 onProxyStop 触发失败', error: e, stackTrace: s);
        return <String>[];
      }));
    } catch (_) {}
    // 代理停止时评估规则引擎
    try {
      unawaited(McpRuleEngine().evaluate({
        'type': 'proxyStatus',
        'status': 'stopped',
        'timestamp': DateTime.now().toIso8601String(),
      }).catchError((e, s) {
        logger.e('代理停止规则评估失败', error: e, stackTrace: s);
      }));
    } catch (_) {}
    return server;
  }

  /// 启动 QUIC 元数据探测监听：接收 VPN 层经本机 TCP 抄送的 UDP:443 首包
  Future<void> _startQuicProbeListener() async {
    try {
      _quicProbeSocket =
          await ServerSocket.bind(InternetAddress.loopbackIPv4, quicProbePort);
      _quicProbeSocket!.listen((client) {
        // 单包即发即断：数据可能拆包，防抖合并后交给解析器
        final buffer = BytesBuilder();
        Timer? t;
        // 兜底关闭：本端口虽只监听 loopback，但连上不发数据的连接以前会一直挂着
        // （既不触发 onDone 也没有定时器），socket 只增不减。
        final idle = Timer(const Duration(seconds: 30), () {
          try {
            client.close();
          } catch (_) {}
        });
        client.listen((chunk) {
          buffer.add(chunk);
          t?.cancel();
          t = Timer(const Duration(milliseconds: 80), () {
            try {
              QuicProbe.instance
                  .handlePacket(buffer.toBytes(), client.remoteAddress.address);
            } catch (_) {}
            try { client.close(); } catch (_) {}
          });
        }, onDone: () {
          t?.cancel();
          idle.cancel();
          try {
            if (buffer.length > 0) {
              QuicProbe.instance
                  .handlePacket(buffer.toBytes(), client.remoteAddress.address);
            }
          } catch (_) {}
        }, onError: (Object e) {
          logger.w('QUIC 探测连接异常', error: e);
        });
      }, onError: (Object e) {
        logger.w('QUIC 探测监听异常', error: e);
      });
    } catch (e) {
      logger.w('QUIC 探测监听启动失败', error: e);
    }
  }

  void _stopQuicProbeListener() {
    try {
      _quicProbeSocket?.close();
    } catch (_) {}
    _quicProbeSocket = null;
  }

  /// 启动 WebSocket 流量推送服务（上游 #756），返回是否启动成功
  Future<bool> _startWsTrafficServer() async {
    try {
      final traffic = WsTrafficServer.instance;
      if (!listeners.contains(traffic)) {
        listeners.add(traffic);
      }
      await traffic.start(configuration);
      return true;
    } catch (e) {
      logger.w('WebSocket 流量推送服务启动失败', error: e);
      return false;
    }
  }

  /// 应用 WebSocket 流量推送配置（偏好设置切换开关时即时生效，无需重启抓包）。
  /// 返回 true 表示服务正在运行；启动失败返回 false，由调用方提示用户。
  Future<bool> applyWsTraffic() async {
    if (configuration.wsTrafficEnabled) {
      return _startWsTrafficServer();
    }
    try {
      await WsTrafficServer.instance.stop();
    } catch (_) {}
    return false;
  }

  /// 退出时的原生兜底清理：Dart 层恢复系统代理失败、用户仍确认退出后调用（目前仅 Windows）。
  /// 正常停止/交接路径不走这里，避免误清外部代理交接结果。
  Future<void> clearSystemProxyNative() async {
    if (!Platform.isWindows) return;
    try {
      await SystemProxy.resetSystemProxy();
    } catch (e, s) {
      logger.w('native proxy cleanup failed', error: e, stackTrace: s);
    }
  }

  /// 设置系统代理（串行化，避免与启停交错把系统代理改成半开状态）
  Future<void> setSystemProxyEnable(bool enable) => _serialize(() => _setSystemProxyNow(enable));

  Future<void> _setSystemProxyNow(bool enable) async {
    if (!Platforms.isDesktop()) {
      return;
    }

    //关闭系统代理 恢复成外部代理地址
    if (!enable && configuration.externalProxy?.enabled == true) {
      // 直接把系统代理指向外部代理（不再绕本机这一跳）。host 必须传 ——
      // 以前只传 port，地址被写死 127.0.0.1，外部代理在别的机器上时等于断网。
      final ext = configuration.externalProxy!;
      await SystemProxy.setSystemProxy(ext.port!, enableSsl, configuration.proxyPassDomains,
          host: ext.host);
      // 系统代理仍处于「已接管」状态：外部代理也是我们写进去的，关闭抓包时要恢复
      _systemProxyActive = true;
      return;
    }

    await SystemProxy.setSystemProxyEnable(port, enable, enableSsl, passDomains: configuration.proxyPassDomains);
    _systemProxyActive = enable;
  }

  /// 启动反向代理服务（可选）。
  ///
  /// 只在用户开启且至少配了一条规则时启动；端口与正向代理冲突时给出告警而不
  /// 影响主服务。
  Future<void> _startReverseProxy() async {
    try {
      final existing = ReverseProxyServer.current;
      if (!ReverseProxy.enabled) {
        await existing?.stop();
        return;
      }
      if (ReverseProxy.rules.isEmpty) {
        logger.i('[ReverseProxy] enabled but no rule configured, skip');
        await existing?.stop();
        return;
      }
      if (ReverseProxy.port == port) {
        logger.w('[ReverseProxy] listen port(${ReverseProxy.port}) 与正向代理端口相同，已跳过');
        return;
      }
      await ReverseProxyServer(configuration).start();
    } catch (e, s) {
      logger.e('[ReverseProxy] 启动失败', error: e, stackTrace: s);
    }
  }

  /// 重启代理服务（串行化；**不能**在锁内再调 stop()/start() 公共方法，会自锁）
  Future<void> restart() => _serialize(_rebind);

  Future<void> _rebind() async {
    try {
      await _stopNow();
    } catch (e, s) {
      logger.w('重启前停止失败（继续启动）', error: e, stackTrace: s);
    }
    await _startOnce();
  }

  ///检查是否监听端口 没有监听则启动
  Future<void> retryBind({bool onlyIfRunning = false}) => _serialize(() async {
        if (onlyIfRunning && !isRunning) return;
        try {
          final socket = await Socket.connect('127.0.0.1', port,
              timeout: const Duration(milliseconds: 350));
          socket.destroy();
        } catch (e) {
          logger.d('端口未被占用，尝试重新绑定 $port');
          await _rebind();
        }
      });

  ///添加监听器
  void addListener(EventListener listener) {
    listeners.add(listener);
  }

  ///移除监听器
  void removeListener(EventListener listener) {
    listeners.remove(listener);
  }
}
