import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:io' as io;
import 'dart:math' as math;

import 'package:proxypin/native/rust_diff.dart';
import 'package:proxypin/network/bin/configuration.dart';
import 'package:proxypin/network/components/host_filter.dart';
import 'package:proxypin/network/components/manager/hosts_manager.dart';
import 'package:proxypin/network/reverse/reverse_proxy.dart';
import 'package:proxypin/network/reverse/reverse_proxy_server.dart';
import 'package:proxypin/network/bin/server.dart';
import 'package:proxypin/network/components/manager/script_manager.dart';
import 'package:proxypin/network/components/manager/request_breakpoint_manager.dart';
import 'package:proxypin/network/components/manager/request_rewrite_manager.dart';
import 'package:proxypin/network/components/manager/rewrite_rule.dart';
import 'package:proxypin/network/components/manager/network_condition_manager.dart';
import 'package:proxypin/network/components/manager/environment_manager.dart';
import 'package:proxypin/network/components/request_breakpoint.dart';
import 'package:proxypin/network/http/http_client.dart';
import 'package:proxypin/network/http/http_headers.dart';
import 'package:proxypin/mcp/capture/cert_status.dart';
import 'package:proxypin/mcp/capture/flow_store.dart';
import 'package:proxypin/mcp/capture/flow_view.dart';
import 'package:proxypin/mcp/capture/history_provider.dart';
import 'package:proxypin/mcp/protocol/mcp_actions.dart';
import 'package:proxypin/mcp/protocol/mcp_tool.dart';
import 'package:proxypin/mcp/transport/mcp_stdio_bridge.dart';
import 'package:proxypin/mcp/transport/setup_script.dart';
import 'package:proxypin/mcp/capture/sensitive_data.dart';
import 'package:proxypin/network/mcp/mcp_bridge.dart';
import 'package:proxypin/network/mcp/mcp_runtime.dart';
import 'package:proxypin/network/mcp/mcp_h2_server.dart';
import 'package:proxypin/network/mcp/mcp_wait_gate.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/network/util/request_action_runner.dart';
import 'package:proxypin/utils/request_actions.dart';
import 'package:proxypin/network/util/cert/emudhra.dart';
import 'package:proxypin/network/util/cert/ja3_registry.dart';
import 'package:proxypin/network/util/crts.dart';
import 'package:proxypin/utils/text_diff.dart';
import 'package:proxypin/utils/share_devices.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:proxypin/native/virtual_display.dart';
import 'package:proxypin/native/installed_apps.dart';
import 'package:proxypin/native/vd_script.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:proxypin/utils/text_stats.dart';
import 'package:proxypin/utils/traffic_stats.dart';
import 'package:proxypin/network/util/calc_engine.dart';
import 'package:proxypin/network/util/grpc_decoder.dart';
import 'package:proxypin/network/util/capture_diagnose.dart';
import 'package:proxypin/network/util/artex_client.dart';
import 'package:proxypin/l10n/app_localizations_en.dart';
import 'package:proxypin/network/util/security_audit.dart';
import 'package:proxypin/network/util/security_rule_store.dart';
import 'package:proxypin/network/util/quic/quic_1rtt.dart';
import 'package:proxypin/network/util/quic/quic_keylog.dart';
import 'package:proxypin/network/util/quic/quic_probe.dart';
import 'package:proxypin/utils/har.dart';
import 'package:proxypin/utils/platform.dart';
import 'package:proxypin/network/util/random.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/storage/histories.dart';
import 'package:proxypin/native/mcp_screen.dart';
import 'package:proxypin/native/vpn.dart';
import 'package:flutter/material.dart';
import 'package:proxypin/utils/reachability_probe_log.dart';
import 'package:proxypin/utils/text_patch.dart';

part 'mcp_tools_defs.dart';

/// MCP 客户端（尤其是 LLM）经常把布尔值传成 `"true"` / `"1"` / `1`，
/// 直接 `as bool?` 会抛类型错误让整个工具调用失败。这里做宽容解析。
bool? mcpAsBool(Object? value) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) {
    final v = value.trim().toLowerCase();
    if (v == 'true' || v == '1' || v == 'yes' || v == 'on') return true;
    if (v == 'false' || v == '0' || v == 'no' || v == 'off') return false;
  }
  return null;
}

/// 同上：接受 `"8080"` 这种字符串形式的整数。
int? mcpAsInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim());
  return null;
}

/// 同上：接受 `"0.5"` 这种字符串形式的小数。
double? mcpAsDouble(Object? value) {
  if (value is double) return value;
  if (value is num) return value.toDouble();
  if (value is String) return double.tryParse(value.trim());
  return null;
}

/// 同上：LLM 常把数字/布尔当字符串参数传（`{"status_code": 200}`），
/// 直接 `as String?` 会抛类型错误让整个工具调用失败。
String? mcpAsString(Object? value) {
  if (value == null) return null;
  if (value is String) return value;
  return value.toString();
}

/// 同上：参数可能是 Map，也可能是 LLM 直接塞进来的 JSON 字符串。
Map<String, dynamic>? mcpAsMap(Object? value) {
  if (value == null) return null;
  if (value is Map) return Map<String, dynamic>.from(value);
  if (value is String) {
    final text = value.trim();
    if (text.startsWith('{')) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
      } catch (_) {
        return null;
      }
    }
  }
  return null;
}

/// 请求体解码失败：非法 UTF-8，或 JSON 语法错误。
///
/// 单独一个异常类型，是为了让每个入口都能把它翻译成
/// `400 + JSON-RPC -32700`，而不是让它掉进外层 catch 变成 500。
class McpBodyParseException implements Exception {
  final String message;

  McpBodyParseException(this.message);

  @override
  String toString() => message;
}

/// 已经编码好的 JSON 文本（结果体）。
///
/// `tools/call` 的 `content[0].text` 必须是「工具结果自己的 JSON 文本」：
/// 旧实现先 `jsonEncode(result)` 得到一段文本，再被外层响应的 `jsonEncode`
/// 逐字符转义第二遍 —— 两遍扫描、两份内存（大结果时是几百 KB 的临时字符串）。
/// 现在 McpServer.toolCallResultBytes 一次写成「已为外层字符串转义」的 JSON 文本，
/// 外层 `_encodeJsonCached` 遇到它就按字节拼进信封，
/// 不再对整棵结果树做 `jsonEncode`。
class _PreEncodedJson {
  const _PreEncodedJson(this.bytes);

  /// 一段完整、合法的 JSON 文本的 UTF-8 字节（不带外层引号/转义）。
  final List<int> bytes;
}

/// 严格解码 JSON-RPC 请求体。
///
/// 旧实现直接 `jsonDecode`：畸形 JSON 抛 FormatException、非法 UTF-8 抛
/// FormatException，两者都被外层 `catch (e)` 收成 500 + `{'error': '...'}`。
/// 客户端既拿不到规范要求的 -32700，也分不清「我的 JSON 坏了」和「服务端炸了」。
dynamic decodeRpcPayload(List<int> bytes) {
  if (bytes.isEmpty) throw McpBodyParseException('empty request body');
  final String text;
  try {
    // allowMalformed: false —— 非法字节序列直接报错，不再悄悄替换成 U+FFFD
    text = utf8.decode(bytes);
  } on FormatException catch (e) {
    throw McpBodyParseException('request body is not valid UTF-8 (${e.message})');
  }
  if (text.trim().isEmpty) throw McpBodyParseException('empty request body');
  try {
    return jsonDecode(text);
  } on FormatException catch (e) {
    throw McpBodyParseException(e.message);
  }
}

/// 一次 JSON-RPC 分派的**作用域**：谁发的这个请求。
///
/// 两处必须按作用域隔离，否则会串台：
///   - 取消令牌（`notifications/cancelled` 按 id 找调用）—— 旧实现用裸 id
///     做全局键，A 客户端的取消通知能把 B 客户端正在跑的工具调用掐掉；
///   * 资源订阅（`resources/subscribe` 推送到哪个连接）。
class McpRpcScope {
  /// Streamable HTTP 会话 id（无会话 / 无状态模式为 null）
  final String? sessionId;

  /// 对端地址（**仅 IP**，不含临时端口），unix socket / 进程内直调时为 null。
  ///
  /// 不能带端口：取消令牌的键要能在「另一个 TCP 连接」上算出来（见 [cancelScope]）。
  final String? peer;

  /// 传输类型：http / unix / h2c / stdio / local
  final String transport;

  const McpRpcScope({this.sessionId, this.peer, this.transport = 'http'});

  /// 进程内直调（UI 的 sendRequest / 单元测试）：没有网络上下文，
  /// 取消键保持裸 id，行为与加作用域之前一致。
  static const McpRpcScope local = McpRpcScope(transport: 'local');

  /// 取消令牌的组合作用域前缀。
  ///
  /// - local：空（键 = 裸 id）
  /// - stdio：固定前缀 `t:stdio` —— 桥进程只有一条 stdin 串行队列，
  ///   id 在桥内唯一，但本机端口每次重启都会变，不能用 peer 当键
  /// - 其余：`t:<传输>|s:<sessionId>|p:<peer>`，无 session 时 s 段写 `-`
  String get cancelScope {
    switch (transport) {
      case 'local':
        return '';
      case 'stdio':
        return 't:stdio';
      default:
        final sid = (sessionId == null || sessionId!.isEmpty) ? '-' : sessionId!;
        return 't:$transport|s:$sid|p:${peer ?? '-'}';
    }
  }

  /// 资源订阅的订阅者标识：会话内按 sessionId，无会话时退化为通配。
  String get subscriberId {
    final sid = sessionId;
    if (sid != null && sid.isNotEmpty) return sid;
    return McpServer.sseSubscriberWildcard;
  }
}

/// 必填字符串参数：缺失时抛 [ToolException]（可读的工具错误），而不是 TypeError。
String mcpRequireString(Object? value, String name) {
  final v = mcpAsString(value);
  if (v == null || v.isEmpty) throw ToolException('$name is required');
  return v;
}

/// 必填整数参数：缺失/非法时抛 [ToolException]。
///
/// 坐标、键码这类「漏传就等于 0」的参数必须走这里。旧实现是
/// `mcpAsInt(args['x']) ?? 0`：模型漏传 x/y 时**不报错**，静默点在屏幕
/// 左上角 (0,0)，后续步骤全对不上，而调用方只看到 `success: true`，
/// 根本不知道参数没生效。
int mcpRequireInt(Object? value, String name) {
  final v = mcpAsInt(value);
  if (v == null) {
    throw ToolException('$name is required (integer, got: $value)');
  }
  return v;
}




class McpServer {
  static final McpServer _instance = McpServer._internal();

  factory McpServer() => _instance;

  /// 默认监听端口（配置里的端口非法/被占用时的兜底）。
  static const int defaultPort = 9010;

  McpServer._internal() {
    _routeHandler = handleRequest;
  }

  io.HttpServer? _server;
  /// 额外的 Unix domain socket 监听（同机客户端用，省掉整条 TCP 栈）。
  io.HttpServer? _unixServer;
  String? _unixSocketPath;
  /// HTTP 请求路由：TCP 与 Unix socket 共用同一份处理逻辑。
  void Function(io.HttpRequest)? _routeHandler;
  /// h2c（明文 HTTP/2 prior knowledge）额外监听，默认关闭。
  McpH2Server? _h2Server;
  int? _h2Port;
  int? _port;
  String? _lastError;

  int get port => _port ?? 9010;

  /// 上次启动错误信息（端口冲突等），供 UI 展示
  String? get lastError => _lastError;

  /// MCP 协议版本：最新稳定版 2026-07-28（无状态核心）
  /// 同时兼容旧版 2024-11-05 / 2025-11-25（initialize 握手路径）
  static const String protocolVersion = '2026-07-28';

  /// 兼容的旧版协议版本列表（仍支持握手路径）
  static const List<String> legacyProtocolVersions = [
    '2024-11-05',
    '2025-03-26',
    '2025-06-18',
    '2025-11-25',
  ];

  /// 是否启用 Streamable HTTP（新式传输，支持 /mcp 端点与会话）
  static const bool streamableHttpEnabled = true;

  /// 是否启用 2026-07-28 无状态模式（Stateless Core）
  /// 无状态模式下：不要求 initialize 握手、不创建 Mcp-Session-Id，
  /// 请求通过 MCP-Protocol-Version / Mcp-Method / Mcp-Name 头或 _meta 字段自描述
  static const bool statelessEnabled = true;

  // Streamable HTTP 会话管理（sessionId -> 该会话的 SSE 输出流）
  /// Streamable HTTP 会话表：LinkedHashMap 记创建顺序，超出 [maxStreamSessions] 时淘汰最旧的。
  /// 会话此前只有 1 小时过期的 Timer，没有数量上限 —— 局域网暴露（或关掉鉴权）时
  /// 客户端反复 initialize 就能把会话对象和 Timer 堆到无上限。
  final LinkedHashMap<String, _StreamableSession> _streamSessions = LinkedHashMap();

  /// 内存中同时保留的 Streamable HTTP 会话上限
  static const int maxStreamSessions = 256;

  /// 资源订阅表：resource uri → 订阅者 id 集合（会话 id 或 [sseSubscriberWildcard]）。
  ///
  /// MCP 的 `resources/subscribe` 让客户端不必轮询 resources/read：命中时
  /// 服务端推 `notifications/resources/updated`。断连 / 会话过期时清理。
  final Map<String, Set<String>> _resourceSubscriptions = {};

  // SSE 连接池 — 使用 List 的 copy-then-iterate 模式保证并发安全
  final List<io.HttpResponse> _sseConnections = [];

  /// SSE 连接数上限：防止（尤其开启局域网访问后）未认证客户端无限建连耗尽资源（DoS）。
  static const int maxSseConnections = 32;

  /// 无会话（无状态模式）订阅资源时用的订阅者标识：推给所有 SSE 连接。
  static const String sseSubscriberWildcard = '*';

  /// 免鉴权端点白名单。/health 与 /healthz 必须同口径 ——
  /// 旧实现只在 /health 上放行，/healthz 却要 token，客户端探活直接 401。
  static bool isPublicEndpoint(String path) =>
      path == '/health' || path == '/healthz';

  /// 资源目录（uri + 人类可读名）。resources/list、server/discover 与
  /// resources/subscribe 的校验共用同一份，避免三处手写清单各走一遍。
  static const List<(String, String)> _resourceCatalog = <(String, String)>[
    ('proxypin://requests/latest', 'Latest Requests'),
    ('proxypin://config/current', 'Current Configuration'),
    ('proxypin://breakpoints/rules', 'Breakpoint Rules'),
    ('proxypin://network/conditions', 'Weak Network Configuration'),
    ('proxypin://environments/list', 'Environment Variables'),
  ];

  /// 可订阅 / 可读的资源 URI。
  static final List<String> resourceUris =
      List<String>.unmodifiable(_resourceCatalog.map((e) => e.$1));

  /// 线程安全地添加 SSE 连接。超过上限时返回 false，调用方应主动关闭该连接。
  bool _addSseConnection(io.HttpResponse response) {
    if (_sseConnections.length >= maxSseConnections) {
      logger.i('MCP SSE connection rejected: limit $maxSseConnections reached');
      return false;
    }
    _sseConnections.add(response);
    return true;
  }

  /// 线程安全地移除 SSE 连接
  void _removeSseConnection(io.HttpResponse response) {
    _sseConnections.remove(response);
  }

  /// 获取 SSE 连接列表的快照（避免遍历时被并发修改）
  List<io.HttpResponse> _snapshotSseConnections() =>
      List<io.HttpResponse>.from(_sseConnections);

  // SSE 心跳定时器
  Timer? _heartbeatTimer;

  // 状态变化回调
  VoidCallback? onStatusChanged;

  /// 用户自定义 Roots（UI 编辑后经 [setRoots] 注入，优先于内置默认值展示）
  List<Map<String, dynamic>> _customRoots = [];

  /// 更新自定义 Roots 列表（由自动化配置页在增删改后调用，立即对 roots/list 生效）
  void setRoots(List<Map<String, dynamic>> roots) {
    _customRoots = List<Map<String, dynamic>>.from(roots);
  }

  /// 当前生效的 Roots 列表（自定义 + 内置默认，按 uri 去重）
  List<Map<String, dynamic>> getRoots() {
    final seen = <String>{};
    final result = <Map<String, dynamic>>[];
    for (final r in [..._customRoots, ..._getRootsList()]) {
      final uri = r['uri']?.toString() ?? '';
      if (uri.isEmpty || seen.contains(uri)) continue;
      seen.add(uri);
      result.add(r);
    }
    return result;
  }

  bool get isRunning => _server != null;

  /// 重启 MCP 服务器（用于端口、局域网访问、鉴权等运行期配置变更后）。
  ///
  /// 这里必须用 `persistState: false` 停止：默认的 [stop] 会把
  /// `mcpEnabled` 写成 false，紧接着 [start] 的启用检查会直接返回，
  /// 表现为「点一下设置开关，MCP 服务就显示未运行」。
  /// start / stop / restart 的串行锁。
  ///
  /// 并发真的会发生：自动启动、用户点开关、改端口/鉴权触发的 restart、MCP 工具里的
  /// start_proxy……几条路径同时在 await 之间通过 `isRunning` 检查，就会两次 bind
  /// 同一端口，第二次必然 EADDRINUSE（表现为「MCP 打不开了」）。
  /// 用一把 transition 锁串起来：后一个操作永远等前一个跑完再开始。
  Future<void>? _transition;

  Future<void> _synchronized(Future<void> Function() action) {
    final previous = _transition ?? Future<void>.value();
    final next = previous.then((_) => action());
    // 单次失败不能把锁永久占住
    _transition = next.catchError((Object e) {
      logger.w('MCP transition failed', error: e);
    });
    return next;
  }

  Future<void> restart() => _synchronized(() async {
        await _stopNow(persistState: false);
        await _startNow(force: true);
      });

  /// 启动 MCP 服务器。
  ///
  /// [force] 为 true 时忽略配置里的启用开关，用于用户在设置中显式触发的重启
  /// （切换局域网 / 鉴权等），同时也能自愈此前被误写成「已停止」的配置。
  Future<void> start({bool force = false}) =>
      _synchronized(() => _startNow(force: force));

  /// HTTP/1.1 与 Unix socket 共用的请求路由（单元测试可直接驱动此入口）。
  void handleRequest(io.HttpRequest request) {
    // CORS 处理
    if (request.method == 'OPTIONS') {
      _handleOptions(request);
      return;
    }

    // 局域网模式鉴权（探活端点放行，口径见 isPublicEndpoint）
    if (!McpServer.isPublicEndpoint(request.uri.path) && !_authorized(request)) {
      final unauthorized = request.response;
      unauthorized.statusCode = io.HttpStatus.unauthorized;
      unauthorized.headers.contentType = io.ContentType.json;
      unauthorized.write(jsonEncode({
        'error': 'Unauthorized: send Authorization: Bearer <token>',
      }));
      unauthorized.close();
      return;
    }

    final path = request.uri.path;
    if (path == '/sse') {
      _handleSse(request);
    } else if (path == '/messages') {
      _handleMessages(request);
    } else if (path == '/mcp') {
      if (streamableHttpEnabled) {
        _handleStreamableHttp(request);
      } else {
        _handleMcp(request);
      }
    } else if (path == '/mcp/setup.sh' || path == '/mcp/setup.ps1') {
      // 一键配置脚本：客户端在自己的机器上执行，脚本内嵌本服务的 endpoint 与 token
      final host = request.headers.host ?? '127.0.0.1:$_port';
      final endpoint = 'http://$host/mcp';
      final script = path.endsWith('.sh')
          ? McpSetupScript.shell(endpoint: endpoint, token: _token ?? '')
          : McpSetupScript.powershell(endpoint: endpoint, token: _token ?? '');
      final response = request.response;
      response.headers.contentType = io.ContentType('text', 'plain', charset: 'utf-8');
      response.write(script);
      response.close();
    } else if (path == '/health' || path == '/healthz') {
      // 健康检查端点，供客户端探测服务是否可用（保持轻量：只回状态与关键水位）
      final response = request.response;
      response.headers.contentType = io.ContentType.json;
      response.headers.add('Access-Control-Allow-Origin', '*');
      final m = McpMetrics.instance;
      final gate = McpToolRuntime.gate;
      response.write(jsonEncode({
        'status': 'ok',
        'server': 'ProxyPin MCP',
        'version': appVersion,
        'protocol_version': protocolVersion,
        'lan_mode': _lanMode,
        'auth_enabled': _authEnabled,
        'inflight': m.inflight,
        // 水位一目了然：客户端/监控不用再单独拉一次 /metrics 才知道服务端挤不挤
        'sse_connections': _sseConnections.length,
        'sessions': _streamSessions.length,
        'gate': {
          'running': gate.running,
          'queued': gate.queued,
          'max_concurrent': gate.maxConcurrent,
          'saturated': gate.isSaturated,
        },
        'gate.saturated': gate.isSaturated,
      }));
      response.close();
    } else if (path == '/metrics') {
      // 运行指标：供外部监控 / 排查「服务是否健康、哪个工具在拖后腿」
      final response = request.response;
      response.headers.add('Access-Control-Allow-Origin', '*');
      // ?format=prometheus：直接给 Prometheus / Grafana 抓，不用再加一层 exporter
      if ((request.uri.queryParameters['format'] ?? '').toLowerCase() == 'prometheus') {
        response.headers.contentType =
            io.ContentType('text', 'plain', charset: 'utf-8');
        response.write(_prometheusMetrics());
        response.close();
        return;
      }
      response.headers.contentType = io.ContentType.json;
      response.write(jsonEncode({
        'server': 'ProxyPin MCP',
        'version': appVersion,
        'protocol_version': protocolVersion,
        'sessions': _streamSessions.length,
        'sse_connections': _sseConnections.length,
        'metrics': McpMetrics.instance.toJson(),
        'gate': McpToolRuntime.gate.toJson(),
        'audit_buffered': McpAuditLog.instance.length,
      }));
      response.close();
    } else {
      final response = request.response;
      response.statusCode = io.HttpStatus.notFound;
      response.close();
    }
  }

  Future<void> _startNow({required bool force}) async {
    try {
      if (isRunning) return;

      var config = await Configuration.instance;

      // 检查是否启用 MCP 服务（force 表示这是用户的显式操作，跳过该检查）
      if (!config.mcpEnabled && !force) {
        logger.i('MCP Server is disabled by configuration, skipping start');
        return;
      }

      _port = config.mcpPort;
      _redactEnabled = config.mcpRedactEnabled;

      // 安全默认：仅监听回环地址；如需局域网访问，由用户在设置中显式开启 mcpAllowLan
      //
      // 授权回退：开了局域网但把鉴权关掉时，不再"裸奔"监听 0.0.0.0，
      // 而是自动收回本机（等价于「只允许本机用」）。想要局域网访问就必须带 token。
      var allowLan = config.mcpAllowLan;
      if (allowLan && !config.mcpAuthEnabled && config.mcpAuthFallback) {
        allowLan = false;
        logger.w('MCP LAN requested without auth: falling back to loopback only '
            '(enable auth or turn off mcpAuthFallback to allow LAN)');
      }
      final bindAddress = allowLan ? io.InternetAddress.anyIPv4 : io.InternetAddress.loopbackIPv4;
      _server = await io.HttpServer.bind(bindAddress, _port!);
      // 内建压缩兜底关闭：本机回环上 gzip 白花 CPU，_writeJsonBody 已对
      // 非回环客户端按需压缩（>1KB 且 Accept-Encoding: gzip）。
      _server!.autoCompress = false;
      _lastError = null; // 清除之前的错误
      logger.i('MCP Server listening on http://${bindAddress.address}:$_port '
          '(allowLan=${config.mcpAllowLan})');

      // 局域网模式：生成/复用 Bearer token（与官方实现一致），并写握手文件供 stdio 桥发现端口
      _lanMode = allowLan;
      // 运行期开关同步到工具运行时
      McpToolRuntime.strictValidation = config.mcpStrictValidation;
      McpMetrics.instance.markStarted();
      // 预热：工具表 / 参数索引 / 启用集合提前构建好。首次 tools/list 与首次调用
      // 不必再付「拼 100+ 条长描述 + 建索引」的成本（手机上也是几毫秒）。
      _getToolsList();
      _enabledTools();
      _schemaIndex();
      _authEnabled = config.mcpAuthEnabled;
      if (_lanMode && _authEnabled) {
        _token = (config.mcpToken?.isNotEmpty ?? false) ? config.mcpToken : generateToken();
        config.mcpToken = _token;
        ConfigAutoSave.markChanged();
        logger.i('MCP LAN mode: Bearer token required for remote clients');
      } else {
        _token = null;
        if (_lanMode) {
          logger.w('MCP LAN mode without auth (mcpAuthEnabled=false): any host on the LAN can read traffic');
        }
      }
      unawaited(_writeHandshake());

      final route = handleRequest;
      _routeHandler = route;
      _routeHandler = route;
      _server!.listen(route);

      // 额外挂一个 Unix domain socket：同机客户端可以跳过 TCP 连接建立与握手，
      // 一次往返再省零点几毫秒，也不占 TCP 端口。
      await _startUnixSocket(config.mcpUnixSocketPath, route);

      // 可选：h2c（优先知识明文 HTTP/2）。默认关闭 —— 大多数 MCP 客户端只支持
      // HTTP/1.1；支持 h2c 的客户端可以彻底去掉连接建立与头部开销。
      if (config.mcpH2cEnabled) {
        try {
          final h2port = config.mcpH2cPort > 0 ? config.mcpH2cPort : (_port! + 1);
          final h2 = McpH2Server(handler: _handleH2Request);
          await h2.start(bindAddress, h2port);
          _h2Server = h2;
          _h2Port = h2.port;
          logger.i('MCP h2c listening on http://${bindAddress.address}:$_h2Port '
              '(prior knowledge, plain text)');
        } catch (e) {
          _h2Server = null;
          _h2Port = null;
          logger.w('MCP h2c bind failed', error: e);
        }
      }

      // 监听 Bridge 的请求完成事件，推送到 SSE
      McpBridge().onRequestCompleted = (log) {
        // 没人订阅、也没人连 SSE 时直接早退
        if (_sseConnections.isEmpty && _resourceSubscriptions.isEmpty) return;
        // 有订阅者的会话收 notifications/resources/updated（MCP 规范），
        // 其余连接仍收老的 event: resource —— 见 notifyResourceUpdated
        notifyResourceUpdated('proxypin://requests/latest');
      };
      // 启动 SSE 心跳保活（每 30 秒发送 ping）；无订阅者时直接跳过
      _heartbeatTimer?.cancel();
      _heartbeatTimer = Timer.periodic(const Duration(seconds: 30), (_) {
        if (_sseConnections.isEmpty) return;
        _broadcastEvent('ping', {
          'timestamp': DateTime.now().toIso8601String(),
        });
      });

      // 通知状态变化
      onStatusChanged?.call();

      // 运行状态持久化：启动成功后同步启用标记，避免重启后状态与预期不一致
      config.mcpEnabled = true;
      ConfigAutoSave.markChanged();
    } catch (e) {
      _lastError = e.toString();
      logger.e('Failed to start MCP server', error: e);
      // 启动失败必须把「半启动」的状态回滚干净，并通知监听者：
      //   - 端口已 bind 但后续步骤（预热/挂路由/心跳）失败时，`_server` 仍非空
      //     → isRunning 为 true，UI 显示「运行中」，而实际上没人 listen/没挂心跳，
      //     再点一次启动还会被 `if (isRunning) return;` 直接吞掉 —— 服务永久半死。
      //   - 旧实现这里不发 onStatusChanged：设置页拿不到失败结果，仍把开关
      //     画成「已开启」（只有重启 App 才会修正）。
      await _rollbackPartialStart();
      onStatusChanged?.call();
    }
  }

  /// 回滚 [_startNow] 里已经完成的那部分启动动作（幂等）。
  Future<void> _rollbackPartialStart() async {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    McpBridge().onRequestCompleted = null;
    try {
      await _server?.close(force: true);
    } catch (e) {
      logger.w('MCP rollback: close http server failed', error: e);
    }
    _server = null;
    try {
      await _unixServer?.close(force: true);
    } catch (e) {
      logger.w('MCP rollback: close unix socket failed', error: e);
    }
    _unixServer = null;
    final sockPath = _unixSocketPath;
    _unixSocketPath = null;
    if (sockPath != null) {
      try {
        final f = io.File(sockPath);
        if (await f.exists()) await f.delete();
      } catch (_) {
        // socket 文件删不掉无所谓
      }
    }
    try {
      await _h2Server?.stop();
    } catch (e) {
      logger.w('MCP rollback: stop h2 server failed', error: e);
    }
    _h2Server = null;
    _h2Port = null;
  }

  /// [persistState] 为 true 时将"手动停止"写入配置（重启不自动拉起）；
  /// 应用退出清理等场景传 false，避免误把自动清理当成用户操作。
  Future<void> stop({bool persistState = true}) =>
      _synchronized(() => _stopNow(persistState: persistState));

  /// 关闭监听：先优雅关（等在处理的请求收尾），2 秒没关干净就强制关。
  ///
  /// 旧实现直接 `await server.close()`：只要还有一个长调用（wait_for_flow 的
  /// 超时上限是 120 秒）或一条客户端半开的连接，stop() 就永远不返回；而
  /// start/stop/restart 全部串在 [_synchronized] 的锁上 —— 卡住一次之后，
  /// 后面每一次启停都排队等死，MCP 服务再也起不来（UI 上就是「开关点不动」）。
  static Future<void> _closeServerGracefully(io.HttpServer? srv) async {
    if (srv == null) return;
    try {
      await srv.close().timeout(const Duration(seconds: 2));
    } catch (e) {
      try {
        await srv.close(force: true);
      } catch (_) {
        // 已经关掉了
      }
    }
  }

  Future<void> _stopNow({required bool persistState}) async {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;

    // 停掉周期清理器，并清空会话（旧的每会话 Timer 已改为单周期清理）
    _sessionSweeper?.cancel();
    _sessionSweeper = null;
    for (var session in _streamSessions.values) {
      session.stream = null;
    }
    _streamSessions.clear();
    _resourceSubscriptions.clear();

    // 关闭所有 SSE 连接（先取快照再遍历）
    for (var conn in _snapshotSseConnections()) {
      try {
        // SSE 的另一端可能已经不再读了（写缓冲积压），close() 的 future 会一直挂着；
        // 而 stop/start/restart 全串在同一把 [_synchronized] 锁上，这里卡一次，
        // 之后所有启停都排队等死（服务再也起不来）。给它一个上限。
        await conn.close().timeout(const Duration(seconds: 2));
      } catch (e) {
        // ignore（含超时）
      }
    }
    _sseConnections.clear();

    // 清除回调
    McpBridge().onRequestCompleted = null;

    await _closeServerGracefully(_server);
    _server = null;
    await _closeServerGracefully(_unixServer);
    _unixServer = null;
    await _h2Server?.stop();
    _h2Server = null;
    _h2Port = null;
    _routeHandler = handleRequest;
    final sockPath = _unixSocketPath;
    _unixSocketPath = null;
    if (sockPath != null) {
      try {
        final f = io.File(sockPath);
        if (await f.exists()) await f.delete();
      } catch (_) {
        // socket 文件已被 HttpServer.close 收走，删不掉也无所谓
      }
    }

    // stdio 桥的握手文件与运行端口绑定，停止时一并清理
    await _removeHandshake();
    // 清理 Streamable HTTP 会话
    _streamSessions.clear();
    // 手动停止时清除错误状态
    _lastError = null;
    // 通知状态变化
    onStatusChanged?.call();

    // 运行状态持久化：手动停止后写入配置，重启应用不再自动拉起
    if (persistState) {
      try {
        var config = await Configuration.instance;
        config.mcpEnabled = false;
        ConfigAutoSave.markChanged();
      } catch (e) {
        logger.w('Failed to persist MCP stop state', error: e);
      }
    }
  }

  /// 起（或重启）Unix domain socket 监听。
  ///
  /// 复用同一份 [_routeHandler]，所以所有端点（/mcp、/health、/metrics…）在
  /// socket 上都可用。Windows 上 Dart 的 HttpServer 不支持 bind 到 AF_UNIX
  /// 路径（InternetAddressType.unix 只在 posix 上有），直接跳过。
  Future<void> _startUnixSocket(
      String? path, void Function(io.HttpRequest) route) async {
    try {
      await _unixServer?.close();
    } catch (_) {}
    _unixServer = null;
    _unixSocketPath = null;
    if (path == null || path.isEmpty) return;
    if (io.Platform.isWindows) {
      logger.i('MCP unix socket skipped on Windows (AF_UNIX not supported)');
      return;
    }
    try {
      final f = io.File(path);
      if (await f.exists()) await f.delete();
      final srv = await io.HttpServer.bind(path, 0);
      srv.autoCompress = false; // 回环 Unix socket 不做无谓 gzip
      srv.listen(route);
      _unixServer = srv;
      _unixSocketPath = path;
      logger.i('MCP Server also listening on unix socket $path');
    } catch (e) {
      logger.w('MCP unix socket bind failed ($path)', error: e);
    }
  }

  /// 当前实际在用的 unix socket 路径（未启用/绑定失败时 null），供 UI 展示。
  String? get unixSocketPath => _unixSocketPath;

  /// 当前 h2c 实际监听端口（未启用时 null），供 UI 展示。
  int? get h2cPort => _h2Port;

  /// h2c 请求入口：与 HTTP/1.1 共用 [_processJsonRpc]，只多一层路由与鉴权。
  Future<McpH2Response> _handleH2Request(McpH2Request req) async {
    final path = req.path.split('?').first;
    if (req.method == 'GET' && isPublicEndpoint(path)) {
      final gate2 = McpToolRuntime.gate;
      return McpH2Response.json(
          200,
          jsonEncode({
            'status': 'ok',
            'server': 'ProxyPin MCP',
            'version': appVersion,
            'protocol_version': protocolVersion,
            'protocol': 'h2c',
            // 与 HTTP/1.1 的 /health 同口径（客户端不必分辨走哪条传输）
            'sse_connections': _sseConnections.length,
            'sessions': _streamSessions.length,
            'inflight': McpMetrics.instance.inflight,
            'gate': {
              'running': gate2.running,
              'queued': gate2.queued,
              'max_concurrent': gate2.maxConcurrent,
              'saturated': gate2.isSaturated,
            },
            'gate.saturated': gate2.isSaturated,
          }));
    }
    if (req.method != 'POST') {
      return McpH2Response.json(405, jsonEncode({'error': 'method not allowed'}));
    }
    if (path != '/mcp' && path != '/messages') {
      return McpH2Response.json(404, jsonEncode({'error': 'not found'}));
    }
    // 局域网 + 鉴权时，h2 走同一套 Bearer 校验
    if (_lanMode && _authEnabled) {
      final token = _token;
      final auth = req.headers['authorization'] ?? '';
      // 必须用 Uri 解析 query：旧实现 `req.path.split('token=').last` 在
      // `/mcp?a=1&token=xxx&b=2` 下取到的是 `xxx&b=2`（永远鉴权失败），
      // 在 `/mcp?token=` 这种空值下又会把整条路径当 token 比。
      final query = Uri.tryParse(req.path)?.queryParameters['token'] ?? '';
      final bearer = auth.toLowerCase().startsWith('bearer ')
          ? auth.substring(7).trim()
          : auth.trim();
      final ok = token != null &&
          token.isNotEmpty &&
          (_constantTimeEquals(bearer, token) ||
              _constantTimeEquals(query, token));
      if (!ok) {
        return McpH2Response.json(
            401, jsonEncode({'error': 'unauthorized: Bearer token required'}));
      }
    }
    // 畸形 JSON / 非法 UTF-8 → 400 + -32700（旧实现在这里 jsonDecode 抛异常，
    // 掉进下面的 catch 变成 500，与 /mcp 的契约不一致）
    final dynamic decoded;
    try {
      decoded = decodeRpcPayload(req.body);
    } on McpBodyParseException catch (e) {
      return McpH2Response.json(400, jsonEncode(parseErrorResponse(e.message)));
    }
    if (decoded is! Map && decoded is! List) {
      return McpH2Response.json(
          400,
          jsonEncode({
            'jsonrpc': '2.0',
            'id': null,
            'error': {'code': -32600, 'message': 'Invalid Request'},
          }));
    }
    try {
      final out = await _processBodyBytes(decoded,
          scope: McpRpcScope(
            sessionId: req.headers['mcp-session-id'],
            peer: req.peer,
            transport: 'h2c',
          ));
      if (out == null) return McpH2Response(202, const <int>[]);
      return McpH2Response(200, out);
    } catch (e) {
      return McpH2Response.json(500, jsonEncode({'error': '$e'}));
    }
  }

  /// 400 + JSON-RPC -32700（Parse error）：所有入口共用同一份响应体。
  static Map<String, dynamic> parseErrorResponse(String detail) => {
        'jsonrpc': '2.0',
        'id': null,
        'error': {'code': -32700, 'message': 'Parse error: $detail'},
      };

  /// 读请求体字节（HttpRequest 本身就是字节流）。
  static Future<List<int>> _readBodyBytes(io.HttpRequest request) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in request) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  /// 读 + 解码。error 非 null 时调用方回 400 + -32700。
  Future<({dynamic value, String? error})> _decodeRpcRequest(
      io.HttpRequest request) async {
    final List<int> bytes;
    try {
      bytes = await _readBodyBytes(request);
    } catch (e) {
      return (value: null, error: 'cannot read request body: $e');
    }
    try {
      return (value: decodeRpcPayload(bytes), error: null);
    } on McpBodyParseException catch (e) {
      return (value: null, error: e.message);
    }
  }

  /// 请求 → 分派作用域（取消令牌 / 资源订阅都要靠它隔离）。
  static McpRpcScope scopeOf(io.HttpRequest request, {String? sessionId}) {
    // stdio 桥会在请求头里声明自己（Mcp-Transport: stdio），取消键用固定前缀
    final declared = request.headers.value('mcp-transport');
    final transport = (declared != null && declared.isNotEmpty)
        ? declared.toLowerCase()
        : (request.connectionInfo == null ? 'unix' : 'http');
    String? peer;
    try {
      final info = request.connectionInfo;
      // 只取 IP，**不能带 remotePort**：`notifications/cancelled` 是与被取消的
      // tools/call 并发的另一个 HTTP 请求 —— 原请求还占着连接、响应没回，
      // 取消通知必然走另一条连接，源端口不同。把端口写进取消键就等于让
      // 取消永远匹配不上（旧实现就是这样，日志里 matched 恒为 false）。
      if (info != null) peer = info.remoteAddress.address;
    } catch (_) {
      peer = null;
    }
    return McpRpcScope(
      sessionId: sessionId ?? request.headers.value('Mcp-Session-Id'),
      peer: peer,
      transport: transport,
    );
  }

  /// 只处理「请求体 → 响应 JSON 文本」这一步，供 h2 路径复用。
  ///
  /// 不复用 `_handleHttpRequest` 是因为那条路径直接写 `HttpResponse`；
  /// 这里直接返回编码后的字节，走 [_encodeJsonCached]（工具表缓存命中）。
  Future<List<int>?> _processBodyBytes(dynamic decoded, {McpRpcScope? scope}) async {
    final responses =
        await _processRpcBody(decoded, scope: scope ?? McpRpcScope.local);
    if (responses == null || responses.isEmpty) return null;
    // 单条请求仍回单个对象，批量才回数组（与既有 h2 契约一致）
    return _encodeJsonCached(decoded is List ? responses : responses.first);
  }

  /// 所有传输入口（/mcp、/messages、Streamable HTTP、h2c）共用的 JSON-RPC body 分派。
  ///
  /// 批量中连续的只读 tools/call 按 [_batchWidth] 并发，写操作严格按原序执行；
  /// 非对象的批量项按 JSON-RPC 规范返回 -32600（旧实现 `as Map` 抛 500）。
  /// [preCheck] 供无状态模式做请求头一致性校验：返回非 null 时该条不再执行。
  /// 返回 null 表示纯通知批（HTTP 202）。
  Future<List<Map<String, dynamic>>?> _processRpcBody(
    dynamic decoded, {
    Map<String, dynamic>? Function(Map<String, dynamic> jsonRpc)? preCheck,
    McpRpcScope scope = McpRpcScope.local,
  }) async {
    Map<String, dynamic> invalidRequest() => {
          'jsonrpc': '2.0',
          'id': null,
          'error': {'code': -32600, 'message': 'Invalid Request'},
        };

    if (decoded is List) {
      if (decoded.isEmpty) return null;
      final entries = <Map<String, dynamic>?>[];
      for (final item in decoded) {
        entries.add(item is Map ? Map<String, dynamic>.from(item) : null);
      }
      final slots = List<Map<String, dynamic>?>.filled(entries.length, null);
      var ri = 0;
      while (ri < entries.length) {
        final entry = entries[ri];
        if (entry == null) {
          slots[ri] = invalidRequest();
          ri++;
          continue;
        }
        final pre = preCheck?.call(entry);
        if (pre != null) {
          slots[ri] = pre;
          ri++;
          continue;
        }
        if (_isParallelizableRpc(entry)) {
          final chunk = <int>[];
          while (ri < entries.length && chunk.length < _batchWidth) {
            final candidate = entries[ri];
            if (candidate == null) break;
            if (chunk.isNotEmpty) {
              final p = preCheck?.call(candidate);
              if (p != null) {
                slots[ri] = p;
                ri++;
                continue;
              }
            }
            if (!_isParallelizableRpc(candidate)) break;
            chunk.add(ri);
            ri++;
          }
          if (chunk.isNotEmpty) {
            final done = await Future.wait(
                chunk.map((j) => _processJsonRpc(entries[j]!, scope: scope)));
            for (var k = 0; k < chunk.length; k++) {
              slots[chunk[k]] = done[k];
            }
          }
        } else {
          slots[ri] = await _processJsonRpc(entry, scope: scope);
          ri++;
        }
      }
      final responses = <Map<String, dynamic>>[
        for (final r in slots)
          if (r != null) r,
      ];
      return responses.isEmpty ? null : responses;
    }
    if (decoded is Map) {
      final jsonRpc = Map<String, dynamic>.from(decoded);
      final pre = preCheck?.call(jsonRpc);
      if (pre != null) return [pre];
      final r = await _processJsonRpc(jsonRpc, scope: scope);
      return r == null ? null : [r];
    }
    return [invalidRequest()];
  }

  void _handleOptions(io.HttpRequest request) {
    final response = request.response;
    _setCorsHeaders(response);
    response.headers.set('Access-Control-Max-Age', '86400');
    response.close();
  }

  /// SSE 长连接（`/sse` 与 legacy `/mcp` 的 GET 共用）。
  ///
  /// [endpoint] 是回给客户端的 POST 地址，[label] 只用于日志区分两条入口。
  void _handleSse(
    io.HttpRequest request, {
    String endpoint = '/messages',
    String label = 'SSE',
  }) {
    final response = request.response;
    _setCorsHeaders(response);
    // SSE 必须关掉 dart:io 的输出缓冲：默认 bufferOutput=true 时首帧（endpoint 事件）
    // 要等缓冲写满 8KB 或连接关闭才会真正发出去 —— 客户端拿不到 endpoint，
    // 表现成「连上了但一直不回话」（GET /mcp 那条 SSE 流同因）。
    response.bufferOutput = false;
    response.headers.contentType = io.ContentType('text', 'event-stream');
    response.headers.add('Cache-Control', 'no-cache');
    response.headers.add('Connection', 'keep-alive');

    // 发送 endpoint 告知客户端 POST 地址
    response.write('event: endpoint\ndata: $endpoint\n\n');
    response.flush();

    if (!_addSseConnection(response)) {
      response.write('event: error\ndata: too many concurrent connections\n\n');
      response.close();
      return;
    }

    logger.i('New MCP $label connection');

    response.done
        .then((_) {
          _removeSseConnection(response);
          logger.i('MCP $label connection closed');
        })
        .catchError((e) {
          _removeSseConnection(response);
        });
  }

  /// 取 JSON-RPC 的 `params` 对象（不是对象时返回 null）。
  ///
  /// JSON-RPC 2.0 允许 params 是数组，MCP 用对象。客户端给了别的类型（数组、
  /// 字符串、数字）时，旧实现是 `request['params'] as Map<String, dynamic>?`，
  /// 直接抛 TypeError → 被 `_processJsonRpc` 的兜底 catch 收成
  /// `-32603 Internal error`：一次普通的参数错误，看起来像服务端崩了。
  /// 现在统一交给调用方回 -32602。
  static Map<String, dynamic>? _paramsOf(Map<String, dynamic> request) {
    final params = request['params'];
    // jsonDecode 出来的就是 Map<String, dynamic>，直接返回不复制（热路径）；
    // 其它 Map 实现（测试里手写的 <String, Object> 等）才需要拷一份。
    if (params is Map<String, dynamic>) return params;
    if (params is Map) return Map<String, dynamic>.from(params);
    return null;
  }

  /// JSON-RPC 2.0「body 既不是对象也不是数组」的统一错误体。
  static Map<String, dynamic> _invalidRequestResponse() => {
        'jsonrpc': '2.0',
        'id': null,
        'error': {'code': -32600, 'message': 'Invalid Request'},
      };

  /// `/messages`、`/mcp`（legacy）、`/mcp`（Streamable HTTP）三条 POST 路径的
  /// **唯一实现**。三者此前的差异全是「三份逐行拷贝各自漂移」的结果：
  ///   - `/messages` 与 legacy `/mcp` 只回一个 `Access-Control-Allow-Origin`
  ///     （缺 Allow-Methods / Allow-Headers / Expose-Headers，浏览器端预检过不去）；
  ///   - Streamable 那条漏了「body 既不是对象也不是数组」的校验，会回 200 +
  ///     -32600 而不是 400（-32700 的畸形 JSON 分支倒是补上了）。
  /// 现在差别只剩两个参数：[streamable]（无状态头校验 + 会话建立/回传）与
  /// [sessionId]（作用域隔离用的入站会话 id）。
  Future<void> _handleRpcPost(
    io.HttpRequest request, {
    bool streamable = false,
    String? sessionId,
  }) async {
    final response = request.response;
    if (request.method != 'POST') {
      _setCorsHeaders(response);
      response.statusCode = io.HttpStatus.methodNotAllowed;
      response.close();
      return;
    }

    try {
      // 先设置 CORS 和 Content-Type，确保异常时响应也包含 CORS 头
      _setCorsHeaders(response);
      response.headers.contentType = io.ContentType.json;

      // 畸形 JSON / 非法 UTF-8 → 400 + -32700（旧实现 jsonDecode 抛
      // FormatException 被外层 catch 收成 500）
      final body = await _decodeRpcRequest(request);
      if (body.error != null) {
        response.statusCode = io.HttpStatus.badRequest;
        response.write(jsonEncode(parseErrorResponse(body.error!)));
        await response.close();
        return;
      }
      final decoded = body.value;
      if (decoded is! Map && decoded is! List) {
        response.statusCode = io.HttpStatus.badRequest;
        response.write(jsonEncode(_invalidRequestResponse()));
        await response.close();
        return;
      }

      // 2026-07-28 无状态模式：客户端通过 MCP-Protocol-Version 头声明协议版本，
      // 并校验 Mcp-Method / Mcp-Name 与 body 一致。只有 Streamable 这条走无状态。
      final clientProtocol = request.headers.value('MCP-Protocol-Version');
      final checkStateless = streamable &&
          statelessEnabled &&
          clientProtocol != null &&
          clientProtocol != '2024-11-05';
      final responses = await _processRpcBody(
        decoded,
        preCheck: checkStateless
            ? (jsonRpc) => _applyStatelessHeaders(request, jsonRpc)
            : null,
        scope: scopeOf(request, sessionId: sessionId),
      );

      // 会话建立：仅旧版（2024-11-05 等握手协议）在 initialize 成功后返回会话 ID；
      // 无状态模式（2026-07-28）不创建会话。续期只在 _getOrCreateSession 里做一次
      // （旧实现在调用点先 touch 一次、进去又 touch 一次，同一请求重置两遍窗口）。
      if (streamable) {
        final created = _getOrCreateSession(request, decoded);
        if (created != null) response.headers.set('Mcp-Session-Id', created);
      }

      if (responses == null || responses.isEmpty) {
        // 纯通知批：按规范不返回响应体
        response.statusCode = io.HttpStatus.accepted;
      } else if (decoded is List) {
        await _writeJsonBody(response, responses, request: request);
      } else {
        await _writeJsonBody(response, responses.first, request: request);
      }
      await response.close();
    } catch (e) {
      logger.e('MCP rpc post error (streamable=$streamable)', error: e);
      // 客户端在长调用期间断开连接时，response 已经关闭：这里再 write/close
      // 会二次抛错，从 listen 回调里冒出去变成未捕获异步错误。
      try {
        _setCorsHeaders(response);
        response.statusCode = io.HttpStatus.internalServerError;
        response.write(jsonEncode({'error': e.toString()}));
        await response.close();
      } catch (_) {
        // response already closed
      }
    }
  }

  /// SSE 传输的 POST 端点（`/messages`）。
  Future<void> _handleMessages(io.HttpRequest request) =>
      _handleRpcPost(request);

  /// 处理 /mcp 端点 - Streamable HTTP 传输
  /// POST: JSON-RPC 请求/响应
  /// GET: SSE 流式连接
  Future<void> _handleMcp(io.HttpRequest request) async {
    if (request.method == 'GET') {
      // SSE 流式连接（POST 地址就是本端点）
      _handleSse(request, endpoint: '/mcp', label: 'streamable HTTP');
      return;
    }

    return _handleRpcPost(request);
  }

  /// 生成 MCP 会话 ID
  String _generateSessionId() {
    return RandomUtil.randomString(32);
  }

  /// Streamable HTTP 传输处理（MCP 最新传输方式）
  /// GET /mcp: 建立 SSE 流（可携带 Mcp-Session-Id）
  /// POST /mcp: JSON-RPC 请求（可携带 Mcp-Session-Id 并返回流式响应）
  Future<void> _handleStreamableHttp(io.HttpRequest request) async {
    // 未知/已过期的 Mcp-Session-Id 必须显式 404，不再静默忽略后按无状态处理
    final incomingSession = request.headers.value('Mcp-Session-Id');
    if (incomingSession != null &&
        incomingSession.isNotEmpty &&
        !_streamSessions.containsKey(incomingSession)) {
      final response = request.response;
      _setCorsHeaders(response);
      response.statusCode = io.HttpStatus.notFound;
      response.write(jsonEncode({'error': 'Unknown MCP session'}));
      response.close();
      return;
    }
    if (request.method == 'GET') {
      _handleStreamableHttpGet(request);
      return;
    }
    return _handleRpcPost(request, streamable: true, sessionId: incomingSession);
  }

  /// 2026-07-28 无状态模式：校验 MCP-Protocol-Version / Mcp-Method / Mcp-Name 头
  /// 与 JSON-RPC body 一致性。不一致时返回 -32020 错误。
  /// 返回 null 表示校验通过，可继续正常处理。
  Map<String, dynamic>? _applyStatelessHeaders(
    io.HttpRequest request,
    Map<String, dynamic> jsonRpc,
  ) {
    final headerVersion = request.headers.value('MCP-Protocol-Version');
    final headerMethod = request.headers.value('Mcp-Method');
    final headerName = request.headers.value('Mcp-Name');

    // body 中的协议版本（_meta 字段）与头不一致时拒绝
    final metaVersion = (jsonRpc['_meta'] is Map)
        ? (jsonRpc['_meta'] as Map)['protocolVersion']
        : null;
    if (headerVersion != null &&
        metaVersion != null &&
        headerVersion != metaVersion) {
      return {
        'jsonrpc': '2.0',
        'id': jsonRpc['id'],
        'error': {
          'code': -32020,
          'message':
              'MCP-Protocol-Version header ($headerVersion) does not match _meta.protocolVersion ($metaVersion)',
        },
      };
    }

    // 头部 method 与 body method 不一致时拒绝
    final bodyMethod = jsonRpc['method'];
    if (headerMethod != null &&
        bodyMethod != null &&
        headerMethod != bodyMethod) {
      return {
        'jsonrpc': '2.0',
        'id': jsonRpc['id'],
        'error': {
          'code': -32020,
          'message':
              'Mcp-Method header ($headerMethod) does not match body method ($bodyMethod)',
        },
      };
    }

    // 头部 name 与 body 的 params.name 不一致时拒绝。
    // 上面 doc 里写了「校验 MCP-Protocol-Version / Mcp-Method / Mcp-Name 头」，
    // 但这里一直只校验了前两个 —— headerName 读出来就没人用过。
    // 工具名对不上意味着客户端状态已经错乱，放过去会以「另一个工具」的身份执行。
    final bodyName = (jsonRpc['params'] is Map) ? (jsonRpc['params'] as Map)['name'] : null;
    if (headerName != null && bodyName != null && headerName != bodyName) {
      return {
        'jsonrpc': '2.0',
        'id': jsonRpc['id'],
        'error': {
          'code': -32020,
          'message': 'Mcp-Name header ($headerName) does not match params.name ($bodyName)',
        },
      };
    }

    return null;
  }

  /// 会话空闲上限（滑动过期）。
  static const Duration sessionIdleTimeout = Duration(hours: 1);

  /// 会话清理周期：一个 Timer 覆盖所有会话。
  static const Duration sessionSweepInterval = Duration(minutes: 2);

  /// 会话清理器（首次建会话时启动）。
  Timer? _sessionSweeper;

  /// 每次使用会话只做两件事：记 lastUsed、挪到 LRU 队尾。
  ///
  /// 旧实现给每个会话挂一个 1h Timer，每次 touch 都要 cancel + 新建 ——
  /// 那是「每请求一次 Timer 分配」，而且 Timer 数随会话数增长。现在只有
  /// 一个周期清理器，会话过期按 lastUsed 判定。
  void _touchSession(String sessionId) {
    final session = _streamSessions.remove(sessionId);
    if (session == null) return;
    session.lastUsed = DateTime.now();
    _streamSessions[sessionId] = session;
  }

  void _ensureSessionSweeper() {
    _sessionSweeper ??=
        Timer.periodic(sessionSweepInterval, (_) => _sweepSessions());
  }

  /// 清理空闲超时的会话（连同它的 SSE 流与资源订阅）。
  void _sweepSessions() {
    if (_streamSessions.isEmpty) return;
    final now = DateTime.now();
    final dead = <String>[];
    for (final entry in _streamSessions.entries) {
      final last = entry.value.lastUsed;
      if (last == null || now.difference(last) > sessionIdleTimeout) {
        dead.add(entry.key);
      }
    }
    for (final id in dead) {
      final session = _streamSessions.remove(id);
      final stream = session?.stream;
      if (stream != null) {
        unawaited(stream.close().catchError((_) {}));
      }
      _forgetSubscriptions(id);
      logger.i('MCP streamable HTTP session expired: $id');
    }
  }

  /// 根据请求提取或创建 Streamable HTTP 会话
  String? _getOrCreateSession(io.HttpRequest request, dynamic decoded) {
    // 客户端请求头中带的会话 ID
    final existingId = request.headers.value('Mcp-Session-Id');
    if (existingId != null && _streamSessions.containsKey(existingId)) {
      _touchSession(existingId);
      return existingId;
    }

    // 仅对 initialize 请求创建新会话
    final isInitialize = decoded is Map && decoded['method'] == 'initialize';
    if (!isInitialize) return null;

    final sessionId = _generateSessionId();
    final session = _StreamableSession()..lastUsed = DateTime.now();
    _streamSessions[sessionId] = session;
    // 一个周期清理器覆盖所有会话（原来每个会话一个 1h Timer）
    _ensureSessionSweeper();
    // 数量上限：淘汰最早创建（最久未刷新）的会话，其 SSE 输出流一并关闭
    while (_streamSessions.length > maxStreamSessions) {
      final oldestId = _streamSessions.keys.first;
      final oldest = _streamSessions.remove(oldestId);
      final stream = oldest?.stream;
      if (stream != null) {
        unawaited(stream.close().catchError((_) {}));
      }
      _forgetSubscriptions(oldestId);
      logger.i('MCP streamable HTTP session evicted: $oldestId');
    }
    return sessionId;
  }

  /// GET /mcp — 建立 SSE 输出流（Streamable HTTP 的 GET 模式）
  void _handleStreamableHttpGet(io.HttpRequest request) {
    // 这个入口是 fire-and-forget 调用的（见 handleRequest），外面没有 try/catch：
    // 这里抛出的任何异常都会变成「未捕获异步错误」，而且 response 永远不会
    // close —— 连接就挂在服务器上直到超时。所以整段自己兜底。
    try {
      _handleStreamableHttpGetInner(request);
    } catch (e) {
      logger.e('MCP GET /mcp failed', error: e);
      try {
        final response = request.response;
        _setCorsHeaders(response);
        response.statusCode = io.HttpStatus.internalServerError;
        response.write(jsonEncode({'error': '$e'}));
        response.close();
      } catch (_) {
        // 头已经发出去了（已经是 200 SSE 流）：只能放弃这条连接
      }
    }
  }

  void _handleStreamableHttpGetInner(io.HttpRequest request) {
    final rawSessionId = request.headers.value('Mcp-Session-Id');
    // 空值的 Mcp-Session-Id 头（客户端拼串打错、代理转发加了空头）按「没带」处理。
    // 旧实现只判 null 不判 isEmpty：下面 `_streamSessions[sessionId]!` 直接抛
    // 空值断言错误（对应会话根本不存在），整个 GET 请求挂死。
    final sessionId =
        (rawSessionId != null && rawSessionId.isNotEmpty) ? rawSessionId : null;
    if (sessionId != null && !_streamSessions.containsKey(sessionId)) {
      final response = request.response;
      _setCorsHeaders(response);
      response.statusCode = io.HttpStatus.notFound;
      response.write(jsonEncode({'error': 'Unknown MCP session'}));
      response.close();
      return;
    }
    final response = request.response;
    _setCorsHeaders(response);
    // 同 _handleSse：SSE 流要关掉输出缓冲，否则 endpoint 事件会被 dart:io 攒在缓冲里
    // （8KB 或连接关闭才发），客户端干等 → 超时。
    response.bufferOutput = false;
    response.headers.contentType = io.ContentType('text', 'event-stream');
    response.headers.add('Cache-Control', 'no-cache');
    response.headers.add('Connection', 'keep-alive');

    // 关联到会话（若有），并续期
    if (sessionId != null) {
      _touchSession(sessionId);
      final session = _streamSessions[sessionId];
      if (session != null) {
        session.stream = response;
        logger.i('MCP streamable HTTP session $sessionId connected (GET)');
      }
    }

    response.write('event: endpoint\ndata: /mcp\n\n');
    response.flush();

    if (!_addSseConnection(response)) {
      response.write('event: error\ndata: too many concurrent connections\n\n');
      response.close();
      return;
    }
    void onGone() {
      _removeSseConnection(response);
      if (sessionId != null) {
        final session = _streamSessions[sessionId];
        if (session != null && session.stream == response) {
          session.stream = null;
        }
        // 流断了就摘掉订阅，否则订阅表里会留下永远推不到的死会话
        _forgetSubscriptions(sessionId);
      }
    }

    response.done.then((_) {
      onGone();
    }).catchError((_) {
      onGone();
    });
  }

  /// 设置统一的 CORS 头
  void _setCorsHeaders(io.HttpResponse response) {
    response.headers.add('Access-Control-Allow-Origin', '*');
    response.headers.add('Access-Control-Allow-Methods', 'POST, GET, OPTIONS');
    response.headers.add(
      'Access-Control-Allow-Headers',
      'Content-Type, Accept, Mcp-Session-Id, MCP-Protocol-Version, Mcp-Method, '
          'Mcp-Name, Last-Event-ID, Authorization',
    );
    response.headers.add('Access-Control-Expose-Headers', 'Mcp-Session-Id');
  }

  /// 工具是否启用（可在设置中单独开关）
  bool _isToolEnabled(String name) {
    return McpBridge().isToolEnabled(name);
  }

  /// 广播 SSE 事件
  void _broadcastEvent(String event, Object data) {
    // 没有订阅者时早退：避免每 30 秒心跳/每次请求完成都做快照拷贝 + jsonEncode + flush
    if (_sseConnections.isEmpty) return;
    // 帧体在循环外拼一次：旧实现在每个连接里重复 jsonEncode 同一个 payload，
    // N 条连接就是 N 次编码 + 3N 次 write。编码与连接数无关，只该做一次。
    final frame = 'event: $event\ndata: ${jsonEncode(data)}\n\n';
    var deadConnections = <io.HttpResponse>[];
    // 使用快照遍历，避免遍历期间被并发修改
    for (var conn in _snapshotSseConnections()) {
      try {
        // 单次 write 保证帧不撕裂（event/data 之间不会被其他广播插进来）
        conn.write(frame);
        // 立即刷新确保数据及时发送，避免缓冲延迟
        conn.flush();
      } catch (e) {
        // 标记死连接以便移除
        deadConnections.add(conn);
      }
    }
    // 清理失败的连接
    if (deadConnections.isNotEmpty) {
      for (var conn in deadConnections) {
        _removeSseConnection(conn);
      }
    }
  }

  /// 向**订阅了 [uri] 的会话**推 `notifications/resources/updated`。
  ///
  /// 没有任何订阅者时退回旧的 `event: resource` 广播（老客户端只认这个），
  /// 这样两类客户端都能收到更新，也不会对同一批连接重复推两种帧。
  void notifyResourceUpdated(String uri) {
    final subs = _resourceSubscriptions[uri];
    final targets = <io.HttpResponse>{};
    if (subs != null && subs.isNotEmpty) {
      for (final id in subs.toList(growable: false)) {
        if (id == McpServer.sseSubscriberWildcard) {
          targets.addAll(_snapshotSseConnections());
          continue;
        }
        final stream = _streamSessions[id]?.stream;
        if (stream != null) targets.add(stream);
      }
    }
    if (targets.isEmpty) {
      _broadcastEvent('resource', {'uri': uri});
      return;
    }
    final payload = jsonEncode({
      'jsonrpc': '2.0',
      'method': 'notifications/resources/updated',
      'params': {'uri': uri},
    });
    final frame = 'event: notifications/resources/updated\ndata: $payload\n\n';
    for (final conn in targets) {
      try {
        conn.write(frame);
        conn.flush();
      } catch (_) {
        _removeSseConnection(conn);
      }
    }
  }

  /// `/metrics?format=prometheus` 的文本输出（Prometheus text 0.0.4）。
  ///
  /// 外部监控不用再加一层 exporter：`scrape_configs` 指到
  /// `http://127.0.0.1:9010/metrics?format=prometheus` 就能直接抓。
  String _prometheusMetrics() {
    final m = McpMetrics.instance.toJson();
    final gate = McpToolRuntime.gate;
    final sb = StringBuffer();

    void head(String name, String help, String type) {
      sb.writeln('# HELP $name $help');
      sb.writeln('# TYPE $name $type');
    }

    void scalar(String name, String help, String type, Object? value) {
      head(name, help, type);
      sb.writeln('$name ${value ?? 0}');
    }

    scalar('proxypin_mcp_calls_total', 'Total MCP tool calls', 'counter',
        m['total_calls']);
    scalar('proxypin_mcp_calls_failed_total', 'Failed MCP tool calls',
        'counter', m['failed_calls']);
    scalar('proxypin_mcp_calls_rejected_total', 'Calls rejected by the gate',
        'counter', m['rejected_calls']);
    scalar('proxypin_mcp_calls_timeout_total', 'Calls that timed out',
        'counter', m['timeout_calls']);
    scalar('proxypin_mcp_calls_invalid_total', 'Calls failing schema validation',
        'counter', m['invalid_calls']);
    scalar('proxypin_mcp_inflight', 'Tool calls in flight right now', 'gauge',
        m['inflight']);
    scalar('proxypin_mcp_inflight_peak', 'Peak concurrent tool calls', 'gauge',
        m['peak_inflight']);
    scalar('proxypin_mcp_uptime_seconds', 'Seconds since the MCP service started',
        'gauge', m['uptime_seconds']);
    scalar('proxypin_mcp_sessions', 'Live Streamable HTTP sessions', 'gauge',
        _streamSessions.length);
    scalar('proxypin_mcp_sse_connections', 'Live SSE connections', 'gauge',
        _sseConnections.length);
    scalar('proxypin_mcp_audit_buffered', 'Audit records in the ring buffer',
        'gauge', McpAuditLog.instance.length);
    scalar('proxypin_mcp_gate_running', 'Gate slots in use', 'gauge',
        gate.running);
    scalar('proxypin_mcp_gate_queued', 'Gate waiters queued', 'gauge',
        gate.queued);
    scalar('proxypin_mcp_gate_saturated', 'Gate saturated (1) or not (0)',
        'gauge', gate.isSaturated ? 1 : 0);

    void quantiles(String name, String help, Map<String, Object?> json) {
      head(name, help, 'gauge');
      for (final q in const [
        ('0.5', 'p50_ms'),
        ('0.95', 'p95_ms'),
        ('0.99', 'p99_ms'),
      ]) {
        sb.writeln('${name}{quantile="${q.$1}"} ${json[q.$2] ?? 0}');
      }
    }

    quantiles('proxypin_mcp_call_duration_ms',
        'Tool call duration quantiles in ms (all tools)', m);

    final byTool = m['by_tool'];
    if (byTool is Map && byTool.isNotEmpty) {
      head('proxypin_mcp_tool_calls_total', 'Tool calls per tool', 'counter');
      for (final e in byTool.entries) {
        final v = e.value is Map ? e.value as Map : const {};
        sb.writeln('proxypin_mcp_tool_calls_total{tool="${e.key}"} '
            '${v['calls'] ?? 0}');
      }
      head('proxypin_mcp_tool_failed_total', 'Failed calls per tool', 'counter');
      for (final e in byTool.entries) {
        final v = e.value is Map ? e.value as Map : const {};
        sb.writeln('proxypin_mcp_tool_failed_total{tool="${e.key}"} '
            '${v['failed'] ?? 0}');
      }
      head('proxypin_mcp_tool_duration_ms_p95', 'Per-tool p95 in ms', 'gauge');
      for (final e in byTool.entries) {
        final v = e.value is Map ? e.value as Map : const {};
        sb.writeln('proxypin_mcp_tool_duration_ms_p95{tool="${e.key}"} '
            '${v['p95_ms'] ?? 0}');
      }
    }
    return sb.toString();
  }

  /// 把某个订阅者（会话 id / 通配）从所有订阅里摘掉（断连清理）。
  void _forgetSubscriptions(String subscriberId) {
    for (final set in _resourceSubscriptions.values) {
      set.remove(subscriberId);
    }
    _resourceSubscriptions.removeWhere((_, v) => v.isEmpty);
  }

  /// 配置变更时通知所有 SSE 客户端刷新
  void _notifyConfigChanged(String category, [Map<String, dynamic>? details]) {
    if (_sseConnections.isEmpty && _resourceSubscriptions.isEmpty) return;
    _broadcastEvent('config_changed', {
      'category': category,
      'timestamp': DateTime.now().toIso8601String(),
      if (details != null) ...details,
    });
    // 订阅了 config 资源的客户端按规范收 resources/updated
    notifyResourceUpdated('proxypin://config/current');
  }

  /// 只读工具名判定（按前缀）。并发执行只对只读安全：写操作之间往往有因果
  /// （「先建规则再启用」），并发后语义就变了。
  /// 把 `ignore_line_pattern` 参数编译成正则；空/非法模式一律当作「不忽略」。
  /// 用 LLM 传入的模式很可能语法不对，这里不能抛异常把整个工具调用打挂。
  static RegExp? _safeLinePattern(Object? raw) {
    final s = raw == null ? '' : '$raw'.trim();
    if (s.isEmpty) return null;
    try {
      return RegExp(s);
    } catch (_) {
      return null;
    }
  }

  /// 两个文本块 → unified patch 载荷。
  /// `diff_texts` 与 `diff_flow_to_text` 共用，保证两边输出格式完全一致。
  static Map<String, dynamic> _textDiffPayload(
    String left,
    String right, {
    required int maxLines,
    required bool ignoreCase,
    required bool ignoreWhitespace,
    bool ignoreTrailingWhitespace = false,
    bool ignoreBlankLines = false,
    bool ignoreComments = false,
    bool ignoreNumbers = false,
    RegExp? ignoreLinePattern,
    int? contextOverride,
  }) {
    if (left.isEmpty && right.isEmpty) {
      return {'identical': true, 'stats': '0 added, 0 removed', 'patch': ''};
    }
    // 大文本不拒绝，只把上下文收窄到 1 行：hunk 体积小一半以上，
    // 而「哪里变了、变成什么」这条信息一点不少（省的是 token，不是能力）。
    final context = (contextOverride != null && contextOverride >= 0)
        ? contextOverride
        : ((left.length + right.length) > 500000 ? 1 : 3);
    final sw = Stopwatch()..start();
    // 只跑一次 diff：patch 与统计都基于同一份 hunks。
    final hunks = buildPatchHunks(
      left,
      right,
      context: context,
      ignoreCase: ignoreCase,
      ignoreWhitespace: ignoreWhitespace,
      ignoreTrailingWhitespace: ignoreTrailingWhitespace,
      ignoreBlankLines: ignoreBlankLines,
      ignoreComments: ignoreComments,
      ignoreNumbers: ignoreNumbers,
      ignoreLinePattern: ignoreLinePattern,
    );
    sw.stop();
    if (hunks.isEmpty) {
      return {
        'identical': true,
        'stats': '0 added, 0 removed',
        'hunks': 0,
        'added': 0,
        'removed': 0,
        'context_lines': context,
        'elapsed_ms': sw.elapsedMilliseconds,
        'patch': '',
      };
    }
    // 统计先按完整 hunks 数完：以前边截断边计数，patch 被 max_lines 截断时
    // added/removed 也一起变小，调用方会误以为只改了几行。
    var added = 0;
    var removed = 0;
    for (final h in hunks) {
      for (final l in h.lines) {
        if (l.startsWith('+')) {
          added++;
        } else if (l.startsWith('-')) {
          removed++;
        }
      }
    }
    final sb = StringBuffer()
      ..writeln('--- left')
      ..writeln('+++ right');
    var emitted = 2;
    var truncated = false;
    for (final h in hunks) {
      if (emitted >= maxLines) {
        truncated = true;
        break;
      }
      sb.writeln(h.header);
      emitted++;
      for (final l in h.lines) {
        if (emitted >= maxLines) {
          truncated = true;
          break;
        }
        sb.writeln(l);
        emitted++;
      }
      if (truncated) break;
    }
    return {
      'identical': false,
      'stats': '$added added, $removed removed, ${hunks.length} hunks',
      'hunks': hunks.length,
      'added': added,
      'removed': removed,
      'context_lines': context,
      'elapsed_ms': sw.elapsedMilliseconds,
      'patch': sb.toString(),
      if (truncated) 'patch_truncated': true,
    };
  }

  /// 标识符正则：词频统计用。3 字符起，避免把 `a`/`if` 这类噪音顶上来。
  static final RegExp _identStatRe = RegExp(r'[A-Za-z_][A-Za-z0-9_]{2,}');

  /// 极简 JSON path：`a.b[0].c` / `a.b[*].c` / `["k"]` / `$` 前缀可省。
  ///
  /// 不做完整 JSONPath（filter / recursive descent / slice）—— 那套语法的实现和
  /// 出错面都远大于收益。实际调用里 90% 是「取某个字段」和「遍历数组取字段」，
  /// 这两件事二十行就够，而且失败时能明确告诉调用方是路径写错了还是数据没有。
  static List<dynamic> _jsonPathHits(dynamic root, String path) {
    var p = path.trim();
    if (p.startsWith(r'$')) p = p.substring(1);
    if (p.startsWith('.')) p = p.substring(1);
    if (p.isEmpty) return <dynamic>[root];

    final tokens = <Object>[];
    var i = 0;
    while (i < p.length) {
      final c = p[i];
      if (c == '.') {
        i++;
        continue;
      }
      if (c == '[') {
        final close = p.indexOf(']', i);
        if (close < 0) return const <dynamic>[];
        final inner = p.substring(i + 1, close).trim();
        if (inner == '*') {
          tokens.add('*');
        } else {
          final bare = inner.replaceAll("'", '').replaceAll('"', '');
          final n = int.tryParse(bare);
          tokens.add(n ?? bare);
        }
        i = close + 1;
        continue;
      }
      var j = i;
      while (j < p.length && p[j] != '.' && p[j] != '[') {
        j++;
      }
      if (j > i) tokens.add(p.substring(i, j));
      i = j;
    }

    var cur = <dynamic>[root];
    for (final t in tokens) {
      final next = <dynamic>[];
      for (final v in cur) {
        if (t == '*') {
          if (v is List) {
            next.addAll(v);
          } else if (v is Map) {
            next.addAll(v.values);
          }
        } else if (t is int) {
          if (v is List && t >= 0 && t < v.length) next.add(v[t]);
        } else if (v is Map && v.containsKey(t)) {
          next.add(v[t]);
        }
      }
      cur = next;
      if (cur.isEmpty) break;
    }
    return cur;
  }

  static Map<String, dynamic> _jsonPathPayload(
    String path,
    String raw, {
    required String source,
  }) {
    final sw = Stopwatch()..start();
    // Rust 内核：单遍扫描 + 只求值路径经过的分支，不建整棵对象树；
    // 非法 JSON 返回 null，回退 Dart 以保留原有报错文案。
    List<dynamic>? hits;
    final slices = RustDiff.jsonPath(raw, path);
    if (slices != null) {
      try {
        hits = [for (final s in slices) jsonDecode(s)];
      } catch (_) {
        hits = null;
      }
    }
    if (hits == null) {
      dynamic root;
      try {
        root = jsonDecode(raw);
      } on FormatException catch (e) {
        return {'error': 'body is not valid JSON: ${e.message}', 'source': source};
      }
      hits = _jsonPathHits(root, path);
    }
    sw.stop();
    return {
      'source': source,
      'path': path,
      'count': hits.length,
      if (hits.length == 1) 'value': hits.first,
      if (hits.length != 1) 'values': hits,
      'elapsed_ms': sw.elapsedMilliseconds,
      if (hits.isEmpty) 'hint': 'Path matched nothing — check keys and array indexes',
    };
  }

  /// 文本结构统计。统计本体在 [TextStats] / [TextStructure]（纯函数、可单测），
  /// 这里只补 MCP 特有的词频与耗时。
  static Map<String, dynamic> _textStatsPayload(String text, {int topWords = 0}) {
    final sw = Stopwatch()..start();
    final stat = TextStats.of(text);
    final struct = TextStructure.of(text);
    // 平均行长按「去掉换行符的字符数 / 行数」算 —— 直接 chars/lines 会把 CRLF
    // 的两个字符摊到行里，短行文件会偏大得离谱。
    final contentChars = stat.chars -
        struct.lfCount -
        struct.crlfCount * 2 -
        struct.crCount;
    final out = <String, dynamic>{
      ...stat.toJson(),
      ...struct.toJson(),
      'avg_line_chars': stat.lines == 0
          ? 0.0
          : double.parse((contentChars / stat.lines).toStringAsFixed(1)),
    };
    if (topWords > 0) {
      final counts = <String, int>{};
      for (final m in _identStatRe.allMatches(text)) {
        final w = m.group(0)!;
        counts[w] = (counts[w] ?? 0) + 1;
      }
      final entries = counts.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      out['top_words'] = [
        for (final e in entries.take(topWords)) {'word': e.key, 'count': e.value}
      ];
    }
    out['elapsed_ms'] = sw.elapsedMilliseconds;
    return out;
  }

  /// 三方合并载荷。复用 UI 层同一个 [mergeThreeWay]，保证「AI 判断的冲突」
  /// 与「用户在合并页看到的冲突」是同一份结论，不会出现两套语义。
  static Map<String, dynamic> _threeWayPayload(
    String base,
    String mine,
    String theirs, {
    required bool markers,
    required bool includeResult,
    required int previewLines,
  }) {
    final sw = Stopwatch()..start();
    final r = mergeThreeWay(base, mine, theirs);
    final regions = <Map<String, dynamic>>[];
    for (final reg in r.regions) {
      final preview = <String>[];
      void add(String tag, List<String> ls) {
        for (final l in ls) {
          if (preview.length >= previewLines) return;
          preview.add('$tag $l');
        }
      }

      add('-', reg.baseLines);
      add('M', reg.mineLines);
      add('T', reg.theirsLines);
      regions.add({
        'status': reg.conflict ? 'conflict' : 'auto',
        // 行号给人看，1-based；end 是「到第几行为止」（含），纯插入时 start > end。
        'base_lines': [reg.baseStart + 1, reg.baseEnd],
        'mine_changed': reg.mineChanged,
        'theirs_changed': reg.theirsChanged,
        'same_result': reg.mineChanged &&
            reg.theirsChanged &&
            sameLineLists(reg.mineLines, reg.theirsLines),
        'preview': preview,
      });
    }
    final out = <String, dynamic>{
      'clean': r.conflicts == 0,
      'conflicts': r.conflicts,
      'auto_resolved': r.autoCount,
      'regions': regions,
      'elapsed_ms': sw.elapsedMilliseconds,
    };
    if (includeResult) out['result'] = r.compose(markers: markers);
    return out;
  }

  /// 只读（不改任何状态）的**公开工具名**白名单。
  ///
  /// 以前只按名字前缀猜（`get_` / `list_` / `search_` / `find_` …）。工具整合之后
  /// 大部分读工具改叫 `flows` / `flow` / `stats` / `inspect` / `compare`，
  /// 前缀全对不上 —— 批量里最该并发的几个读工具反而退化成串行，
  /// 一批 8 条 flows 就等于白等 7 个来回；`artex_*` 的查询类同样全落空。
  static const Set<String> _readOnlyTools = {
    'flows', 'flow', 'stats', 'inspect', 'compare',
    'diff_texts', 'diff_three_way', 'diff_flow_to_text', 'text_stats',
    'get_json_path', 'decode_grpc', 'calculator', 'generate_code',
    'apply_patch_to_text', 'wait_for_flow',
    'artex_health', 'artex_stats', 'artex_list_tasks', 'artex_get_task',
    'artex_list_findings', 'artex_get_finding', 'artex_logs',
    'artex_list_tools', 'artex_workspace_list', 'artex_workspace_read',
  };

  static bool _isReadOnlyToolName(String name) {
    if (_readOnlyTools.contains(name)) return true;
    // 前缀兜底：给后续新增的 get_xxx / list_xxx 用（含内部实现名）
    return name.startsWith('get_') ||
        name.startsWith('list_') ||
        name.startsWith('search_') ||
        name.startsWith('find_') ||
        name.startsWith('compare_') ||
        name.startsWith('diff_') ||
        name.startsWith('decode_') ||
        name.startsWith('calculate') ||
        // 纯计算、不碰任何状态：并发批处理里安全。
        name.startsWith('generate_code');
  }

  /// 只读的 `tools/call` 才能在 JSON-RPC 批量里并发。
  static bool _isParallelizableRpc(Map<String, dynamic> req) {
    if (req['method'] != 'tools/call') return false;
    final params = req['params'];
    if (params is! Map) return false;
    final name = params['name'];
    if (name is! String) return false;
    return _isReadOnlyToolName(name);
  }

  /// `batch_call` 的一条调用是否只读。
  static bool _isReadOnlyEntry(Object? entry) {
    if (entry is! Map) return false;
    return _isReadOnlyToolName(entry['tool']?.toString() ?? '');
  }

  /// JSON-RPC 批量 / batch_call 的并发宽度：按核数取 2~8（查询类几乎纯等待）。
  static int get _batchWidth =>
      io.Platform.numberOfProcessors.clamp(2, 8).toInt();

  Future<Map<String, dynamic>?> _processJsonRpc(
    Map<String, dynamic> request, {
    McpRpcScope scope = McpRpcScope.local,
  }) async {
    final method = request['method'];
    final id = request['id'];

    // JSON-RPC Response 结构
    Map<String, dynamic> response(dynamic result) {
      return {'jsonrpc': '2.0', 'id': id, 'result': result};
    }

    Map<String, dynamic> error(int code, String message) {
      return {
        'jsonrpc': '2.0',
        'id': id,
        'error': {'code': code, 'message': message},
      };
    }

    try {
      switch (method) {
        case 'initialize':
          // 协议协商：客户端声明支持的版本，服务端返回双方共同支持的最高版本
          // 2026-07-28 无状态客户端通常不再发 initialize，但保留兼容
          var negotiated = protocolVersion;
          final params = _paramsOf(request);
          // 不能 `as String?`：客户端把 protocolVersion 写成数字（1.0 / 2026）
          // 时强转抛 TypeError，被外层 catch 收成 -32603 Internal error ——
          // 一个普通的版本协商参数不该看起来像服务端崩了。
          final clientVersion = mcpAsString(params?['protocolVersion'])?.trim();
          if (clientVersion != null) {
            if (legacyProtocolVersions.contains(clientVersion)) {
              // 旧版客户端：回复其版本，走有状态握手路径
              negotiated = clientVersion;
            }
            // 客户端版本比服务端新或相同：返回服务端版本
          }
          return response({
            'protocolVersion': negotiated,
            'capabilities': {
              'tools': {'listChanged': false},
              // subscribe: true —— 本服务支持 resources/subscribe 推送
              'resources': {'subscribe': true, 'listChanged': false},
              'prompts': {'listChanged': false},
              // 注意：roots 属于"客户端能力"（由服务端向客户端发起 roots/list），
              // 不应声明为服务端能力，故此处不再声明
              'completions': {},
            },
            'serverInfo': {'name': 'ProxyPin MCP', 'version': appVersion},
            // 工具有一百多个，靠这段说明让模型先按能力分组定位，别在 tools/list 里瞎猜：
            'instructions': _serverInstructions(),
          });

        case 'notifications/initialized':
          // 通知类消息不需要返回响应
          return null;

        case 'notifications/cancelled':
          // 客户端取消通知按 params.requestId 找到正在执行的 tools/call，
          // 触发取消信号；McpToolRuntime.run 在 finally 里立刻释放并发闸位。
          final cancelParams = request['params'];
          final requestId = cancelParams is Map
              ? (cancelParams['requestId'] ?? cancelParams['id'])
              : null;
          // 用与登记时同一个作用域查找：跨客户端不会互相取消
          final cancelled = McpToolRuntime.cancel(requestId?.toString(),
              scope: scope.cancelScope);
          logger.i('Received cancellation notification: '
              'requestId=$requestId, matched=$cancelled');
          return null;

        case 'tools/list': {
          // 非标准但向后兼容的扩展（都是为了少传字节 / 少一次往返）：
          //   {"group": "<name>"}  只回某一组的完整 schema
          //   {"names": [...]}     只回指定工具的完整 schema（模型已知要哪几个）
          //   {"compact": true}    只回 name + 组 + 首句摘要（约全量的 7%）
          // 完整工具表 schema 约 120KB（约 25K token），只在某个领域干活时
          // 没必要每次把全部塞给模型 —— 先用 get_tool_catalog 看组，再按组拉 schema。
          final listParams = request['params'];
          final Map<String, dynamic> lp =
              listParams is Map ? Map<String, dynamic>.from(listParams) : const {};
          final group = lp['group'];
          final names = lp['names'];
          final compact = lp['compact'] == true;
          final tools = _enabledTools();

          // 2026-07-28「可缓存的列表结果」：工具表是静态定义，唯一变量是
          // 用户在设置页关掉了哪些 —— 给 5 分钟 TTL 让客户端直接跳过整次请求。
          Map<String, dynamic> cacheable(Map<String, dynamic> body) => {
                ...body,
                'ttlMs': 300000,
                'cacheScope': 'public',
              };

          if (names is List && names.isNotEmpty) {
            final want = names.map((e) => '$e').toSet();
            final picked = tools
                .where((t) => want.contains(t['name']))
                .toList(growable: false);
            return response(cacheable({
              'tools': picked,
              'missing': want
                  .where((n) => !picked.any((t) => t['name'] == n))
                  .toList(growable: false),
              'total_tools': tools.length,
            }));
          }
          // 静态结果段的 JSON 编码缓存 key：必须带启用指纹，否则用户关掉几个
          // 工具后客户端仍会拿到上一份缓存（脏读）。
          final enabledKey = _enabledToolsKey;
          if (group is String && group.isNotEmpty) {
            final filtered = _toolsInGroup(group);
            return response(cacheable({
              'tools': filtered,
              'group': group,
              'total_in_group': filtered.length,
              'total_tools': tools.length,
              '_cacheKey': 'tools|g:$group|$enabledKey',
            }));
          }
          if (compact) {
            return response(cacheable({
              'tools': _briefTools(),
              'compact': true,
              'total_tools': tools.length,
              'hint': 'Compact view: name + group + one-line summary only. '
                  'Call tools/list with {"names":[...]} for exact inputSchema, '
                  'or {"group":"<name>"} for one whole group.',
              '_cacheKey': 'tools|compact|$enabledKey',
            }));
          }
          return response(cacheable({
            'tools': tools,
            '_cacheKey': 'tools|all|$enabledKey',
          }));
        }

        case 'tools/call':
          final params = _paramsOf(request);
          if (params == null) {
            return error(-32602, 'Missing params');
          }
          final name = params['name'];
          if (name is! String || name.isEmpty) {
            return error(-32602, 'Invalid params: name is required');
          }
          final rawArgs = params['arguments'];
          final Map<String, dynamic> args =
              rawArgs is Map ? Map<String, dynamic>.from(rawArgs) : {};
          try {
            // 按「作用域 + JSON-RPC id」登记可取消信号，与
            // notifications/cancelled 配对（id 只在单条连接内唯一，不能做全局键）
            final cancelKey = id?.toString();
            final reg = cancelKey == null || cancelKey.isEmpty
                ? null
                : McpToolRuntime.registerCancellation(cancelKey,
                    scope: scope.cancelScope);
            try {
              // 统一入口：参数校验 → 并发闸 → per-tool 超时 → 指标与审计
              final result = await _runTool(name, args,
                  caller: _lanMode ? 'lan' : 'loopback',
                  cancelSignal: reg?.signal,
                  cancelToken: reg?.token);
              // 统一错误语义：工具内部以 {'error': ...} 表示失败时，按 MCP 规范标记 isError
              final isErr = result is Map && result.containsKey('error');
              // content[0].text 就是「结果的 JSON 文本」。这里直接用字节级
              // 编码器一次写成（内层 JSON + 外层字符串转义合并为一遍），
              // 外层 _encodeJsonCached 不再对这棵树重新 jsonEncode。
              return response(_PreEncodedJson(
                  toolCallResultBytes(result, isError: isErr)));
            } finally {
              if (reg != null) McpToolRuntime.clearCancellation(reg.key);
            }
          } catch (e) {
            // MCP 规范：工具执行错误应作为结果返回（isError: true），而非 JSON-RPC 错误
            return response({
              'content': [
                {
                  'type': 'text',
                  'text': jsonEncode({'error': e.toString()}),
                },
              ],
              'isError': true,
            });
          }

        case 'resources/list':
          return response({
            // URI 与标题共用同一份常量表：resources/list、server/discover 与
            // resources/subscribe 的校验以前是三份手写清单，容易走偏。
            'resources': [
              for (final r in _resourceCatalog)
                {
                  'uri': r.$1,
                  'name': r.$2,
                  'mimeType': 'application/json',
                }
            ],
            // 资源清单是常量，允许客户端缓存 1 小时
            'ttlMs': 3600000,
            'cacheScope': 'public',
          });

        case 'resources/read':
          final params = _paramsOf(request);
          if (params == null) {
            return error(-32602, 'Missing params');
          }
          final uri = params['uri'];
          final content = await _readResource(uri);
          // `contents[].text` 本身是「资源内容的 JSON 文本」，外层还要再被
          // JSON 字符串转义一遍 —— 和 tools/call 的 content[0].text 是同一种
          // 双层编码。旧实现 `'text': jsonEncode(content)` 之后整棵树再
          // jsonEncode 一次：proxypin://requests/latest（50 条完整请求，几百 KB）
          // 要全量扫两遍并多留一份 N 字符临时串。这里同样合成一遍写出。
          return response(_PreEncodedJson(
              resourceContentsBytes(uri?.toString() ?? '', content)));

        case 'resources/subscribe':
        case 'resources/unsubscribe': {
          // 订阅推送：命中时向订阅会话发 notifications/resources/updated，
          // 客户端不用再定时 resources/read 轮询「有没有新流量 / 配置变了没」。
          final params = request['params'];
          final uri = params is Map ? params['uri'] : null;
          if (uri is! String || uri.trim().isEmpty) {
            return error(-32602, 'Invalid params: uri is required');
          }
          final target = uri.trim();
          final subscribe = method == 'resources/subscribe';
          if (subscribe && !resourceUris.contains(target)) {
            return error(
                -32602, 'Unknown resource: $target (resources/list lists valid uris)');
          }
          final subscriber = scope.subscriberId;
          final set = _resourceSubscriptions
              .putIfAbsent(target, () => <String>{});
          if (subscribe) {
            set.add(subscriber);
          } else {
            set.remove(subscriber);
            if (set.isEmpty) _resourceSubscriptions.remove(target);
          }
          return response({
            'uri': target,
            'subscribed': subscribe,
            'subscribers': _resourceSubscriptions[target]?.length ?? 0,
          });
        }

        case 'ping':
          return response({});

        // MCP 2026-07-28（无状态核心）的能力发现方法。
        // 客户端不再靠 initialize 握手，常见做法是第一发就是 server/discover ——
        // 一次拿到版本、能力、扩展与资源入口，不用再单独发 resources/list。
        case 'server/discover':
          return response({
            'protocolVersion': protocolVersion,
            'serverInfo': {'name': 'ProxyPin MCP', 'version': appVersion},
            'capabilities': {
              'tools': {'listChanged': false},
              'resources': {'subscribe': true, 'listChanged': false},
              'prompts': {'listChanged': false},
              'completions': {},
            },
            'extensions': const <String>[],
            'transport': {
              'kind': 'streamable-http',
              'stateless': true,
              'endpoint': '/mcp',
            },
            'toolCount': _enabledTools().length,
            'resourceUris': resourceUris,
            'promptNames':
                _getPromptsList().map((p) => p['name']).toList(growable: false),
            'instructions': _serverInstructions(),
          });

        // MCP 2026-07-28: Prompts 支持
        case 'prompts/list':
          return response({
            'prompts': _getPromptsList(),
            'ttlMs': 3600000,
            'cacheScope': 'public',
          });

        case 'prompts/get':
          final promptParams = _paramsOf(request);
          if (promptParams == null) {
            return error(-32602, 'Missing params');
          }
          // 同上：name 不是字符串时按「缺参数」回 -32602，而不是 TypeError → -32603
          final promptName = mcpAsString(promptParams['name'])?.trim();
          if (promptName == null || promptName.isEmpty) {
            return error(-32602, 'Missing prompt name');
          }
          final prompt = _getPrompt(promptName);
          if (prompt == null) {
            return error(-32602, 'Prompt not found: $promptName');
          }
          return response(prompt);

        // MCP 2026-07-28: Roots 支持
        case 'roots/list':
          return response({
            'roots': getRoots(),
          });

        // MCP 2026-07-28: Completions 支持
        case 'completion/complete':
          final completionParams = _paramsOf(request);
          if (completionParams == null) {
            return error(-32602, 'Missing params');
          }
          final refRaw = completionParams['ref'];
          final argRaw = completionParams['argument'];
          final ref = refRaw is Map ? Map<String, dynamic>.from(refRaw) : null;
          final argument = argRaw is Map ? Map<String, dynamic>.from(argRaw) : null;
          final result = await _handleCompletion(ref, argument);
          return response(result);

        default:
          return error(-32601, 'Method not found: $method');
      }
    } catch (e, stack) {
      logger.e('MCP Execution Error', error: e, stackTrace: stack);
      return error(-32603, 'Internal error: $e');
    }
  }

  /// 获取全部可用工具列表（供 UI 页面展示，不经过启用过滤）
  List<Map<String, dynamic>> getTools() => _getToolsList();

  /// 供 AI Agent 对话页执行 MCP 工具（文本协议自动调用）
  Future<dynamic> executeTool(String name, Map<String, dynamic> args) =>
      _runTool(name, args, caller: 'internal');

  /// 获取全部可用工具列表（别名，供 UI 页面调用）
  List<Map<String, dynamic>> getToolList() => _getToolsList();

  /// 供 UI 调用的 MCP 请求方法（直接调用内部处理逻辑）
  Future<Map<String, dynamic>?> sendRequest(String method, [Map<String, dynamic>? params]) async {
    try {
      final request = {
        'jsonrpc': '2.0',
        'id': 1,
        'method': method,
        if (params != null) 'params': params,
      };
      final result = await _processJsonRpc(request);
      if (result is Map<String, dynamic>) {
        final r = result['result'];
        // tools/call 的 result 是预编码片段（见 _PreEncodedJson），UI 要的是
        // 解码后的 Map，这里解回来（旧的 `as Map<String, dynamic>?` 会直接抛）。
        if (r is _PreEncodedJson) {
          return jsonDecode(utf8.decode(r.bytes)) as Map<String, dynamic>;
        }
        return r as Map<String, dynamic>?;
      }
      return null;
    } catch (e) {
      logger.e('MCP sendRequest error: $method', error: e);
      return null;
    }
  }

  /// 获取 Prompts 列表（供 UI 调用）
  List<Map<String, dynamic>> getPrompts() => _getPromptsList();

  /// 获取具体提示模板（供 UI 调用，返回 messages/arguments）
  Map<String, dynamic>? getPrompt(String name) => _getPrompt(name);

  // ==================== MCP 2026-07-28: Prompts 支持 ====================

  /// 获取可用提示模板列表
  /// 提示模板是常量，构建一次即可（prompts/list 与 server/discover 都会用到）。
  static final List<Map<String, dynamic>> _promptsList =
      List<Map<String, dynamic>>.unmodifiable(<Map<String, dynamic>>[
    {
      'name': 'api_security_check',
      'description': 'Analyze API security (auth, sensitive data, encryption)',
      'arguments': [
        {
          'name': 'request_id',
          'description': 'Request ID to analyze',
          'required': true,
        },
      ],
    },
    {
      'name': 'performance_analysis',
      'description': 'Analyze request performance and suggest optimizations',
      'arguments': [
        {
          'name': 'domain',
          'description': 'Domain to analyze',
          'required': false,
        },
        {
          'name': 'threshold_ms',
          'description': 'Performance threshold in milliseconds',
          'required': false,
        },
      ],
    },
  ]);

  List<Map<String, dynamic>> _getPromptsList() => _promptsList;

  /// 获取具体提示模板
  Map<String, dynamic>? _getPrompt(String name) {
    final prompts = _getPromptsList();
    final prompt = prompts.firstWhere((p) => p['name'] == name,
        orElse: () => {'name': ''});
    if (prompt['name']!.isEmpty) return null;

    // 返回完整的 prompt 消息结构
    return {
      'name': name,
      'description': prompt['description'],
      'messages': [
        {
          'role': 'user',
          'content': {
            'type': 'text',
            'text': 'Please help me ${prompt['description']}. '
                'I will provide the necessary data.',
          },
        },
      ],
      'arguments': prompt['arguments'],
    };
  }

  // ==================== MCP 2026-07-28: Roots 支持 ====================

  /// 获取项目根目录列表
  List<Map<String, dynamic>> _getRootsList() {
    return [
      {
        'uri': 'proxypin://workspace',
        'name': 'ProxyPin Workspace',
      },
      {
        'uri': 'proxypin://captures',
        'name': 'Capture Files',
      },
      {
        'uri': 'proxypin://scripts',
        'name': 'Script Files',
      },
    ];
  }

  // ==================== MCP 2026-07-28: Completions 支持 ====================

  /// 处理自动完成请求
  Future<Map<String, dynamic>> _handleCompletion(
    Map<String, dynamic>? ref,
    Map<String, dynamic>? argument,
  ) async {
    final completions = <Map<String, dynamic>>[];

    // 根据 ref 类型提供不同的完成建议
    if (ref != null) {
      final refType = ref['type'] as String?;
      final refName = ref['name'] as String?;

      if (refType == 'ref/tool' && refName == 'tools/call') {
        // 工具调用时的参数完成
        final toolName = argument?['name'] as String?;
        if (toolName != null) {
          _getToolsList();
          final tool = _toolIndex[toolName];
          if (tool != null) {
            final schemaRaw = tool['inputSchema'];
            final schema = schemaRaw is Map ? schemaRaw : null;
            final propsRaw = schema?['properties'];
            final properties = propsRaw is Map ? propsRaw : null;
            if (properties != null) {
              for (var prop in properties.keys) {
                completions.add({
                  'value': prop,
                  'description': 'Parameter: $prop',
                });
              }
            }
          }
        }
      } else if (refType == 'ref/resource' && refName == 'resources/read') {
        // 资源读取时的 URI 完成。用同一份常量表（_resourceCatalog）：
        // 这里原来是第四份手写清单，新加资源只改表不改这里就「补全里没有」。
        for (final uri in resourceUris) {
          completions.add({'value': uri, 'description': 'Resource URI'});
        }
      }
    }

    // 根据 argument 名称提供完成建议
    if (argument != null) {
      final argName = argument['name'] as String?;
      final argValue = argument['value'] as String?;

      switch (argName) {
        case 'domain':
          // 从最近请求中提取域名建议
          final recentDomains = McpBridge().getRecentRequests(limit: 50)
              .map((r) {
                try {
                  return Uri.parse(r.requestUrl).host;
                } catch (_) {
                  return null;
                }
              })
              .where((h) => h != null && h.isNotEmpty)
              .toSet()
              .take(10);
          for (var domain in recentDomains) {
            completions.add({'value': domain!, 'description': 'Recent domain'});
          }
          break;

        case 'method':
          final methods = ['GET', 'POST', 'PUT', 'DELETE', 'PATCH', 'HEAD', 'OPTIONS'];
          for (var method in methods) {
            if (argValue == null || method.startsWith(argValue)) {
              completions.add({'value': method, 'description': 'HTTP method'});
            }
          }
          break;

        case 'url_pattern':
          // 从最近请求中提取 URL 模式建议
          final recentUrls = McpBridge().getRecentRequests(limit: 20)
              .map((r) => r.requestUrl)
              .toSet()
              .take(10);
          for (var url in recentUrls) {
            completions.add({'value': url, 'description': 'Recent URL'});
          }
          break;
      }
    }

    return {
      'completion': {
        'values': completions.map((c) => c['value'] as String).toList(),
        'total': completions.length,
        'hasMore': completions.length > 10,
      },
      'details': completions,
    };
  }

  // ==================== 上游 proxypin v1.3.2 官方工具接入 ====================
  //
  // 本 fork 的 MCP 是唯一服务主体（协议 2026-07-28 + Streamable HTTP / SSE）。
  // 官方那套（规则 CRUD、脚本、Hosts、SSL、重放构造、收藏等）在这里作为
  // 「官方工具源」注册进来，与自有工具合成同一张工具表，对外只有一套工具清单。
  //
  // 同名工具怎么办：MCP 规范要求工具名在 tools/list 里唯一，所以同一个名字
  // 只能有一条定义。约定是「由 fork 侧实现承载，官方那份不再单列」——
  // 参数与返回字段已经并集（官方用空 schema 的那几个，我们补齐了它返回的
  // 全部字段），所以官方客户端按官方文档调用同样能拿到它要的字段。
  //
  // 与上游 builtin **同名**的工具：由 fork 侧实现承载（参数与返回字段已并集），
  /// 官方那份不再单独列出，避免 tools/list 出现重名（MCP 规范要求唯一）。
  /// 官方工具的存在与语义通过 _upstreamBuiltinNotes 写进描述的，不算隐藏。
  static const Set<String> _nativeToolNames = {
    'generate_code',
    'update_script',
    'list_hosts',
    'get_proxy_status',
    'list_histories',
    'get_ssl_proxying_list',
  };

  /// 官方工具源的默认脱敏开关（启动时从配置读取，默认开启）
  bool _redactEnabled = true;

  /// 局域网模式的 Bearer token（桌面回环模式为 null）
  String? _token;
  bool _lanMode = false;

  /// 是否启用局域网 Bearer 鉴权（用户可关；关闭时局域网无鉴权，UI 需显式警示）
  bool _authEnabled = true;

  /// 当前局域网鉴权 token（桌面回环模式返回 null）
  String? get token => _token;

  /// 是否绑定在非回环地址上（移动端局域网接入）
  bool get lanMode => _lanMode;

  /// 生成 48 位十六进制随机 token
  static String generateToken() {
    final random = math.Random.secure();
    return List.generate(24, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  }

  /// 恒定时间字符串比较，避免 Bearer token 的逐字节早退侧信道。
  static bool _constantTimeEquals(String a, String b) {
    int diff = a.length ^ b.length;
    final len = a.length > b.length ? a.length : b.length;
    for (var i = 0; i < len; i++) {
      final ca = i < a.length ? a.codeUnitAt(i) : 0;
      final cb = i < b.length ? b.codeUnitAt(i) : 0;
      diff |= ca ^ cb;
    }
    return diff == 0;
  }

  /// 请求鉴权：仅局域网模式生效；[io.HttpRequest] 携带 Bearer token 或 ?token= 查询参数均可。
  bool _authorized(io.HttpRequest request) {
    final expected = _token;
    if (!_lanMode || !_authEnabled) return true;
    // 鉴权开着但没有 token（启动时生成失败 / 被清空）：fail closed，
    // 不能因为"没配置"就默认放行。
    if (expected == null || expected.isEmpty) return false;
    final auth = request.headers.value('authorization') ?? '';
    final bearer = auth.toLowerCase().startsWith('bearer ') ? auth.substring(7).trim() : '';
    final query = request.uri.queryParameters['token'] ?? '';
    return _constantTimeEquals(bearer, expected) ||
        _constantTimeEquals(query, expected);
  }

  /// 握手文件：stdio 桥是独立进程、不共享内存，靠该文件发现当前 HTTP 端口。
  Future<void> _writeHandshake() async {
    try {
      final file = await McpStdioBridge.handshakeFile();
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode({
        'port': _port,
        'lan': _lanMode,
        'ts': DateTime.now().millisecondsSinceEpoch,
      }));
    } catch (e) {
      logger.w('MCP handshake write failed: $e');
    }
  }

  Future<void> _removeHandshake() async {
    try {
      final file = await McpStdioBridge.handshakeFile();
      if (await file.exists()) await file.delete();
    } catch (e) {
      logger.w('MCP handshake cleanup failed: $e');
    }
  }

  FlowStore? _historyStore;

  /// 内存清理：把 MCP 侧的流量缓存裁到最近 [retain] 条（上游 #899）。
  /// 这些缓存默认最多存 1000 条含 body 的请求，与界面列表独立，界面清理时必须一起裁。
  void trimFlowStore(int retain) {
    _historyStore?.trimTo(retain);
    _officialFlowStore?.trimTo(retain);
  }

  /// 带历史数据源的 FlowStore（官方工具与历史分析工具共用）。
  FlowStore _getHistoryStore() =>
      _historyStore ??= FlowStore(historyProvider: _McpHistoryBridge());

  McpActions? _officialActions;
  FlowStore? _officialFlowStore;
  List<McpTool>? _officialToolCache;
  /// 官方工具 name → handler 的 O(1) 索引，随 [_officialTools] 一并建立。
  final Map<String, Future<dynamic> Function(Map<String, dynamic> args)>
      _officialHandlerIndex = {};

  /// 当前已挂载 [_officialFlowStore] 的 ProxyServer 实例。
  ProxyServer? _flowStoreAttached;

  /// 把官方 FlowStore 挂到「当前」的 ProxyServer 上（幂等，实例变了会先摘旧的）。
  ///
  /// `ProxyServer(config)` 的构造函数里会 `current = this`，而桌面/手机页面重建
  /// 以及 MCP 的 `start_proxy` 都会新建实例且新实例的 listeners 是空表——
  /// 只在首次构建时 addListener 一次的话，换实例后官方工具（list_flows 等）
  /// 就再也收不到新请求，表现为「AI 说抓不到流量」。
  void _ensureFlowStoreAttached() {
    final store = _officialFlowStore;
    if (store == null) return;
    final server = ProxyServer.current;
    if (identical(server, _flowStoreAttached)) return;
    final previous = _flowStoreAttached;
    if (previous != null) {
      try {
        previous.removeListener(store);
      } catch (_) {}
    }
    try {
      server?.addListener(store);
    } catch (e) {
      logger.w('MCP official FlowStore attach failed: $e');
    }
    _flowStoreAttached = server;
  }

  /// 惰性构建官方工具源：抓包索引与 UI 同源（挂到同一个 [ProxyServer]）。
  List<McpTool> _officialTools() {
    if (_officialToolCache != null) return _officialToolCache!;
    if (_officialActions == null) {
      final store = _getHistoryStore();
      _officialFlowStore = store;
      _flowStoreAttached = null;
      _ensureFlowStoreAttached();
      _officialActions = McpActions(
        store: store,
        // 桌面端根 CA 安装/信任状态：注入平台实现，否则 get_certificate_status 永远返回占位值
        certStatusProvider: CertStatus.query,
        redactEnabled: () => _redactEnabled,
      );
    }
    _officialToolCache = _officialActions!.tools();
    _officialHandlerIndex.clear();
    for (final tool in _officialToolCache!) {
      _officialHandlerIndex[tool.name] = tool.handler;
    }
    return _officialToolCache!;
  }

  /// 与上游 builtin 同名、但由 fork 侧实现承载的 3 个工具。
  ///
  /// 这不是「隐藏官方工具」：官方版的参数（都是空 schema）与返回字段已经
  /// 全部并入我们这一条（见 _executeTool 的 get_proxy_status /
  /// get_ssl_proxying_list / list_histories 分支），名字也一致，模型按官方
  /// 文档写出来的调用直接可用。MCP 规范要求工具名唯一，所以同一个名字只能
  /// 有一条定义 —— 这里把「官方版存在」这件事写进描述，信息不丢、也不重复。
  static const Map<String, String> _upstreamBuiltinNotes = {
    'get_proxy_status':
        'Also the upstream MCP builtin get_proxy_status: the result carries '
            'recording / proxyPort / sslInterception / mcpVersion / protocolVersion / '
            'bufferedFlows in addition to isRunning / port.',
    'list_histories': 'Also the upstream MCP builtin list_histories (identical result shape).',
    'get_ssl_proxying_list':
        'Also the upstream MCP builtin get_ssl_proxying_list: the result carries '
            'sslInterception plus blacklist / whitelist, each with both rules and domains.',
  };

  /// 官方工具源 → toJson 的产物缓存。
  ///
  /// 官方工具定义本身已有缓存，但 `toJson()` 每次都要把每条工具重新拼一遍
  /// Map。这里把「过滤 + toJson」的结果一并缓存，启用集合变化时失效。
  List<Map<String, dynamic>>? _officialToolsJsonCache;

  /// 使工具派生缓存失效（启用集合变化 / 官方工具源重建时调用）。
  void invalidateToolCaches() {
    _officialToolsJsonCache = null;
    _groupToolsCache.clear();
    _groupToolsKey = null;
    _catalogCache = null;
    _catalogKey = null;
    _briefToolsCache = null;
    _briefToolsKey = null;
    // instructions 里的分组图例也是从工具表派生的，一并失效
    _instructionsCache = null;
    _instructionsKey = null;
    // 工具表本体与它的派生索引：schema 索引是「统一参数校验 + 工具名存在性」
    // 的唯一来源，不跟着失效的话，官方工具源重建 / 启用集合变化后校验仍然
    // 拿着旧 schema（新参数校验不到、老参数被误拒），而 `_toolsListCache`
    // 不清则 `_schemaIndex()` 连重建的机会都没有。
    _toolsListCache = null;
    _toolIndex.clear();
    _schemaIndexCache = null;
    // tools/list 的**已编码字节**缓存（_resultJsonCache）也要清：它的 key 是
    // `tools|all|<启用指纹>`，只覆盖「启用集合」这一种变化源 —— 官方工具源
    // 重建（描述 / schema 变了而指纹没变）时旧实现会继续把上一份 JSON 字节
    // 原样发出去，客户端永远看不到新工具表。
    _resultJsonCache.clear();
    _resultJsonCacheChars = 0;
  }

  List<Map<String, dynamic>> _officialToolsJson() {
    final cached = _officialToolsJsonCache;
    if (cached != null) return cached;
    try {
      final built = _officialTools()
          .where((t) => !_nativeToolNames.contains(t.name))
          // 能力已被新形态承载的官方工具，不单列也不可调用。
          .where((t) => !_hiddenOfficialNames.contains(t.name))
          .map((t) => t.toJson())
          .toList();
      _officialToolsJsonCache = built;
      return built;
    } catch (e) {
      logger.w('MCP official tools unavailable: $e');
      return const [];
    }
  }

  /// 合并入口 + action → 具体实现名（environment 的六个动作等）。
  ///
  /// 入口本身不写业务逻辑：它只把 `action` 翻成实现名，逻辑仍在原来的实现
  /// 分支里。这样「一个能力只有一份实现」，入口是零成本的薄壳。
  static const Map<String, Map<String, String>> _groupedTools = {
    'environment': {
      'list': 'list_environments',
      'create': 'create_environment',
      'remove': 'remove_environment',
      'set_active': 'set_active_environment',
      'set_variable': 'set_environment_variable',
      'toggle_variables': 'toggle_environment_variables',
    },
    'weak_network': {
      'list': 'list_weak_network_rules',
      'add': 'add_weak_network_rule',
      'remove': 'remove_weak_network_rule',
      'toggle': 'toggle_weak_network',
      'add_profile': 'add_custom_network_profile',
    },
    'scripts': {'list': 'get_scripts', 'update': 'update_script'},
    'breakpoint': {
      'list': 'get_pending_intercepts',
      'approve': 'approve_intercept',
      'reject': 'reject_intercept',
      'toggle': 'toggle_breakpoint',
    },
    'websocket': {
      'list': 'get_paused_websocket_messages',
      'resume': 'resume_websocket_message',
      'abort': 'abort_websocket_message',
    },
    'device': {
      'screenshot': 'screenshot',
      'dump_ui': 'dump_ui',
      'activity': 'get_current_activity',
      'tap': 'tap_screen',
      'long_press': 'long_press',
      'swipe': 'swipe_screen',
      'input': 'input_text',
      'key': 'key_event',
      'settings': 'open_accessibility_settings',
    },
  };

  /// 合并入口背后的实现名：只供内部按 `action` 分派，对外不出现。
  static final Set<String> _groupedToolImpls = {
    for (final m in _groupedTools.values) ...m.values,
  };

  /// 内部实现名的兜底黑名单（tools/list 过滤用）。
  ///
  /// 这些名字的 case 还在 `_dispatchImpl` 里，但**不是**公开工具：
  /// 一部分由合并入口分派（见 [_groupedToolImpls]），一部分是旧的细粒度
  /// 工具被新工具吸收后剩下的实现（batch_call / diff_flows / get_statistics …）。
  /// 正常情况下 defs 里已经没有了，这里再拦一层，避免以后误加回来
  /// 造成「同一能力出现两条路径」。
  static const Set<String> _internalImplNames = {
    'batch_call',
    'export_har',
    'import_har',
    'find_similar_requests',
    'extract_api_endpoints',
    'find_sensitive_data',
    'get_cookie_info',
    'compare_requests',
    'diff_flows',
    'get_statistics',
    'get_domain_summary',
    'analyze_traffic',
    'get_recent_requests',
    'search_requests',
    'get_history_requests',
    'get_request_details',
    'get_curl',
  };

  /// 不进 tools/list 的官方工具名（同时也不可调用）。
  ///
  /// 全部都是「能力已由 fork 侧用更薄的新形态承载」的那批：一条新工具 +
  /// 一个 action 顶掉原来一串细粒度工具。它们既不出现在列表里，
  /// 也不会被重定向过去 —— 调它们会直接报 Unknown tool。
  ///
  /// 注：clear_session / replay_flow 这两个官方名连定义都删了（自研的
  /// clear_requests / replay_request 是唯一实现），保留在这里只是兜底。
  static const Set<String> _hiddenOfficialNames = {
    // 官方 builtin 的流量读取 6 个（由 flows / flow 承载）
    'list_flows', 'search_flows', 'get_flow_detail', 'get_flow_body',
    'get_flow_messages', 'export_flow_curl',
    // 官方 builtin 的会话/重放（由 clear_requests / replay_request 承载）
    'clear_session', 'replay_flow',
  };

  /// `redact` 参数：显式传就用传的，否则跟随应用里的脱敏开关。
  bool _redactFor(Map<String, dynamic> args) {
    final v = args['redact'];
    if (v == null) return _redactEnabled;
    return mcpAsBool(v) ?? (v == true);
  }

  /// `name → group` 的记忆化结果。分组判据全是纯字符串规则，与运行期状态
  /// 无关，所以按 name 记一次就永远有效（catalog / tools/list?group /
  /// 描述前缀都靠它，每次重建都是几十条 string.contains）。
  final Map<String, String> _toolGroupMemo = {};

  /// `tools/list?group=<name>` 的过滤结果缓存（按启用指纹失效）。
  final Map<String, List<Map<String, dynamic>>> _groupToolsCache = {};
  int? _groupToolsKey;

  /// 某一组的工具（启用过滤 + 缓存）。
  List<Map<String, dynamic>> _toolsInGroup(String group) {
    final key = _enabledToolsKey;
    if (_groupToolsKey != key) {
      _groupToolsCache.clear();
      _groupToolsKey = key;
    }
    final cached = _groupToolsCache[group];
    if (cached != null) return cached;
    final list = _enabledTools()
        .where((t) => _toolGroup(t['name'] as String) == group)
        .toList(growable: false);
    _groupToolsCache[group] = list;
    return list;
  }

  /// 工具分组（用于 get_tool_catalog）：按能力归类，便于模型快速定位工具。
  String _toolGroup(String name) {
    final memo = _toolGroupMemo[name];
    if (memo != null) return memo;
    final computed = _computeToolGroup(name);
    _toolGroupMemo[name] = computed;
    return computed;
  }

  String _computeToolGroup(String name) {
    if (name.startsWith('artex_')) return 'artex';
    // JA3 指纹与兼容链是一体的：放在 ssl 组里，模型看「证书/解密」时能一起找到
    if (name.contains('ja3')) return 'ssl';
    if (name.startsWith('tap_') ||
        name.startsWith('swipe_') ||
        name.startsWith('input_') ||
        name.startsWith('key_') ||
        const {'screenshot', 'dump_ui', 'long_press', 'get_current_activity', 'get_device_info',
            'open_accessibility_settings'}.contains(name)) {
      return 'device';
    }
    if (name.contains('security') ||
        name.contains('sensitive') ||
        name.startsWith('analyze_auth') ||
        name.startsWith('api_security') ||
        name.startsWith('api_key') ||
        name == 'calculate_entropy') {
      return 'security';
    }
    if (name.contains('ssl') || name.contains('cert')) return 'ssl';
    if (name.contains('breakpoint') || name.contains('intercept')) return 'breakpoint';
    if (name.contains('environment')) return 'environment';
    if (name.contains('weak') || name.contains('network_condition') || name.contains('profile')) {
      return 'network_condition';
    }
    // 历史会话单独成组：list_histories 此前落到 other，与「读抓包」混在一起
    if (name.contains('histories') || name.startsWith('get_history')) return 'history';
    // ICMP 探测日志：与「抓包」分开，它是网络层事实而不是流量内容。
    if (name.contains('reachability')) return 'diagnose';
    // 纯文本 diff：给 AI 自己手里两段内容用的，不涉及抓包数据。
    if (name == 'device' || name == 'virtual_display') return 'device';
    if (name == 'stats' || name == 'inspect') return 'analyze';
    if (name == 'har') return 'capture';
    if (name == 'compare') return 'capture';
    if (name == 'text_stats') return 'analyze';
    if (name == 'get_json_path') return 'analyze';
    if (name == 'diff_texts') return 'analyze';
    // 改 flow 的写操作单独成组：混在 capture（全是读）里会让人以为它是只读的。
    if (name.startsWith('patch_')) return 'mutate';
    // 上游协议层那批「读流量」工具（list_flows / search_flows / get_flow_*）
    if (name.contains('flow')) return 'capture';
    if (name.contains('rewrite') ||
        name.contains('rule') ||
        name.contains('block') ||
        name.contains('host') ||
        name.contains('map') ||
        name.contains('favorite') ||
        name.contains('redirect')) {
      return 'rules';
    }
    if (name.contains('script')) return 'scripts';
    if (name.contains('quic')) return 'quic';
    if (name.contains('websocket')) return 'websocket';
    if (name.startsWith('start_') ||
        name.startsWith('stop_') ||
        name.contains('proxy_status') ||
        name.startsWith('set_config') ||
        name == 'config_transaction') {
      return 'server';
    }
    if (name.contains('performance') || name.contains('diagnose') || name.contains('memory')) {
      return 'runtime';
    }
    if (name == 'keep_alive') return 'server';
    if (name == 'calculator' || name == 'batch' || name == 'decode_grpc') return 'runtime';
    if (name == 'get_mcp_audit') return 'meta';
    if (name.startsWith('mcp') || name.contains('catalog') || name.contains('client_setup')) return 'meta';
    if (name.contains('har') ||
        name.contains('curl') ||
        name.contains('code') ||
        name.contains('compare') ||
        name.contains('replay') ||
        name.contains('statistics') ||
        name.contains('summary') ||
        name.contains('domain') ||
        name.contains('similar') ||
        name.contains('endpoint') ||
        name.contains('request') ||
        name.contains('traffic')) {
      return 'capture';
    }
    return 'other';
  }

  /// ARTEX（Termux 里的 headless 渗透工具箱）工具。
  ///
  /// 全部走 REST：地址/token 与界面共用 [Configuration]（`artexBaseUrl`），所以
  /// 用户在 ARTEX 页面连过一次之后，AI 这边不需要任何额外配置就能接管。
  /// 本机回环（ARTEX_TRUST_LOOPBACK=1）免 token，空 token 也照常可用。
  Future<Map<String, dynamic>> _executeArtexTool(
      String name, Map<String, dynamic> args) async {
    final conf = await Configuration.instance;
    final raw = conf.artexBaseUrl.trim();
    final base = raw.isEmpty ? 'http://127.0.0.1:8787' : raw;
    final client = ArtexClient(base, token: conf.artexToken);
    try {
      switch (name) {
        case 'artex_health':
          final h = await client.health();
          return {
            'status': h.ok ? 'success' : 'error',
            'ok': h.ok,
            if (h.service.isNotEmpty) 'service': h.service,
            if (h.version.isNotEmpty) 'version': h.version,
            'latency_ms': h.ms,
            'base_url': base,
          };

        case 'artex_stats':
          return {'status': 'success', 'stats': await client.stats()};

        case 'artex_list_tasks':
          final status = mcpAsString(args['status']);
          final limit = (mcpAsInt(args['limit']) ?? 50).clamp(1, 200).toInt();
          final r = await client.tasks(
            status: (status == null || status.isEmpty) ? null : status,
            limit: limit,
          );
          return {
            'status': 'success',
            'count': r.tasks.length,
            if (r.active.isNotEmpty) 'active_task': r.active,
            'tasks': r.tasks.map(artexTaskBrief).toList(),
          };

        case 'artex_get_task':
          final id = mcpAsString(args['id']);
          if (id == null || id.isEmpty) return {'error': 'id is required'};
          final detail = await client.task(id);
          return {
            'status': 'success',
            'task': detail.isEmpty ? {'id': id} : detail,
          };

        case 'artex_create_task':
          final description = mcpAsString(args['description']);
          if (description == null || description.trim().isEmpty) {
            return {'error': 'description is required (write the IP/domain inside it)'};
          }
          final created = await client.createTask(
            description: description.trim(),
            goal: mcpAsString(args['goal']) ?? '',
            name: mcpAsString(args['name']) ?? '',
          );
          final id = '${created['id'] ?? created['task_id'] ?? ''}';
          return {
            'status': 'success',
            if (id.isNotEmpty) 'task_id': id,
            'note': 'If no site/scope was created the description did not contain a parsable '
                'host - add the IP/domain and retry.',
            'raw': created,
          };

        case 'artex_control_task':
          final id = mcpAsString(args['id']);
          final action = mcpAsString(args['action']);
          if (id == null || id.isEmpty) return {'error': 'id is required'};
          if (action == null || (action != 'pause' && action != 'resume')) {
            return {'error': 'action must be pause or resume'};
          }
          final r = await client.controlTask(id, action);
          return {'status': 'success', 'action': action, 'task_id': id, 'raw': r};

        case 'artex_add_goal':
          final id = mcpAsString(args['id']);
          final goal = mcpAsString(args['goal']);
          if (id == null || id.isEmpty) return {'error': 'id is required'};
          if (goal == null || goal.trim().isEmpty) return {'error': 'goal is required'};
          final r = await client.addGoal(id, goal.trim());
          return {'status': 'success', 'task_id': id, 'raw': r};

        case 'artex_list_findings':
          final taskId = mcpAsString(args['task_id']);
          final limit = (mcpAsInt(args['limit']) ?? 100).clamp(1, 500).toInt();
          final list = await client.findings(
            taskId: (taskId == null || taskId.isEmpty) ? null : taskId,
            limit: limit,
          );
          return {
            'status': 'success',
            'count': list.length,
            'findings': list.map(artexFindingBrief).toList(),
          };

        case 'artex_get_finding':
          final id = mcpAsString(args['id']);
          if (id == null || id.isEmpty) return {'error': 'id is required'};
          final detail = await client.finding(id);
          return {
            'status': detail.isEmpty ? 'error' : 'success',
            'finding': detail.isEmpty ? {'id': id} : detail,
          };

        case 'artex_logs':
          final limit = (mcpAsInt(args['limit']) ?? 50).clamp(1, 300).toInt();
          final lines = await client.logs(limit: limit);
          return {
            'status': 'success',
            'count': lines.length,
            'lines': lines.map((e) => e.text).toList(),
          };

        case 'artex_list_tools':
          final tools = await client.tools();
          return {
            'status': 'success',
            'count': tools.length,
            'tools': tools
                .map((t) => {
                      'tool_key': t.key,
                      'kind': t.kind,
                      if (t.description.isNotEmpty) 'description': t.description,
                      if (t.params.isNotEmpty) 'params': t.params.keys.toList(),
                    })
                .toList(),
          };

        case 'artex_run_tool':
          final key = mcpAsString(args['tool_key']);
          if (key == null || key.isEmpty) return {'error': 'tool_key is required'};
          final params = mcpAsMap(args['params']) ?? <String, dynamic>{};
          final r = await client.runTool(key, params);
          final out = r.output.length > 20000
              ? '${r.output.substring(0, 20000)}\n…(truncated)'
              : r.output;
          return {
            'status': r.ok ? 'success' : 'error',
            'tool_key': key,
            'ok': r.ok,
            'exit_code': r.exitCode,
            'duration_ms': r.ms,
            'output': out,
          };

        case 'artex_workspace_list':
          final taskId = mcpAsString(args['task_id']);
          if (taskId == null || taskId.isEmpty) return {'error': 'task_id is required'};
          final files = await client.workspace(taskId);
          return {
            'status': 'success',
            'count': files.length,
            'files': files
                .map((f) => {
                      'path': f.path,
                      'size': f.size,
                      if (f.isDir) 'dir': true,
                    })
                .toList(),
          };

        case 'artex_workspace_read':
          final taskId = mcpAsString(args['task_id']);
          final path = mcpAsString(args['path']);
          if (taskId == null || taskId.isEmpty) return {'error': 'task_id is required'};
          if (path == null || path.isEmpty) return {'error': 'path is required'};
          final content = await client.readWorkspace(taskId, path);
          final clipped = content.length > 40000
              ? '${content.substring(0, 40000)}\n…(truncated)'
              : content;
          return {
            'status': 'success',
            'task_id': taskId,
            'path': path,
            'bytes': content.length,
            'content': clipped,
          };

        default:
          throw ToolException('Unknown ARTEX tool: $name');
      }
    } on ArtexException catch (e) {
      return {
        'error': 'ARTEX: ${e.message}',
        'hint': 'Is ARTEX running? Open the ARTEX page and use "Start locally", or check '
            'artex_health. Base URL: $base',
      };
    } on ToolException catch (e) {
      return {'error': e.message};
    }
  }

  Future<dynamic> _executeOfficialTool(String name, Map<String, dynamic> args) async {
    // ProxyServer 实例会被 UI 重建、也会被 start_proxy 新建（构造时改写 current），
    // 每次调用官方工具前同步一次挂载，否则换了实例后官方工具永远看不到新流量。
    _ensureFlowStoreAttached();
    _officialTools();
    final handler = _officialHandlerIndex[name];
    if (handler != null) return await handler(args);
    throw Exception('Unknown tool: $name');
  }

  /// `tools/list` 等**静态大结果**的 JSON 段缓存（result 部分，不含 id）。
  ///
  /// 全量工具表约 120KB，jsonEncode 要 1~2ms —— 每次刷新工具表都白算一遍。
  /// result 里带 `_cacheKey` 的响应会走这里：第一次编码后按 LRU 存下来，
  /// 之后只拼 `{"jsonrpc":"2.0","id":<id>,"result":<cached>}`（id 每次不同，
  /// 所以只缓存 result 段，缓存也不能跨 id 复用整条响应）。
  ///
  /// 只有"工具表 / 分组 / compact"这种离散且稳定的 key 才用；
  /// `names` 组合无穷多，不参与缓存（否则等于拿内存换不到命中）。
  /// 存的是**已经 UTF-8 编码好的字节**而不是 String：120KB 的工具表每次
  /// `utf8.encode` 还要再花 0.2~0.3ms，缓存命中时直接拼三段落盘即可。
  static final LinkedHashMap<String, Uint8List> _resultJsonCache =
      LinkedHashMap<String, Uint8List>();
  static int _resultJsonCacheChars = 0;
  /// 条数上限 6：全量 + compact + 最多 4 个组，足够覆盖常用组合。
  static const int _resultJsonCacheMaxEntries = 6;
  /// 按 String.length（UTF-16 码元）计的 120 万上限，实际内存约翻倍。
  static const int _resultJsonCacheMaxChars = 1200000;

  static List<int> _encodeJsonCached(Object? data) {
    // 批量响应不缓存（id 各自不同、条数组合无穷），但必须把 _cacheKey 剥掉，
    // 否则这个内部标记会原样发给客户端。改为**逐条走单条编码再拼数组**：
    //   - 批量里的 tools/list（带 _cacheKey）现在也能命中结果缓存，旧实现是整批
    //     jsonEncode，等于每次批量都重编码一遍 120KB 的工具表；
    //   - 批量里的 tools/call 走 [_PreEncodedJson] 快路径。
    if (data is List) {
      final out = BytesBuilder(copy: false);
      out.addByte(0x5b); // '['
      for (var i = 0; i < data.length; i++) {
        if (i > 0) out.addByte(0x2c); // ','
        out.add(_encodeJsonCached(data[i]));
      }
      out.addByte(0x5d); // ']'
      return out.takeBytes();
    }
    if (data is Map) {
      final result = data['result'];
      // 结果已经是 JSON 文本（tools/call）：直接拼信封，跳过整棵树的 jsonEncode
      if (result is _PreEncodedJson) {
        return _wrapJsonRpcBytes(data['id'], result.bytes);
      }
      if (result is Map) {
        final key = result['_cacheKey'];
        if (key is String) {
          final hit = _resultJsonCache.remove(key);
          Uint8List body;
          if (hit != null) {
            // LRU：命中后挪到队尾
            _resultJsonCache[key] = hit;
            body = hit;
          } else {
            final stripped = Map<String, dynamic>.from(result)
              ..remove('_cacheKey');
            body = utf8.encode(jsonEncode(stripped));
            _resultJsonCache[key] = body;
            _resultJsonCacheChars += body.length;
            while (_resultJsonCache.length > _resultJsonCacheMaxEntries ||
                _resultJsonCacheChars > _resultJsonCacheMaxChars) {
              final oldestKey = _resultJsonCache.keys.first;
              final removed = _resultJsonCache.remove(oldestKey);
              if (removed == null) break;
              _resultJsonCacheChars -= removed.length;
            }
          }
          return _wrapJsonRpcBytes(data['id'], body);
        }
      }
    }
    return utf8.encode(jsonEncode(data));
  }

  /// `{"jsonrpc":"2.0","id":<id>,"result":` + [body] + `}` 的字节级拼接：
  /// 前缀与后缀都是常量，只有 id 需要编码。
  static Uint8List _wrapJsonRpcBytes(Object? id, List<int> body) {
    final prefix = utf8.encode('{"jsonrpc":"2.0","id":${jsonEncode(id)},"result":');
    final out = Uint8List(prefix.length + body.length + 1);
    out.setRange(0, prefix.length, prefix);
    out.setRange(prefix.length, prefix.length + body.length, body);
    out[out.length - 1] = 0x7d; // '}'
    return out;
  }

  static const String _hexDigits = '0123456789abcdef';

  /// `tools/call` 的 result 体（`{"content":[{"type":"text","text":"..."}],"isError"?}`）
  /// 一次写成 UTF-8 字节。
  ///
  /// 关键点：`content[0].text` 是「结果自己的 JSON 文本」，它在**外层**又是一个
  /// JSON 字符串，所以文本里的每个 `"`/`\`/控制字符都要经过两层转义。旧实现
  /// 老老实实做两遍：`jsonEncode(result)` 扫一遍产出 N 字符，外层 `jsonEncode`
  /// 再把这段文本逐字符转义一遍（JSON 里引号密度约 1/3，输出还要再涨 ~35%）。
  /// [writeEscapedJson] 把两层转义合并成一次写出：结构字符原样写，字符串内容按
  /// 「内层转义 ∘ 外层转义」的合成规则写。语义与旧实现完全一致（单测逐条比
  /// `jsonDecode(jsonDecode(响应).result.content[0].text)` 与原始结果相等）。
  static Uint8List toolCallResultBytes(Object? result, {required bool isError}) {
    final out = StringBuffer('{"content":[{"type":"text","text":"');
    writeEscapedJson(out, result);
    out.write('"}]');
    if (isError) out.write(',"isError":true');
    out.write('}');
    return utf8.encode(out.toString());
  }

  /// `resources/read` 的 result 体（`{"contents":[{"uri":..,"text":".."}]}`）一次写成。
  ///
  /// `text` 是「资源内容的 JSON 文本」，在协议里又是一个 JSON 字符串 ——
  /// 与 [toolCallResultBytes] 同样的双层编码，用同一个 [writeEscapedJson]
  /// 合成一遍写出（外层 `_encodeJsonCached` 收到 [_PreEncodedJson] 直接拼信封）。
  static Uint8List resourceContentsBytes(String uri, Object? content) {
    final out = StringBuffer('{"contents":[{"uri":');
    out.write(jsonEncode(uri));
    out.write(',"mimeType":"application/json","text":"');
    writeEscapedJson(out, content);
    out.write('"}]}');
    return utf8.encode(out.toString());
  }

  /// 把 [value] 按 JSON 写出，且**结果已经是一个合法 JSON 字符串的内容**
  /// （可以直接放进一对双引号里，无需再转义）。
  static void writeEscapedJson(StringBuffer out, Object? value) {
    if (value == null) {
      out.write('null');
    } else if (value is bool) {
      out.write(value ? 'true' : 'false');
    } else if (value is int) {
      out.write(value);
    } else if (value is double) {
      // 交给 dart:convert：浮点格式（以及 NaN/Infinity 抛错）与 jsonEncode 完全一致
      out.write(jsonEncode(value));
    } else if (value is String) {
      // 内层 JSON 字符串本身带一对引号，再经外层转义变成 \"…\"
      out.write(r'\"');
      _writeEscapedString(out, value);
      out.write(r'\"');
    } else if (value is List) {
      out.write('[');
      for (var i = 0; i < value.length; i++) {
        if (i > 0) out.write(',');
        writeEscapedJson(out, value[i]);
      }
      out.write(']');
    } else if (value is Map) {
      out.write('{');
      var first = true;
      for (final entry in value.entries) {
        final k = entry.key;
        // 与 jsonEncode 一致：非字符串 key 视为不可编码
        if (k is! String) throw JsonUnsupportedObjectError(value);
        if (!first) out.write(',');
        first = false;
        out.write(r'\"');
        _writeEscapedString(out, k);
        out.write(r'\"');
        out.write(':');
        writeEscapedJson(out, entry.value);
      }
      out.write('}');
    } else {
      // DateTime / 带 toJson() 的对象等：交给 dart:convert 得到一段 JSON，
      // 再对它做一次外层转义（少见路径，正确性优先）。
      _writeEscapedRaw(out, jsonEncode(value));
    }
  }

  /// 字符串内容：内层 JSON 转义 + 外层 JSON 字符串转义，合成一次写出。
  ///
  /// 合成规则（内层 → 外层）：
  ///   `"`  → `\"`  → `\\\"`；  `\`  → `\\` → `\\\\`
  ///   `\n` → `\n`  → `\\n`；   0x00..0x1F → `\u00XX` → `\\u00XX`
  /// 其余字符（含非 ASCII）两层都不需要转义，原样写。
  static void _writeEscapedString(StringBuffer out, String s) {
    var start = 0;
    for (var i = 0; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      // 快路径：只有 `"`、`\` 与 0x00..0x1F 需要转义（与 dart:convert 一致，
      // 非 ASCII 与 0x7F 都原样写）
      if (c >= 0x20 && c != 0x22 && c != 0x5c) continue;
      if (start < i) out.write(s.substring(start, i));
      start = i + 1;
      switch (c) {
        case 0x22:
          out.write(r'\\\"');
          break;
        case 0x5c:
          out.write(r'\\\\');
          break;
        case 0x0a:
          out.write(r'\\n');
          break;
        case 0x0d:
          out.write(r'\\r');
          break;
        case 0x09:
          out.write(r'\\t');
          break;
        case 0x08:
          out.write(r'\\b');
          break;
        case 0x0c:
          out.write(r'\\f');
          break;
        default:
          out.write(r'\\u00');
          out.write(_hexDigits[c >> 4]);
          out.write(_hexDigits[c & 0xf]);
      }
    }
    if (start < s.length) out.write(s.substring(start));
  }

  /// 对一段**已经是 JSON 的文本**做一次外层字符串转义后写出。
  static void _writeEscapedRaw(StringBuffer out, String raw) {
    var start = 0;
    for (var i = 0; i < raw.length; i++) {
      final c = raw.codeUnitAt(i);
      if (c >= 0x20 && c != 0x22 && c != 0x5c) continue;
      if (start < i) out.write(raw.substring(start, i));
      start = i + 1;
      switch (c) {
        case 0x22:
          out.write(r'\"');
          break;
        case 0x5c:
          out.write(r'\\');
          break;
        case 0x0a:
          out.write(r'\n');
          break;
        case 0x0d:
          out.write(r'\r');
          break;
        case 0x09:
          out.write(r'\t');
          break;
        case 0x08:
          out.write(r'\b');
          break;
        case 0x0c:
          out.write(r'\f');
          break;
        default:
          out.write(r'\u00');
          out.write(_hexDigits[c >> 4]);
          out.write(_hexDigits[c & 0xf]);
      }
    }
    if (start < raw.length) out.write(raw.substring(start));
  }

  /// 写 JSON 响应体：超过 1KB 且客户端支持时走 gzip。
  ///
  /// `tools/list` 的完整 schema 有 60~100KB，压完只剩一成多；局域网反复拉工具表、
  /// 或者取大 body 时，这是最直接的一笔传输量/耗时节省。客户端不支持就原样发。
  static Future<void> _writeJsonBody(io.HttpResponse response, Object data,
      {io.HttpRequest? request}) async {
    final bytes = _encodeJsonCached(data);
    // HttpResponse 上没有 request getter（那是 HttpRequest 的），只能由调用方传进来。
    final accept = (request?.headers.value('accept-encoding') ?? '').toLowerCase();
    response.headers.contentType = io.ContentType.json;
    // 同一 URL 的响应内容会随 Accept-Encoding 变化，必须声明 Vary，
    // 否则中间代理/客户端可能缓存住未压缩版本再发给支持 gzip 的调用方。
    response.headers.set('Vary', 'Accept-Encoding');
    // 状态类端点不应被缓存，避免客户端拿到过期的 inflight。
    // 列表类结果带了 ttlMs（2026-07-28 的 cacheable list results），
    // HTTP 层就跟着放行同样的时长 —— 两层都写 no-store 等于把客户端缓存关掉。
    final ttl = (data is Map && data['result'] is Map)
        ? ((data['result'] as Map)['ttlMs'] as int?)
        : null;
    if (ttl != null && ttl > 0) {
      response.headers.set('Cache-Control', 'private, max-age=${ttl ~/ 1000}');
    } else {
      response.headers.set('Cache-Control', 'no-store');
    }
    final acceptsGzip = accept.contains('gzip');
    // 压缩只省「传输字节」。本机回环调用（MCP 客户端和 App 在同一台机器）
    // 传输成本接近于 0，gzip 反而白花 3~8ms CPU（大工具表更久）——直接不压。
    // 只有从局域网/远程连进来的客户端才值得压，且 1KB 以上才有净收益
    // （gzip 头约 20B，小响应压完可能更大）。
    bool loopback = false;
    try {
      loopback = request?.connectionInfo?.remoteAddress.isLoopback ?? false;
    } catch (_) {
      loopback = false;
    }
    if (!loopback && bytes.length > 1024 && acceptsGzip) {
      final gz = io.gzip.encode(bytes);
      response.headers.set('content-encoding', 'gzip');
      response.contentLength = gz.length;
      response.add(gz);
    } else {
      response.contentLength = bytes.length;
      response.add(bytes);
    }
  }

  /// 工具表构建结果（纯静态定义，构建一次即可，避免每次 tools/list 都重建 90+ 条长描述）
  List<Map<String, dynamic>>? _toolsListCache;

  /// 随 [_getToolsList] 一并建立的 name → 工具定义索引（O(1) 分发/查找，
  /// 避免每次调用都在 ~90 条含长描述的列表上线性扫描）。
  final Map<String, Map<String, dynamic>> _toolIndex = {};

  List<Map<String, dynamic>> _getToolsList() {
    final cached = _toolsListCache;
    if (cached != null) return cached;
    final list = _buildToolsList();
    _toolIndex.clear();
    for (final tool in list) {
      final name = tool['name'];
      if (name is String) _toolIndex[name] = tool;
    }
    _toolsListCache = list;
    return list;
  }

  /// 启用状态过滤后的工具表（按「启用配置」指纹缓存）。
  ///
  /// 工具定义是静态的，唯一会变的是「哪些被用户在设置页关掉」。以前每次 tools/list
  /// 都把 100+ 条过滤一遍，客户端刷新工具表频繁时纯属白做。
  List<Map<String, dynamic>>? _enabledToolsCache;
  int? _enabledToolsKey;

  /// `get_tool_catalog` 的分组结果缓存（按启用指纹失效）。
  Map<String, dynamic>? _catalogCache;
  int? _catalogKey;

  /// `tools/list?compact=1` 的简报工具表（按启用指纹缓存）。
  ///
  /// 全量 schema 约 120KB，模型只想「看有哪些工具」时不必付这个代价：
  /// 简报只给 name + 组 + 首句摘要（约 8KB）。要精确参数再用
  /// `{"names":[...]}` 或 `{"group":"..."}`。
  List<Map<String, dynamic>>? _briefToolsCache;
  int? _briefToolsKey;

  List<Map<String, dynamic>> _briefTools() {
    final tools = _enabledTools();
    final key = _enabledToolsKey;
    final cached = _briefToolsCache;
    if (cached != null && _briefToolsKey == key) return cached;
    final brief = tools.map((t) {
      final name = (t['name'] as String?) ?? '';
      final desc = ((t['description'] as String?) ?? '').trim();
      var cut = desc.length;
      for (final mark in const ['。', '. ', '\n']) {
        final i = desc.indexOf(mark);
        if (i > 0 && i < cut) cut = i;
      }
      if (cut > 110) cut = 110;
      return <String, dynamic>{
        'name': name,
        'group': _toolGroup(name),
        'summary': cut <= 0 ? '' : desc.substring(0, cut),
      };
    }).toList(growable: false);
    _briefToolsCache = brief;
    _briefToolsKey = key;
    return brief;
  }

  /// 「工具启用集合」的内容指纹。
  ///
  /// 不能用 `Map.hashCode`：Dart 的 Map 没有覆写 hashCode，取到的是**实例**
  /// 的 identity hash，而设置页是原地改这个 Map（`mcpToolsEnabled[name] = x`），
  /// 实例一直没变 → 指纹永远不变 → 所有「按启用指纹缓存」的结果（tools/list、
  /// 分组、compact 简报、catalog）在用户开关工具后整份陈旧：
  /// 关掉的工具还在列表里，打开的看不到，只有重启 App 才会好。
  /// 这里按「键 + 值」逐项累加算内容指纹（O(n)、不排序、不分配）。
  ///
  /// 用异或累加而不是求和：与遍历顺序无关，且单个键的值变化一律会引起变化。
  static int toolsEnabledFingerprint() {
    final map = Configuration.loaded?.mcpToolsEnabled;
    if (map == null || map.isEmpty) return 0;
    var hash = map.length & 0x3fffffff;
    map.forEach((name, enabled) {
      hash = (hash ^ ((name.hashCode * 31 + (enabled ? 1 : 0)) & 0x3fffffff)) & 0x3fffffff;
    });
    return hash;
  }

  List<Map<String, dynamic>> _enabledTools() {
    final key = toolsEnabledFingerprint();
    final cached = _enabledToolsCache;
    if (cached != null && _enabledToolsKey == key) return cached;
    // 启用集合变了：所有「按启用指纹派生」的缓存一并失效（分组结果、简报、
    // catalog、官方 toJson 清单），避免用户关掉工具后仍拿到旧表。
    invalidateToolCaches();
    final list = _getToolsList()
        .where((t) => _isToolEnabled(t['name'] as String))
        .toList(growable: false);
    _enabledToolsCache = list;
    _enabledToolsKey = key;
    return list;
  }

  List<Map<String, dynamic>> _buildToolsList() {
    final raw = <Map<String, dynamic>>[
      ..._nativeToolsJson(),
      // 官方工具源。同名者（get_proxy_status / list_histories /
      // get_ssl_proxying_list）由 fork 侧承载、不重复列出（见 _upstreamBuiltinNotes）
      ..._officialToolsJson(),
    ];
    // 描述前面挂上能力分组（与 get_tool_catalog 的分组同一套判据）：
    // 一百多个工具里，模型靠 `[rules]` / `[capture]` 这类前缀就能先筛出候选，
    // 不必逐条读长描述。构建一次即缓存，不影响每次 tools/list 的开销。
    // 同名去重（原生优先）：官方工具源与原生工具同名时不重复列出。
    // _nativeToolNames 是静态常量表，后加的原生工具（如 virtual_display）
    // 不在表里，只靠它过滤会漏出重名条目 —— 这里按出现顺序兜底去重。
    final seenNames = <String>{};
    return [
      for (final tool in raw)
        // 只列公开工具。实现名（入口背后的动作、被吸收的旧细粒度工具）
        // 一律不列出 —— 它们只供内部按 action 分派。
        if (seenNames.add(tool['name'] as String? ?? '') &&
            !_groupedToolImpls.contains(tool['name']) &&
            !_internalImplNames.contains(tool['name']) &&
            !_hiddenOfficialNames.contains(tool['name']))
          {
            ...tool,
            'description': _describeTool(tool),
          }
    ];
  }

  /// 工具描述 = [能力分组] + 原始描述 + （同名上游 builtin 的存在声明）。
  /// 构建一次即缓存，热路径无额外开销。
  String _describeTool(Map<String, dynamic> tool) {
    final name = tool['name'] as String? ?? '';
    final buffer = StringBuffer('[')
      ..write(_toolGroup(name))
      ..write('] ')
      ..write(tool['description'] ?? '');
    final note = _upstreamBuiltinNotes[name];
    if (note != null) buffer.write(' $note');
    return buffer.toString().trim();
  }

  /// 能力分组的一句话说明。
  ///
  /// `initialize.instructions` 与 `get_tool_catalog` 共用这一份表：以前
  /// instructions 里是手写的 10 组清单，而实际分组有 20 个（analyze / mutate /
  /// history / diagnose / security / network_condition / websocket / quic /
  /// artex …），没被列进去的组模型只能靠猜；`get_tool_catalog` 也只给组名不给
  /// 「这组是干什么的」，模型得先把整组 schema 拉下来才知道值不值得用。
  static const Map<String, String> _groupLegends = {
    'capture': 'read, search, export, compare or replay captured traffic',
    'rules': 'hosts, block, rewrite, map-local, reverse-proxy and favorites rules',
    'breakpoint': 'intercept rules and pending paused flows',
    'scripts': 'scripts and workflows',
    'ssl': 'certificate status, SSL proxying scope and JA3 fingerprints',
    'environment': 'script environment variables',
    'history': 'previously saved capture sessions',
    'network_condition': 'weak-network simulation profiles',
    'websocket': 'paused WebSocket frames',
    'quic': 'QUIC sessions',
    'security': 'security audit, entropy and API-key detection',
    'device': 'drive a connected Android device or the hidden virtual display',
    'server': 'start/stop/status/config of the proxy itself',
    'runtime': 'performance, diagnostics, decode helpers, calculator and batching',
    'analyze': 'local text/JSON analysis helpers (stats, json path, text diff)',
    'mutate': 'write operations on a captured flow (patch body / patch text)',
    'diagnose': 'reachability probes (ICMP)',
    'meta': 'this MCP server itself (catalog, audit, client setup)',
    'artex': 'ARTEX headless pentest toolbox',
    'other': 'uncategorised',
  };

  /// 当前**启用工具里真实出现**的分组 → 一句话说明（按组名升序）。
  ///
  /// 只列真实存在的组：空组（所有工具都被用户关掉）不该出现在说明里，
  /// 否则模型会照着一个拉不出任何工具的组名去调 tools/list?group=。
  Map<String, String> _groupLegend() {
    final groups = <String>{};
    for (final t in _enabledTools()) {
      final name = t['name'];
      if (name is String && name.isNotEmpty) groups.add(_toolGroup(name));
    }
    final keys = groups.toList()..sort();
    return {
      for (final k in keys) k: _groupLegends[k] ?? _groupLegends['other']!,
    };
  }

  /// instructions 前半段（分组图例之前的部分）。
  static const String _instructionsHead =
      'ProxyPin exposes live HTTP(S) / WebSocket / SSE / MQTT capture plus control of the proxy itself. '
      'Every tool description starts with its capability group in brackets: ';

  /// instructions 后半段（分组图例之后的部分）。
  static const String _instructionsTail =
      'Prefer read-only tools first. Before updating or removing a rule, list it and use its exact '
      'id / name / url pattern; never guess an index. Large payloads are paginated - use offset/limit '
      'instead of retrying with a bigger limit. '
      'Reading traffic has exactly two entry points: `flows` (list / search / history sessions) and '
      '`flow` (one flow: meta / body / messages / curl). Both accept history_id and redact. '
      'Older granular names are gone, not aliases - calling list_flows, search_flows, '
      'get_flow_detail, get_flow_body, get_flow_messages, export_flow_curl, get_recent_requests, '
      'search_requests, get_request_details, get_curl or get_history_requests returns Unknown tool. '
      'Use `flows` / `flow` with the parameters above. '
      'Resource-style tools take one `action` argument instead of being split into a dozen '
      'names: environment (list/create/remove/set_active/set_variable/toggle_variables), '
      'weak_network (list/add/remove/toggle/add_profile), scripts (list/update), '
      'breakpoint (list/approve/reject/toggle), websocket (list/resume/abort). The old '
      'fine-grained names still work if a client already uses them. '
      'Token savers: `tools/list` accepts {"group": "<name>"} for one group\'s schemas, '
      '{"names": [...]} for exactly those tools, or {"compact": true} for a name+summary '
      'table (~7% of the bytes); '
      '`flows` accepts since_id for incremental polls; `analyze_traffic` gives a full '
      'traffic summary in one call instead of pulling hundreds of flows; `batch_call` runs a list of calls in one '
      'tools in one round-trip (pass parallel:true for read-only batches); '
      '`wait_for_flow` blocks on a McpBridge flow event until URL/status/JSONPath matches '
      'instead of polling `flows` every 300ms.';

  String? _instructionsCache;
  int? _instructionsKey;

  /// initialize 返回给模型的服务端说明。
  ///
  /// 分组图例由当前启用工具**现算**（按启用指纹缓存），不再手写：手写清单必然
  /// 落后于分组规则，模型看到的组名和 tools/list 里描述前缀的组名会对不上。
  String _serverInstructions() {
    final key = toolsEnabledFingerprint();
    final cached = _instructionsCache;
    if (cached != null && _instructionsKey == key) return cached;
    final legend = _groupLegend().entries.map((e) => '[${e.key}] ${e.value}').join('; ');
    final text = '$_instructionsHead$legend. $_instructionsTail';
    _instructionsCache = text;
    _instructionsKey = key;
    return text;
  }

  /// gRPC 解析：拆长度前缀帧 + protobuf wire format 盲解，不需要 .proto 也能看字段。
  ///
  /// 「解密」在这里分两层：TLS 那层由 MITM 解决了，剩下的 gRPC 语义层
  /// （长度前缀分帧、protobuf 字段、trailer 里的 grpc-status）由解码器补上。
  Map<String, dynamic> _decodeGrpc(Map<String, dynamic> args) {
    final raw = (args['body'] ?? '').toString();
    if (raw.isEmpty) {
      return {'error': 'body is required'};
    }
    final format = (args['bodyFormat'] ?? 'hex').toString().toLowerCase();
    Uint8List bytes;
    try {
      bytes = _bytesOf(raw, format);
    } catch (e) {
      return {'error': 'cannot parse body as $format: $e'};
    }
    final trailers = <String, String>{};
    if (args['grpcStatus'] != null) {
      trailers['grpc-status'] = '${args['grpcStatus']}';
    }
    if (args['grpcMessage'] != null) {
      trailers['grpc-message'] = '${args['grpcMessage']}';
    }
    final decoded = GrpcDecoder.decode(
      bytes,
      contentType: args['contentType']?.toString(),
      trailers: trailers.isEmpty ? null : trailers,
      path: args['path']?.toString(),
    );
    decoded['summary'] = GrpcDecoder.summarize(decoded);
    return decoded;
  }

  /// 把 hex / base64 文本还原成字节。
  static Uint8List _bytesOf(String raw, String format) {
    if (format == 'base64') {
      return base64Decode(raw.trim());
    }
    var hex = raw.trim().replaceAll(RegExp(r'^0x', caseSensitive: false), '');
    hex = hex.replaceAll(RegExp(r'[\s:_-]'), '');
    if (hex.length.isOdd) {
      hex = '0$hex';
    }
    final out = Uint8List(hex.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      final pair = hex.substring(i * 2, i * 2 + 2);
      // 这里的 hex 来自 MCP 客户端（常常是模型生成），不能假定合法：
      // int.parse 抛的 FormatException 会让整个工具调用变成未捕获异常。
      final byte = int.tryParse(pair, radix: 16);
      if (byte == null) {
        throw FormatException('invalid hex "$pair" at offset ${i * 2}');
      }
      out[i] = byte;
    }
    return out;
  }

  /// 单次 batch 允许的最大步数（防止一次请求把服务拖住）。
  static const int maxBatchSteps = 20;

  /// 通用批处理：在一个请求里按序执行多个工具，并支持引用前序结果。
  ///
  /// 引用语法：`{"$step": 0, "field": "result.hex"}` —— 取第 0 步结果的
  /// `result.hex` 字段（field 支持 `a.b` 点路径，省略 field 则取整份结果）。
  /// 每一步都复用 [_runTool]，因此参数校验、并发闸、超时、指标与审计一个都不少。
  Future<Map<String, dynamic>> _handleBatch(Map<String, dynamic> args) async {
    final rawSteps = args['steps'];
    if (rawSteps is! List || rawSteps.isEmpty) {
      return {'error': 'steps must be a non-empty array of {"tool": ..., "args": {...}}'};
    }
    if (rawSteps.length > maxBatchSteps) {
      return {'error': 'too many steps: ${rawSteps.length} (max $maxBatchSteps)'};
    }
    final stopOnError = mcpAsBool(args['stop_on_error']) ?? true;
    final results = <Map<String, dynamic>>[];

    for (var i = 0; i < rawSteps.length; i++) {
      final raw = rawSteps[i];
      if (raw is! Map) {
        return {'error': 'step $i is not an object'};
      }
      final tool = raw['tool']?.toString();
      if (tool == null || tool.isEmpty) {
        return {'error': 'step $i is missing "tool"'};
      }
      if (tool == 'batch') {
        return {'error': 'step $i: nested batch is not allowed'};
      }
      final Map<String, dynamic> callArgs;
      try {
        final resolved = _resolveStepRefs(raw['args'], results);
        if (resolved is! Map) {
          throw _StepRefFailure('step $i: args must be an object');
        }
        callArgs = Map<String, dynamic>.from(resolved);
      } on _StepRefFailure catch (e) {
        // $step 解析失败绝不是工具参数：显式中止该步并回报，
        // 不再把 {'error': ...} 当作 args 传给工具导致静默错跑。
        final failure = <String, dynamic>{
          'step': i,
          'tool': tool,
          'ok': false,
          'error': e.message,
          'result': {'error': e.message},
        };
        results.add(failure);
        if (stopOnError) break;
        continue;
      }
      // batch 已经持有并发名额，内部步骤不再重复申请，避免互等死锁
      final result = await _runTool(tool, callArgs, caller: 'batch', acquireSlot: false);
      final ok = !(result is Map && result.containsKey('error'));
      results.add({
        'step': i,
        'tool': tool,
        'ok': ok,
        if (!ok) 'error': result['error']?.toString(),
        'result': result,
      });
      if (!ok && stopOnError) break;
    }

    return {
      'steps_total': rawSteps.length,
      'steps_run': results.length,
      'completed': results.where((r) => r['ok'] == true).length,
      'results': results,
    };
  }

  /// 递归解析步骤参数里的 `{"$step": n, "field": "..."}` 引用。
  dynamic _resolveStepRefs(dynamic node, List<Map<String, dynamic>> results) {
    if (node is Map) {
      if (node.containsKey(r'$step')) {
        final index = (node[r'$step'] as num?)?.toInt();
        if (index == null || index < 0 || index >= results.length) {
          throw _StepRefFailure('invalid \$step reference at step $index');
        }
        dynamic value = results[index]['result'];
        final field = node['field']?.toString();
        if (field != null && field.isNotEmpty) {
          for (final part in field.split('.')) {
            if (value is Map && value.containsKey(part)) {
              value = value[part];
            } else {
              throw _StepRefFailure('field "$field" not found in step $index result');
            }
          }
        }
        return value;
      }
      final mapped = <String, dynamic>{};
      for (final entry in node.entries) {
        mapped[entry.key.toString()] = _resolveStepRefs(entry.value, results);
      }
      return mapped;
    }
    if (node is List) {
      return node.map((e) => _resolveStepRefs(e, results)).toList();
    }
    return node;
  }

  /// 应用保活设置入口（供设置页调用）：开关变化后立即生效。
  Future<Map<String, dynamic>> setKeepAlive(bool enabled) =>
      _handleKeepAlive({'action': enabled ? 'enable' : 'disable'});

  /// 事件驱动的流量等待：订阅 McpBridge 的完成事件，按 URL / 状态 / JSONPath 匹配，
  /// 命中即返回该条 flow。把客户端「触发请求 → 每 300ms 轮询 list_flows」的多次
  /// RPC 压成一次阻塞调用；同时支持取消（notifications/cancelled）与滑动超时。
  Future<Map<String, dynamic>> _handleWaitForFlow(
      Map<String, dynamic> args) async {
    final sw = Stopwatch()..start();
    final urlNeedle = mcpAsString(args['url_contains'])?.trim().toLowerCase();
    final statusRaw = mcpAsString(args['status'])?.trim().toUpperCase();
    final jsonPath = mcpAsString(args['json_path'])?.trim();
    final sinceId = mcpAsString(args['since_id']);
    final timeoutMs = (mcpAsInt(args['timeout_ms']) ?? 10000).clamp(50, 120000);
    final redact = _redactFor(args);

    var startIndex = 0;
    if (sinceId != null && sinceId.isNotEmpty) {
      final idx = McpBridge().sourceView.indexWhere((r) => r.requestId == sinceId);
      if (idx >= 0) startIndex = idx + 1;
    }

    bool statusOk(int? code) {
      if (statusRaw == null || statusRaw.isEmpty) return true;
      if (code == null) return false;
      if (statusRaw.length == 3 && statusRaw.endsWith('XX')) {
        final digit = int.tryParse(statusRaw.substring(0, 1));
        return digit != null && code ~/ 100 == digit;
      }
      return '$code' == statusRaw;
    }

    bool cheapMatch(HttpRequest req) {
      if (urlNeedle != null &&
          urlNeedle.isNotEmpty &&
          !req.requestUrl.toString().toLowerCase().contains(urlNeedle)) {
        return false;
      }
      return statusOk(req.response?.status.code);
    }

    final matched = Completer<Map<String, dynamic>>();
    Future<void> tryMatch(HttpRequest req) async {
      if (matched.isCompleted || !cheapMatch(req)) return;
      final Map<String, dynamic> flow;
      try {
        flow = await McpBridge.requestToJsonWithBody(req, redact: redact);
      } catch (_) {
        return;
      }
      if (matched.isCompleted) return;
      if (jsonPath != null && jsonPath.isNotEmpty) {
        final resp = flow['response'];
        final body = resp is Map ? resp['body'] : null;
        if (body is! String) return;
        dynamic root;
        try {
          root = jsonDecode(body);
        } catch (_) {
          return;
        }
        if (_jsonPathHits(root, jsonPath).isEmpty) return;
      }
      matched.complete({
        'matched': true,
        'waited_ms': sw.elapsedMilliseconds,
        if (jsonPath != null && jsonPath.isNotEmpty) 'json_path': jsonPath,
        'flow': flow,
      });
    }

    // 先订阅再扫存量（最近 200 条），避免订阅与扫描之间漏掉事件
    final remove = McpBridge().addFlowListener((req) {
      unawaited(tryMatch(req));
    });
    try {
      final view = McpBridge().sourceView;
      final from = view.length - 200 > startIndex ? view.length - 200 : startIndex;
      for (var i = view.length - 1; i >= from; i--) {
        await tryMatch(view[i]);
        if (matched.isCompleted) break;
      }
      if (matched.isCompleted) return await matched.future;
      // 事件驱动等待：命中由上面的监听回调 complete，超时是**单个** Timer，
      // 取消直接等 cancel token 的 signal（见 mcpAwaitOnce）。
      // 旧实现是 `while (!matched && elapsed < timeout) { await 20ms; }`：
      // 默认 10s 要醒 500 次、最长 120s 要醒 6000 次，纯忙等；并发闸允许多个
      // 调用同时在跑时，这些短定时器会一直占着事件循环。
      final result = await mcpAwaitOnce<Map<String, dynamic>>(
        matched: matched.future,
        timeoutMs: timeoutMs,
        cancelSignal: McpToolRuntime.currentCancelSignal,
        isCancelled: McpToolRuntime.isCurrentCancelled,
      );
      if (result.outcome == McpWaitOutcome.matched) {
        return result.value!;
      }
      if (result.outcome == McpWaitOutcome.cancelled) {
        return {
          'matched': false,
          'cancelled': true,
          'waited_ms': sw.elapsedMilliseconds,
        };
      }
      return {
        'matched': false,
        'waited_ms': sw.elapsedMilliseconds,
        'timeout_ms': timeoutMs,
      };
    } finally {
      remove();
    }
  }

  /// 参数强校验开关（供设置页调用）：立即生效，无需重启服务。
  void setStrictValidation(bool enabled) {
    McpToolRuntime.strictValidation = enabled;
  }

  /// 本应用包名（与 android/app/build.gradle 的 applicationId 一致）。
  static const String _appPackage = 'com.network.proxy';

  /// 保活：把目标包加入电池优化白名单并解除后台限制。
  ///
  /// 命令集就是 adb shell 语义（deviceidle / appops / am），通过 Shizuku、root 或
  /// Dhizuku 任一通道执行；不安装任何额外组件，也不需要重启设备。
  Future<Map<String, dynamic>> _handleKeepAlive(Map<String, dynamic> args) async {
    // 保活靠 shell（dumpsys / appops），只有 Android 有这条通道。
    // 桌面端走到这里如果不提前拒绝，会挂在 MethodChannel 超时上，表现成「工具没反应」。
    if (!McpScreen.isSupported) {
      return {'error': 'keep_alive requires Android (shell channel unavailable)'};
    }
    final action = (mcpAsString(args['action']) ?? 'status').toLowerCase();
    final mode = (mcpAsString(args['mode']))?.toLowerCase();
    final pkgArg = (mcpAsString(args['package']))?.trim();
    final target = (pkgArg == null || pkgArg.isEmpty) ? _appPackage : pkgArg;
    final config = await Configuration.instance;

    // 只允许包名字符集，避免命令注入
    if (!RegExp(r'^[A-Za-z0-9._]+$').hasMatch(target)) {
      return {'error': 'Invalid package name: $target'};
    }

    if (action == 'status') {
      final probe = 'dumpsys deviceidle whitelist | grep -F "$target" ; '
          'cmd appops get "$target" RUN_IN_BACKGROUND ; '
          'cmd appops get "$target" RUN_ANY_IN_BACKGROUND';
      final out = await McpScreen.shell(probe, useSu: false, mode: mode, timeoutMs: 15000);
      return {
        'package': target,
        'keep_alive_enabled': config.mcpKeepAlive,
        'mode': mode ?? 'auto',
        'raw': out,
      };
    }

    if (action == 'enable' || action == 'disable') {
      config.mcpKeepAlive = action == 'enable';
      ConfigAutoSave.markChanged();
    }

    if (action == 'apply' || action == 'enable') {
      return _keepAliveApply(target, mode);
    }
    if (action == 'restore' || action == 'disable') {
      return _keepAliveRestore(target, mode);
    }
    return {
      'error': 'Unknown action "$action"; expected status | enable | disable | apply | restore',
    };
  }

  Future<Map<String, dynamic>> _keepAliveApply(String pkg, String? mode) async {
    final commands = <String>[
      'dumpsys deviceidle whitelist +$pkg',
      'cmd appops set $pkg RUN_IN_BACKGROUND allow',
      'cmd appops set $pkg RUN_ANY_IN_BACKGROUND allow',
      'am set-inactive $pkg false',
    ];
    final results = <Map<String, dynamic>>[];
    for (final command in commands) {
      try {
        final out = await McpScreen.shell(command, useSu: false, mode: mode, timeoutMs: 15000);
        results.add({'command': command, 'ok': true, 'output': out});
      } catch (e) {
        results.add({'command': command, 'ok': false, 'error': e.toString()});
      }
    }
    final failed = results.where((r) => r['ok'] != true).length;
    return {
      'package': pkg,
      'action': 'apply',
      'mode': mode ?? 'auto',
      'applied': results.length - failed,
      'failed': failed,
      'details': results,
      'note': failed == 0
          ? 'Keep-alive applied. If the permission channel was unavailable, check Shizuku/root status first.'
          : 'Some commands failed - usually means no shell-level channel (Shizuku/root/Dhizuku) is available.',
    };
  }

  Future<Map<String, dynamic>> _keepAliveRestore(String pkg, String? mode) async {
    final commands = <String>[
      'dumpsys deviceidle whitelist -$pkg',
      'cmd appops set $pkg RUN_IN_BACKGROUND default',
      'cmd appops set $pkg RUN_ANY_IN_BACKGROUND default',
    ];
    final results = <Map<String, dynamic>>[];
    for (final command in commands) {
      try {
        final out = await McpScreen.shell(command, useSu: false, mode: mode, timeoutMs: 15000);
        results.add({'command': command, 'ok': true, 'output': out});
      } catch (e) {
        results.add({'command': command, 'ok': false, 'error': e.toString()});
      }
    }
    return {
      'package': pkg,
      'action': 'restore',
      'mode': mode ?? 'auto',
      'details': results,
    };
  }

  /// 虚拟屏自动化脚本：名字 → 脚本文本
  /// 取「脚本执行期间」新增、且来自虚拟屏的请求（最多 8 条，最新在前）。
  ///
  /// 只认 `attributes['virtualDisplay']`：同一个 App 用户也可能在主屏上用过，
  /// 混进来会让模型以为脚本点的按钮生效了。
  /// 读 PNG IHDR 里的宽度（大端 4 字节在偏移 16）：判断宿主缩图有没有生效
  static int _pngWidthOf(List<int> bytes) {
    if (bytes.length < 24) return 0;
    if (bytes[0] != 0x89 || bytes[1] != 0x50 || bytes[2] != 0x4E || bytes[3] != 0x47) return 0;
    return (bytes[16] << 24) | (bytes[17] << 16) | (bytes[18] << 8) | bytes[19];
  }

  /// 后台虚拟屏脚本的运行记录（最新在前，最多 20 条）：background:true 的 run_script
  /// 以前只打日志，调用方拿不到「跑完没有 / 第几步挂了 / 抓到哪些请求」。
  static final List<Map<String, dynamic>> _vdBgRuns = [];
  static int _vdRunSeq = 0;

  static List<Map<String, dynamic>> _captureSince(int before, {int limit = 8}) =>
      VdScriptRunner.captureSince(before, limit: limit);

  static Future<Map<String, String>> _loadVdScripts() async {
    try {
      final raw = await (_prefsVd()).getString(VdScriptStore.key);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          return decoded.map((k, v) => MapEntry(k.toString(), v.toString()));
        }
      }
    } catch (e) {
      logger.w('load vd scripts failed', error: e);
    }
    return <String, String>{};
  }

  static SharedPreferencesAsync _prefsVd() => SharedPreferencesAsync();

  /// 虚拟屏 `apps` action 的应用列表短缓存（枚举应用要 100~200ms）
  static List<AppInfo>? _appListCache;
  static DateTime? _appListCacheAt;

  Map<String, Map<String, dynamic>>? _schemaIndexCache;

  /// 工具名 → inputSchema 的索引（供统一参数校验）。
  ///
  /// 自有工具与官方工具源合并后构建一次并缓存。schema 里声明得不准的工具
  /// 只是校验不到，不会因为缺 schema 而被拒绝调用。
  Map<String, Map<String, dynamic>> _schemaIndex() {
    final cached = _schemaIndexCache;
    if (cached != null) return cached;
    final index = <String, Map<String, dynamic>>{};
    // _getToolsList() 已包含官方工具（同名者由 native 承载），不必再并一遍。
    for (final tool in _getToolsList()) {
      final name = tool['name'];
      final schema = tool['inputSchema'];
      if (name is String && schema is Map) {
        index[name] = Map<String, dynamic>.from(schema);
      }
    }
    _schemaIndexCache = index;
    return index;
  }

  /// 校验 + 归一 `config_transaction` 的 ops（纯函数，无副作用，便于单测）。
  ///
  /// 返回 `(ops, error)`：error 非 null 时整笔事务不该开始。每个 op 是
  /// `{"key": ..., "value": ...}`，value 会被归一到与当前值同型
  /// （`"true"` → true、`"50"` → 50），类型对不上就拒绝。
  static ({List<({String key, Object? before, Object? after})> ops, String? error})
      planConfigOps(Map<String, dynamic> snapshot, List rawOps) {
    final planned = <({String key, Object? before, Object? after})>[];
    for (var i = 0; i < rawOps.length; i++) {
      final entry = rawOps[i];
      if (entry is! Map) {
        return (
          ops: const [],
          error: 'ops[$i] must be an object {"key": ..., "value": ...}'
        );
      }
      final key = mcpAsString(entry['key'])?.trim() ?? '';
      if (key.isEmpty) return (ops: const [], error: 'ops[$i].key is required');
      if (!snapshot.containsKey(key)) {
        return (
          ops: const [],
          error: 'ops[$i]: unknown config key "$key" '
              '(call config_transaction with {"ops": []} to list writable keys)'
        );
      }
      final cur = snapshot[key];
      final raw = entry['value'];
      Object? val = raw;
      if (cur is bool) {
        final b = mcpAsBool(raw);
        if (b == null) {
          return (ops: const [], error: 'ops[$i]: "$key" expects a boolean, got $raw');
        }
        val = b;
      } else if (cur is int) {
        final n = mcpAsInt(raw);
        if (n == null) {
          return (ops: const [], error: 'ops[$i]: "$key" expects an integer, got $raw');
        }
        val = n;
      } else if (cur is double) {
        final d = mcpAsDouble(raw);
        if (d == null) {
          return (ops: const [], error: 'ops[$i]: "$key" expects a number, got $raw');
        }
        val = d;
      } else if (cur is String) {
        val = mcpAsString(raw) ?? '';
      } else if (cur is List && raw is! List) {
        return (ops: const [], error: 'ops[$i]: "$key" expects an array');
      } else if (cur is Map && raw is! Map) {
        return (ops: const [], error: 'ops[$i]: "$key" expects an object');
      }
      planned.add((key: key, before: cur, after: val));
    }
    return (ops: planned, error: null);
  }

  /// `replay_matrix` 的变体名 → 基准下标（纯函数，便于单测）。
  ///
  /// [names] 按变体顺序，[baseline] 可以是名字或下标；找不到就回落到 0。
  static int pickBaseline(List<String> names, Object? baseline) {
    if (baseline is String && baseline.isNotEmpty) {
      final hit = names.indexOf(baseline);
      if (hit >= 0) return hit;
    } else if (baseline is num) {
      final idx = baseline.toInt();
      if (idx >= 0 && idx < names.length) return idx;
    }
    return 0;
  }

  /// 全部工具调用的统一入口：Schema 校验 → 并发闸 → per-tool 超时 → 指标与审计。
  Future<dynamic> _runTool(String name, Map<String, dynamic> args,
      {String caller = 'http',
      bool acquireSlot = true,
      Future<void>? cancelSignal,
      McpCancelToken? cancelToken}) {
    return McpToolRuntime.run(
      name,
      args,
      () => _executeTool(name, args),
      inputSchema: _schemaIndex()[name],
      caller: caller,
      acquireSlot: acquireSlot,
      cancelSignal: cancelSignal,
      cancelToken: cancelToken,
    );
  }

  /// 全部工具调用的唯一入口：启用检查 → 合并入口分派 → 名字校验 → 实现。
  Future<dynamic> _executeTool(String name, Map<String, dynamic> args) async {
    // 启用检查放在分派之前 —— 用户关掉的是列表里看到的那个名字（environment）。
    if (!_isToolEnabled(name)) {
      return {
        'error':
            'Tool is disabled: $name. Enable it in the MCP settings page first.',
      };
    }
    // 合并入口（environment / weak_network / scripts / breakpoint /
    // websocket / device）只带一个 `action`，业务逻辑全在各自的实现分支里。
    final actions = _groupedTools[name];
    if (actions != null) {
      final act = _actionOf(args);
      final impl = actions[act];
      if (impl == null) {
        throw ToolException(
            'Unknown action: $act for $name. Valid: ${actions.keys.join(', ')}');
      }
      return _dispatchImpl(impl, args);
    }
    // 旧名一律不再接受。早期用一张重定向表把 20 多个旧名字指到新工具上，
    // 结果是「tools/list 精简了、旧路径还在」：模型照旧习惯调照样能通，
    // 整合只剩表面效果。现在旧名只是内部实现（由上面的入口分派），
    // 对外必须报未知工具 —— 校验用 tools/list 的名字表，成本 O(1)（有缓存）。
    if (!_schemaIndex().containsKey(name)) {
      throw ToolException('Unknown tool: $name');
    }
    return _dispatchImpl(name, args);
  }

  /// `action` 参数归一：缺省视为 `list`，容忍 `op` 别名与多余空白/大小写。
  static String _actionOf(Map<String, dynamic> args) {
    final raw = args['action'] ?? args['op'];
    return raw is String && raw.trim().isNotEmpty
        ? raw.trim().toLowerCase()
        : 'list';
  }

  /// 真正执行（入口分派后的内部实现）。不做名字校验 —— 调用方已完成。
  Future<dynamic> _dispatchImpl(String name, Map<String, dynamic> args) async {
    switch (name) {
      case 'wait_for_flow':
        return await _handleWaitForFlow(args);
      case 'batch_call': {
        // 一次 HTTP 往返执行多个工具：局域网/跨进程场景下 RTT 是主要耗时，
        // 把 N 次调用合成 1 次，实测能把一串「查 → 改 → 验」从 N*R 降到 R+本地执行。
        final raw = args['calls'];
        if (raw is! List || raw.isEmpty) {
          return {'error': 'calls must be a non-empty array of {tool, args}'};
        }
        // 不再截断到 50 条：以前超出的调用会被静默丢掉，调用方完全不知道没执行
        final entries = raw;
        final results = <Map<String, dynamic>>[];

        Future<Map<String, dynamic>> runOne(dynamic entry) async {
          if (entry is! Map) {
            return {'error': 'invalid call entry (expected an object)'};
          }
          final tool = entry['tool']?.toString() ?? '';
          if (tool.isEmpty) {
            return {'error': 'tool name is required'};
          }
          if (tool == 'batch_call') {
            return {'tool': tool, 'error': 'batch_call cannot be nested'};
          }
          final sub = entry['args'];
          final subArgs =
              sub is Map ? Map<String, dynamic>.from(sub) : <String, dynamic>{};
          try {
            // acquireSlot: false —— 外层这次 batch_call 已占一个并发名额，
            // 子调用再去抢闸会在批量稍大时被自己的闸卡住（父等子、子等名额）。
            final r = await _runTool(tool, subArgs,
                caller: 'batch', acquireSlot: false);
            return {'tool': tool, 'result': r};
          } catch (e) {
            return {'tool': tool, 'error': '$e'};
          }
        }

        // parallel: true 才并行 —— 工具有副作用时执行顺序本身就是语义的一部分，
        // 默认串行。
        //
        // 宽度：原来是写死的 4。查询类工具几乎全是「等」，按核数取（2~8）
        // 更贴合实测；有需要可传 width 调（1~16），批量大又都是读的时候能明显缩短墙钟。
        // stop_on_error: true 时第一条失败就停（「查 → 改 → 验」里改失败后
        // 再跑验没有意义，也避免白做一串副作用）。
        final stopOnError = args['stop_on_error'] == true;
        final widthArg = mcpAsInt(args['width']);
        final int width = widthArg == null
            ? _batchWidth
            : widthArg.clamp(1, 16).toInt();
        var aborted = false;
        if (args['parallel'] == true && entries.length > 1) {
          // 只并行只读条目：写操作之间有因果，「同时建规则 + 同时启用」
          // 的结果不可预期。遇到写操作就地串行，前后顺序仍然是请求里的顺序。
          var i = 0;
          while (i < entries.length && !aborted) {
            if (_isReadOnlyEntry(entries[i])) {
              final chunk = <int>[];
              while (i < entries.length &&
                  chunk.length < width &&
                  _isReadOnlyEntry(entries[i])) {
                chunk.add(i);
                i++;
              }
              final done =
                  await Future.wait(chunk.map((j) => runOne(entries[j])));
              results.addAll(done);
              if (stopOnError && done.any((r) => r.containsKey('error'))) {
                aborted = true;
              }
            } else {
              final r = await runOne(entries[i]);
              results.add(r);
              i++;
              if (stopOnError && r.containsKey('error')) aborted = true;
            }
          }
        } else {
          for (final entry in entries) {
            final r = await runOne(entry);
            results.add(r);
            if (stopOnError && r.containsKey('error')) {
              aborted = true;
              break;
            }
          }
        }
        return {
          'count': results.length,
          'parallel': args['parallel'] == true,
          'width': width,
          if (aborted) 'aborted': true,
          if (aborted) 'remaining': entries.length - results.length,
          'results': results,
        };
      }
      case 'config_transaction': {
        // 事务型配置：ops 顺序执行，任一失败回滚到快照；成功路径只写盘一次。
        // 一批改 5 个键时，旧做法是 5 次工具调用 + 5 次 flushConfig，
        // 中途失败还会留下一半新一半旧的配置。
        final config = await Configuration.instance;
        final snapshot = Map<String, dynamic>.from(config.toJson());
        final rawOps = args['ops'];
        if (rawOps is! List) {
          return {
            'error': 'ops must be an array of {"key": "<config key>", "value": ...}'
          };
        }
        if (rawOps.isEmpty) {
          // 空 ops 当作「列出可写键」：模型不必先猜键名
          final keys = snapshot.keys.toList(growable: false)..sort();
          return {'keys': keys, 'count': keys.length};
        }
        final dryRun = mcpAsBool(args['dry_run']) ?? false;
        // 校验与归一抽成纯函数（planConfigOps）：不依赖 Configuration 就能单测
        final check = planConfigOps(snapshot, rawOps);
        if (check.error != null) return {'error': check.error};
        final planned = check.ops;
        final ops = [
          for (final p in planned)
            {'key': p.key, 'before': p.before, 'after': p.after}
        ];
        if (dryRun) {
          return {
            'dry_run': true,
            'ok': true,
            'count': planned.length,
            'ops': ops,
            'flushed': false,
            'note': 'dry_run 只校验键名与类型，不改内存配置、不写盘。',
          };
        }
        var applied = 0;
        try {
          for (final p in planned) {
            // 每条都「整体套用当前配置 + 这一个键」：applyJson 是唯一赋值入口，
            // 手工挑字段的写法必然漏字段。
            final next = Map<String, dynamic>.from(config.toJson());
            next[p.key] = p.after;
            config.applyJson(next);
            applied++;
          }
          await config.flushConfig(); // 整笔事务只写盘一次
        } catch (e) {
          config.applyJson(snapshot); // 回滚到快照
          await config.flushConfig(); // 回滚也要落盘，否则内存与磁盘不一致
          return {
            'error': 'config transaction failed at op $applied: $e',
            'rolled_back': true,
            'applied': applied,
            'ops': ops,
            'flushed': true,
          };
        }
        return {
          'status': 'success',
          'applied': applied,
          'ops': ops,
          'flushed': true,
        };
      }

      case 'replay_matrix': {
        // 一次调用跑完「同一请求 + 多组变体」的对比：以前每个变体都要
        // 改一遍配置 + replay_request + 手工比对，N 个变体 N 次往返。
        final rawVariants = args['variants'];
        if (rawVariants is! List || rawVariants.isEmpty) {
          return {
            'error': 'variants must be a non-empty array of '
                '{name, method, url, headers, body, timeout_ms}'
          };
        }
        final id = args['request_id'];
        final historyId = mcpAsInt(args['history_id']);
        late HttpRequest base;
        try {
          if (historyId != null) {
            final fromHistory = await _getHistoryStore()
                .historyGetById(historyId, id?.toString() ?? '');
            if (fromHistory == null) {
              return {'error': 'flow not found in history: $id'};
            }
            base = fromHistory;
          } else {
            base = McpBridge().sourceView.firstWhere((r) => r.requestId == id);
          }
        } catch (e) {
          return {'error': 'flow not found: $id ($e)'};
        }

        final timeoutMs =
            (mcpAsInt(args['timeout_ms']) ?? 30000).clamp(200, 120000).toInt();
        // 并发受限：默认 4，最多 8 —— 重放是对**外部**服务发请求，
        // 无上限并发会把目标打挂，也会把自己的并发闸占满。
        final width = (mcpAsInt(args['concurrency']) ?? 4).clamp(1, 8).toInt();
        final wantDiff = args['diff'] != false;
        final maxDiffLines =
            (mcpAsInt(args['max_diff_lines']) ?? 60).clamp(4, 400).toInt();

        HttpRequest cloneFor(Map<String, dynamic> v) {
          final methodName =
              (mcpAsString(v['method']) ?? base.methodLabel).toUpperCase();
          final m = HttpMethod.values.firstWhere(
            (x) => x.name.toUpperCase() == methodName,
            orElse: () => base.method,
          );
          final req = HttpRequest(
            m,
            mcpAsString(v['url']) ?? base.uri,
            rawMethod: m == HttpMethod.unknown ? methodName : null,
          );
          base.headers.forEach((k, values) {
            for (final val in values) {
              req.headers.add(k, val);
            }
          });
          // headers 覆盖：值 null 表示删掉这个头
          final hs = v['headers'];
          if (hs is Map) {
            hs.forEach((k, val) {
              if (val == null) {
                req.headers.remove('$k');
              } else {
                req.headers.set('$k', '$val');
              }
            });
          }
          final bodyArg = v['body'];
          final bodyText = bodyArg == null ? base.bodyAsString : '$bodyArg';
          req.body = utf8.encode(bodyText);
          return req;
        }

        final bodies = List<String?>.filled(rawVariants.length, null);
        final results = List<Map<String, dynamic>?>.filled(rawVariants.length, null);

        Future<Map<String, dynamic>> runOne(int index) async {
          final entry = rawVariants[index];
          final variant = entry is Map
              ? Map<String, dynamic>.from(entry)
              : <String, dynamic>{};
          final name = mcpAsString(variant['name']) ?? 'variant_$index';
          final sw = Stopwatch()..start();
          try {
            final response = await HttpClients.proxyRequest(
              cloneFor(variant),
              timeout: Duration(milliseconds: timeoutMs),
            );
            sw.stop();
            final bodyBytes = response.body ?? const <int>[];
            final text = response.bodyAsString;
            bodies[index] = text;
            return {
              'index': index,
              'name': name,
              'ok': true,
              'status': response.status.code,
              'duration_ms': sw.elapsedMilliseconds,
              'bytes': bodyBytes.length,
              // 指纹：把「变体是否真的改了这一份响应」压成一次字符串比较
              'sha256': sha256.convert(bodyBytes).toString(),
            };
          } catch (e) {
            sw.stop();
            return {
              'index': index,
              'name': name,
              'ok': false,
              'error': '$e',
              'duration_ms': sw.elapsedMilliseconds,
            };
          }
        }

        // 并发受限地跑完所有变体
        var cursor = 0;
        Future<void> worker() async {
          while (true) {
            final i = cursor++;
            if (i >= rawVariants.length) return;
            results[i] = await runOne(i);
          }
        }

        await Future.wait([for (var i = 0; i < width; i++) worker()]);

        // 基准：baseline 可给 name 或下标，默认第一个
        final names = [for (final r in results) (r?['name'] ?? '').toString()];
        final baselineIndex = McpServer.pickBaseline(names, args['baseline']);
        final baselineName = results[baselineIndex]?['name'];
        final baselineBody = bodies[baselineIndex];

        if (wantDiff && baselineBody != null) {
          for (var i = 0; i < results.length; i++) {
            final r = results[i];
            if (r == null || r['ok'] != true) continue;
            final body = bodies[i];
            if (body == null) continue;
            final diff = _textDiffPayload(
              baselineBody,
              body,
              maxLines: maxDiffLines,
              ignoreCase: false,
              ignoreWhitespace: false,
            );
            r['identical'] = diff['identical'] == true;
            r['diff_stats'] = diff['stats'];
            if (diff['identical'] != true) r['diff'] = diff['patch'];
          }
        }

        return {
          'request_id': base.requestId,
          'url': base.uri,
          'baseline': baselineName,
          'count': results.length,
          'concurrency': width,
          'responses': [for (final r in results) if (r != null) r],
        };
      }

      case 'set_config':
        var config = await Configuration.instance;
        var changed = false;

        if (args.containsKey('system_proxy')) {
          bool enable = args['system_proxy'];
          config.enableSystemProxy = enable;
          if (ProxyServer.current?.isRunning == true) {
            if (Platforms.isDesktop()) {
              // 桌面端：直接调用 setSystemProxyEnable
              await ProxyServer.current?.setSystemProxyEnable(enable);
            } else if (Vpn.isVpnStarted) {
              // 移动端：VPN 运行时需要重启 VPN 以应用新的 system_proxy 设置
              Vpn.restartVpn("127.0.0.1", ProxyServer.current!.port, config);
            }
          }
          changed = true;
        }

        if (args.containsKey('ssl_capture')) {
          bool enable = args['ssl_capture'];
          config.enableSsl = enable;
          ProxyServer.current?.enableSsl = enable;
          changed = true;
        }

        if (args.containsKey('vpn_http_proxy_notice')) {
          final enable = mcpAsBool(args['vpn_http_proxy_notice']) ?? config.vpnHttpProxyNotice;
          config.vpnHttpProxyNotice = enable;
          // 通告方式只在建立 VPN 时生效，VPN 已在跑就重启一次。
          if (Platforms.isAndroid() && Vpn.isVpnStarted) {
            Vpn.restartVpn("127.0.0.1", ProxyServer.current!.port, config);
          }
          changed = true;
        }

        if (changed) await config.flushConfig();
        return {
          'status': 'success',
          'system_proxy': config.enableSystemProxy,
          'ssl_capture': config.enableSsl,
          'vpn_http_proxy_notice': config.vpnHttpProxyNotice,
        };

      case 'inspect': {
        // 四个「对已抓流量做分析」的工具合成一个入口，按 action 分派。
        // domain_filter 是 endpoints 的老参数名，一并接住。
        final act = (mcpAsString(args['action']) ?? '').toLowerCase();
        final a = (args['domain'] == null && args['domain_filter'] != null)
            ? <String, dynamic>{...args, 'domain': args['domain_filter']}
            : args;
        switch (act) {
          case 'similar':
            return await _dispatchImpl('find_similar_requests', a);
          case 'endpoints':
            return await _dispatchImpl('extract_api_endpoints', a);
          case 'sensitive':
            return await _dispatchImpl('find_sensitive_data', a);
          case 'cookies':
            return await _dispatchImpl('get_cookie_info', a);
          default:
            return {
              'error': "action must be similar | endpoints | sensitive | cookies, "
                  "got: '$act'"
            };
        }
      }

      case 'har': {
        // 一个入口两个方向：action=import 走导入，export（默认）走导出。
        final act = (mcpAsString(args['action']) ?? 'export').toLowerCase();
        if (act == 'import') return await _dispatchImpl('import_har', args);
        if (act != 'export') {
          return {'error': "action must be 'export' or 'import', got: $act"};
        }
        return await _dispatchImpl('export_har', args);
      }

      case 'export_har':
        final limit = _clampLimit(args['limit'], 100);
        // request_ids 可能是数组，也可能被 LLM 写成逗号分隔字符串；
        // 直接 contains 在字符串上会退化成子串匹配（"abc" 命中 "abcdef"）。
        final rawIds = args['request_ids'];
        final Set<String>? requestIdSet = rawIds is List
            ? rawIds.map((e) => '$e').toSet()
            : (rawIds is String && rawIds.trim().isNotEmpty
                ? rawIds.split(',').map((e) => e.trim()).toSet()
                : null);

        var list = McpBridge().sourceView;
        if (requestIdSet != null) {
          list = list.where((r) => requestIdSet.contains(r.requestId)).toList();
        } else {
          // 默认导出最近的
          list = list.reversed.take(limit).toList();
        }

        return _generateHar(list);

      case 'import_har':
        final content = args['har_content'];
        try {
          // 与 UI 的 HAR 导入走同一条解析路径（Har.readEntries）：
          // 之前这里有一份重复实现，忽略 base64 编码、非法时间直接丢弃整条，
          // 同一份 HAR 用 MCP 导入和用界面导入结果不一致。
          final decoded = jsonDecode(content is String ? content : '$content');
          final log = decoded is Map ? decoded['log'] : null;
          final entries = log is Map ? log['entries'] : null;
          if (entries is! List) {
            return {'error': 'Invalid HAR: missing log.entries'};
          }
          final parsed = Har.readEntries(entries);
          for (final req in parsed) {
            McpBridge().addRequest(req);
          }
          return {'status': 'success', 'imported_count': parsed.length};
        } catch (e) {
          return {'error': 'Failed to import HAR: $e'};
        }

      case 'generate_code':
        final id = args['request_id'];
        final lang = args['language'];

        try {
          var req = McpBridge().sourceView.firstWhere((r) => r.requestId == id);
          String code;
          if (lang == 'python') {
            code = _generatePythonCode(req);
          } else if (lang == 'js' || lang == 'javascript') {
            code = _generateJsCode(req);
          } else if (lang == 'go' || lang == 'golang') {
            code = _generateGoCode(req);
          } else if (lang == 'node' || lang == 'nodejs') {
            code = _generateNodeJsCode(req);
          } else {
            code = _generateCurl(req);
          }
          return {'code': code, 'language': lang};
        } catch (e) {
          return {'error': 'Request not found or generation failed: $e'};
        }

      case 'start_proxy':
        int port = mcpAsInt(args['port']) ?? 9099;
        var config = await Configuration.instance;
        config.port = port;
        if (ProxyServer.current?.isRunning == true) {
          await ProxyServer.current?.stop();
        }
        var server = ProxyServer(config);
        // 重新注册 McpBridge 监听器，确保代理重启后仍能接收流量事件
        server.addListener(McpBridge());
        await server.start();
        return {'status': 'started', 'port': port};

      case 'stop_proxy':
        await ProxyServer.current?.stop();
        return {'status': 'stopped'};

      case 'get_proxy_status':
        // 双形态返回：既满足 fork 侧的老字段（isRunning/port），也完整补齐上游
        // builtin 的字段（recording/proxyPort/sslInterception/mcpVersion/
        // protocolVersion/bufferedFlows），按官方文档写出来的客户端读得到，
        // 按我们早期文档写出来的客户端也读得到。
        final psServer = ProxyServer.current;
        final psRunning = psServer?.isRunning ?? false;
        final psPort = psServer?.port;
        // 走 sourceLength/sourceAt 零拷贝读：以前 `McpBridge().sourceView.length` 每次都要
        // toList() 把整张抓包表复制一份，轮询型客户端调用这里就是白白拷贝上万条。
        final psBridge = McpBridge();
        final buffered = psBridge.sourceLength;
        // 内存水位：抓包缓冲里所有 body 的字节数（含压缩态），一眼看出是不是吃内存
        var bodyBytes = 0;
        for (var i = 0; i < buffered; i++) {
          final req = psBridge.sourceAt(i);
          if (req == null) continue;
          bodyBytes += req.body?.length ?? 0;
          bodyBytes += req.response?.body?.length ?? 0;
        }
        _ensureFlowStoreAttached();
        return {
          'isRunning': psRunning,
          'port': psPort,
          'recording': psRunning,
          'proxyPort': psPort,
          'sslInterception': psServer?.enableSsl ?? false,
          'mcpVersion': protocolVersion,
          'protocolVersion': protocolVersion,
          'bufferedFlows': buffered,
          'flowStoreCount': _officialFlowStore?.count ?? 0,
          'bufferedBodyBytes': bodyBytes,
          'bufferedBodyKB': (bodyBytes / 1024).round(),
        };

      case 'diagnose_capture':
        // 抓包链路只读自检：与界面「抓包自检」同一份结论，便于 AI 先诊断再建议
        final diagnoseRequests = McpBridge().sourceView;
        final diagnoseResult =
            await CaptureDiagnose.run(diagnoseRequests, AppLocalizationsEn());
        return diagnoseResult.toJson(AppLocalizationsEn());

      case 'get_quic_sessions':
        // QUIC 连接概览：会话元数据 + 10 分钟时间轴 + 密钥日志状态 + 已解密流预览
        final quicHostFilter = (mcpAsString(args['host_filter']))?.toLowerCase();
        final quicLimit = _clampLimit(args['limit'], 50);
        final quicNow = DateTime.now();
        final allQuic = QuicProbe.instance.sessions
          ..sort((a, b) => b.lastSeen.compareTo(a.lastSeen));
        final quicSessions = (quicHostFilter == null || quicHostFilter.isEmpty)
            ? allQuic
            : allQuic
                .where((s) => s.host.toLowerCase().contains(quicHostFilter))
                .toList();
        final quicKeylog = QuicKeylogStore.instance;
        return {
          'total_sessions': allQuic.length,
          'returned': quicSessions.length > quicLimit ? quicLimit : quicSessions.length,
          'keylog': {
            'imported': !quicKeylog.isEmpty,
            'entries': quicKeylog.entryCount,
            'connections': quicKeylog.connectionCount,
            'hint': quicKeylog.isEmpty
                ? '未导入密钥日志：QUIC 业务数据受 TLS 1.3 加密无法旁路解密，'
                    '需要目标应用导出 SSLKEYLOGFILE 后在 App 内导入。'
                : '已导入密钥日志；命中连接的 1-RTT 客户端方向流数据会自动解密。',
          },
          'timeline': {
            'window_minutes':
                (QuicProbe.timelineBucketCount * QuicProbe.timelineBucketMs) ~/ 60000,
            'bucket_seconds': QuicProbe.timelineBucketMs ~/ 1000,
            'packets': QuicProbe.instance.timelinePackets(),
            'bytes': QuicProbe.instance.timelineBytes(),
          },
          'sessions': quicSessions.take(quicLimit).map((s) {
            return {
              'host': s.host.isEmpty ? '(no SNI)' : s.host,
              'version': s.version,
              'remote': s.remote,
              'dcid': s.dcid,
              'packets': s.packets,
              'frames': s.frames,
              'bytes': s.bytes,
              'first_seen': s.firstSeen.toIso8601String(),
              'last_seen': s.lastSeen.toIso8601String(),
              'last_seen_ago_seconds': quicNow.difference(s.lastSeen).inSeconds,
              'decrypted_streams': s.decrypted.length,
              // QPACK 动态表状态（由本连接的编码器单向流 0x02 还原，上游 #489）
              'qpack_dynamic_table': {
                'insert_count': s.qpackTable.insertCount,
                'live_entries': s.qpackTable.length,
                'capacity': s.qpackTable.capacity,
                'evicted': s.qpackTable.evicted,
              },
              'decrypted': s.decrypted.take(20).map((d) {
                return {
                  'stream_id': d.streamId,
                  'stream_type': d.uniStreamType == null
                      ? null
                      : h3UniStreamTypeName(d.uniStreamType!),
                  'frame': http3FrameName(d.frameType),
                  'length': d.length,
                  'fin': d.fin,
                  // HTTP/3 HEADERS 帧经 QPACK 解出的头部字段（含动态表，上游 #489）
                  if (d.headers.isNotEmpty) 'headers_unresolved': d.headersUnresolved,
                  if (d.headers.isNotEmpty)
                    'headers': d.headers.map((h) => {'name': h.name, 'value': h.value}).toList(),
                  'preview': d.preview,
                };
              }).toList(),
            };
          }).toList(),
        };

      case 'get_security_audit':
        // 对已抓流量跑被动安全自检（只读：不发送请求、不投递载荷）
        final auditRequests = McpBridge().sourceView;
        final auditLimit = _clampLimit(args['limit'], 100);
        final auditSeverity = mcpAsString(args['severity']);
        final auditCategoryArg = mcpAsString(args['category']);
        final auditCategories = (auditCategoryArg == null || auditCategoryArg.trim().isEmpty)
            ? null
            : auditCategoryArg
                .split(',')
                .map((s) => s.trim().toLowerCase())
                .where((s) => s.isNotEmpty)
                .toSet();
        final auditStore = await SecurityRuleStore.instance;
        final auditReport = SecurityAuditor.audit(
          auditRequests,
          AppLocalizationsEn(),
          customRules: auditStore.rules,
          onlyCategories: auditCategories,
        );
        final auditIssues = (auditSeverity == null || auditSeverity.isEmpty)
            ? auditReport.issues
            : auditReport.issues
                .where((i) => i.severity.name == auditSeverity)
                .toList();
        return {
          'scanned_requests': auditReport.scannedRequests,
          'total_issues': auditReport.issues.length,
          'clean': auditReport.isClean,
          'by_category': auditReport.byCategory,
          'summary': {
            'high': auditReport.count(SecuritySeverity.high),
            'medium': auditReport.count(SecuritySeverity.medium),
            'low': auditReport.count(SecuritySeverity.low),
            'info': auditReport.count(SecuritySeverity.info),
          },
          'returned': auditIssues.length > auditLimit ? auditLimit : auditIssues.length,
          'issues': auditIssues.take(auditLimit).map((i) {
            return {
              'rule': i.rule,
              'category': SecurityAuditor.categoryOf(i.rule),
              'severity': i.severity.name,
              'title': i.title,
              'method': i.method,
              'url': i.url,
              'detail': i.detail,
              'suggestion': i.suggestion,
              'request_id': i.requestId,
            };
          }).toList(),
        };

      case 'get_performance_metrics':
        // 进程内存 + 抓包聚合统计
        final rss = io.ProcessInfo.currentRss;
        final maxRss = io.ProcessInfo.maxRss;
        return {
          'memory': {
            'current_rss_bytes': rss,
            'current_rss_mb': double.parse((rss / 1024 / 1024).toStringAsFixed(1)),
            'peak_rss_bytes': maxRss,
            'peak_rss_mb': double.parse((maxRss / 1024 / 1024).toStringAsFixed(1)),
          },
          'capture': McpBridge().getStatistics(),
          'captured_requests': McpBridge().sourceView.length,
          // MCP 服务自身的运行指标（调用量/失败率/并发水位），区别于上面的抓包统计
          'mcp': {
            'metrics': McpMetrics.instance.toJson(),
            'gate': McpToolRuntime.gate.toJson(),
            'audit_buffered': McpAuditLog.instance.length,
            'strict_validation': McpToolRuntime.strictValidation,
          },
        };

      case 'calculator':
        final calcOp = (args['op'] ?? '').toString();
        if (calcOp.isEmpty) {
          return {'error': 'op is required', 'supported': CalcEngine.operations};
        }
        return CalcEngine.run(calcOp, args);

      case 'decode_grpc':
        return _decodeGrpc(args);

      case 'batch': {
        // 合并入口：mode=parallel（或直接给 calls）走并发实现 batch_call，
        // 默认 chain 走串联实现（前一步的结果可被后一步引用）。
        final mode = (mcpAsString(args['mode']) ?? 'chain').toLowerCase();
        if (mode == 'parallel' || args['calls'] != null) {
          return await _dispatchImpl('batch_call', args);
        }
        return await _handleBatch(args);
      }

      case 'keep_alive':
        return await _handleKeepAlive(args);

      case 'get_mcp_audit':
        final auditLimit = _clampLimit(args['limit'], 50);
        final auditTool = mcpAsString(args['tool']);
        final auditOnlyFailed = mcpAsBool(args['only_failed']);
        final records = McpAuditLog.instance.recent(
          limit: auditLimit,
          tool: auditTool,
          onlyFailed: auditOnlyFailed,
        );
        return {
          'buffered': McpAuditLog.instance.length,
          'returned': records.length,
          'records': records.map((r) => r.toJson()).toList(),
        };

      case 'clear_requests':
        // 兼容官方 clear_session 的确认语义：调用方显式传了 confirm 但没给 true
        // 就拒绝执行（官方就是这么要求的）。不传 confirm 的调用照旧 —— 那是
        // fork 自己的用法，UI 上本来就有二次确认。
        if (args.containsKey('confirm') && args['confirm'] != true) {
          return {'error': 'Pass confirm:true to clear the session'};
        }
        // 调用真正的清除方法（对应UI垃圾桶图标）
        final success = McpBridge().clearWithUI();
        if (success) {
          return {
            'status': 'cleared',
            'message': 'All requests cleared (UI and storage)',
          };
        } else {
          // 降级方案：只清空内存容器
          McpBridge().clear();
          return {
            'status': 'cleared',
            'message': 'Requests cleared from memory only',
          };
        }

      case 'replay_request':
        final id = args['request_id'];
        try {
          // history_id：官方 replay_flow 支持从历史会话重放，这里补齐，
          // 否则隐藏官方版就是负提升（历史会话里的请求再也重放不了）。
          final replayHistoryId = mcpAsInt(args['history_id']);
          late HttpRequest req;
          if (replayHistoryId != null) {
            final fromHistory = await _getHistoryStore()
                .historyGetById(replayHistoryId, id?.toString() ?? '');
            if (fromHistory == null) {
              return {
                'error': 'flow not found in history: $id '
                    '(call list_histories for valid ids)',
              };
            }
            req = fromHistory;
          } else {
            req = McpBridge().sourceView.firstWhere((r) => r.requestId == id);
          }

          var startTime = DateTime.now();
          var response = await HttpClients.proxyRequest(
            req,
            timeout: const Duration(seconds: 30),
          );

          return {
            'status': 'success',
            'response': {
              'statusCode': response.status.code,
              'statusText': response.status.reasonPhrase,
              'headers': response.headers.toMap(),
              'body': response.bodyAsString,
              'duration': response.responseTime
                  .difference(startTime)
                  .inMilliseconds,
            },
          };
        } catch (e) {
          return {'error': 'Failed to replay request: $e'};
        }

      case 'update_script':
        final name = args['name'];
        final urlPattern = args['url_pattern'];
        final scriptContent = args['script_content'];

        try {
          var manager = await ScriptManager.instance;

          var existingIndex = manager.list.indexWhere((s) => s.name == name);

          if (existingIndex >= 0) {
            var item = manager.list[existingIndex];
            item.urls = [urlPattern];
            item.urlRegs = null;
            await manager.updateScript(item, scriptContent);
            await manager.flushConfig();
            return {'status': 'success', 'message': 'Updated script: $name'};
          } else {
            var item = ScriptItem(true, name, [urlPattern]);
            await manager.addScript(item, scriptContent);
            await manager.flushConfig();
            return {'status': 'success', 'message': 'Created script: $name'};
          }
        } catch (e) {
          return {'error': 'Failed to update script: $e'};
        }

      case 'get_scripts':
        try {
          var manager = await ScriptManager.instance;
          var scripts = manager.list
              .map(
                (s) => {
                  'name': s.name,
                  'enabled': s.enabled,
                  'urls': s.urls,
                  'scriptPath': s.scriptPath,
                },
              )
              .toList();
          return {'scripts': scripts, 'enabled': manager.enabled};
        } catch (e) {
          return {'error': 'Failed to get scripts: $e'};
        }

      case 'diff_flows':
        {
          final idA = mcpAsString(args['id_a']);
          final idB = mcpAsString(args['id_b']);
          if (idA == null || idA.isEmpty || idB == null || idB.isEmpty) {
            return {'error': 'id_a and id_b are required (ids from list_requests / list_flows)'};
          }
          final side = mcpAsString(args['side']) ?? 'response';
          if (side != 'request' && side != 'response') {
            return {'error': 'side must be "request" or "response"'};
          }
          final historyId = mcpAsInt(args['history_id']);

          Future<HttpRequest?> pick(String id) async {
            if (historyId != null) {
              // 按 id 直查（不能借 historyQuery(limit:5000)：它的 limit 会被夹到 100）
              return _getHistoryStore().historyGetById(historyId, id);
            }
            for (final f in McpBridge().sourceView) {
              if (f.requestId == id) return f;
            }
            return null;
          }

          final left = await pick(idA);
          final right = await pick(idB);
          if (left == null) return {'error': 'flow not found: $idA'};
          if (right == null) return {'error': 'flow not found: $idB'};

          Future<String?> bodyOf(HttpRequest r) async {
            final message = side == 'request' ? r : r.response;
            if (message == null) return null;
            if (FlowView.isBinary(message)) return null;
            // 走 FlowView 的解码缓存：同一条 flow 之前被 get_flow_body 读过就直接复用。
            return FlowView.decodedText(message, maxBytes: 512 * 1024);
          }

          final lt = await bodyOf(left);
          final rt = await bodyOf(right);
          if (lt == null || rt == null) {
            return {
              'error': 'body unavailable on the $side side (not received yet, binary, or larger '
                  'than 512KB)',
            };
          }

          final blocks = buildDiffBlocks(
            diffLines(
              lt,
              rt,
              ignoreCase: mcpAsBool(args['ignore_case']) ?? false,
              ignoreWhitespace: mcpAsBool(args['ignore_whitespace']) ?? false,
            ),
          );
          final stats = diffStats(blocks);
          final leftLines = lt.isEmpty ? const <String>[] : lt.split('\n');
          final rightLines = rt.isEmpty ? const <String>[] : rt.split('\n');

          List<String> sampleOf(List<String> all, List<int> indexes) => [
                for (final i in indexes.take(5))
                  if (i >= 0 && i < all.length) all[i]
              ];

          const showedBlocks = 20;
          final samples = <Map<String, dynamic>>[];
          for (final b in blocks.take(showedBlocks)) {
            samples.add({
              'leftLine': b.leftStart + 1,
              'rightLine': b.rightStart + 1,
              'removed': sampleOf(leftLines, b.leftLines),
              'added': sampleOf(rightLines, b.rightLines),
              if (b.leftLines.length > 5) 'removedLines': b.leftLines.length,
              if (b.rightLines.length > 5) 'addedLines': b.rightLines.length,
            });
          }

          return {
            'identical': stats.identical,
            'side': side,
            'left': {
              'id': left.requestId,
              'url': left.requestUrl,
              'lines': leftLines.length,
              'chars': lt.length,
            },
            'right': {
              'id': right.requestId,
              'url': right.requestUrl,
              'lines': rightLines.length,
              'chars': rt.length,
            },
            'stats': {
              'added': stats.added,
              'deleted': stats.deleted,
              'modified': stats.modified,
            },
            'blockCount': blocks.length,
            'blocks': samples,
            if (blocks.length > showedBlocks) 'blocksTruncated': blocks.length,
          };
        }

      case 'list_histories':
        final histories = await _getHistoryStore().listHistories();
        return {
          'count': histories.length,
          'histories': histories.map((h) => h.toJson()).toList(),
        };

      case 'compare': {
        // 两种「对比两条 flow」收敛成一个：meta 看结构差异，patch 看正文差异。
        final mode = (mcpAsString(args['mode']) ?? 'patch').toLowerCase();
        final idA = mcpAsString(args['id_a']) ?? mcpAsString(args['request_id_1']);
        final idB = mcpAsString(args['id_b']) ?? mcpAsString(args['request_id_2']);
        if (idA == null || idA.isEmpty || idB == null || idB.isEmpty) {
          return {'error': 'id_a and id_b are required'};
        }
        if (mode == 'meta') {
          return await _dispatchImpl(
            'compare_requests',
            {...args, 'request_id_1': idA, 'request_id_2': idB},
          );
        }
        return await _dispatchImpl(
          'diff_flows',
          {...args, 'id_a': idA, 'id_b': idB},
        );
      }
      case 'stats': {
        // 三个统计工具收敛成一个入口：只按 scope 分派，实现在原来的 case 里。
        final scope = (mcpAsString(args['scope']) ?? 'summary').toLowerCase();
        switch (scope) {
          case 'all':
          case 'overview':
            return await _dispatchImpl('get_statistics', args);
          case 'domain':
            return await _dispatchImpl('get_domain_summary', args);
          default:
            return await _dispatchImpl('analyze_traffic', args);
        }
      }
      case 'flows': {
        final historyId = mcpAsInt(args['history_id']);
        final limit = _clampLimit(args['limit'], 20);
        final offsetArg = mcpAsInt(args['offset']);
        // page 是 offset 的另一种写法（schema 里就声明了），两者都给时 offset 优先。
        final pageArg = mcpAsInt(args['page']);
        final start = (offsetArg != null && offsetArg > 0)
            ? offsetArg
            : (pageArg != null && pageArg > 0 ? pageArg * limit : 0);
        final keyword = mcpAsString(args['keyword']);
        final side = (mcpAsString(args['side']) ?? 'both').toLowerCase();
        final compact = args['compact'] == true;
        final redacted = _redactFor(args);
        // schema 里 host / query 是 domain / url_filter 的别名，两者都必须生效。
        final domain =
            mcpAsString(args['domain']) ?? mcpAsString(args['host']);
        final urlFilter =
            mcpAsString(args['url_filter']) ?? mcpAsString(args['query']);
        final method = mcpAsString(args['method']);
        // 来源设备（上游 #1018）："local" 只看本机，其它按设备名子串匹配
        final sourceDevice = mcpAsString(args['source_device'])?.trim();
        // 按进程过滤：包名 / 应用名子串（抓某个 App 的流量，不用再猜 URL）
        final appFilter = mcpAsString(args['app'])?.trim();
        // 只看 / 只看非 虚拟屏流量（后台自动跑的 App 混在正常流量里很难挑）
        final vdFilter = mcpAsBool(args['virtual_display']);
        // 时间窗只解析一次，两条路径（历史会话 / 实时缓冲）共用同一份口径。
        // 旧实现把 `parseTimeArg(since_time) ?? since_ms` 各写了一遍，而且
        // 只在 history 分支读了 since_ms —— 实时缓冲传 since_ms/since_time 的
        // epoch 写法时过滤条件被静默忽略（见 parseTimeArg 的注释）。
        final sinceTime = parseTimeArg(mcpAsString(args['since_time']));
        final sinceMsArg = mcpAsInt(args['since_ms']);
        final since = sinceTime ??
            (sinceMsArg == null
                ? null
                : DateTime.fromMillisecondsSinceEpoch(sinceMsArg));
        final until = parseTimeArg(mcpAsString(args['end_time']));

        bool matchSource(HttpRequest r) {
          if (sourceDevice == null || sourceDevice.isEmpty) return true;
          final key = ShareDevices.keyOf(r);
          if (sourceDevice.toLowerCase() == 'local') return key == ShareDevices.localKey;
          return key != ShareDevices.localKey &&
              key.toLowerCase().contains(sourceDevice.toLowerCase());
        }

        bool matchVd(HttpRequest r) {
          if (vdFilter == null) return true;
          return (r.attributes['virtualDisplay'] == true) == vdFilter;
        }

        Map<String, dynamic> pack(List<HttpRequest> items) {
          final list = items.where(matchSource).where(matchVd).toList();
          return {
            'count': list.length,
            'requests': list
                .map((r) => compact
                    ? _compactRequestJson(r)
                    : McpBridge.requestToJson(r, redact: redacted))
                .toList(),
          };
        }

        // 历史会话：请求/响应都在，WS 帧不在（见 flow(part=messages)）。
        if (historyId != null) {
          final store = _getHistoryStore();
          List<HttpRequest> flows;
          try {
            if (keyword != null && keyword.isNotEmpty) {
              flows = await store.historySearch(historyId, keyword,
                  side: side, limit: limit, offset: start);
            } else {
              flows = await store.historyQuery(historyId,
                  limit: limit,
                  offset: start,
                  host: domain,
                  method: method,
                  app: appFilter,
                  statusFrom: mcpAsInt(args['status_from']),
                  statusTo: mcpAsInt(args['status_to']),
                  sinceMs: since?.millisecondsSinceEpoch);
            }
          } on ArgumentError catch (_) {
            return {
              'error': 'history not found: $historyId '
                  '(call list_histories for valid ids)',
            };
          }
          return {'history_id': historyId, ...pack(flows)};
        }

        final searchRequest = keyword != null &&
            keyword.isNotEmpty &&
            (side == 'both' || side == 'request');
        final searchResponse = keyword != null &&
            keyword.isNotEmpty &&
            (side == 'both' || side == 'response');
        var requests = McpBridge().getRecentRequests(
          limit: start + limit,
          urlFilter: urlFilter,
          method: method,
          statusCode: mcpAsString(args['status_code']),
          domain: domain,
          headerSearch: mcpAsString(args['header_search']),
          app: appFilter,
          requestBodySearch: searchRequest
              ? keyword
              : mcpAsString(args['request_body_search']),
          responseBodySearch: searchResponse
              ? keyword
              : mcpAsString(args['response_body_search']),
          minDuration: mcpAsInt(args['min_duration']),
          maxDuration: mcpAsInt(args['max_duration']),
        );

        // 增量轮询：只返回比 since_id 更新的流，避免每次重复解析同样 20 条。
        final sinceId = mcpAsString(args['since_id']);
        if (sinceId != null && sinceId.isNotEmpty) {
          final anchorReq = McpBridge().getRequestById(sinceId);
          if (anchorReq != null) {
            final t = anchorReq.requestTime;
            requests = requests
                .where((r) => r.requestId != sinceId && r.requestTime.isAfter(t))
                .toList();
          }
        }

        // 状态范围与时间窗：getRecentRequests 只支持精确 statusCode，这里补范围。
        final statusFrom = mcpAsInt(args['status_from']);
        final statusTo = mcpAsInt(args['status_to']);
        if (statusFrom != null ||
            statusTo != null ||
            since != null ||
            until != null) {
          requests = requests.where((r) {
            final code = r.response?.status.code;
            if (statusFrom != null && (code == null || code < statusFrom)) {
              return false;
            }
            if (statusTo != null && (code == null || code > statusTo)) return false;
            if (since != null && r.requestTime.isBefore(since)) return false;
            if (until != null && r.requestTime.isAfter(until)) return false;
            return true;
          }).toList();
        }

        final items = start < requests.length
            ? requests.skip(start).take(limit).toList()
            : <HttpRequest>[];
        return pack(items);
      }
      case 'flow': {
        final idArg =
            mcpAsString(args['id']) ?? mcpAsString(args['request_id']);
        if (idArg == null || idArg.isEmpty) return {'error': 'id is required'};
        final part = (mcpAsString(args['part']) ?? 'all').toLowerCase();
        final redacted = _redactFor(args);
        final historyId = mcpAsInt(args['history_id']);
        final offset = mcpAsInt(args['offset']) ?? 0;
        final limitArg = mcpAsInt(args['limit']);
        final side = (mcpAsString(args['side']) ?? 'both').toLowerCase();

        HttpRequest? req;
        if (historyId != null) {
          try {
            req = await _getHistoryStore().historyGetById(historyId, idArg);
          } on ArgumentError catch (_) {
            return {'error': 'history not found: $historyId'};
          }
        } else {
          req = McpBridge().getRequestById(idArg);
        }
        if (req == null) return {'error': 'flow not found: $idArg'};

        if (part == 'curl') {
          return {'id': req.requestId, 'curl': _generateCurl(req)};
        }
        if (part == 'messages') {
          // 实时流优先取 FlowStore 收集的帧（有界）；历史会话的帧存在 HAR 的
          // _webSocketMessages 里（Har.toRequest 已还原到 request/response.messages），
          // 实时帧为空时也回退到请求对象自身的 allMessages。
          final liveFrames = historyId != null ? null : _getHistoryStore().frames(req.requestId);
          final frames = (liveFrames != null && liveFrames.isNotEmpty) ? liveFrames : req.allMessages;
          if (frames.isEmpty) {
            return {
              'available': false,
              'reason': 'no websocket frames for this flow',
            };
          }
          return FlowView.messages(
            frames,
            offset: offset,
            limit: limitArg ?? 200,
            includeBinary: args['include_binary'] == true,
          );
        }
        if (part == 'meta') {
          return McpBridge.requestToJson(req, redact: redacted);
        }
        // body 或显式分页：只回正文片段（大 body 靠这里翻页）。
        if (part == 'body' || offset > 0 || limitArg != null) {
          final window = (limitArg ?? FlowView.defaultPreviewBytes)
              .clamp(1, FlowView.maxBodySliceBytes)
              .toInt();
          return {
            'id': req.requestId,
            'url': req.requestUrl,
            'method': req.methodLabel,
            'statusCode': req.response?.status.code,
            'requestBody': (side == 'both' || side == 'request')
                ? await FlowView.bodySlice(req, offset: offset, limit: window)
                : null,
            'responseBody': (side == 'both' || side == 'response') &&
                    req.response != null
                ? await FlowView.bodySlice(req.response!,
                    offset: offset, limit: window)
                : null,
          };
        }
        return await McpBridge.requestToJsonWithBody(req, redact: redacted);
      }
      case 'get_json_path': {
        final path = mcpAsString(args['path']);
        if (path == null || path.trim().isEmpty) {
          return {'error': 'path is required'};
        }
        final inline = mcpAsString(args['text']);
        if (inline != null && inline.isNotEmpty) {
          return _jsonPathPayload(path, inline, source: 'text');
        }
        final id = mcpAsString(args['flow_id']);
        if (id == null || id.isEmpty) {
          return {'error': 'provide text or flow_id'};
        }
        final req = McpBridge().getRequestById(id);
        if (req == null) return {'error': 'flow not found: $id'};
        final side = (mcpAsString(args['side']) ?? 'response').toLowerCase();
        final target = side == 'request' ? req : req.response;
        if (target == null) return {'error': 'no $side on this flow'};
        return _jsonPathPayload(path, target.bodyAsString,
            source: 'flow:$id/$side');
      }
      case 'text_stats': {
        final text = mcpAsString(args['text']) ?? '';
        final top = mcpAsInt(args['top_words']) ?? 0;
        return _textStatsPayload(text, topWords: top < 0 ? 0 : top);
      }
      case 'diff_three_way': {
        final b = mcpAsString(args['base']) ?? '';
        final m = mcpAsString(args['mine']) ?? '';
        final t = mcpAsString(args['theirs']) ?? '';
        final pv = mcpAsInt(args['preview_lines']) ?? 6;
        return _threeWayPayload(
          b,
          m,
          t,
          markers: mcpAsBool(args['markers']) ?? false,
          includeResult: mcpAsBool(args['include_result']) ?? true,
          previewLines: pv < 0 ? 0 : pv,
        );
      }
      case 'diff_texts': {
        final rawMax = mcpAsInt(args['max_lines']) ?? 400;
        final maxLines = rawMax < 1 ? 1 : rawMax;
        final l0 = mcpAsString(args['left']) ?? '';
        final r0 = mcpAsString(args['right']) ?? '';
        return _textDiffPayload(
          l0,
          r0,
          maxLines: maxLines,
          ignoreCase: mcpAsBool(args['ignore_case']) ?? false,
          ignoreWhitespace: mcpAsBool(args['ignore_whitespace']) ?? false,
          ignoreTrailingWhitespace: mcpAsBool(args['ignore_trailing_whitespace']) ?? false,
          ignoreBlankLines: mcpAsBool(args['ignore_blank_lines']) ?? false,
          ignoreComments: mcpAsBool(args['ignore_comments']) ?? false,
          ignoreNumbers: mcpAsBool(args['ignore_numbers']) ?? false,
          ignoreLinePattern: _safeLinePattern(args['ignore_line_pattern']),
          contextOverride: mcpAsInt(args['context_lines']),
        );
      }
      case 'apply_patch_to_text': {
        final text = mcpAsString(args['text']) ?? '';
        final patch = mcpAsString(args['patch']) ?? '';
        if (patch.isEmpty) return {'error': 'patch is required'};
        final sw = Stopwatch()..start();
        final r = applyUnifiedPatch(text, patch);
        sw.stop();
        return {
          'ok': r.ok,
          'applied': r.applied,
          'failed': r.failed,
          if (r.error != null) 'error': r.error,
          'chars_before': text.length,
          'chars_after': r.text.length,
          'elapsed_ms': sw.elapsedMilliseconds,
          'result': r.text,
        };
      }
      case 'patch_flow_body': {
        final id = mcpAsString(args['id']);
        if (id == null || id.isEmpty) return {'error': 'id is required'};
        final patch = mcpAsString(args['patch']) ?? '';
        if (patch.isEmpty) return {'error': 'patch is required'};
        final req = McpBridge().getRequestById(id);
        if (req == null) return {'error': 'flow not found: $id'};
        final side = (mcpAsString(args['side']) ?? 'response').toLowerCase();
        final apply = mcpAsBool(args['apply']) ?? false;
        final target = side == 'request' ? req : req.response;
        if (target == null) return {'error': 'no $side on this flow'};
        final sw = Stopwatch()..start();
        final before = target.bodyAsString;
        final r = applyUnifiedPatch(before, patch);
        sw.stop();
        final rawPreview = mcpAsInt(args['preview_chars']) ?? 20000;
        final previewLimit = rawPreview < 0 ? 0 : rawPreview;
        final preview = r.text.length > previewLimit
            ? r.text.substring(0, previewLimit)
            : r.text;
        final out = <String, dynamic>{
          'ok': r.ok,
          'applied': r.applied,
          'failed': r.failed,
          if (r.error != null) 'error': r.error,
          'chars_before': before.length,
          'chars_after': r.text.length,
          'elapsed_ms': sw.elapsedMilliseconds,
          'preview': preview,
          if (r.text.length > previewLimit) 'preview_truncated': true,
        };
        if (!apply) return {...out, 'applied_to_flow': false};
        if (!r.ok) {
          return {
            ...out,
            'applied_to_flow': false,
            'hint': 'Some hunks failed to apply; fix the patch and retry with apply=true',
          };
        }
        final bytes = utf8.encode(r.text);
        target.body = bytes;
        // body 现在是明文了：保留旧的 Content-Encoding 会让读取端再解压一次，
        // 得到一堆乱码。
        target.bodyDecoded = true;
        try {
          final h = target.headers;
          h.remove(HttpHeaders.CONTENT_ENCODING);
          if (h.get(HttpHeaders.CONTENT_LENGTH) != null) {
            h.set(HttpHeaders.CONTENT_LENGTH, '${bytes.length}');
          }
        } catch (_) {}
        return {...out, 'applied_to_flow': true};
      }
      case 'diff_flow_to_text': {
        final id = mcpAsString(args['id']);
        if (id == null || id.isEmpty) return {'error': 'id is required'};
        final req = McpBridge().getRequestById(id);
        if (req == null) return {'error': 'flow not found: $id'};
        final side = (mcpAsString(args['side']) ?? 'response').toLowerCase();
        final source = side == 'request'
            ? req.bodyAsString
            : (req.response?.bodyAsString ?? '');
        final rawMax = mcpAsInt(args['max_lines']) ?? 400;
        final maxLines = rawMax < 1 ? 1 : rawMax;
        final payload = _textDiffPayload(
          source,
          mcpAsString(args['text']) ?? '',
          maxLines: maxLines,
          ignoreCase: mcpAsBool(args['ignore_case']) ?? false,
          ignoreWhitespace: mcpAsBool(args['ignore_whitespace']) ?? false,
          ignoreTrailingWhitespace: mcpAsBool(args['ignore_trailing_whitespace']) ?? false,
          ignoreBlankLines: mcpAsBool(args['ignore_blank_lines']) ?? false,
          ignoreComments: mcpAsBool(args['ignore_comments']) ?? false,
          ignoreNumbers: mcpAsBool(args['ignore_numbers']) ?? false,
          ignoreLinePattern: _safeLinePattern(args['ignore_line_pattern']),
          contextOverride: mcpAsInt(args['context_lines']),
        );
        return {
          'id': id,
          'side': side,
          'source_chars': source.length,
          ...payload,
        };
      }
      case 'get_reachability_probes': {
        final rawLimit = mcpAsInt(args['limit']) ?? 30;
        final limit = rawLimit < 1 ? 1 : (rawLimit > 100 ? 100 : rawLimit);
        final onlyUnreachable = mcpAsBool(args['only_unreachable']) ?? false;
        var items = ReachabilityProbeLog.items;
        if (onlyUnreachable) {
          items = items.where((r) => !r.ok).toList();
        }
        final out = items.take(limit).map((r) => {
              'ip': r.ip,
              'reachable': r.ok,
              'latency_ms': r.latencyMs,
              'at': r.at.toIso8601String(),
            }).toList();
        return {
          'total': ReachabilityProbeLog.total,
          'reachable': ReachabilityProbeLog.reachable,
          'unreachable': ReachabilityProbeLog.unreachable,
          'avg_latency_ms': ReachabilityProbeLog.avgLatencyMs,
          'returned': out.length,
          'probes': out,
        };
      }
      case 'analyze_traffic': {
        final limit = _clampLimit(args['limit'], 500);
        final rawTop = mcpAsInt(args['top_n']) ?? 8;
        final topN = rawTop < 1 ? 1 : (rawTop > 30 ? 30 : rawTop);
        final domain = mcpAsString(args['domain']);
        final reqs = McpBridge().getRecentRequests(limit: limit, domain: domain);
        if (reqs.isEmpty) return {'analyzed': 0, 'total': 0};

        // 一次聚合就把「哪里慢、哪里大、谁在刷」算好：
        // 让人（或模型）不必先拉几百条流再自己数 —— 那是十倍的 token 和十倍的时间。
        final s = TrafficStats.compute(reqs, topN: topN);
        Map<String, dynamic> ce(CountEntry e) => {'label': e.label, 'count': e.count};
        Map<String, dynamic> re(RequestEntry e) => {
              'method': e.method,
              'url': e.url,
              'status': e.status,
              'duration_ms': e.durationMs,
              'bytes': e.bytes,
            };
        return {
          'analyzed': reqs.length,
          'total': s.total,
          'success': s.success,
          'fail': s.fail,
          'pending': s.pending,
          'avg_ms': s.avgDurationMs,
          'request_bytes': s.totalRequestBytes,
          'response_bytes': s.totalResponseBytes,
          'top_hosts': s.topHosts.map(ce).toList(),
          'status_codes': s.statusCodes.map(ce).toList(),
          'content_types': s.topContentTypes.map(ce).toList(),
          'slowest': s.slowest.map(re).toList(),
          'largest': s.largest.map(re).toList(),
        };
      }

      case 'get_statistics':
        return McpBridge().getStatistics();

      case 'compare_requests':
        final id1 = args['request_id_1'];
        final id2 = args['request_id_2'];

        final req1 = McpBridge().getRequestById(id1);
        final req2 = McpBridge().getRequestById(id2);

        if (req1 == null) return {'error': 'Request 1 not found'};
        if (req2 == null) return {'error': 'Request 2 not found'};

        // Header 差异对比
        var reqHeaders1 = req1.headers.toMap();
        var reqHeaders2 = req2.headers.toMap();
        var respHeaders1 = req1.response?.headers.toMap() ?? {};
        var respHeaders2 = req2.response?.headers.toMap() ?? {};

        var headerDiff = _compareHeaders(reqHeaders1, reqHeaders2);
        var respHeaderDiff = _compareHeaders(respHeaders1, respHeaders2);

        // Body 差异对比（如果是 JSON）
        var bodyDiff = _compareBody(req1.bodyAsString, req2.bodyAsString);
        var respBodyDiff = _compareBody(
          req1.response?.bodyAsString ?? '',
          req2.response?.bodyAsString ?? '',
        );

        // body 走解码后的文本（gzip/br 压缩体不再吐乱码或大段 base64）
        final json1 = await McpBridge.requestToJsonWithBody(req1, redact: _redactEnabled);
        final json2 = await McpBridge.requestToJsonWithBody(req2, redact: _redactEnabled);

        return {
          'request_1': json1,
          'request_2': json2,
          'comparison': {
            'same_url': req1.requestUrl == req2.requestUrl,
            'same_method': req1.method == req2.method,
            'same_status':
                req1.response?.status.code == req2.response?.status.code,
            'duration_diff':
                (req1.response?.responseTime
                        .difference(req1.requestTime)
                        .inMilliseconds ??
                    0) -
                (req2.response?.responseTime
                        .difference(req2.requestTime)
                        .inMilliseconds ??
                    0),
            'request_header_diff': headerDiff,
            'response_header_diff': respHeaderDiff,
            'request_body_diff': bodyDiff,
            'response_body_diff': respBodyDiff,
          },
        };

      case 'find_similar_requests':
        final refId = mcpRequireString(args['request_id'], 'request_id');
        final limit = _clampLimit(args['limit'], 10);

        final refReq = McpBridge().getRequestById(refId);
        if (refReq == null) return {'error': 'Reference request not found'};

        try {
          var refUri = Uri.parse(refReq.requestUrl);
          var refPath = refUri.path;

          // 查找相似的请求（相同路径模式和方法）
          var similar = McpBridge().sourceView
              .where((req) {
                if (req.requestId == refId) return false; // 排除自己
                if (req.method != refReq.method) return false; // 方法必须相同

                try {
                  var uri = Uri.parse(req.requestUrl);
                  // 相同域名和路径
                  return uri.host == refUri.host && uri.path == refPath;
                } catch (e) {
                  return false;
                }
              })
              .take(limit)
              .toList();

          return {
            'reference': McpBridge.requestToJson(refReq, redact: _redactEnabled),
            'similar_requests': similar
                .map((r) => McpBridge.requestToJson(r, redact: _redactEnabled))
                .toList(),
            'count': similar.length,
          };
        } catch (e) {
          return {'error': 'Failed to find similar requests: $e'};
        }

      case 'extract_api_endpoints':
        final domainFilter = args['domain_filter'];

        try {
          var requests = McpBridge().sourceView;
          var endpoints = <String, ApiEndpoint>{};

          for (var req in requests) {
            try {
              var uri = Uri.parse(req.requestUrl);

              // 域名过滤
              if (domainFilter != null && !uri.host.contains(domainFilter)) {
                continue;
              }

              var key = '${req.methodLabel} ${uri.host}${uri.path}';

              if (!endpoints.containsKey(key)) {
                endpoints[key] = ApiEndpoint(
                  req.methodLabel,
                  uri.host,
                  uri.path,
                );
              }

              endpoints[key]!.addRequest(req);
            } catch (e) {
              // 忽略解析失败的 URL
            }
          }

          // 转换为列表并按请求数量排序
          var result = endpoints.values.toList();
          result.sort((a, b) => b.count.compareTo(a.count));

          return {
            'endpoints': result.map((e) => e.toJson()).toList(),
            'total_unique': result.length,
          };
        } catch (e) {
          return {'error': 'Failed to extract endpoints: $e'};
        }

      // ==================== 安全分析工具（2.x 增强） ====================
      case 'find_sensitive_data':
        // 在请求/响应中搜索敏感数据（密钥、密码、手机号、身份证等）
        try {
          final requestId = mcpAsString(args['request_id']);
          final searchBody = mcpAsBool(args['search_body']) ?? true;
          final requests = requestId != null
              ? McpBridge().sourceView
                    .where((r) => r.requestId == requestId)
                    .toList()
              : McpBridge().sourceView.take(100).toList();

          // 敏感模式列表（非 raw 字符串，正则中 \\ 表示 \）
          final patterns = <Map<String, String>>[
            {
              'name': 'password',
              'regex':
                  "(?i)(password|passwd|pwd)\\s*[=:]\\s*[\"']?([^\"'&\\s,;]{4,})",
            },
            {
              'name': 'api_key',
              'regex':
                  "(?i)(api[_-]?key|apikey)\\s*[=:]\\s*[\"']?([^\"'&\\s,;]{8,})",
            },
            {
              'name': 'secret',
              'regex':
                  "(?i)(secret|client[_-]?secret)\\s*[=:]\\s*[\"']?([^\"'&\\s,;]{8,})",
            },
            {
              'name': 'token',
              'regex':
                  "(?i)(access[_-]?token|auth[_-]?token|bearer)\\s*[=:]\\s*[\"']?([^\"'&\\s,;]{8,})",
            },
            {
              'name': 'private_key',
              'regex': '-----BEGIN [A-Z ]*PRIVATE KEY-----',
            },
            {'name': 'phone', 'regex': r'(?<!\d)1[3-9]\d{9}(?!\d)'},
            {
              'name': 'id_card',
              'regex':
                  r'(?<!\d)[1-9]\d{5}(?:18|19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[\dXx](?!\d)',
            },
            {
              'name': 'email',
              'regex': r'[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}',
            },
          ];

          final findings = <Map<String, dynamic>>[];
          for (var req in requests) {
            // 请求头
            req.headers.forEach((key, values) {
              for (var v in values) {
                for (var p in patterns) {
                  try {
                    var re = RegExp(p['regex']!);
                    if (re.hasMatch('$key: $v')) {
                      findings.add({
                        'type': p['name'],
                        'location': 'request_header',
                        'request_id': req.requestId,
                        'url': req.requestUrl,
                        'detail':
                            '$key: ${v.length > 60 ? v.substring(0, 60) : v}',
                      });
                    }
                  } catch (e, st) {
                    // 正则表达式无效时静默忽略
                    debugPrint('[MCP Security] Header regex error: $e\n$st');
                  }
                }
              }
            });

            // 请求体
            if (searchBody) {
              var body = req.bodyAsString;
              if (body.isNotEmpty) {
                for (var p in patterns) {
                  try {
                    var re = RegExp(p['regex']!);
                    var match = re.firstMatch(body);
                    if (match != null) {
                      findings.add({
                        'type': p['name'],
                        'location': 'request_body',
                        'request_id': req.requestId,
                        'url': req.requestUrl,
                        'detail': match.group(0)!.length > 80
                            ? match.group(0)!.substring(0, 80)
                            : match.group(0),
                      });
                    }
                  } catch (e, st) {
                    // 正则表达式无效时静默忽略
                    debugPrint('[MCP Security] Body regex error: $e\n$st');
                  }
                }
              }
            }
          }

          return {
            'count': findings.length,
            'requests_scanned': requestId != null ? 1 : requests.length,
            'findings': findings,
          };
        } catch (e) {
          return {'error': 'Failed to find sensitive data: $e'};
        }

      case 'get_cookie_info':
        // 分析某个域的 Cookie（名称、值、过期时间、HttpOnly 等）
        try {
          final domain = mcpAsString(args['domain']);
          final requestId = mcpAsString(args['request_id']);

          var requests = McpBridge().sourceView;
          if (requestId != null) {
            requests = requests.where((r) => r.requestId == requestId).toList();
          } else if (domain != null) {
            requests = requests.where((r) {
              try {
                return Uri.parse(r.requestUrl).host.contains(domain);
              } catch (_) {
                return false;
              }
            }).toList();
          }

          final cookieMap = <String, Map<String, dynamic>>{};
          for (var req in requests.take(500)) {
            var cookieHeader = req.headers.get('cookie');
            if (cookieHeader != null && cookieHeader.isNotEmpty) {
              for (var c in _parseCookies(cookieHeader)) {
                var name = c['name'] ?? '';
                var value = c['value'] ?? '';
                if (!cookieMap.containsKey(name)) {
                  cookieMap[name] = {
                    'name': name,
                    'value_preview': value.length > 30
                        ? '${value.substring(0, 30)}...'
                        : value,
                    'domains': <String>[],
                    'request_count': 0,
                    'http_only': false,
                    'secure': false,
                  };
                }
                try {
                  var host = Uri.parse(req.requestUrl).host;
                  if (!(cookieMap[name]!['domains'] as List).contains(host)) {
                    (cookieMap[name]!['domains'] as List).add(host);
                  }
                } catch (e, st) {
                  // URL 解析失败时静默忽略（可能是无效 URL）
                  debugPrint('[MCP Security] Cookie URL parse error: $e\n$st');
                }
                cookieMap[name]!['request_count'] =
                    (cookieMap[name]!['request_count'] as int) + 1;
              }
            }

            // Set-Cookie 响应头
            var setCookieHeaders = <String>[];
            req.response?.headers.forEach((key, values) {
              if (key.toLowerCase() == 'set-cookie') {
                setCookieHeaders.addAll(values);
              }
            });
            for (var sc in setCookieHeaders) {
              var parts = sc.split(';');
              var kv = parts.first.split('=');
              if (kv.length == 2) {
                var name = kv[0].trim();
                var value = kv[1].trim();
                if (!cookieMap.containsKey(name)) {
                  cookieMap[name] = {
                    'name': name,
                    'value_preview': value.length > 30
                        ? '${value.substring(0, 30)}...'
                        : value,
                    'domains': <String>[],
                    'request_count': 0,
                    'http_only': false,
                    'secure': false,
                  };
                }
                cookieMap[name]!['http_only'] = parts.any(
                  (p) => p.trim().toLowerCase() == 'httponly',
                );
                cookieMap[name]!['secure'] = parts.any(
                  (p) => p.trim().toLowerCase() == 'secure',
                );
                var expires = parts.firstWhere(
                  (p) => p.trim().toLowerCase().startsWith('expires='),
                  orElse: () => '',
                );
                if (expires.isNotEmpty) {
                  cookieMap[name]!['expires'] = expires.trim().substring(
                    'expires='.length,
                  );
                }
              }
            }
          }

          return {
            'domain':
                domain ?? (requestId != null ? 'request_$requestId' : 'all'),
            'total_cookies': cookieMap.length,
            'cookies': cookieMap.values.toList(),
          };
        } catch (e) {
          return {'error': 'Failed to get cookie info: $e'};
        }

      case 'get_domain_summary':
        // 汇总某个域名的请求统计（方法分布、状态码、平均耗时、数据量）
        try {
          final domain = mcpAsString(args['domain']);
          if (domain == null || domain.isEmpty) {
            return {'error': 'domain parameter is required'};
          }

          final requests = McpBridge().sourceView.where((r) {
            try {
              return Uri.parse(r.requestUrl).host.contains(domain);
            } catch (_) {
              return false;
            }
          }).toList();

          final methods = <String, int>{};
          final statusCodes = <int, int>{};
          var totalDuration = 0;
          var totalSize = 0;
          var errorCount = 0;

          for (var req in requests) {
            methods[req.methodLabel] = (methods[req.methodLabel] ?? 0) + 1;
            totalSize += req.packageSize ?? 0;
            var res = req.response;
            if (res != null) {
              var code = res.status.code;
              statusCodes[code] = (statusCodes[code] ?? 0) + 1;
              totalDuration += res.responseTime
                  .difference(req.requestTime)
                  .inMilliseconds;
              if (code >= 400) errorCount++;
            }
          }

          return {
            'domain': domain,
            'total_requests': requests.length,
            'methods': methods,
            'status_codes': statusCodes,
            'avg_duration_ms': requests.isEmpty
                ? 0
                : (totalDuration / requests.length).round(),
            'error_count': errorCount,
            'total_size_bytes': totalSize,
          };
        } catch (e) {
          return {'error': 'Failed to get domain summary: $e'};
        }

      // 虚拟屏：把目标应用投到一块用户看不见的屏上后台跑，前台照常使用。
      // 坐标都是虚拟屏像素（先 status 拿尺寸）。
      case 'virtual_display': {
        if (!McpScreen.isSupported) {
          return {'error': 'Virtual display is only available on Android'};
        }
        final action = (mcpAsString(args['action']) ?? 'status').toLowerCase();
        // 总开关关着：status 如实返回 enabled:false，其它动作一律拒绝（stop 仍允许，把残留停掉）
        if (!VirtualDisplay.isEnabled) {
          if (action == 'stop') await VirtualDisplay.stop();
          return {
            'enabled': false,
            'running': false,
            'disabled': true,
            if (action != 'status' && action != 'stop')
              'error': 'virtual display is disabled in settings (设置 › 虚拟屏)',
          };
        }
        Map<String, dynamic> stateJson(VirtualDisplayState state) => {
              'running': true,
              'displayId': state.displayId,
              'width': state.width,
              'height': state.height,
              'dpi': state.dpi,
              'pid': state.pid,
              'locked': state.locked,
              'port': state.port,
            };

        // 命令结果统一出口：失败时把 VirtualDisplay.lastCommandError 带出去
        // （宿主明确回执 `INJECT_SKIP invalid displayId=-1` / shell 写失败
        // 这类根因都在那里；只回 success:false 时调用方只能瞎猜「是没投屏？
        // 无障碍没开？还是坐标越界？」）。
        //
        // 声明放在本 case 块的最前面：后面 resume/resize/launch 与触摸类动作
        // 都要用，Dart 的局部函数虽然能在块内前向引用，但把定义放在使用点
        // 之前最不容易被后续编辑改坏。
        Map<String, dynamic> cmdResult(bool ok) {
          if (ok) return {'success': true};
          final err = VirtualDisplay.lastCommandError;
          return {
            'success': false,
            if (err != null && err.isNotEmpty) 'error': err,
          };
        }

        /// 轮询 [VirtualDisplay.status] 直到 [done] 成立或超时，返回最后一次快照。
        ///
        /// 为什么不是事件驱动：虚拟屏的状态（解锁完成 / 重建屏完成）是原生宿主
        /// 通过 MethodChannel 回写的，**没有任何可订阅的事件源** —— 这里只能拉取。
        /// 但「拉取到条件成立就立刻返回」远好于无条件 `Future.delayed(300~600ms)`：
        /// 宿主实际上几十毫秒就写完 state，固定 sleep 等于白等 5~10 倍时间。
        ///
        /// 间隔 50ms、上限取旧实现的那个固定值 ⇒ 最坏耗时与原实现一致，典型耗时
        /// 降到原来的 1/6 左右；而且不是忙等（每次只是判断一个已取回的对象）。
        Future<VirtualDisplayState?> waitForStatus(
          bool Function(VirtualDisplayState? s) done, {
          required int maxWaitMs,
        }) async {
          final sw = Stopwatch()..start();
          var state = await VirtualDisplay.status();
          while (!done(state) && sw.elapsedMilliseconds < maxWaitMs) {
            await Future<void>.delayed(const Duration(milliseconds: 50));
            state = await VirtualDisplay.status();
          }
          return state;
        }

        /// 虚拟屏状态指纹：屏重建后 displayId / 尺寸 / dpi 会变，用它判断「变了吗」。
        String stateSignature(VirtualDisplayState? s) => s == null
            ? '-'
            : '${s.displayId}/${s.width}x${s.height}@${s.dpi}';

        if (action == 'status') {
          final state = await VirtualDisplay.status();
          return state == null ? {'enabled': true, 'running': false} : stateJson(state);
        }
        // 主屏锁屏时虚拟屏会黑屏/收不到触摸：先解锁（无密码锁屏直接生效，有密码需用户手动）
        if (action == 'unlock') {
          final ok = await VirtualDisplay.unlock();
          // 等宿主把 locked 写成 false（旧实现是无条件睡满 300ms 再读一次）
          final state = await waitForStatus(
            (s) => s == null || !s.locked,
            maxWaitMs: 300,
          );
          return {
            'success': ok,
            if (state != null) ...stateJson(state) else 'running': false,
          };
        }
        // 跨应用悬浮窗（原生 TYPE_APPLICATION_OVERLAY 小窗）：离开 App 也能看/操作虚拟屏
        if (action == 'overlay') {
          final on = mcpAsBool(args['on']) ?? true;
          if (!on) {
            final ok = await VirtualDisplay.stopSystemOverlay();
            return {'success': ok, 'running': false};
          }
          final r = await VirtualDisplay.startSystemOverlay(
            fps: (mcpAsInt(args['fps']) ?? 60).clamp(1, 240).toInt(),
          );
          final running = await VirtualDisplay.isSystemOverlayRunning();
          return {...r, 'running': running};
        }
        if (action == 'overlay_status') {
          return {'running': await VirtualDisplay.isSystemOverlayRunning()};
        }
        // 虚拟屏上的 App 抓到了哪些请求（只认 virtualDisplay 标记，主屏上的同名 App 不算）
        if (action == 'app_traffic') {
          final limit = (mcpAsInt(args['limit']) ?? 20).clamp(1, 200).toInt();
          final list = VdScriptRunner.captureSince(0, limit: limit);
          // 状态码分布 + 最慢一条：模型不用把整个列表读完就能判断「是不是在报错/卡在哪」
          final byStatus = <String, int>{};
          var slowestMs = 0;
          String? slowestUrl;
          for (final item in list) {
            final status = item['status'];
            final String key;
            if (status is! int) {
              key = 'pending';
            } else if (status >= 200 && status < 300) {
              key = '2xx';
            } else if (status < 400) {
              key = '3xx';
            } else if (status < 500) {
              key = '4xx';
            } else {
              key = '5xx';
            }
            byStatus[key] = (byStatus[key] ?? 0) + 1;
            final cost = item['costMs'];
            if (cost is int && cost > slowestMs) {
              slowestMs = cost;
              slowestUrl = '${item['method'] ?? ''} ${item['url'] ?? ''}'.trim();
            }
          }
          return {
            'package': VirtualDisplay.launchedPackage,
            'count': VirtualDisplay.requestCount,
            'returned': list.length,
            'byStatus': byStatus,
            if (slowestUrl != null) 'slowestMs': slowestMs,
            if (slowestUrl != null) 'slowest': slowestUrl,
            'requests': list,
          };
        }
        // 列出可投屏的应用：模型不知道用户装了什么，先给清单比自己猜包名靠谱
        if (action == 'apps') {
          final filter = (mcpAsString(args['filter']) ?? '').toLowerCase();
          // 枚举一次全部应用要 100~200ms，30 秒内复用（装/卸应用后最多 30s 才刷新）
          // 注意：显式声明成非空 List 而不是 `var x = 可空字段` —— 含 await 的块里
          // Dart 不会把可空局部变量提升为非空，用可空声明后面会编译不过。
          final cached = _appListCache;
          final cachedAt = _appListCacheAt;
          final List<AppInfo> installed;
          if (cached != null && cachedAt != null && DateTime.now().difference(cachedAt).inSeconds < 30) {
            installed = cached;
          } else {
            installed = await InstalledApps.getInstalledApps(false);
            _appListCache = installed;
            _appListCacheAt = DateTime.now();
          }
          final apps = <Map<String, dynamic>>[];
          for (final app in installed) {
            final pkg = app.packageName;
            if (pkg == null || pkg.isEmpty) continue;
            if (filter.isNotEmpty &&
                !(app.name ?? '').toLowerCase().contains(filter) &&
                !pkg.toLowerCase().contains(filter)) {
              continue;
            }
            apps.add({'name': app.name ?? pkg, 'package': pkg});
          }
          apps.sort((a, b) => (a['name'] ?? '').toString().compareTo((b['name'] ?? '').toString()));
          return {'count': apps.length, 'total': installed.length, 'apps': apps};
        }
        if (action == 'start') {
          final state = await VirtualDisplay.start(
            width: mcpAsInt(args['width']) ?? 720,
            height: mcpAsInt(args['height']) ?? 1280,
            dpi: mcpAsInt(args['dpi']) ?? 320,
          );
          if (state == null) {
            final log = await VirtualDisplay.logTail(lines: 20);
            return {
              'running': false,
              'error': 'start failed (needs Shizuku or root)',
              if (log.trim().isNotEmpty) 'log': log,
            };
          }
          return stateJson(state);
        }
        if (action == 'stop') {
          await VirtualDisplay.stop();
          return {'running': false};
        }
        if (action == 'launch' || action == 'takeover') {
          final pkg = mcpAsString(args['package']);
          if (pkg == null || pkg.isEmpty) return {'error': 'package is required'};
          if (action == 'launch') {
            // 一条命令直接可用：虚拟屏没开就先拉起（尺寸没传就用默认/自定义参数）
            var st = await VirtualDisplay.status();
            if (st == null) {
              st = await VirtualDisplay.start(
                width: mcpAsInt(args['width']) ?? 720,
                height: mcpAsInt(args['height']) ?? 1280,
                dpi: mcpAsInt(args['dpi']) ?? 320,
              );
              if (st == null) {
                return {
                  'success': false,
                  'package': pkg,
                  'error': 'virtual display is not running and auto-start failed (needs Shizuku or root)',
                };
              }
            }
          }
          final ok = action == 'launch' ? await VirtualDisplay.launch(pkg) : await VirtualDisplay.takeover(pkg);
          return {
            ...cmdResult(ok),
            'package': pkg,
            // 明确告诉调用方「虚拟屏上现在跑的是哪个包」，脚本里省一次 status
            if (ok) 'launched': pkg,
          };
        }
        if (action == 'resize') {
          final width = mcpAsInt(args['width']);
          final height = mcpAsInt(args['height']);
          final dpi = mcpAsInt(args['dpi']);
          if (width == null || height == null || dpi == null) {
            return {'error': 'width, height and dpi are required for resize'};
          }
          // 重建屏后 displayId 会变，宿主回写 state 是异步的：先记指纹，
          // 改完等「指纹变」就立刻返回（旧实现无条件睡满 600ms）。
          final before = stateSignature(await VirtualDisplay.status());
          final ok = await VirtualDisplay.resize(width, height, dpi);
          final state = await waitForStatus(
            (s) => s != null && stateSignature(s) != before,
            maxWaitMs: 600,
          );
          return state == null
              ? cmdResult(ok)
              : {...stateJson(state), ...cmdResult(ok)};
        }
        if (action == 'longpress') {
          final x = mcpAsInt(args['x']);
          final y = mcpAsInt(args['y']);
          if (x == null || y == null) {
            return {'error': 'x and y are required for longpress'};
          }
          return cmdResult(await VirtualDisplay.longPress(x, y));
        }
        if (action == 'tap') {
          final x = mcpAsInt(args['x']);
          final y = mcpAsInt(args['y']);
          if (x == null || y == null) {
            return {
              'error': 'x and y are required for tap '
                  '(virtual display pixels; virtual_display action=status gives the size)',
            };
          }
          return cmdResult(await VirtualDisplay.tap(x, y));
        }
        // 双击：宿主在同一条命令里连发两次 tap（间隔 ~90ms）。schema 的 _vdActions 里
        // 一直有 double_tap，这边以前没有对应分支 → 模型调用只会得到 unknown action
        if (action == 'double_tap') {
          final x = mcpAsInt(args['x']);
          final y = mcpAsInt(args['y']);
          if (x == null || y == null) {
            return {'error': 'x and y are required for double_tap'};
          }
          return cmdResult(await VirtualDisplay.doubleTap(x, y));
        }
        if (action == 'swipe') {
          final x1 = mcpAsInt(args['x1']);
          final y1 = mcpAsInt(args['y1']);
          final x2 = mcpAsInt(args['x2']);
          final y2 = mcpAsInt(args['y2']);
          if (x1 == null || y1 == null || x2 == null || y2 == null) {
            return {'error': 'x1, y1, x2 and y2 are required for swipe'};
          }
          return cmdResult(await VirtualDisplay.swipe(x1, y1, x2, y2,
              durationMs: mcpAsInt(args['duration_ms']) ?? 300));
        }
        // keycode 必填：以前缺参会被 `?? 0` 变成 key 0（KEYCODE_UNKNOWN），
        // 宿主静默丢掉，调用方拿到的却还是 true。
        if (action == 'key') {
          final keycode = mcpAsInt(args['keycode']);
          if (keycode == null) {
            return {
              'error': 'keycode is required for key (Android key code, e.g. 3=HOME, '
                  '4=BACK, 66=ENTER)',
            };
          }
          return cmdResult(await VirtualDisplay.key(keycode));
        }
        if (action == 'text') {
          final text = mcpAsString(args['text']);
          if (text == null || text.isEmpty) {
            return {'error': 'text is required for text (non-empty string)'};
          }
          return cmdResult(await VirtualDisplay.text(text));
        }
        // 等界面变化：点完按钮后判断「有没有跳转」比固定 sleep 靠谱
        if (action == 'wait_change') {
          final timeoutMs = mcpAsInt(args['timeout_ms']) ?? 5000;
          final before = await VirtualDisplay.dumpUi(compact: true);
          if (before == null) {
            return {'error': 'virtual display is not running, or the accessibility service is off'};
          }
          // 界面变化**没有事件源**可订阅（无障碍事件没有接到 MCP 这条链路上，
          // 虚拟屏的视图树只能靠 dumpUi 主动拉），所以这里天然只能是「轮询」；
          // 能做的是把每一次「睡着等下一轮」换成对取消/超时敏感的事件等待：
          //   - 取消（notifications/cancelled）立刻醒来返回，不用等这一觉睡完
          //     （旧实现最多多等 250ms 才轮到下一圈的 isCurrentCancelled 检查）；
          //   - 剩余时间不足 250ms 时按剩余时间等待并如实超时返回，不再「超时了
          //     还多 dump 一次再报 changed:true」（旧实现 while 条件只在圈首判）。
          // 轮询间隔仍是 250ms、dumpUi 的调用次数不变，返回结构不变。
          final sw = Stopwatch()..start();
          final cancelSignal = McpToolRuntime.currentCancelSignal;
          while (true) {
            final remaining = timeoutMs - sw.elapsedMilliseconds;
            if (remaining <= 0) {
              return {'changed': false, 'timeoutMs': timeoutMs};
            }
            final wait = await mcpAwaitOnce<int>(
              matched: Future<int>.delayed(
                  const Duration(milliseconds: 250), () => 0),
              timeoutMs: remaining,
              cancelSignal: cancelSignal,
              isCancelled: McpToolRuntime.isCurrentCancelled,
            );
            if (wait.outcome == McpWaitOutcome.cancelled) {
              return {'changed': false, 'cancelled': true};
            }
            if (wait.outcome == McpWaitOutcome.timedOut) {
              return {'changed': false, 'timeoutMs': timeoutMs};
            }
            final now = await VirtualDisplay.dumpUi(compact: true);
            if (now != null && now != before) {
              return {'changed': true, 'elapsedMs': sw.elapsedMilliseconds};
            }
          }
        }
        // 导航类：都在隐藏屏里执行，不会把用户的 App 拉到前台
        if (action == 'back') return cmdResult(await VirtualDisplay.back());
        if (action == 'home') return cmdResult(await VirtualDisplay.home());
        if (action == 'recents') return cmdResult(await VirtualDisplay.recents());
        if (action == 'scroll') {
          final dir = (mcpAsString(args['direction']) ?? 'down').toLowerCase();
          if (!const {'down', 'up', 'left', 'right'}.contains(dir)) {
            return {'error': 'direction must be down/up/left/right'};
          }
          return {...cmdResult(await VirtualDisplay.scroll(dir)), 'direction': dir};
        }
        if (action == 'open_url') {
          final url = (mcpAsString(args['url']) ?? '').trim();
          if (url.isEmpty) return {'error': 'url is required'};
          return {...cmdResult(await VirtualDisplay.openUrl(url)), 'url': url};
        }
        // 读虚拟屏的控件树：比截图省得多（一张 720×1280 的 PNG base64 是几百 KB）
        if (action == 'dump_ui') {
          // compact 默认开（丢纯布局节点）：模型要的是「有哪些能点的东西」，
          // 不是整个 View 层级；全量只在排查「为什么找不到控件」时才需要。
          final json = await VirtualDisplay.dumpUi(
              clickableOnly: args['clickable_only'] == true,
              packageFilter: mcpAsString(args['package_filter']),
              compact: mcpAsBool(args['compact']) ?? true,
              withResId: mcpAsBool(args['res_id']) ?? false);
          if (json == null) {
            return {
              'error': 'virtual display is not running, or the accessibility service is off',
            };
          }
          final dynamic decoded;
          try {
            decoded = jsonDecode(json);
          } catch (_) {
            // 原生侧异常时可能返回纯文本错误信息而不是 JSON：原样回传，别让整次 RPC 报内部错误
            return {'count': 0, 'nodes': const [], 'raw': json};
          }
          return {
            'count': decoded is List ? decoded.length : 0,
            'nodes': decoded,
          };
        }
        // 按文本点击：先 dump 无障碍树找中心点，再 tap —— 模型不用再猜像素
        if (action == 'tap_text') {
          final label = mcpAsString(args['text']);
          if (label == null || label.trim().isEmpty) return {'error': 'text is required'};
          final hit = await VirtualDisplay.tapText(label);
          return hit == null
              ? {'success': false, 'error': 'no control matched "$label" (try dump_ui)'}
              : {'success': true, 'hit': hit};
        }
        // 按文本长按：长按菜单 / 拖拽手柄 / 多选模式，和 tap_text 同一套「找控件」逻辑
        if (action == 'longpress_text') {
          final label = mcpAsString(args['text']);
          if (label == null || label.trim().isEmpty) return {'error': 'text is required'};
          final hit = await VirtualDisplay.longPressText(label);
          return hit == null
              ? {'success': false, 'error': 'no control matched "$label" (try dump_ui)'}
              : {'success': true, 'hit': hit};
        }
        // 等文本出现/消失：模型最常用的「等页面加载好」动作，服务端轮询比让模型每轮 dump_ui 省十几倍 token。
        // 轮询实现与脚本引擎（VdScript.waitForText）共用一份，普通英文文案走 JSON 原文快路径不再每次 jsonDecode。
        if (action == 'wait_text' || action == 'wait_gone_text') {
          final label = mcpAsString(args['text']);
          if (label == null || label.trim().isEmpty) return {'error': 'text is required'};
          final timeoutMs = mcpAsInt(args['timeout_ms']) ?? 8000;
          final gone = action == 'wait_gone_text';
          final r = await VdScriptRunner.waitForText(label, timeoutMs: timeoutMs, gone: gone);
          return {
            'ok': r.ok,
            if (gone) 'gone': r.ok else 'found': r.ok,
            'elapsedMs': r.elapsedMs,
            if (!r.ok) 'timeoutMs': timeoutMs,
            if (r.message != null) 'message': r.message,
          };
        }
        // 脚本：列出 / 运行 / 保存。脚本跑在后台，手机前台照常用（虚拟屏本来就不需要用户盯着看）
        if (action == 'scripts') {
          final scripts = await _loadVdScripts();
          return {
            'count': scripts.length,
            'scripts': [
              for (final entry in scripts.entries)
                {'name': entry.key, 'lines': entry.value.split('\n').length},
            ],
          };
        }
        if (action == 'save_script') {
          final name = mcpAsString(args['name'])?.trim();
          final body = mcpAsString(args['script']);
          if (name == null || name.isEmpty) return {'error': 'name is required'};
          if (body == null || body.trim().isEmpty) return {'error': 'script is required'};
          final parsed = VdScript.parse(body);
          if (!parsed.ok) return {'error': parsed.error};
          final scripts = await _loadVdScripts();
          scripts[name] = body;
          await (_prefsVd()).setString(VdScriptStore.key, jsonEncode(scripts));
          return {'saved': name, 'steps': parsed.steps.length};
        }
        if (action == 'run_script') {
          var body = mcpAsString(args['script']);
          final name = mcpAsString(args['name'])?.trim();
          if ((body == null || body.trim().isEmpty) && name != null && name.isNotEmpty) {
            body = (await _loadVdScripts())[name];
            if (body == null) return {'error': 'script not found: $name'};
          }
          if (body == null || body.trim().isEmpty) {
            return {'error': 'script (or name) is required'};
          }
          final parsed = VdScript.parse(body);
          if (!parsed.ok) return {'error': parsed.error};
          final timeoutMs = mcpAsInt(args['timeout_ms']) ?? 60000;
          // background：长脚本（点登录、翻列表、等弹窗）会让 MCP 调用一直挂着，
          // 模型既不知道进度也没法去做别的事。给个开关：立刻返回，结果进日志。
          if (mcpAsBool(args['background']) == true) {
            final bgBefore = McpBridge().sourceLength;
            final runId = 'vd-${++_vdRunSeq}-${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}';
            final entry = <String, dynamic>{
              'id': runId,
              if (name != null && name.isNotEmpty) 'name': name,
              'steps': parsed.steps.length,
              'startedAt': DateTime.now().millisecondsSinceEpoch,
              'running': true,
            };
            _vdBgRuns.insert(0, entry);
            if (_vdBgRuns.length > 20) _vdBgRuns.removeRange(20, _vdBgRuns.length);
            unawaited(VdScriptRunner.run(parsed.steps,
                    timeout: Duration(milliseconds: timeoutMs),
                    progressId: runId,
                    captured: () => _captureSince(bgBefore))
                .then((r) {
              entry['running'] = false;
              entry['ok'] = r.ok;
              entry['doneSteps'] = r.steps.length;
              entry['finishedAt'] = DateTime.now().millisecondsSinceEpoch;
              if (r.error != null) entry['error'] = r.error;
              if (r.captured.isNotEmpty) entry['captured'] = r.captured;
              logger.i('vd script(background) ${r.ok ? 'ok' : 'failed'} · ${r.steps.length} steps'
                  '${r.error == null ? '' : ' · ${r.error}'}');
            }).catchError((Object e) {
              entry['running'] = false;
              entry['ok'] = false;
              entry['finishedAt'] = DateTime.now().millisecondsSinceEpoch;
              entry['error'] = '$e';
              logger.w('vd script(background) crashed', error: e);
            }));
            // 带 id 返回：调用方随后可用 virtual_display action=run_status {id} 查询进度/结果
            return {'started': true, 'id': runId, 'steps': parsed.steps.length};
          }
          // 脚本跑前记一下抓包列表长度：跑完把「这段时间虚拟屏里 App 发出的请求」
          // 一起带回去，自动化才算闭环（点了登录 → 有没有真的发出登录请求）。
          final sourceBefore = McpBridge().sourceLength;
          final result = await VdScriptRunner.run(parsed.steps,
              timeout: Duration(milliseconds: timeoutMs),
              // expect_request 步骤的探针：只认虚拟屏里新增的请求，主屏上的同名请求不算
              // （不设固定 limit，避免请求多于一页时漏匹配）
              captured: () => _captureSince(sourceBefore));
          final json = result.toJson();
          try {
            if (!json.containsKey('captured')) {
              final captured = _captureSince(sourceBefore);
              if (captured.isNotEmpty) json['captured'] = captured;
            }
          } catch (e) {
            logger.w('vd script capture summary failed', error: e);
          }
          return json;
        }
        if (action == 'run_status') {
          final id = mcpAsString(args['id']);
          if (id != null && id.isNotEmpty) {
            for (final r in _vdBgRuns) {
              if (r['id'] == id) {
                final out = Map<String, dynamic>.from(r);
                // 运行中合并实时进度（doneSteps / lastStep），不再只在结束时一次性写入
                final prog = VdScriptRunner.progressOf(id);
                if (prog != null) {
                  out['doneSteps'] = prog.doneSteps;
                  out['totalSteps'] = prog.totalSteps;
                  out['running'] = prog.running;
                  if (prog.lastStep != null) out['lastStep'] = prog.lastStep!.toJson();
                  if (prog.error != null) out['error'] = prog.error;
                }
                return out;
              }
            }
            return {'error': 'run not found: $id'};
          }
          return {'runs': _vdBgRuns.take(10).map((e) => Map<String, dynamic>.from(e)).toList()};
        }
        if (action == 'stayon') {
          final enabled = args['enabled'] != false;
          return {'success': await VirtualDisplay.stayOn(enabled), 'enabled': enabled};
        }
        if (action == 'screenshot') {
          final displayId = await VirtualDisplay.currentDisplayId();
          if (displayId == null) return {'error': 'virtual display is not running'};
          final includeImage = args['include_image'] == true;
          // max_width：抓屏原图 720×1280 的 base64 有几百 KB，给个宽度就缩一下，
          // 画面内容够判断界面，响应体积能降到 1/4。
          final maxWidth = mcpAsInt(args['max_width']);
          final wantWidth = (includeImage && maxWidth != null && maxWidth > 0) ? maxWidth : null;
          // 直接把 max_width 交给宿主缩（宿主是最近邻缩 + Up 滤波 PNG，省一次 Flutter 解码重编码）
          final bytes = await VirtualDisplay.screenshot(displayId, maxWidth: wantWidth);
          if (bytes == null) return {'error': 'screenshot failed'};
          Uint8List payload = bytes;
          if (wantWidth != null && _pngWidthOf(bytes) > wantWidth) {
            // 宿主走 screencap 回退路径时给的是原宽（或宿主没缩成目标宽度）：本地补一次缩放
            payload = await VirtualDisplay.shrinkPng(bytes, targetWidth: wantWidth) ?? bytes;
          }
          return {
            'displayId': displayId,
            'size': bytes.length,
            if (includeImage) 'pngBase64': base64Encode(payload),
            if (includeImage && payload.length != bytes.length) 'sentSize': payload.length,
          };
        }
        return {'error': 'unknown action: $action'};
      }

      case 'get_device_info':
        if (!McpScreen.isSupported) {
          return {'error': 'Device control is only available on Android'};
        }
        try {
          return await McpScreen.getDeviceInfo();
        } catch (e) {
          return {'error': 'Failed to get device info: $e'};
        }

      case 'get_current_activity':
        if (!McpScreen.isSupported) {
          return {'error': 'Device control is only available on Android'};
        }
        try {
          var activity = await McpScreen.getCurrentActivity();
          return {'activity': activity};
        } catch (e) {
          return {'error': 'Failed to get current activity: $e'};
        }

      case 'dump_ui':
        if (!McpScreen.isSupported) {
          return {'error': 'Device control is only available on Android'};
        }
        try {
          var clickableOnly = mcpAsBool(args['clickable_only']) ?? false;
          var packageFilter = mcpAsString(args['package_filter']);
          var uiJson = await McpScreen.dumpUi(
            clickableOnly: clickableOnly,
            packageFilter: packageFilter,
          );
          return {'ui': jsonDecode(uiJson)};
        } catch (e) {
          return {'error': 'Failed to dump UI: $e'};
        }

      case 'tap_screen':
        if (!McpScreen.isSupported) {
          return {'error': 'Device control is only available on Android'};
        }
        try {
          // x/y 必填：漏传就点是 (0,0) 的屏幕左上角，调用方还只看到 success
          var x = mcpRequireInt(args['x'], 'x');
          var y = mcpRequireInt(args['y'], 'y');
          var success = await McpScreen.tap(x, y);
          return {'success': success};
        } catch (e) {
          return {'error': 'Failed to tap: $e'};
        }

      case 'long_press':
        if (!McpScreen.isSupported) {
          return {'error': 'Device control is only available on Android'};
        }
        try {
          var x = mcpRequireInt(args['x'], 'x');
          var y = mcpRequireInt(args['y'], 'y');
          var duration = mcpAsInt(args['duration']) ?? 50;
          var success = await McpScreen.click(x, y, duration: duration);
          return {'success': success};
        } catch (e) {
          return {'error': 'Failed to long press: $e'};
        }

      case 'swipe_screen':
        if (!McpScreen.isSupported) {
          return {'error': 'Device control is only available on Android'};
        }
        try {
          var x1 = mcpRequireInt(args['x1'], 'x1');
          var y1 = mcpRequireInt(args['y1'], 'y1');
          var x2 = mcpRequireInt(args['x2'], 'x2');
          var y2 = mcpRequireInt(args['y2'], 'y2');
          var duration = mcpAsInt(args['duration']) ?? 300;
          var success = await McpScreen.swipe(
            x1,
            y1,
            x2,
            y2,
            duration: duration,
          );
          return {'success': success};
        } catch (e) {
          return {'error': 'Failed to swipe: $e'};
        }

      case 'key_event':
        if (!McpScreen.isSupported) {
          return {'error': 'Device control is only available on Android'};
        }
        try {
          var keycode = mcpRequireInt(args['keycode'], 'keycode');
          var success = await McpScreen.keyEvent(keycode);
          return {'success': success};
        } catch (e) {
          return {'error': 'Failed to send key event: $e'};
        }

      case 'input_text':
        if (!McpScreen.isSupported) {
          return {'error': 'Device control is only available on Android'};
        }
        try {
          var text = mcpRequireString(args['text'], 'text');
          var success = await McpScreen.inputText(text);
          return {'success': success};
        } catch (e) {
          return {'error': 'Failed to input text: $e'};
        }

      case 'screenshot':
        if (!McpScreen.isSupported) {
          return {'error': 'Device control is only available on Android'};
        }
        try {
          var base64 = await McpScreen.screenshot();
          return {'image': base64, 'format': 'png_base64'};
        } catch (e) {
          return {'error': 'Failed to take screenshot: $e'};
        }

      case 'open_accessibility_settings':
        if (!McpScreen.isSupported) {
          return {'error': 'Device control is only available on Android'};
        }
        try {
          var success = await McpScreen.openAccessibilitySettings();
          return {'success': success};
        } catch (e) {
          return {'error': 'Failed to open accessibility settings: $e'};
        }

      case 'shell':
        if (!McpScreen.isSupported) {
          return {'error': 'Device control is only available on Android'};
        }
        try {
          var command = mcpRequireString(args['command'], 'command');
          var useSu = mcpAsBool(args['use_su']) ?? false;
          var mode = mcpAsString(args['mode']);
          var timeoutMs = mcpAsInt(args['timeout_ms']) ?? 10000;
          return await McpScreen.shell(
            command,
            useSu: useSu,
            mode: mode,
            timeoutMs: timeoutMs,
          );
        } catch (e) {
          return {'error': 'Failed to execute shell command: $e'};
        }

      // ==================== Breakpoint Debugging Tools (1.3.1+) ====================
      case 'toggle_breakpoint':
        try {
          final enabled = (mcpAsBool(args['enabled']) ?? true);
          var manager = await RequestBreakpointManager.instance;
          manager.enabled = enabled;
          await manager.save();
          _notifyConfigChanged('breakpoint', {
            'action': 'toggle',
            'enabled': enabled,
          });
          return {'status': 'success', 'enabled': manager.enabled};
        } catch (e) {
          return {'error': 'Failed to toggle breakpoint: $e'};
        }

      // ==================== MCP 拦截队列工具（2.x 增强） ====================
      case 'get_pending_intercepts':
        try {
          final items = RequestBreakpointInterceptor.instance
              .pendingIntercepts();
          return {'count': items.length, 'intercepts': items};
        } catch (e) {
          return {'error': 'Failed to get pending intercepts: $e'};
        }

      case 'approve_intercept':
        try {
          final requestId = mcpRequireString(args['request_id'], 'request_id');
          // 改写参数两种写法都接受：schema 里的顶层 method/url/headers/body，
          // 以及旧版的 modifier 对象。以前只读 modifier，按 schema 顶层传
          // 会「静默放行原请求」—— 声明了却不生效，比报错更糟。
          final modifier = Map<String, dynamic>.from(
              mcpAsMap(args['modifier']) ?? const <String, dynamic>{});
          for (final k in const ['method', 'url', 'headers', 'body']) {
            if (args[k] != null && !modifier.containsKey(k)) modifier[k] = args[k];
          }
          final interceptor = RequestBreakpointInterceptor.instance;

          if (interceptor.isRequestPaused(requestId)) {
            // 请求拦截：可携带 modifier 修改请求后放行
            if (modifier != null && modifier.isNotEmpty) {
              // 通过 toJson/fromJson 重建并应用修改
              final original = interceptor.pendingIntercepts().firstWhere(
                (e) => e['id'] == requestId,
                orElse: () => {},
              );
              if (original.isNotEmpty) {
                final req = interceptor.getPausedRequest(requestId);
                if (req != null) {
                  final json = req.toJson();
                  if (modifier['method'] is String) {
                    json['method'] = modifier['method'];
                  }
                  if (modifier['url'] is String) {
                    json['uri'] = modifier['url'];
                  }
                  if (modifier['headers'] is Map) {
                    // 规范化 headers：支持 Map<String, String> 或 Map<String, List<String>>
                    final rawHeaders = modifier['headers'] as Map;
                    final normalized = <String, List<String>>{};
                    rawHeaders.forEach((k, v) {
                      if (v is List) {
                        normalized[k.toString()] = v
                            .map((e) => e.toString())
                            .toList();
                      } else {
                        normalized[k.toString()] = [v.toString()];
                      }
                    });
                    json['headers'] = normalized;
                  }
                  if (modifier['body'] is String) {
                    json['body'] = modifier['body'];
                  }
                  final modified = HttpRequest.fromJson(json);
                  interceptor.resumeRequest(requestId, modified);
                  return {
                    'status': 'approved',
                    'id': requestId,
                    'type': 'request',
                    'modified': true,
                  };
                }
              }
            }
            // 无修改：放行原请求
            interceptor.resumeRequest(requestId, null);
            return {'status': 'approved', 'id': requestId, 'type': 'request'};
          }

          if (interceptor.isResponsePaused(requestId)) {
            // 响应拦截：放行原响应（响应修改请使用响应重写规则）
            interceptor.resumeResponse(requestId, null);
            return {'status': 'approved', 'id': requestId, 'type': 'response'};
          }

          return {'error': 'No pending intercept with id: $requestId'};
        } catch (e) {
          return {'error': 'Failed to approve intercept: $e'};
        }

      case 'reject_intercept':
        try {
          final requestId = mcpRequireString(args['request_id'], 'request_id');
          final reason = mcpAsString(args['reason']) ?? 'Rejected by user';
          final interceptor = RequestBreakpointInterceptor.instance;

          if (interceptor.isResponsePaused(requestId)) {
            // 响应拦截：拒绝即丢弃响应
            interceptor.resumeResponse(requestId, null);
            return {
              'status': 'rejected',
              'id': requestId,
              'type': 'response',
              'reason': reason,
            };
          } else if (interceptor.isRequestPaused(requestId)) {
            // 请求拦截：拒绝即中止请求（resume null 会 abort）
            interceptor.resumeRequest(requestId, null);
            return {
              'status': 'rejected',
              'id': requestId,
              'type': 'request',
              'reason': reason,
            };
          }
          return {'error': 'No pending intercept with id: $requestId'};
        } catch (e) {
          return {'error': 'Failed to reject intercept: $e'};
        }

      // ==================== WebSocket Message Tools (v1.6.0+) ====================
      case 'get_paused_websocket_messages':
        try {
          final paused = McpBridge().getPausedWebSocketMessages();
          return {
            'status': 'success',
            'count': paused.length,
            'messages': paused.map((m) => {
              'frame_id': m.frameId,
              'url': m.url,
              'direction': m.isOutgoing ? 'outgoing' : 'incoming',
              'payload_preview': m.payloadPreview,
              'paused_at': m.pausedAt,
            }).toList(),
          };
        } catch (e) {
          return {'error': 'Failed to get paused WebSocket messages: $e'};
        }

      case 'resume_websocket_message':
        try {
          final frameId = mcpRequireString(args['frame_id'], 'frame_id');
          final payload = mcpAsString(args['payload']);
          final result = await McpBridge().resumeWebSocketMessage(frameId, payload: payload);
          return {
            'status': result ? 'resumed' : 'failed',
            'frame_id': frameId,
            'modified': payload != null,
          };
        } catch (e) {
          return {'error': 'Failed to resume WebSocket message: $e'};
        }

      case 'abort_websocket_message':
        try {
          final frameId = mcpRequireString(args['frame_id'], 'frame_id');
          final reason = mcpAsString(args['reason']) ?? 'Aborted by user';
          final result = await McpBridge().abortWebSocketMessage(frameId, reason: reason);
          return {
            'status': result ? 'aborted' : 'failed',
            'frame_id': frameId,
            'reason': reason,
          };
        } catch (e) {
          return {'error': 'Failed to abort WebSocket message: $e'};
        }


      // ==================== Weak Network Simulation Tools (1.3.1+) ====================
      case 'add_weak_network_rule':
        try {
          final urlPattern = mcpRequireString(args['url_pattern'], 'url_pattern');
          final profileId = mcpRequireString(args['profile_id'], 'profile_id');
          final enabled = mcpAsBool(args['enabled']) ?? true;

          var manager = await NetworkConditionManager.instance;

          // Validate profile exists
          var profile = manager.findProfile(profileId);
          if (profile == null) {
            return {
              'error':
                  'Profile not found: $profileId. Available: ${manager.allProfiles.map((p) => p.id).join(", ")}',
            };
          }

          var rule = NetworkConditionRule(
            enabled: enabled,
            url: urlPattern,
            profileId: profileId,
          );
          manager.rules.add(rule);
          await manager.flushConfig();
          _notifyConfigChanged('weak_network', {
            'action': 'add_rule',
            'url': urlPattern,
          });
          return {
            'status': 'success',
            'message':
                'Added weak network rule for $urlPattern with profile $profileId',
            'rule': rule.toJson(),
          };
        } catch (e) {
          return {'error': 'Failed to add weak network rule: $e'};
        }

      case 'add_custom_network_profile':
        try {
          final name = mcpRequireString(args['name'], 'name');
          final uploadKbps = mcpAsInt(args['upload_kbps']);
          final downloadKbps = mcpAsInt(args['download_kbps']);
          final requestLatencyMs =
              mcpAsInt(args['request_latency_ms']) ?? 0;
          final responseLatencyMs =
              mcpAsInt(args['response_latency_ms']) ?? 0;
          final jitterMs = mcpAsInt(args['jitter_ms']) ?? 0;
          final lossRate = mcpAsDouble(args['loss_rate']) ?? 0.0;
          final offline = mcpAsBool(args['offline']) ?? false;

          var manager = await NetworkConditionManager.instance;
          var profile = NetworkConditionProfile(
            id: NetworkConditionManager.newCustomId(),
            name: name,
            uploadKbps: uploadKbps,
            downloadKbps: downloadKbps,
            requestLatencyMs: requestLatencyMs,
            responseLatencyMs: responseLatencyMs,
            jitterMs: jitterMs,
            lossRate: lossRate,
            offline: offline,
          );
          await manager.upsertCustomProfile(profile);
          _notifyConfigChanged('weak_network', {
            'action': 'add_profile',
            'name': name,
          });
          return {
            'status': 'success',
            'message': 'Created custom network profile: $name',
            'profile': profile.toJson(),
          };
        } catch (e) {
          return {'error': 'Failed to create custom network profile: $e'};
        }

      case 'list_weak_network_rules':
        try {
          var manager = await NetworkConditionManager.instance;
          return {
            'enabled': manager.enabled,
            'rules': manager.rules.map((r) => r.toJson()).toList(),
            'builtin_profiles': NetworkConditionProfile.builtin
                .map((p) => p.toJson())
                .toList(),
            'custom_profiles': manager.customProfiles
                .map((p) => p.toJson())
                .toList(),
            'total_rules': manager.rules.length,
          };
        } catch (e) {
          return {'error': 'Failed to list weak network rules: $e'};
        }

      case 'remove_weak_network_rule':
        try {
          final urlPattern = mcpRequireString(args['url_pattern'], 'url_pattern');
          var manager = await NetworkConditionManager.instance;
          manager.rules.removeWhere((r) => r.url == urlPattern);
          await manager.flushConfig();
          _notifyConfigChanged('weak_network', {
            'action': 'remove_rule',
            'url': urlPattern,
          });
          return {
            'status': 'success',
            'message': 'Removed weak network rule for $urlPattern',
          };
        } catch (e) {
          return {'error': 'Failed to remove weak network rule: $e'};
        }

      case 'toggle_weak_network':
        try {
          final enabled = (mcpAsBool(args['enabled']) ?? true);
          var manager = await NetworkConditionManager.instance;
          manager.enabled = enabled;
          await manager.flushConfig();
          _notifyConfigChanged('weak_network', {
            'action': 'toggle',
            'enabled': enabled,
          });
          return {'status': 'success', 'enabled': manager.enabled};
        } catch (e) {
          return {'error': 'Failed to toggle weak network: $e'};
        }

      // ==================== Environment Variable Tools (1.3.1+) ====================
      case 'list_environments':
        try {
          var manager = await EnvironmentManager.instance;
          return {
            'enabled': manager.enabled,
            'active_id': manager.activeId,
            'active_name': manager.active?.name,
            'environments': manager.environments
                .map((e) => e.toJson())
                .toList(),
            'flat_variables': manager.flatMap(),
            'total_environments': manager.environments.length,
          };
        } catch (e) {
          return {'error': 'Failed to list environments: $e'};
        }

      case 'set_environment_variable':
        try {
          final key = mcpRequireString(args['key'], 'key');
          final value = mcpAsString(args['value']);
          final environmentId = mcpAsString(args['environment_id']);
          final enabled = mcpAsBool(args['enabled']) ?? true;

          var manager = await EnvironmentManager.instance;

          // Determine target environment
          Environment target;
          if (environmentId != null && environmentId.isNotEmpty) {
            // Find by explicit ID; return error if not found
            var found = manager.environments.firstWhere(
              (e) => e.id == environmentId,
              orElse: () => Environment(id: '', name: ''),
            );
            if (found.id.isEmpty) {
              return {'error': 'Environment not found: $environmentId'};
            }
            target = found;
          } else {
            // Default: write to active environment or Global
            target = manager.active ?? manager.global;
          }

          if (value == null) {
            // Delete the variable
            target.variables.removeWhere((v) => v.key == key);
          } else {
            // Update or add
            var existing = target.variables.firstWhere(
              (v) => v.key == key,
              orElse: () => EnvironmentVariable(key: '', value: ''),
            );
            if (existing.key.isNotEmpty) {
              existing.value = value;
              existing.enabled = enabled;
            } else {
              target.variables.add(
                EnvironmentVariable(key: key, value: value, enabled: enabled),
              );
            }
          }
          await manager.flushConfig();
          _notifyConfigChanged('environment', {
            'action': 'set_variable',
            'key': key,
          });
          return {
            'status': 'success',
            'message': value == null
                ? 'Deleted variable $key from ${target.name}'
                : 'Set variable $key=$value in ${target.name}',
            'environment': target.name,
          };
        } catch (e) {
          return {'error': 'Failed to set environment variable: $e'};
        }

      case 'create_environment':
        try {
          final name = mcpRequireString(args['name'], 'name');
          var manager = await EnvironmentManager.instance;
          var env = Environment(id: RandomUtil.randomString(8), name: name);
          manager.upsertEnvironment(env);
          await manager.flushConfig();
          _notifyConfigChanged('environment', {
            'action': 'create',
            'name': name,
          });
          return {
            'status': 'success',
            'message': 'Created environment: $name',
            'environment': env.toJson(),
          };
        } catch (e) {
          return {'error': 'Failed to create environment: $e'};
        }

      case 'set_active_environment':
        try {
          final environmentId = mcpAsString(args['environment_id']);
          var manager = await EnvironmentManager.instance;

          if (environmentId == null || environmentId.isEmpty) {
            manager.setActive(null);
          } else {
            // Verify the environment exists and is not Global
            var env = manager.environments.firstWhere(
              (e) => e.id == environmentId && !e.isGlobal,
              orElse: () => Environment(id: '', name: ''),
            );
            if (env.id.isEmpty) {
              return {'error': 'Named environment not found: $environmentId'};
            }
            manager.setActive(environmentId);
          }
          await manager.flushConfig();
          _notifyConfigChanged('environment', {
            'action': 'set_active',
            'active_id': manager.activeId,
          });
          return {
            'status': 'success',
            'active_id': manager.activeId,
            'active_name': manager.active?.name,
          };
        } catch (e) {
          return {'error': 'Failed to set active environment: $e'};
        }

      case 'remove_environment':
        try {
          final environmentId = mcpRequireString(args['environment_id'], 'environment_id');
          var manager = await EnvironmentManager.instance;

          // Prevent removing Global
          if (environmentId == 'global') {
            return {'error': 'Cannot remove the Global environment'};
          }

          manager.removeEnvironment(environmentId);
          await manager.flushConfig();
          _notifyConfigChanged('environment', {
            'action': 'remove',
            'environment_id': environmentId,
          });
          return {
            'status': 'success',
            'message': 'Removed environment: $environmentId',
          };
        } catch (e) {
          return {'error': 'Failed to remove environment: $e'};
        }

      case 'toggle_environment_variables':
        try {
          final enabled = (mcpAsBool(args['enabled']) ?? true);
          var manager = await EnvironmentManager.instance;
          manager.setEnabled(enabled);
          await manager.flushConfig();
          _notifyConfigChanged('environment', {
            'action': 'toggle',
            'enabled': enabled,
          });
          return {'status': 'success', 'enabled': manager.enabled};
        } catch (e) {
          return {'error': 'Failed to toggle environment variables: $e'};
        }


      case 'get_ja3_samples':
        {
          final onlyRejected = mcpAsBool(args['only_rejected']) ?? false;
          final samples = Ja3Registry.sortedSamples()
              .where((sample) => !onlyRejected || sample.reject > 0)
              .map((sample) => {
                    'ja3': sample.ja3Hash,
                    'ja3_text': sample.ja3Text,
                    'user_agent': sample.userAgent,
                    'sni': sample.sni,
                    'ok': sample.accept,
                    'reject': sample.reject,
                    'chain_id': Ja3Registry.rules[sample.ja3Hash]?.chainId ?? sample.chainId,
                    'pinned': Ja3Registry.rules[sample.ja3Hash]?.chainId,
                    'probed_chains': sample.tried,
                    'updated_at': sample.updatedAt,
                  })
              .toList(growable: false);
          return {
            'mode': Configuration.loaded?.emudhraChain ?? 'off',
            'auto_learn': Ja3Registry.autoLearn,
            'rule_count': Ja3Registry.rules.length,
            'sample_count': samples.length,
            'chains': EmudhraChains.all.map((chain) => {'id': chain.id, 'label': chain.label}).toList(growable: false),
            'samples': samples,
          };
        }
      case 'set_ja3_rule':
        {
          final ja3 = '${args['ja3'] ?? ''}'.trim().toLowerCase();
          if (ja3.isEmpty) {
            throw ToolException('ja3 is required; call get_ja3_samples first');
          }
          final action = '${args['action'] ?? 'pin'}'.toLowerCase();
          if (action == 'clear') {
            Ja3Registry.removeRule(ja3);
          } else if (action == 'reset') {
            Ja3Registry.resetTried(ja3);
          } else {
            final chainId = '${args['chain_id'] ?? ''}'.trim();
            if (EmudhraChains.byId(chainId) == null) {
              throw ToolException('unknown chain_id: $chainId');
            }
            Ja3Registry.setRule(ja3, chainId);
            // 旧叶子是在上一套链下签的，必须作废，否则下一个连接还在用它
            CertificateManager.cleanCache();
          }
          unawaited(Ja3Registry.flush());
          return {
            'ja3': ja3,
            'action': action,
            'chain_id': Ja3Registry.rules[ja3]?.chainId,
            'rules': Ja3Registry.rules.length,
          };
        }
      case 'get_ssl_proxying_list':
        {
          // 每份名单同时给 rules（fork 侧叫法）与 domains（上游 builtin 叫法），
          // 顶层再补 sslInterception，形状与官方工具一致 —— 两套客户端都能直接读。
          Map<String, dynamic> pack(bool enabled, List<RegExp> rules) {
            final patterns = rules.map((r) => r.pattern).toList(growable: false);
            return {
              'enabled': enabled,
              'count': patterns.length,
              'rules': patterns,
              'domains': patterns,
            };
          }

          return {
            'sslInterception': ProxyServer.current?.enableSsl ?? false,
            'whitelist': pack(HostFilter.whitelist.enabled, HostFilter.whitelist.list),
            'blacklist': pack(HostFilter.blacklist.enabled, HostFilter.blacklist.list),
            'semantics':
                '白名单启用时只解密名单内域名；黑名单启用时跳过名单内域名（规则可写 host 或 URL 前缀）。',
          };
        }

      case 'get_tool_catalog':
        {
          // 分组结果是纯静态的（只跟「哪些工具被启用」有关）：按启用指纹缓存，
          // 客户端反复拉目录时不再每次重排 88 条。
          // 用「当前配置」算指纹，不能复用 _enabledToolsKey —— 那个只在
          // tools/list 里更新，用户改了启用项后先调 catalog 会拿到旧分组。
          final catalogKey = toolsEnabledFingerprint();
          final cached = _catalogCache;
          if (cached != null && _catalogKey == catalogKey) return cached;
          final groups = <String, List<String>>{};
          // 用「启用过滤后的表」：tools/list?group=<g> 走的就是 _enabledTools()，
          // 目录若列了被关掉的工具，模型按目录点进去只会得到空组（缓存按启用
          // 指纹失效也才有意义）。
          for (final t in _enabledTools()) {
            final name = t['name']?.toString() ?? '';
            if (name.isEmpty || name == 'get_tool_catalog') continue;
            groups.putIfAbsent(_toolGroup(name), () => <String>[]).add(name);
          }
          for (final v in groups.values) {
            v.sort();
          }
          final sortedKeys = groups.keys.toList()..sort();
          // 每组的「一句话说明」：与 initialize.instructions 的图例同源。
          // 有了它，模型先看目录就能判断该拉哪一组的完整 schema，不用把
          // 20 个组全拉一遍才发现有一半用不上。
          final legends = _groupLegend();
          final catalog = <String, dynamic>{
            'total': groups.values.fold<int>(0, (a, b) => a + b.length),
            'groups': {for (final k in sortedKeys) k: groups[k]},
            'group_notes': {
              for (final k in sortedKeys) k: legends[k] ?? _groupLegends['other']!
            },
            'note': '按能力分组；group_notes 是每组一句话说明；'
                '完整 JSON Schema 请调用 tools/list?group=<name>（或 tools/list?names=[...]）。',
          };
          _catalogCache = catalog;
          _catalogKey = catalogKey;
          return catalog;
        }

      case 'get_client_setup':
        {
          final port = _port ?? 9010;
          final loopback = 'http://127.0.0.1:$port/mcp';
          final tok = _token;
          final want = args['client']?.toString().toLowerCase();
          final out = <String, dynamic>{
            'endpoint': _lanMode ? 'http://<device-ip>:$port/mcp' : loopback,
            'transport': 'streamable-http',
            'bearer_token_required': _lanMode,
            if (_lanMode) 'bearer_token': tok,
            'stdio_bridge': 'ProxyPin App 以 --mcp-stdio 参数启动即作为 stdio 桥转发到本地 HTTP',
          };
          final claude = 'claude mcp add proxypin -s user --transport http $loopback';
          final codex = 'codex mcp add proxypin --url $loopback';
          final curl =
              'curl -s $loopback -H "Content-Type: application/json" -d \'{"jsonrpc":"2.0","id":1,"method":"tools/list"}\'';
          if (want == null || want.isEmpty) {
            out['commands'] = {
              'claude_code': claude,
              'codex': codex,
              'curl': curl,
            };
          } else {
            out['command'] = switch (want) {
              'claude' => claude,
              'codex' => codex,
              'curl' => curl,
              'stdio' => out['stdio_bridge'],
              'cursor' => '在 Cursor 的 mcpServers 中配置: {"proxypin": {"url": "$loopback"}}',
              _ => 'unknown client: $want (可选 claude | codex | cursor | curl | stdio)',
            };
          }
          return out;
        }

      case 'rewrite':
        return await _handleRewriteTool(args);

      case 'list_hosts':
        try {
          var manager = await HostsManager.instance;
          return {
            'enabled': manager.enabled,
            'total': manager.list.length,
            'rules': manager.list
                .map((e) => {
                      ...e.toJson(),
                      'hit_count': manager.hitsOf(e),
                    })
                .toList(),
          };
        } catch (e) {
          return {'error': 'Failed to list hosts: $e'};
        }

      case 'set_host':
        try {
          final action = (mcpAsString(args['action']) ?? 'add').toLowerCase();
          final host = (mcpAsString(args['host']) ?? '').trim();
          if (host.isEmpty) return {'error': 'host is required'};
          final port = mcpAsInt(args['port']);
          var manager = await HostsManager.instance;

          // 带上端口匹配：同 host 不同端口的规则是合法的（a.com:8080 与 a.com:9090），
          // 只按 host 找会永远命中第一条，导致 update/remove 改错规则、
          // add 也无法新增第二条同 host 不同端口的映射。
          HostsItem? find() {
            for (var it in manager.list) {
              if (it.isFolder || it.host != host) continue;
              if (port != null && it.port != port) continue;
              return it;
            }
            return null;
          }

          switch (action) {
            case 'remove':
              final item = find();
              if (item == null) return {'error': 'No rule found for $host'};
              await manager.removeHosts([item]);
              _notifyConfigChanged('hosts', {'action': 'remove', 'host': host});
              return {'status': 'success', 'message': 'Removed rule $host'};

            case 'toggle':
              final item = find();
              if (item == null) return {'error': 'No rule found for $host'};
              final enabled = mcpAsBool(args['enabled']) ?? !item.enabled;
              item.enabled = enabled;
              await manager.flushConfig();
              _notifyConfigChanged('hosts', {'action': 'toggle', 'host': host, 'enabled': enabled});
              return {
                'status': 'success',
                'host': host,
                'enabled': enabled,
              };

            case 'update':
              final item = find();
              if (item == null) return {'error': 'No rule found for $host'};
              final toAddress = (mcpAsString(args['to_address']) ?? '').trim();
              if (toAddress.isEmpty) return {'error': 'to_address is required for update'};
              item.toAddress = toAddress;
              if (args.containsKey('port')) item.port = port;
              await manager.flushConfig();
              _notifyConfigChanged('hosts', {'action': 'update', 'host': host});
              return {
                'status': 'success',
                'host': host,
                'to_address': toAddress,
                'port': item.port,
              };

            case 'add':
            default:
              final toAddress = (mcpAsString(args['to_address']) ?? '').trim();
              if (toAddress.isEmpty) return {'error': 'to_address is required for add'};
              final existing = find();
              if (existing != null) {
                existing.toAddress = toAddress;
                if (args.containsKey('port')) existing.port = port;
                existing.enabled = mcpAsBool(args['enabled']) ?? existing.enabled;
                await manager.flushConfig();
                _notifyConfigChanged('hosts', {'action': 'update', 'host': host});
                return {
                  'status': 'success',
                  'message': 'Rule $host updated',
                  'host': host,
                  'to_address': toAddress,
                  'port': existing.port,
                };
              }
              final item = HostsItem(
                host: host,
                toAddress: toAddress,
                port: port,
                enabled: mcpAsBool(args['enabled']) ?? true,
              );
              await manager.addHosts(item);
              await manager.flushConfig();
              _notifyConfigChanged('hosts', {'action': 'add', 'host': host});
              return {
                'status': 'success',
                'message': 'Rule $host added',
                'host': host,
                'to_address': toAddress,
                'port': port,
              };
          }
        } catch (e) {
          return {'error': 'Failed to set host: $e'};
        }

      case 'list_reverse_proxy':
        try {
          return {
            'enabled': ReverseProxy.enabled,
            'port': ReverseProxy.port,
            'running': ReverseProxyServer.current?.isRunning ?? false,
            'total': ReverseProxy.rules.length,
            'rules': ReverseProxy.rules
                .map((r) => {
                      ...r.toJson(),
                      'hit_count': ReverseProxy.hitsOf(r),
                    })
                .toList(),
          };
        } catch (e) {
          return {'error': 'Failed to list reverse proxy: $e'};
        }

      case 'set_reverse_proxy':
        try {
          final action = (mcpAsString(args['action']) ?? 'list').toLowerCase();
          var conf = Configuration.loaded;
          if (conf == null) return {'error': 'Configuration not loaded yet'};

          if (action == 'list') {
            return {
              'enabled': ReverseProxy.enabled,
              'port': ReverseProxy.port,
              'running': ReverseProxyServer.current?.isRunning ?? false,
              'rules': ReverseProxy.rules.map((r) => r.toJson()).toList(),
            };
          }

          if (action == 'set_port') {
            final port = mcpAsInt(args['port']);
            if (port == null || port < 1 || port > 65535) return {'error': 'Invalid port (1-65535)'};
            if (port == conf.port) return {'error': 'Port conflicts with the forward proxy port'};
            conf.reverseProxyPort = port;
            await conf.flushConfig();
            ReverseProxy.load(enabled: conf.reverseProxyEnabled, port: port, rules: conf.reverseProxyRules);
            await ReverseProxyServer.apply(conf);
            return {'status': 'success', 'port': port};
          }

          if (action == 'enable') {
            final enabled = mcpAsBool(args['enabled']) ?? true;
            conf.reverseProxyEnabled = enabled;
            await conf.flushConfig();
            ReverseProxy.load(enabled: enabled, port: conf.reverseProxyPort, rules: conf.reverseProxyRules);
            await ReverseProxyServer.apply(conf);
            return {'status': 'success', 'enabled': enabled};
          }

          final prefix = (mcpAsString(args['prefix']) ?? '').trim();
          if (prefix.isEmpty) return {'error': 'prefix is required for $action'};
          final normalized = ReverseProxyRule.normalizePrefix(prefix);

          ReverseProxyRule? find() {
            for (var r in conf.reverseProxyRules) {
              if (r.prefix == normalized) return r;
            }
            return null;
          }

          if (action == 'remove') {
            final rule = find();
            if (rule == null) return {'error': 'No route found for $normalized'};
            conf.reverseProxyRules = List<ReverseProxyRule>.from(conf.reverseProxyRules)..remove(rule);
            await conf.flushConfig();
            ReverseProxy.load(
                enabled: conf.reverseProxyEnabled, port: conf.reverseProxyPort, rules: conf.reverseProxyRules);
            await ReverseProxyServer.apply(conf);
            return {'status': 'success', 'message': 'Removed route $normalized'};
          }

          if (action == 'toggle') {
            final rule = find();
            if (rule == null) return {'error': 'No route found for $normalized'};
            final enabled = mcpAsBool(args['enabled']) ?? !rule.enabled;
            final list = List<ReverseProxyRule>.from(conf.reverseProxyRules);
            list[list.indexOf(rule)] = rule.copyWith(enabled: enabled);
            conf.reverseProxyRules = list;
            await conf.flushConfig();
            ReverseProxy.load(
                enabled: conf.reverseProxyEnabled, port: conf.reverseProxyPort, rules: conf.reverseProxyRules);
            return {'status': 'success', 'prefix': normalized, 'enabled': enabled};
          }

          // add / update
          final target = (mcpAsString(args['target']) ?? '').trim();
          if (target.isEmpty) return {'error': 'target is required for $action'};
          final uri = Uri.tryParse(target);
          if (uri == null || uri.host.isEmpty) return {'error': 'Invalid target URL: $target'};
          final stripPrefix = mcpAsBool(args['strip_prefix']) ?? false;
          final hostHeader = (mcpAsString(args['host_header']) ?? '').trim();
          final enabled = mcpAsBool(args['enabled']) ?? true;

          final list = List<ReverseProxyRule>.from(conf.reverseProxyRules);
          final existing = find();
          if (existing != null) {
            list[list.indexOf(existing)] = existing.copyWith(
              target: target,
              stripPrefix: stripPrefix,
              hostHeader: hostHeader,
              clearHostHeader: hostHeader.isEmpty,
              enabled: enabled,
            );
          } else {
            list.add(ReverseProxyRule(
              id: DateTime.now().millisecondsSinceEpoch.toRadixString(36),
              prefix: normalized,
              target: target,
              stripPrefix: stripPrefix,
              hostHeader: hostHeader.isEmpty ? null : hostHeader,
              enabled: enabled,
            ));
          }
          conf.reverseProxyRules = list;
          await conf.flushConfig();
          ReverseProxy.load(
              enabled: conf.reverseProxyEnabled, port: conf.reverseProxyPort, rules: conf.reverseProxyRules);
          await ReverseProxyServer.apply(conf);
          return {
            'status': 'success',
            'message': 'Route $normalized -> $target',
            'prefix': normalized,
            'target': target,
          };
        } catch (e) {
          return {'error': 'Failed to set reverse proxy: $e'};
        }

      case 'list_request_actions':
        try {
          final actions = await RequestActionStore.load();
          return {
            'total': actions.length,
            'actions': actions
                .map((a) => {
                      'id': a.id,
                      'name': a.name,
                      'enabled': a.enabled,
                      'script_chars': a.script.length,
                    })
                .toList(),
          };
        } catch (e) {
          return {'error': 'Failed to list request actions: $e'};
        }

      case 'run_request_action':
        try {
          final actionKey =
              ((mcpAsString(args['action_id']) ?? mcpAsString(args['action']) ?? '')).trim();
          final id = (mcpAsString(args['request_id']) ?? mcpAsString(args['id']) ?? '').trim();
          if (actionKey.isEmpty) return {'error': 'action_id is required'};
          if (id.isEmpty) return {'error': 'request_id is required'};
          final actions = await RequestActionStore.load();
          RequestAction? action;
          for (final a in actions) {
            if (a.id == actionKey || a.name == actionKey) {
              action = a;
              break;
            }
          }
          if (action == null) {
            return {'error': 'request action not found: $actionKey'};
          }
          HttpRequest? req;
          for (final r in McpBridge().sourceView) {
            if (r.requestId == id) {
              req = r;
              break;
            }
          }
          if (req == null) {
            return {'error': 'request not found: $id (call get_recent_requests for valid ids)'};
          }
          final result = await RequestActionRunner.run(action, req);
          return {
            'action': action.name.isEmpty ? action.id : action.name,
            ...result.toJson(),
          };
        } catch (e) {
          return {'error': 'Failed to run request action: $e'};
        }

      default:
        // 自有工具未命中：转交官方工具源（规则 CRUD / 脚本 / Hosts / SSL / 构造请求等）。
        // 但必须先确认该名字在对外工具表里声明过：被重定向表吸收的名字
        // （clear_session 等）在进入 switch 前就已经改写成等价的自研工具，
        // 根本走不到这里；能走到 default 的只有工具表里真有、但 fork 没实现的
        // 官方规则类工具。没声明过的名字一律拒绝，避免「猜中名字就能调」。
        if (name.startsWith('artex_')) {
          return await _executeArtexTool(name, args);
        }
        final groupedActions = _groupedTools[name];
        if (groupedActions != null) {
          // 传了合并入口但 action 缺失/拼错：直接把合法值列出来，别只回「未知工具」。
          return {
            'error': 'action "$name" is not recognized',
            'actions': groupedActions.keys.toList(),
          };
        }
        _getToolsList(); // 确保 name→handler 索引已建立
        final declared = _toolIndex.containsKey(name);
        if (!declared) {
          // 抛异常而不是返回 error map：调用方（_runTool / tools/call）会把它转成
          // 明确的错误内容，同时保持「未知工具必须显式失败」的既有契约。
          throw ToolException('Unknown tool: $name (not declared in tools/list)');
        }
        try {
          return await _executeOfficialTool(name, args);
        } on ToolException catch (e) {
          // 可预期的参数/状态错误，直接回给模型，不吞成堆栈
          return {'error': e.message, 'tool': name};
        }
    }
  }

  // ==================== rewrite 工具（Mock / 重写规则） ====================

  /// `rewrite` 工具的实现：读写 request_rewrite.json 里的那套 Mock/重写规则，
  /// 外加「某条 URL 到底命中哪条规则」的调试入口。
  ///
  /// 这块能力之前 MCP 里完全没有入口：模型读得到流量、能重放，却回答不了
  /// 「这个响应为什么没被重写」「把这条 mock 打开」——
  /// 只能让用户自己去设置页里翻。
  Future<dynamic> _handleRewriteTool(Map<String, dynamic> args) async {
    final action = (mcpAsString(args['action']) ?? 'list').toLowerCase();
    final RequestRewriteManager manager;
    try {
      manager = await RequestRewriteManager.instance;
    } catch (e) {
      return {'error': 'rewrite manager unavailable: $e'};
    }
    final rules = manager.rules;

    Future<Map<String, dynamic>> pack(int i, {bool withItems = false}) async {
      final rule = rules[i];
      final json = <String, dynamic>{'index': i, ...rule.toJson()};
      if (withItems) {
        final items = await manager.getRewriteItems(rule);
        json['items'] = items?.map((it) => it.toJson()).toList();
      }
      return json;
    }

    switch (action) {
      case 'list': {
        final withItems = args['include_items'] == true;
        final scenarioFilter = mcpAsString(args['filter_scenario'])?.trim();
        final out = <Map<String, dynamic>>[];
        for (var i = 0; i < rules.length; i++) {
          if (scenarioFilter != null && scenarioFilter.isNotEmpty) {
            if ((rules[i].scenario ?? '').trim() != scenarioFilter) continue;
          }
          out.add(await pack(i, withItems: withItems));
        }
        return {
          'enabled': manager.enabled,
          'total': rules.length,
          'rules': out,
          'scenarios': manager.scenarios,
          'unassigned': manager.unassignedCount,
        };
      }

      case 'match': {
        // 「这条 URL 会被哪条规则改写」：规则按顺序匹配，第一条命中即生效。
        final url = (mcpAsString(args['url']) ?? '').trim();
        if (url.isEmpty) return {'error': 'url is required'};
        final method = _httpMethodOf(mcpAsString(args['method']));
        // 规则里存的是 domainPath 形态（host + path），模型多半给完整 URL：
        // 两种形态都试，避免「明明有规则却说没命中」。
        final candidates = <String>[url];
        final derived = _domainPathOfUrl(url);
        if (derived != null && derived != url) candidates.add(derived);
        final hits = <int>[];
        // 命中了但有规则没启用：`match()` 对禁用规则一律返回 false，所以这类
        // 规则在 matched 里根本不出现 —— 而这正是「为什么这个响应没被改写？」
        // 的最常见答案（规则存在、URL 也对，就是开关关着）。单独列出来，
        // 模型一步就能定位，不用把整张规则表拉下来肉眼比对。
        final disabledHits = <int>[];
        for (var i = 0; i < rules.length; i++) {
          final rule = rules[i];
          for (final c in candidates) {
            if (rule.match(c, method: method)) {
              hits.add(i);
              break;
            }
          }
          if (!rule.enabled) {
            for (final c in candidates) {
              if (rule.matchUrl(c, rule.type)) {
                disabledHits.add(i);
                break;
              }
            }
          }
        }
        return {
          'url': url,
          'tested': candidates,
          'rewrite_enabled': manager.enabled,
          'matched': [for (final i in hits) await pack(i)],
          'first': hits.isEmpty ? null : hits.first,
          if (hits.isEmpty && disabledHits.isNotEmpty) ...{
            'disabled_matches': disabledHits,
            'hint': 'these rules match the url but are disabled '
                '(rewrite action=toggle {index})',
          },
          'note': !manager.enabled
              ? 'request rewrite is globally disabled (Settings > Request rewrite)'
              : (hits.isEmpty
                  ? 'no rule matched: enabled rules are evaluated top-down on "host + path"'
                  : 'rules are evaluated top-down; the rule at "first" is the one that applies'),
        };
      }

      case 'add': {
        final url = (mcpAsString(args['url']) ?? '').trim();
        if (url.isEmpty) {
          return {
            'error': 'url is required (a wildcard pattern such as '
                '*api.example.com/v1/user*)',
          };
        }
        final type = _ruleTypeOf(mcpAsString(args['type']));
        if (type == null) {
          return {
            'error': 'type is required',
            'supported': [for (final t in RuleType.values) t.name],
          };
        }
        final built = _rewriteItemsOf(args['items'], type, mcpAsString(args['body']));
        if (built.error != null) return {'error': built.error};
        final rule = RequestRewriteRule(
          enabled: args['enabled'] != false,
          name: mcpAsString(args['name']),
          url: url,
          type: type,
          scenario: mcpAsString(args['scenario']),
          method: _httpMethodOf(mcpAsString(args['method'])),
        );
        await manager.addRule(rule, built.items!);
        await manager.flushRequestRewriteConfig();
        _notifyConfigChanged('rewrite', {'action': 'add', 'url': url});
        return {
          'status': 'success',
          'index': rules.length - 1,
          'rule': await pack(rules.length - 1, withItems: true),
        };
      }

      case 'update': {
        final index = mcpAsInt(args['index']);
        if (index == null || index < 0 || index >= rules.length) {
          return {'error': 'index out of range (0..${rules.length - 1})'};
        }
        final old = rules[index];
        // 空串要当成「非法」而不是「用空模式」：模型从模板里带出 url:"" 时，
        // 旧实现会写出一个 url 为空串的规则 —— updatePathReg 编译出来的正则
        // 什么都匹配得上，等于把这条规则悄悄变成「改写全部流量」。
        final urlArg = mcpAsString(args['url']);
        if (urlArg != null && urlArg.trim().isEmpty) {
          return {'error': 'url cannot be empty (pass a wildcard pattern or omit it)'};
        }
        final url = (urlArg ?? old.url).trim();
        final type = args['type'] == null ? old.type : _ruleTypeOf(mcpAsString(args['type']));
        if (type == null) {
          return {
            'error': 'unknown type',
            'supported': [for (final t in RuleType.values) t.name],
          };
        }
        final built = _rewriteItemsOf(args['items'], type, mcpAsString(args['body']));
        if (built.error != null) return {'error': built.error};
        final rule = RequestRewriteRule(
          enabled: args['enabled'] == null ? old.enabled : args['enabled'] == true,
          name: args['name'] == null ? old.name : mcpAsString(args['name']),
          url: url,
          type: type,
          scenario: args['scenario'] == null ? old.scenario : mcpAsString(args['scenario']),
          method: args['method'] == null
              ? old.method
              : _httpMethodOf(mcpAsString(args['method'])),
        );
        final hasItems = args['items'] != null || mcpAsString(args['body']) != null;
        // rewritePath 指向上一次写下的 items 文件：不继承就会指向空，
        // 下次读 items 得到 null，规则变成「看起来还在、其实什么都不改」。
        rule.rewritePath = old.rewritePath;
        // items 不传就传 null：updateRule 会保留原来的 items 文件，
        // 传空数组等于把它们抹掉。
        await manager.updateRule(index, rule, hasItems ? built.items : null);
        await manager.flushRequestRewriteConfig();
        _notifyConfigChanged('rewrite', {'action': 'update', 'index': index, 'url': url});
        return {'status': 'success', 'rule': await pack(index, withItems: true)};
      }

      case 'remove': {
        final many = args['indexes'];
        final single = mcpAsInt(args['index']);
        final picked = <int>[];
        if (many is List) {
          for (final e in many) {
            final v = mcpAsInt(e);
            if (v != null) picked.add(v);
          }
        }
        if (single != null) picked.add(single);
        final targets = picked.toSet().toList()..sort();
        if (targets.isEmpty) return {'error': 'index or indexes is required'};
        final bad = targets.where((i) => i < 0 || i >= rules.length).toList();
        if (bad.isNotEmpty) return {'error': 'index out of range: $bad'};
        await manager.removeIndex(targets);
        _notifyConfigChanged('rewrite', {'action': 'remove', 'indexes': targets});
        return {
          'status': 'success',
          'removed': targets.length,
          'remaining': manager.rules.length,
        };
      }

      case 'toggle': {
        final index = mcpAsInt(args['index']);
        if (index == null || index < 0 || index >= rules.length) {
          return {'error': 'index out of range (0..${rules.length - 1})'};
        }
        final enabled = mcpAsBool(args['enabled']) ?? !rules[index].enabled;
        rules[index].enabled = enabled;
        await manager.flushRequestRewriteConfig();
        _notifyConfigChanged('rewrite', {
          'action': 'toggle',
          'index': index,
          'enabled': enabled,
        });
        return {'status': 'success', 'index': index, 'enabled': enabled};
      }

      case 'enable_all':
      case 'disable_all': {
        final enabled = action == 'enable_all';
        manager.enabled = enabled;
        await manager.flushRequestRewriteConfig();
        _notifyConfigChanged('rewrite', {'action': action, 'enabled': enabled});
        return {'status': 'success', 'enabled': enabled};
      }

      case 'scenarios': {
        return {
          'enabled': manager.enabled,
          'scenarios': [
            for (final s in manager.scenarios)
              {
                'name': s,
                'total': manager.scenarioTotal(s),
                'enabled': manager.scenarioEnabledCount(s),
              }
          ],
          'unassigned': manager.unassignedCount,
        };
      }

      case 'scenario': {
        // 一个 action 做场景的批量开关：给 scenario + enabled 就是整组启停，
        // solo=true 表示「只启用这个场景」，clear=true 表示把规则移出该分组。
        final scenario = (mcpAsString(args['scenario']) ?? '').trim();
        if (scenario.isEmpty) return {'error': 'scenario is required'};
        if (manager.scenarioTotal(scenario) == 0) {
          return {
            'error': 'no rule belongs to scenario "$scenario"',
            'scenarios': manager.scenarios,
          };
        }
        if (args['clear'] == true) {
          await manager.clearScenario(scenario);
        } else if (args['solo'] == true) {
          await manager.soloScenario(scenario);
        } else {
          final enabled = mcpAsBool(args['enabled']) ?? true;
          await manager.setScenarioEnabled(scenario, enabled);
        }
        _notifyConfigChanged('rewrite', {'action': 'scenario', 'scenario': scenario});
        return {
          'status': 'success',
          'scenario': scenario,
          'total': manager.scenarioTotal(scenario),
          'enabled': manager.scenarioEnabledCount(scenario),
          'rewrite_enabled': manager.enabled,
        };
      }

      default:
        return {
          'error': 'unknown action: $action',
          'actions': const [
            'list', 'match', 'add', 'update', 'remove', 'toggle',
            'scenarios', 'scenario', 'enable_all', 'disable_all',
          ],
        };
    }
  }

  /// 规则类型名的宽容解析（大小写 / 下划线 / 连字符都不敏感）。
  static RuleType? _ruleTypeOf(String? raw) {
    if (raw == null) return null;
    final want = raw.trim().toLowerCase().replaceAll('_', '').replaceAll('-', '');
    if (want.isEmpty) return null;
    for (final t in RuleType.values) {
      if (t.name.toLowerCase() == want) return t;
    }
    return null;
  }

  /// HTTP 方法名 → [HttpMethod]；未知/空一律当作「不按方法过滤」。
  static HttpMethod? _httpMethodOf(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final parsed = HttpMethod.valueOf(raw.trim().toUpperCase());
    return parsed == HttpMethod.unknown ? null : parsed;
  }

  /// 完整 URL → 规则匹配用的 domainPath（`host + path`）。
  static String? _domainPathOfUrl(String url) {
    try {
      final uri = Uri.parse(url.contains('://') ? url : 'http://$url');
      if (!uri.hasAuthority) return null;
      return '${uri.host}${uri.path}';
    } catch (_) {
      return null;
    }
  }

  /// 解析 `items` / `body` 两个入口，产出 [RewriteItem] 列表。
  ///
  /// `body` 是给最常见场景的快捷方式（「把这条响应 mock 成 ...」），
  /// 按规则类型自动挑 replaceRequestBody / replaceResponseBody。
  static ({List<RewriteItem>? items, String? error}) _rewriteItemsOf(
      dynamic raw, RuleType ruleType, String? body) {
    final items = <RewriteItem>[];
    if (raw != null) {
      if (raw is! List) {
        return (
          items: null,
          error: 'items must be an array of {type, enabled, values}; '
              'item types: ${RewriteType.values.map((e) => e.name).join(", ")}'
        );
      }
      for (final e in raw) {
        if (e is! Map) {
          return (items: null, error: 'each item must be an object');
        }
        final t = (e['type'] ?? '').toString().trim().toLowerCase();
        RewriteType? type;
        for (final v in RewriteType.values) {
          if (v.name.toLowerCase() == t) {
            type = v;
            break;
          }
        }
        if (type == null) {
          return (
            items: null,
            error: 'unknown item type "$t"; '
                'item types: ${RewriteType.values.map((e) => e.name).join(", ")}'
          );
        }
        final values = e['values'];
        items.add(RewriteItem(
          type,
          e['enabled'] != false,
          values: values is Map ? Map<String, dynamic>.from(values) : null,
        ));
      }
    }
    if (body != null) {
      final isRequest = ruleType == RuleType.requestReplace ||
          ruleType == RuleType.requestUpdate;
      items.add(RewriteItem(
        isRequest
            ? RewriteType.replaceRequestBody
            : RewriteType.replaceResponseBody,
        true,
        values: {'body': body},
      ));
    }
    return (items: items, error: null);
  }

  /// headers -> JSON（按脱敏开关处理敏感头），与 `McpBridge._headersToJson` 同一口径。
  Map<String, dynamic> _headersJson(HttpHeaders headers) {
    final json = <String, dynamic>{};
    headers.forEach((name, values) {
      // 单值给字符串、多值给数组（与 McpBridge/_headersToJson 一致，别把数组挤成 "[a, b]"）
      json[name] = _redactEnabled && SensitiveData.isRedactedHeader(name)
          ? SensitiveData.placeholder
          : (values.length == 1 ? values.first : List<String>.from(values));
    });
    return json;
  }

  /// 分页/数量参数统一收敛。
  ///
  /// 负数会让 `take()` 抛 RangeError（回给模型的是 Dart 内部错误），0 会返回
  /// 「成功但空」的结果，过大则全量序列化（工具超时后任务仍在后台跑）。
  static int _clampLimit(dynamic value, int fallback, {int max = 2000}) {
    final raw = value is num ? value.toInt() : int.tryParse('$value') ?? fallback;
    if (raw < 1) return fallback;
    return raw > max ? max : raw;
  }

  String _generateCurl(HttpRequest req) {
    var sb = StringBuffer();
    sb.write("curl -X ${req.methodLabel} '${req.requestUrl}'");

    req.headers.forEach((key, values) {
      for (var v in values) {
        // 与 requestToJson 共用脱敏策略：脱敏开关打开时不能通过
        // 「生成 cURL」把 Authorization / Cookie 原文交给模型
        var redacted = SensitiveData.redactValue(key, v);
        sb.write(" -H '$key: $redacted'");
      }
    });

    var body = req.bodyAsString;
    if (body.isNotEmpty) {
      var escapedBody = body.replaceAll("'", "'\\''");
      sb.write(" -d '$escapedBody'");
    }

    if (req.headers.contentEncoding == 'gzip') {
      sb.write(" --compressed");
    }
    return sb.toString();
  }

  String _generatePythonCode(HttpRequest req) {
    var sb = StringBuffer();
    sb.writeln("import requests");
    sb.writeln();
    sb.writeln("url = \"${req.requestUrl}\"");
    sb.writeln();

    sb.writeln("headers = {");
    req.headers.forEach((key, values) {
      // Python requests usually takes the first value if multiple, or list
      var val = SensitiveData.redactValue(key, values.length == 1 ? values.first : values.join(','));
      // Escape quotes
      val = val.replaceAll('"', '\\"');
      sb.writeln("    \"$key\": \"$val\",");
    });
    sb.writeln("}");
    sb.writeln();

    var body = req.bodyAsString;
    if (body.isNotEmpty) {
      // Try to pretty print JSON if possible
      try {
        // Check if it's json
        if (req.headers.contentType.contains("json")) {
          // Use json parameter
          sb.writeln(
            "payload = $body",
          ); // Assume body is valid json string, maybe problematic if not formatted
          // Safe way: treat as string then json.loads? Or just raw string
          // Let's just use data for now to be safe
          sb.writeln(
            "response = requests.request(\"${req.methodLabel}\", url, headers=headers, data='''$body''')",
          );
        } else {
          sb.writeln(
            "response = requests.request(\"${req.methodLabel}\", url, headers=headers, data='''$body''')",
          );
        }
      } catch (e) {
        sb.writeln(
          "response = requests.request(\"${req.methodLabel}\", url, headers=headers, data='''$body''')",
        );
      }
    } else {
      sb.writeln(
        "response = requests.request(\"${req.methodLabel}\", url, headers=headers)",
      );
    }

    sb.writeln();
    sb.writeln("print(response.text)");
    return sb.toString();
  }

  String _generateJsCode(HttpRequest req) {
    var sb = StringBuffer();
    sb.writeln("const url = \"${req.requestUrl}\";");
    sb.writeln("const options = {");
    sb.writeln("  method: \"${req.methodLabel}\",");
    sb.writeln("  headers: {");
    req.headers.forEach((key, values) {
      var val = SensitiveData.redactValue(key, values.join(','));
      val = val.replaceAll('"', '\\"');
      sb.writeln("    \"$key\": \"$val\",");
    });
    sb.writeln("  },");

    var body = req.bodyAsString;
    if (body.isNotEmpty) {
      // 转义 backtick 和 ${} 防止模板字符串注入
      var escapedBody = body
          .replaceAll('\\', '\\\\')
          .replaceAll('`', '\\`')
          .replaceAll('\$', '\\\$');
      sb.writeln("  body: `$escapedBody`");
    }
    sb.writeln("};");
    sb.writeln();
    sb.writeln("fetch(url, options)");
    sb.writeln("  .then(response => response.text())");
    sb.writeln("  .then(result => console.log(result))");
    sb.writeln("  .catch(error => console.error('error', error));");
    return sb.toString();
  }

  /// 生成 Go 语言请求代码（net/http）
  String _generateGoCode(HttpRequest req) {
    var sb = StringBuffer();
    sb.writeln("package main");
    sb.writeln();
    sb.writeln("import (");
    sb.writeln("    \"fmt\"");
    sb.writeln("    \"io\"");
    sb.writeln("    \"net/http\"");
    sb.writeln("    \"strings\"");
    sb.writeln(")");
    sb.writeln();
    sb.writeln("func main() {");
    sb.writeln("    url := \"${req.requestUrl}\"");
    sb.writeln("    method := \"${req.methodLabel}\"");

    var body = req.bodyAsString;
    if (body.isNotEmpty) {
      var escapedBody = body.replaceAll('"', '\\"').replaceAll('\n', '\\n');
      sb.writeln("    payload := strings.NewReader(\"$escapedBody\")");
    } else {
      sb.writeln("    var payload io.Reader");
    }
    sb.writeln();
    sb.writeln("    req, err := http.NewRequest(method, url, payload)");
    sb.writeln("    if err != nil {");
    sb.writeln("        fmt.Println(err)");
    sb.writeln("        return");
    sb.writeln("    }");
    req.headers.forEach((key, values) {
      for (var v in values) {
        var val = SensitiveData.redactValue(key, v).replaceAll('"', '\\"');
        sb.writeln("    req.Header.Add(\"$key\", \"$val\")");
      }
    });
    sb.writeln();
    sb.writeln("    res, err := http.DefaultClient.Do(req)");
    sb.writeln("    if err != nil {");
    sb.writeln("        fmt.Println(err)");
    sb.writeln("        return");
    sb.writeln("    }");
    sb.writeln("    defer res.Body.Close()");
    sb.writeln("    bodyBytes, _ := io.ReadAll(res.Body)");
    sb.writeln("    fmt.Println(string(bodyBytes))");
    sb.writeln("}");
    return sb.toString();
  }

  /// 生成 Node.js 原生 http/https 请求代码（fetch 之外的选择）
  String _generateNodeJsCode(HttpRequest req) {
    var sb = StringBuffer();
    sb.writeln("const http = require('http');");
    sb.writeln("const https = require('https');");
    sb.writeln();
    sb.writeln("const url = new URL(\"${req.requestUrl}\");");
    sb.writeln("const options = {");
    sb.writeln("  method: \"${req.methodLabel}\",");
    sb.writeln("  hostname: url.hostname,");
    sb.writeln("  port: url.port || (url.protocol === 'https:' ? 443 : 80),");
    sb.writeln("  path: url.pathname + url.search,");
    sb.writeln("  headers: {");
    req.headers.forEach((key, values) {
      var val = SensitiveData.redactValue(key, values.join(','));
      val = val.replaceAll('"', '\\"');
      sb.writeln("    \"$key\": \"$val\",");
    });
    sb.writeln("  }");
    sb.writeln("};");
    sb.writeln();
    sb.writeln("const client = url.protocol === 'https:' ? https : http;");
    sb.writeln("const req = client.request(options, (res) => {");
    sb.writeln("  let data = '';");
    sb.writeln("  res.on('data', (chunk) => { data += chunk; });");
    sb.writeln("  res.on('end', () => { console.log(data); });");
    sb.writeln("});");
    var body = req.bodyAsString;
    if (body.isNotEmpty) {
      var escapedBody = body.replaceAll('`', '\\`').replaceAll('\$', '\\\$');
      sb.writeln("req.write(`$escapedBody`);");
    }
    sb.writeln("req.end();");
    return sb.toString();
  }

  Map<String, dynamic> _generateHar(Iterable<HttpRequest> requests) {
    var entries = [];
    for (var req in requests) {
      var response = req.response;
      var duration = response != null
          ? response.responseTime.difference(req.requestTime).inMilliseconds
          : 0;

      entries.add({
        "startedDateTime": req.requestTime.toIso8601String(),
        "time": duration,
        "request": {
          "method": req.methodLabel,
          "url": req.requestUrl,
          "httpVersion": req.protocolVersion,
          "cookies": _parseCookies(req.headers.get('cookie')),
          "headers": req.headers.entries
              .map((e) => {"name": e.key, "value": SensitiveData.redactValue(e.key, e.value.join(','))})
              .toList(),
          "queryString": _parseQueryString(req.requestUrl),
          "headersSize": -1,
          "bodySize": req.packageSize ?? -1,
          "postData": req.bodyAsString.isNotEmpty
              ? {"mimeType": req.headers.contentType, "text": req.bodyAsString}
              : null,
        },
        "response": {
          "status": response?.status.code ?? 0,
          "statusText": response?.status.reasonPhrase ?? "",
          "httpVersion": response?.protocolVersion ?? "HTTP/1.1",
          "cookies": [],
          "headers":
              response?.headers.entries
                  .map((e) => {"name": e.key, "value": SensitiveData.redactValue(e.key, e.value.join(','))})
                  .toList() ??
              [],
          "content": {
            "size": response?.body?.length ?? 0,
            "mimeType": response?.headers.contentType ?? "",
            "text": response?.bodyAsString,
          },
          "redirectURL": "",
          "headersSize": -1,
          "bodySize": response?.packageSize ?? -1,
        },
        "cache": {},
        "timings": {"send": 0, "wait": duration, "receive": 0},
      });
    }

    return {
      "log": {
        "version": "1.2",
        "creator": {"name": "ProxyPin MCP", "version": "1.0"},
        "entries": entries,
      },
    };
  }

  Future<dynamic> _readResource(String uri) async {
    if (uri == 'proxypin://requests/latest') {
      return McpBridge()
          .getRecentRequests(limit: 50)
          .map((r) => McpBridge.requestToJson(r, redact: _redactEnabled))
          .toList();
    } else if (uri == 'proxypin://config/current') {
      var config = await Configuration.instance;
      // 脱敏：不向前端/客户端暴露 aiApiKey、mTLS 私钥路径、上游代理口令
      return Configuration.redactSecrets(config.toJson());
    } else if (uri == 'proxypin://breakpoints/rules') {
      var manager = await RequestBreakpointManager.instance;
      return {
        'enabled': manager.enabled,
        'rules': manager.list.map((r) => r.toJson()).toList(),
      };
    } else if (uri == 'proxypin://network/conditions') {
      var manager = await NetworkConditionManager.instance;
      return {
        'enabled': manager.enabled,
        'rules': manager.rules.map((r) => r.toJson()).toList(),
        'custom_profiles': manager.customProfiles
            .map((p) => p.toJson())
            .toList(),
      };
    } else if (uri == 'proxypin://environments/list') {
      var manager = await EnvironmentManager.instance;
      return {
        'enabled': manager.enabled,
        'active_id': manager.activeId,
        'environments': manager.environments.map((e) => e.toJson()).toList(),
        'flat_variables': manager.flatMap(),
      };
    }
    throw Exception('Resource not found: $uri');
  }

  /// 解析时间参数（ISO 时间 **或** epoch 毫秒），无法解析返回 null。
  ///
  /// schema 里 since_time / end_time 一直写着 "ISO time or epoch ms"，但旧实现
  /// 只有 `DateTime.tryParse`：纯数字（`1700000000000`）解析失败返回 null，
  /// 过滤条件被**静默忽略** —— 调用方以为筛掉了旧流量，其实拿到的是全量，
  /// 既多花 token 又得出错误结论。现在数字串按 epoch 解析（13 位毫秒；
  /// 10 位按秒兼容，乘 1000 后等价）。
  static DateTime? parseTimeArg(String? value) {
    if (value == null) return null;
    final text = value.trim();
    if (text.isEmpty) return null;
    final epoch = int.tryParse(text);
    if (epoch != null) {
      // 1e11 是分界：10 位秒（最大 9999999999）小于它，13 位毫秒远大于它
      final ms = epoch.abs() < 100000000000 ? epoch * 1000 : epoch;
      return DateTime.fromMillisecondsSinceEpoch(ms);
    }
    return DateTime.tryParse(text.replaceFirst(' ', 'T'));
  }

  /// 精简版请求 JSON（仅核心字段，降低 AI 读取 token，借鉴 MCP4HttpCanary）
  Map<String, dynamic> _compactRequestJson(HttpRequest r) {
    return {
      'id': r.requestId,
      'method': r.methodLabel,
      'url': r.requestUrl,
      'status': r.response?.status.code,
      'duration': r.response?.responseTime.difference(r.requestTime).inMilliseconds,
      'contentType': r.response?.headers.contentType,
    };
  }

  Map<String, dynamic> _compareHeaders(
    Map<String, dynamic> h1,
    Map<String, dynamic> h2,
  ) {
    // 上游 #901 起 toMap() 对多值头返回 List，这里统一按字符串比较，避免类型断言崩溃
    String s(dynamic v) => v is List ? v.join(', ') : v.toString();
    var added = <String, dynamic>{};
    var removed = <String, dynamic>{};
    var changed = <String, Map<String, String>>{};

    // 检查新增和修改
    h2.forEach((key, value) {
      if (!h1.containsKey(key)) {
        added[key] = value;
      } else if (s(h1[key]) != s(value)) {
        changed[key] = {'old': s(h1[key]), 'new': s(value)};
      }
    });

    // 检查删除
    h1.forEach((key, value) {
      if (!h2.containsKey(key)) {
        removed[key] = value;
      }
    });

    return {
      'added': added,
      'removed': removed,
      'changed': changed,
      'has_diff': added.isNotEmpty || removed.isNotEmpty || changed.isNotEmpty,
    };
  }

  /// 比较两个 Body 的差异（支持 JSON）
  Map<String, dynamic> _compareBody(String body1, String body2) {
    if (body1 == body2) {
      return {'same': true, 'type': 'identical'};
    }

    // 尝试作为 JSON 对比
    try {
      var json1 = jsonDecode(body1);
      var json2 = jsonDecode(body2);

      if (json1 is Map && json2 is Map) {
        return {
          'same': false,
          'type': 'json',
          'diff': _compareJsonObjects(json1, json2),
        };
      }
    } catch (e) {
      // 不是 JSON，按文本对比
    }

    return {
      'same': false,
      'type': 'text',
      'length_diff': body2.length - body1.length,
      'body1_length': body1.length,
      'body2_length': body2.length,
    };
  }

  /// 比较两个 JSON 对象
  Map<String, dynamic> _compareJsonObjects(Map json1, Map json2) {
    var added = <String, dynamic>{};
    var removed = <String, dynamic>{};
    var changed = <String, Map<String, dynamic>>{};

    // 检查新增和修改
    json2.forEach((key, value) {
      if (!json1.containsKey(key)) {
        added[key.toString()] = value;
      } else if (json1[key] != value) {
        changed[key.toString()] = {'old': json1[key], 'new': value};
      }
    });

    // 检查删除
    json1.forEach((key, value) {
      if (!json2.containsKey(key)) {
        removed[key.toString()] = value;
      }
    });

    return {'added': added, 'removed': removed, 'changed': changed};
  }

  /// 解析 Cookie 字符串为 HAR 格式
  /// 计算以 2 为底的对数

  List<Map<String, String>> _parseCookies(String? cookieHeader) {
    if (cookieHeader == null || cookieHeader.isEmpty) return [];

    var cookies = <Map<String, String>>[];
    var parts = cookieHeader.split(';');

    for (var part in parts) {
      var trimmed = part.trim();
      var index = trimmed.indexOf('=');
      if (index > 0) {
        var name = trimmed.substring(0, index);
        var value = trimmed.substring(index + 1);
        cookies.add({'name': name, 'value': value});
      }
    }

    return cookies;
  }

  /// 解析 URL 查询参数为 HAR 格式
  List<Map<String, String>> _parseQueryString(String url) {
    try {
      var uri = Uri.parse(url);
      return uri.queryParameters.entries
          .map((e) => {'name': e.key, 'value': e.value})
          .toList();
    } catch (e) {
      return [];
    }
  }
}

/// `batch` 的 `$step` 引用解析失败标记：与工具参数严格区分，
/// 防止 `{'error': ...}` 被当作 args 传给下一个工具静默错跑。
class _StepRefFailure implements Exception {
  final String message;

  _StepRefFailure(this.message);

  @override
  String toString() => message;
}

/// API 端点信息类
class ApiEndpoint {
  final String method;
  final String domain;
  final String path;
  final List<HttpRequest> requests = [];
  final Set<int> statusCodes = {};

  ApiEndpoint(this.method, this.domain, this.path);

  void addRequest(HttpRequest req) {
    requests.add(req);
    if (req.response?.status.code != null) {
      statusCodes.add(req.response!.status.code);
    }
  }

  int get count => requests.length;

  Map<String, dynamic> toJson() {
    return {
      'method': method,
      'domain': domain,
      'path': path,
      'count': count,
      'status_codes': statusCodes.toList()..sort(),
    };
  }
}

/// Streamable HTTP 会话（保存该会话的 SSE 输出流，用于服务端推送）
class _StreamableSession {
  io.HttpResponse? stream;

  /// 最后一次使用时间（滑动过期的唯一依据，由周期清理器统一收割）
  DateTime? lastUsed;
}


/// 桥接 [HistoryStorage] 为 [HistoryProvider]，供 MCP 历史会话分析。
///
/// 会话以 [HistoryItem.stableId] 为稳定 id；请求列表按需读取、由 FlowStore 做有界缓存，
/// 不写入 [HistoryItem.requests] 永久字段，避免大历史会话长期常驻内存。
class _McpHistoryBridge implements HistoryProvider {
  @override
  Future<List<HistoryMeta>> list() async {
    var storage = await HistoryStorage.instance;
    return [
      for (var history in storage.histories)
        HistoryMeta(
          id: history.stableId,
          name: history.name,
          requestCount: history.requestLength,
          fileSize: history.fileSize,
          createTimeMs: history.createTime.millisecondsSinceEpoch,
        )
    ];
  }

  @override
  Future<List<HttpRequest>> requests(int id) async {
    var storage = await HistoryStorage.instance;
    HistoryItem? history;
    for (var item in storage.histories) {
      if (item.stableId == id) {
        history = item;
        break;
      }
    }
    if (history == null) throw ArgumentError('history not found: $id');
    return await storage.readRequests(history);
  }
}

