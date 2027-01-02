import 'dart:async';
import 'dart:convert';

import 'package:proxypin/network/bin/listener.dart';
import 'package:proxypin/network/channel/channel.dart';
import 'package:proxypin/network/channel/channel_context.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/http/websocket.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/network/bin/configuration.dart';
import 'package:proxypin/utils/listenable_list.dart';
import 'package:proxypin/network/util/cache.dart';
import 'package:proxypin/network/rules/websocket_rule_manager.dart';
import 'package:proxypin/network/http/http_headers.dart';
import 'package:proxypin/mcp/capture/sensitive_data.dart';
import 'package:proxypin/utils/share_devices.dart';
import 'package:proxypin/utils/text_stats.dart' show utf8LengthOf;

/// MCP 数据桥接，负责从 ProxyPin 收集流量并提供给 MCP Server
class McpBridge implements EventListener {
  static final McpBridge _instance = McpBridge._internal();

  factory McpBridge() => _instance;

  McpBridge._internal();

  /// 主程序的请求容器（由外部设置，避免重复存储）
  ListenableList<HttpRequest>? _requestContainer;

  /// 设置请求容器（从主程序传入）
  void setRequestContainer(ListenableList<HttpRequest> container) {
    _requestContainer = container;
  }

  /// 获取请求源列表（供 McpServer 使用，避免直接依赖 UI 层）
  List<HttpRequest> get source => _requestContainer?.source.toList() ?? [];

  /// 零拷贝读：抓包列表可能有上万条，而 `source` 每次都要 toList 全量复制。
  /// 轮询型探针（虚拟屏 expect_request 每 300ms 查一次）必须走这里。
  int get sourceLength => _requestContainer?.source.length ?? 0;

  /// 只读视图：不复制整张列表（工具的只读遍历直接用它，省一次 O(n) 拷贝）。
  /// 调用方**绝不能**修改返回的 List（增删要经 addRequest/content 容器）。
  List<HttpRequest> get sourceView => _requestContainer?.source ?? const <HttpRequest>[];

  HttpRequest? sourceAt(int index) {
    final list = _requestContainer?.source;
    if (list == null || index < 0 || index >= list.length) return null;
    return list[index];
  }

  /// 向容器中添加请求（用于 HAR 导入等场景）
  void addRequest(HttpRequest request) {
    _requestContainer?.add(request);
  }

  // 当请求完成（收到响应）时通知 McpServer 推送 SSE
  Function(HttpRequest)? onRequestCompleted;

  /// 流量完成事件订阅者：`wait_for_flow` 等组合工具直接订阅，
  /// 把客户端的多次 300ms 轮询压成一次阻塞 RPC。
  final Set<void Function(HttpRequest)> _flowListeners = <void Function(HttpRequest)>{};

  /// 订阅每条完成的流量；返回取消订阅函数。
  void Function() addFlowListener(void Function(HttpRequest) listener) {
    _flowListeners.add(listener);
    return () => _flowListeners.remove(listener);
  }

  void _notifyFlowListeners(HttpRequest request) {
    if (_flowListeners.isEmpty) return;
    // 先取快照，避免回调里增删订阅者导致 ConcurrentModificationError
    for (final listener in List<void Function(HttpRequest)>.from(_flowListeners)) {
      try {
        listener(request);
      } catch (e) {
        logger.w('MCP flow listener error', error: e);
      }
    }
  }
  
  // UI清除回调（由主程序设置，对应垃圾桶图标的清除功能）
  Function()? onClearUI;

  /// 查询工具是否启用（读取用户配置，默认启用）
  bool isToolEnabled(String name) {
    // 配置尚未加载时视为全部启用
    var config = Configuration.loaded;
    if (config == null) return true;
    return config.mcpToolsEnabled[name] ?? true;
  }

  /// 获取最近的请求列表（增强版过滤）
  ///
  /// 单趟遍历 + 只对命中项排序：旧实现每个过滤条件都 `toList()` 新建一份列表，
  /// 抓包上万条且开多个过滤条件时会做 5~6 次全量拷贝 + 多次小写化/解码；
  /// 这里所有条件在同一个循环里判断，命中的（通常很少）才进入结果列表。
  List<HttpRequest> getRecentRequests({
    int limit = 20,
    String? urlFilter,
    String? method,
    String? statusCode,
    String? domain,
    int? minDuration,
    int? maxDuration,
    String? headerSearch, // 搜索 header（key 或 value）
    String? requestBodySearch, // 搜索请求 body
    String? responseBodySearch, // 搜索响应 body
    String? app, // 按进程过滤：包名或应用名子串
  }) {
    final source = _requestContainer?.source;
    if (source == null || source.isEmpty) return [];
    final appNeedle = (app != null && app.trim().isNotEmpty) ? app.trim().toLowerCase() : null;
    final urlNeedle = (urlFilter != null && urlFilter.isNotEmpty) ? urlFilter.toLowerCase() : null;
    final methodUpper = (method != null && method.isNotEmpty) ? method.toUpperCase() : null;
    final statusNeedle = (statusCode != null && statusCode.isNotEmpty) ? statusCode : null;
    final statusPrefix =
        statusNeedle != null && statusNeedle.endsWith('xx') ? int.tryParse(statusNeedle.substring(0, 1)) : null;
    final domainNeedle = (domain != null && domain.isNotEmpty) ? domain.toLowerCase() : null;
    final headerNeedle =
        (headerSearch != null && headerSearch.isNotEmpty) ? headerSearch.toLowerCase() : null;
    final reqBodyNeedle =
        (requestBodySearch != null && requestBodySearch.isNotEmpty) ? requestBodySearch.toLowerCase() : null;
    final respBodyNeedle =
        (responseBodySearch != null && responseBodySearch.isNotEmpty) ? responseBodySearch.toLowerCase() : null;
    final checkDuration = minDuration != null || maxDuration != null;

    // 快路径（性能）：无任何过滤条件时最常见的调用（limit=20）。container 基本按抓取顺序追加，
    // 从尾部倒序取 limit 条即可，省掉"全量扫描 + 排序"；若发现时间序有逆序则回退完整路径。
    final hasFilter = appNeedle != null ||
        urlNeedle != null ||
        methodUpper != null ||
        statusNeedle != null ||
        domainNeedle != null ||
        headerNeedle != null ||
        reqBodyNeedle != null ||
        respBodyNeedle != null ||
        checkDuration;
    if (!hasFilter && limit > 0) {
      final fast = <HttpRequest>[];
      DateTime? prevTime;
      var monotonic = true;
      for (var i = source.length - 1; i >= 0 && fast.length < limit; i--) {
        final req = source[i];
        final t = req.requestTime;
        if (prevTime != null && t.isAfter(prevTime)) {
          monotonic = false;
          break;
        }
        prevTime = t;
        fast.add(req);
      }
      if (monotonic) return fast;
    }

    final matched = <HttpRequest>[];
    for (final req in source) {
      if (appNeedle != null) {
        final info = req.processInfo;
        if (info == null) continue;
        if (!info.id.toLowerCase().contains(appNeedle) &&
            !info.name.toLowerCase().contains(appNeedle)) {
          continue;
        }
      }
      if (urlNeedle != null && !req.requestUrl.toLowerCase().contains(urlNeedle)) continue;
      if (methodUpper != null && req.methodLabel.toUpperCase() != methodUpper) continue;
      if (statusNeedle != null) {
        final resp = req.response;
        if (resp == null) continue;
        final code = resp.status.code;
        if (statusPrefix != null) {
          if (code < statusPrefix * 100 || code >= (statusPrefix + 1) * 100) continue;
        } else if (code.toString() != statusNeedle) {
          continue;
        }
      }
      if (domainNeedle != null) {
        // requestUri 是缓存的 Uri：以前每条都 Uri.parse(requestUrl) 重新解析一次
        final host = req.requestUri?.host.toLowerCase() ?? '';
        if (host.isEmpty || !host.contains(domainNeedle)) continue;
      }
      if (headerNeedle != null) {
        // 直接遍历 entries：toMap() 每次都给每个请求拼一份新 Map，扫描上万条时白白分配
        var hit = req.headers.entries.any((e) =>
            e.key.toLowerCase().contains(headerNeedle) ||
            e.value.any((v) => v.toLowerCase().contains(headerNeedle)));
        if (!hit) {
          final rh = req.response?.headers;
          if (rh != null) {
            hit = rh.entries.any((e) =>
                e.key.toLowerCase().contains(headerNeedle) ||
                e.value.any((v) => v.toLowerCase().contains(headerNeedle)));
          }
        }
        if (!hit) continue;
      }
      if (reqBodyNeedle != null) {
        final body = req.body;
        if (body == null) continue;
        try {
          // 走 bodyAsString：自动解 gzip/br/deflate + 按声明的 charset 解码 + 缓存结果。
          // 以前直接 utf8.decode(body) 对压缩/GBK 请求体是乱码，永远搜不到。
          if (!req.bodyAsString.toLowerCase().contains(reqBodyNeedle)) continue;
        } catch (_) {
          continue;
        }
      }
      if (respBodyNeedle != null) {
        final resp = req.response;
        final body = resp?.body;
        if (resp == null || body == null) continue;
        try {
          if (!resp.bodyAsString.toLowerCase().contains(respBodyNeedle)) continue;
        } catch (_) {
          continue;
        }
      }
      if (checkDuration) {
        final resp = req.response;
        if (resp == null) continue;
        final duration = resp.responseTime.difference(req.requestTime).inMilliseconds;
        if (minDuration != null && duration < minDuration) continue;
        if (maxDuration != null && duration > maxDuration) continue;
      }
      matched.add(req);
    }
    // 按时间倒序（最新的在前）
    matched.sort((a, b) => b.requestTime.compareTo(a.requestTime));
    final n = limit <= 0 ? 0 : (limit < matched.length ? limit : matched.length);
    return matched.sublist(0, n);
  }
  
  /// 根据 ID 获取请求详情
  HttpRequest? getRequestById(String id) {
    final list = _requestContainer?.source;
    if (list == null) return null;
    // 最近的请求在尾部，倒序找更快命中；不整表复制、也不靠 firstWhere 抛异常收尾
    for (var i = list.length - 1; i >= 0; i--) {
      final req = list[i];
      if (req.requestId == id) return req;
    }
    return null;
  }

  /// 获取当前存储的请求总数
  int get totalCount => _requestContainer?.length ?? 0;
  
  /// 清空所有请求（对应垃圾桶按钮）
  void clear() {
    _requestContainer?.clear();
    // 抓包数据没了，缓存的 body 就没有意义了：不清会一直钉住最多 32 份
    // （每份 ≤256KB）的解码结果，等于一次「清空」之后还漏着几 MB 内存。
    clearBodyCache();
  }
  
  /// 通过UI清除（调用真正的UI清除方法）
  bool clearWithUI() {
    if (onClearUI != null) {
      try {
        onClearUI!();
        return true;
      } catch (e) {
        logger.e('Failed to call UI clear callback: $e');
        return false;
      }
    }
    return false;
  }

  /// 从抓包列表移除指定请求（供脚本 / MCP 使用，上游 #645）。
  ///
  /// 只影响列表展示，已发生的转发不受影响。
  bool removeRequest(String requestId) {
    final container = _requestContainer;
    if (container == null || requestId.isEmpty) return false;

    final targets = container.source.where((r) => r.requestId == requestId).toList();
    if (targets.isEmpty) return false;

    for (final target in targets) {
      container.remove(target);
    }
    return true;
  }
  
  /// 清理早期数据，保留最新的 N 条（内存优化）
  void cleanupEarlyData(int retain) {
    if (_requestContainer == null) return;
    var list = _requestContainer!.source;
    if (list.length <= retain) return;

    // 上游 #899：移除后显式释放字节数据，避免等 GC 造成内存堆积
    final removed = _requestContainer!.removeRange(0, list.length - retain);
    for (final request in removed) {
      request.release();
    }
  }
  
  /// 获取请求统计信息
  Map<String, dynamic> getStatistics() {
    if (_requestContainer == null) return {};
    
    var requests = _requestContainer!.source;
    var methodCount = <String, int>{};
    var statusCount = <String, int>{};
    var domainCount = <String, int>{};
    var totalSize = 0;
    var totalDuration = 0;
    var responded = 0;
    var errorCount = 0;
    
    for (var req in requests) {
      // 方法统计
      methodCount[req.methodLabel] = (methodCount[req.methodLabel] ?? 0) + 1;
      
      // 状态码统计
      if (req.response != null) {
        var code = req.response!.status.code;
        var codeGroup = '${code ~/ 100}xx';
        statusCount[codeGroup] = (statusCount[codeGroup] ?? 0) + 1;
        
        if (code >= 400) errorCount++;
        
        // 大小统计
        totalSize += (req.body?.length ?? 0) + (req.response!.body?.length ?? 0);
        
        // 耗时统计（只统计真正收到响应的请求，别把未完成的请求当 0ms 拉低平均值）
        totalDuration += req.response!.responseTime.difference(req.requestTime).inMilliseconds;
        responded++;
      }
      
      // 域名统计
      // 走缓存的 requestUri（getRecentRequests 已经这么做了）：这里对每条请求
      // 都 Uri.parse 一次，抓包上万条时是白扔掉上万次解析。
      try {
        var domain = req.requestUri?.host ?? '';
        if (domain.isEmpty) continue;
        domainCount[domain] = (domainCount[domain] ?? 0) + 1;
      } catch (e) {
        // ignore
      }
    }
    
    return {
      'total': requests.length,
      'methods': methodCount,
      'statusCodes': statusCount,
      'domains': domainCount,
      'totalSize': totalSize,
      'averageDuration': responded == 0 ? 0 : totalDuration ~/ responded,
      'errorCount': errorCount,
    };
  }

  @override
  void onRequest(Channel channel, HttpRequest request) {
    // MCP不需要在这里处理，主程序已经添加到容器了
    // 只需要通知回调即可
  }

  @override
  void onResponse(ChannelContext channelContext, HttpResponse response) {
    final request = response.request;
    if (request == null) return;
    
    // 通知请求已完成（收到响应），可用于 SSE 推送与 wait_for_flow 订阅
    _notifyFlowListeners(request);
    onRequestCompleted?.call(request);
  }

  @override
  void onMessage(Channel channel, HttpMessage message, WebSocketFrame frame) {
    // 使用规则管理器检查是否应该拦截
    final url = message.requestUrl?.toString() ?? 'unknown';
    final isOutgoing = message is HttpRequest;
    final decision = WebSocketRuleManager().shouldIntercept(url, isOutgoing);
    
    if (!decision.shouldIntercept) return;
    
    // 匹配规则，暂停消息
    pauseWebSocketMessage(frame, url, isOutgoing);
  }

  // ==================== WebSocket Message Interception (v1.6.0+) ====================
  // 使用 WebSocketRuleManager 管理规则和全局开关
  
  // 存储暂停的 WebSocket 帧：frameId -> PausedWebSocketFrame
  final Map<String, PausedWebSocketFrame> _pausedWebSocketDetails = {};
  
  // 暂停的 WebSocket 帧缓存（10 分钟过期）
  final _pausedWebSockets = ExpiringCache<String, PausedWebSocketFrame>(
    duration: const Duration(minutes: 10),
  );

  /// 暂停帧保留时长：超过后惰性清理，避免 _pausedWebSocketDetails 无限增长造成内存泄漏
  static const Duration _pausedTtl = Duration(minutes: 10);

  /// 暂停帧数量上限：MCP 客户端始终不 resume 时的兜底保护（超出丢弃最旧的）
  static const int _maxPausedFrames = 256;

  /// 惰性清理过期 / 超量的暂停帧（在写入与读取时触发）
  void _purgeExpiredPausedFrames() {
    final now = DateTime.now();
    _pausedWebSocketDetails.removeWhere((_, v) => now.difference(v.pausedAt) > _pausedTtl);
    final overflow = _pausedWebSocketDetails.length - _maxPausedFrames;
    if (overflow > 0) {
      final sorted = _pausedWebSocketDetails.entries.toList()
        ..sort((a, b) => a.value.pausedAt.compareTo(b.value.pausedAt));
      for (var i = 0; i < overflow; i++) {
        _pausedWebSocketDetails.remove(sorted[i].key);
        _pausedWebSockets.remove(sorted[i].key);
      }
    }
  }

  /// 登记一条“暂停”的 WebSocket 消息并通知 MCP 客户端。
  ///
  /// 受原始字节直通转发架构限制，本方法不阻塞也不改写实际转发的字节，
  /// 属观测 / 登记语义（MCP 侧可据此 resume / abort）。
  Future<bool> pauseWebSocketMessage(WebSocketFrame frame, String url, bool isOutgoing) async {
    final frameId = 'ws_${DateTime.now().millisecondsSinceEpoch}_${frame.hashCode}';
    final paused = PausedWebSocketFrame(
      frameId: frameId,
      url: url,
      isOutgoing: isOutgoing,
      payload: frame.payloadData,
      opcode: frame.opcode,
      pausedAt: DateTime.now(),
    );
    
    _pausedWebSocketDetails[frameId] = paused;
    _pausedWebSockets.set(frameId, paused);
    _purgeExpiredPausedFrames();
    
    logger.i('WebSocket message paused: $frameId (${isOutgoing ? "outgoing" : "incoming"})');
    
    // 通知 MCP 客户端（通过回调）
    onWebSocketMessage?.call(paused);
    
    // 说明：本方法登记暂停帧并通知 MCP 客户端，由客户端决定 resume / abort。
    // 由于 WebSocket 转发采用原始字节直通（保真、零拷贝），此处不会阻塞或改写
    // 实际转发的字节；resume 时可回写登记内容供 MCP 侧展示。
    return true;
  }

  /// 恢复（释放）暂停的 WebSocket 消息
  Future<bool> resumeWebSocketMessage(String frameId, {String? payload}) async {
    final paused = _pausedWebSocketDetails[frameId];
    if (paused == null) {
      logger.w('Cannot resume: frame not found: $frameId');
      return false;
    }
    
    // 如果有修改的 payload，更新它
    if (payload != null && paused.opcode == 1) { // 1 = text frame
      paused.payload = utf8.encode(payload);
    }
    
    // 从暂停列表中移除
    _pausedWebSocketDetails.remove(frameId);
    _pausedWebSockets.remove(frameId);
    
    logger.i('WebSocket message resumed: $frameId');
    return true;
  }

  /// 中止（丢弃）暂停的 WebSocket 消息
  Future<bool> abortWebSocketMessage(String frameId, {String? reason}) async {
    final paused = _pausedWebSocketDetails[frameId];
    if (paused == null) {
      logger.w('Cannot abort: frame not found: $frameId');
      return false;
    }
    
    // 从暂停列表中移除
    _pausedWebSocketDetails.remove(frameId);
    _pausedWebSockets.remove(frameId);
    
    logger.i('WebSocket message aborted: $frameId, reason: ${reason ?? "none"}');
    return true;
  }

  /// 获取所有暂停的 WebSocket 消息
  List<PausedWebSocketFrame> getPausedWebSocketMessages() {
    _purgeExpiredPausedFrames();
    return _pausedWebSocketDetails.values.toList();
  }

  /// WebSocket 消息回调（用于通知 MCP Server）
  Function(PausedWebSocketFrame)? onWebSocketMessage;

  /// 辅助方法：将 HttpRequest 转换为 JSON（用于 MCP 响应）。
  ///
  /// [redact] 为 true 时对敏感头（Authorization/Cookie/Set-Cookie 等）打码，
  /// 避免经 MCP 交给 AI 时泄露凭据；调用方按用户“脱敏开关”传入。
  static Map<String, dynamic> requestToJson(HttpRequest request,
      {bool includeBody = false, bool redact = true}) {
    return {
      'id': request.requestId,
      'url': request.requestUrl,
      'method': request.methodLabel,
      'timestamp': request.requestTime.toIso8601String(),
      'statusCode': request.response?.status.code,
      'duration': request.response?.responseTime.difference(request.requestTime).inMilliseconds,
      // 快捷分享进来的请求标明来源设备（上游 #1018），本机流量不带该字段以省 token
      if (request.attributes['quickShare'] == true) 'sourceDevice': ShareDevices.nameOf(request),
      if (includeBody) ...{
        'request': {
          'headers': _headersToJson(request.headers, redact),
          ..._encodeBodyWithMetadata(request.body,
              truncated: request.bodyTruncated, originalLength: request.originalBodyLength),
        },
        'response': {
          'statusCode': request.response?.status.code,
          'statusText': request.response?.status.reasonPhrase,
          'headers': request.response == null ? null : _headersToJson(request.response!.headers, redact),
          ..._encodeBodyWithMetadata(request.response?.body,
              truncated: request.response?.bodyTruncated ?? false,
              originalLength: request.response?.originalBodyLength),
        },
      },
    };
  }
  
  /// 与 [requestToJson] 相同，但 body 用「解码后」的内容。
  ///
  /// 原来直接吐原始 body 字节：gzip / br / zstd 压缩过的响应会变成乱码文本或一大段
  /// base64，模型既读不懂也不知道要自己解压。这里统一走有界解码（解压 + 文本化），
  /// 超过 [maxInlineBodyBytes] 的部分只给前缀并标记，剩余用 `get_request_details`
  /// 的 `body_offset` / `body_limit` 翻页取。
  static Future<Map<String, dynamic>> requestToJsonWithBody(HttpRequest request,
      {bool redact = true}) async {
    final json = requestToJson(request, includeBody: false, redact: redact);
    json['request'] = {
      'headers': _headersToJson(request.headers, redact),
      ...await _decodedBody(request),
    };
    final response = request.response;
    json['response'] = response == null
        ? null
        : {
            'statusCode': response.status.code,
            'statusText': response.status.reasonPhrase,
            'headers': _headersToJson(response.headers, redact),
            ...await _decodedBody(response),
          };
    return json;
  }

  /// 已编码 body 的 LRU：同一个 HttpMessage 被反复 `get_request_details` /
  /// `get_flow` 时不重复解压 + 转码 + base64。
  ///
  /// 上限 32 条、单条 body ≤ 256KB —— 再大就每次现算（缓存比解码还占内存）。
  ///
  /// key 用 [identityHashCode] 合成出来的 30bit 整数**会发生碰撞**（两个不同
  /// 对象算出同一个 key 是必然事件，只是频率低），旧实现命中后直接返回，
  /// 等于把 A 请求的 body 当成 B 请求的 body 发出去。现在条目里存着对象引用，
  /// 命中后再 `identical` 复核一次，不一致按未命中处理。
  static final Map<int, _BodyCacheEntry> _bodyCache = <int, _BodyCacheEntry>{};
  static const int _bodyCacheMax = 32;

  /// 清空 body 缓存（抓包数据被清空/切换后调用，避免白占最多 8MB 内存）。
  static void clearBodyCache() => _bodyCache.clear();

  static Future<Map<String, dynamic>> _decodedBody(HttpMessage message) async {
    final body = message.body;
    // key 里必须带上 body 自己的 identity：断点/重写/重放都可能把同一个
    // HttpMessage 的 body 换成新对象（长度还可能一样），只按 message 缓存会读到旧内容。
    final cacheable = body != null && body.isNotEmpty && body.length <= 256 * 1024;
    final cacheKey = cacheable
        ? Object.hash(identityHashCode(message), identityHashCode(body), body.length)
        : null;
    if (cacheKey != null) {
      final hit = _bodyCache.remove(cacheKey);
      if (hit != null) {
        // 只有 message 与 body 都是同一个对象才算命中（挡住 identityHashCode 碰撞）
        if (identical(hit.message, message) && identical(hit.body, body)) {
          _bodyCache[cacheKey] = hit; // 真 LRU：命中后挪到队尾
          return hit.value;
        }
      }
    }
    final result = await _decodedBodyUncached(message);
    if (cacheKey != null) {
      _bodyCache[cacheKey] = _BodyCacheEntry(message, body!, result);
      while (_bodyCache.length > _bodyCacheMax) {
        _bodyCache.remove(_bodyCache.keys.first);
      }
    }
    return result;
  }

  static Future<Map<String, dynamic>> _decodedBodyUncached(HttpMessage message) async {
    final size = message.originalBodyLength ?? message.body?.length ?? 0;
    final meta = <String, dynamic>{'bodySize': size};
    if (message.bodyTruncated && message.originalBodyLength != null) {
      meta['originalBodySize'] = message.originalBodyLength;
      meta['bodyTruncated'] = true;
    }
    final body = message.body;
    if (body == null || body.isEmpty) {
      return {...meta, 'body': null, 'bodyEncoding': 'none'};
    }

    // 二进制（图片 / 音视频 / protobuf / 压缩包…）不做文本解码，给前缀的 base64
    if (message.contentType.isBinary) {
      final clipped = body.length > maxInlineBodyBytes;
      final data = clipped ? body.sublist(0, maxInlineBodyBytes) : body;
      meta['body'] = base64Encode(data);
      meta['bodyEncoding'] = 'base64';
      if (clipped) _markClipped(meta);
      return meta;
    }

    final text = await message.decodeBodyStringBounded(maxBytes: maxInlineBodyBytes);
    meta['body'] = text;
    meta['bodyEncoding'] = 'utf8';
    // bounded 解码到上限就停：把「其实是截断过的」告诉调用方。
    // 这里的字节数必须**不分配**地算：旧实现 `utf8.encode(text).length` 每次
    // 读取 body 都额外把最多 64KB 的文本整份编成 Uint8List，只为比一个阈值
    // —— 一次 `flow(part=body)` 就要白分配几十 KB。
    if (message.bodyDecodeTruncated || utf8LengthOf(text) >= maxInlineBodyBytes) {
      _markClipped(meta);
    }
    return meta;
  }

  static void _markClipped(Map<String, dynamic> meta) {
    meta['bodyClipped'] = true;
    meta['bodyClippedAt'] = maxInlineBodyBytes;
    meta['bodyHint'] = 'body exceeds the 64KB inline limit; call flow with part="body" and '
        'body_offset/body_limit to page through the rest';
  }

  /// 对 headers 打码后转 JSON，形状与 [HttpHeaders.toMap] 一致（单值字符串 / 多值数组）。
  static Map<String, dynamic> _headersToJson(HttpHeaders headers, bool redact) {
    final json = <String, dynamic>{};
    headers.forEach((name, values) {
      final v = values.length == 1 ? values.first : List<String>.from(values);
      json[name] = (redact && SensitiveData.isRedactedHeader(name)) ? SensitiveData.placeholder : v;
    });
    return json;
  }

  /// 内联 body 的字节上限（解压前的原始字节）。
  ///
  /// 超过就只返回前缀并标记 `bodyClipped`：一个 4MB 的响应转 base64 会变成 5MB+
  /// 的字符串塞进 MCP 响应，客户端（Claude Code / Codex 等）要么直接爆内存，
  /// 要么把整个上下文撑满。完整内容让模型用分页的 body 工具按 offset/limit 取。
  static const int maxInlineBodyBytes = 64 * 1024;

  /// 编码 body 并返回元数据（包含编码类型、大小、内容）
  static Map<String, dynamic> _encodeBodyWithMetadata(List<int>? body,
      {bool truncated = false, int? originalLength}) {
    final size = originalLength ?? body?.length ?? 0;
    // 被「抓包内容上限」裁剪时，bodySize 反映原始大小，并显式标记（上游 #773）
    final meta = <String, dynamic>{
      if (truncated && originalLength != null) 'originalBodySize': originalLength,
      if (truncated) 'bodyTruncated': true,
    };
    if (body == null || body.isEmpty) {
      return {
        'body': null,
        'bodySize': size,
        'bodyEncoding': 'none',
        ...meta,
      };
    }

    final clipped = body.length > maxInlineBodyBytes;
    final data = clipped ? body.sublist(0, maxInlineBodyBytes) : body;
    if (clipped) {
      meta['bodyClipped'] = true;
      meta['bodyClippedAt'] = maxInlineBodyBytes;
      meta['bodyHint'] = 'body exceeds the 64KB inline limit; call flow with part="body" and '
          'body_offset/body_limit to page through the rest';
    }

    try {
      // 尝试 UTF-8 解码；被裁剪时末尾可能切在多字节字符中间，允许容错
      var text = utf8.decode(data, allowMalformed: clipped);
      return {
        'body': text,
        'bodySize': size,
        'bodyEncoding': 'utf8',
        ...meta,
      };
    } catch (e) {
      // 解码失败，说明是二进制数据，用 Base64 编码
      return {
        'body': base64Encode(data),
        'bodySize': size,
        'bodyEncoding': 'base64',
        ...meta,
      };
    }
  }
}


/// `McpBridge._bodyCache` 的条目：值 + 生成它的两个对象引用。
///
/// 存引用有两个作用：命中时 `identical` 复核（挡住 identityHashCode 碰撞），
/// 以及钉住这两个对象不放（对象只要活着，identityHashCode 就不会被别的对象复用）。
class _BodyCacheEntry {
  _BodyCacheEntry(this.message, this.body, this.value);

  final HttpMessage message;
  final List<int> body;
  final Map<String, dynamic> value;
}
