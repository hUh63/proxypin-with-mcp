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

import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/util/logger.dart';

/// 事件回调类型
typedef EventCallback = void Function(dynamic data);

/// 事件记录
class EventRecord {
  final String eventName;
  final DateTime timestamp;
  final dynamic data;
  
  EventRecord(this.eventName, this.data) : timestamp = DateTime.now();
  
  @override
  String toString() => '[$timestamp] $eventName: $data';
}

/// 网络状态枚举
enum NetworkStatus { connected, disconnected, wifi, mobile, weak }

/// 代理状态枚举
enum ProxyStatus { started, stopped, paused, resumed }

/// MCP 事件触发自动化框架
/// 支持监听网络请求事件、网络状态变化事件等
/// @author wanghongen
/// 2026-08-12
class McpEventAutomation {
  static final McpEventAutomation _instance = McpEventAutomation._internal();
  factory McpEventAutomation() => _instance;
  McpEventAutomation._internal();

  // 事件监听器
  final Map<String, List<EventCallback>> _listeners = {};
  
  // 事件历史记录（用于调试）
  final List<EventRecord> _eventHistory = [];
  static const int _maxHistorySize = 100;

  /// 添加事件监听器
  void addListener(String eventName, EventCallback callback) {
    if (eventName.startsWith('capture_threshold:')) {
      final n = int.tryParse(eventName.substring('capture_threshold:'.length));
      if (n != null && n > 0) _captureThresholds.add(n);
    }
    if (eventName.startsWith('network_status:')) {
      // 网络状态事件在此之前没有触发源（UI 能配、配了永远不响）。
      // 监听器一出现就启动本地探测，见 NetworkStatusWatcher。
      NetworkStatusWatcher.instance
          .ensureStarted((s) => triggerNetworkStatusChange(s));
    }
    _listeners.putIfAbsent(eventName, () => []);
    _listeners[eventName]!.add(callback);
    logger.d('添加事件监听器：$eventName');
  }

  /// 移除事件监听器
  void removeListener(String eventName, EventCallback callback) {
    _listeners[eventName]?.remove(callback);
    if (_listeners[eventName]?.isEmpty == true) {
      _listeners.remove(eventName);
      _dropCaptureThreshold(eventName);
    }
    _prunePatternCache();
  }

  /// 移除所有监听器
  void removeAllListeners(String eventName) {
    _listeners.remove(eventName);
    _dropCaptureThreshold(eventName);
    _prunePatternCache();
  }

  /// 清除所有监听器
  void clearAllListeners() {
    _listeners.clear();
    _requestPatternCache.clear();
    _captureThresholds.clear();
  }

  /// 监听器没了就把它的阈值登记也摘掉。
  ///
  /// `_captureThresholds` 只在 addListener 里加、从不删：反复创建/删除
  /// 「抓到第 N 个包」的自动化会让这个 Set 一直涨，而且已经删掉的阈値仍然
  /// 让 [_countCapture] 每来一条请求都数一次数（白做功）。
  void _dropCaptureThreshold(String eventName) {
    if (!eventName.startsWith('capture_threshold:')) return;
    final n = int.tryParse(eventName.substring('capture_threshold:'.length));
    if (n == null) return;
    // 同一个阈值可能还有别的监听器（多个自动化用同一阈值），有人就不再摘。
    if (_listeners.containsKey(eventName)) return;
    _captureThresholds.remove(n);
  }

  /// 清掉已经没有监听器的事件所对应的正则缓存。
  ///
  /// 缓存按事件名（`http_request:<pattern>`）只增不减：用户反复创建/删除不同 URL
  /// 模式的自动化后，这些 RegExp 会一直留在内存里。
  void _prunePatternCache() {
    if (_requestPatternCache.isEmpty) return;
    const prefix = 'http_request:';
    final alive = <String>{};
    for (final name in _listeners.keys) {
      if (name.startsWith(prefix)) {
        alive.add(name.substring(prefix.length));
      }
    }
    _requestPatternCache.removeWhere((key, _) => !alive.contains(key));
  }

  /// 触发事件
  /// 每个请求数一下，命中阈値就触发一次（同一阈值只触发一次/会话）。
  ///
  /// 热路径：本方法在**每条被抓到的请求**上都会走一遍。旧实现每次都用
  /// `_captureThresholds.where(...).toList()` 做一次「全量扫描 + 建一个 List」，
  /// 而阈值命中是「一个整数是否在集合里」——集合本来就 O(1)，不需要分配。
  void _countCapture() {
    if (_captureThresholds.isEmpty) return;
    _captureCount++;
    if (!_captureThresholds.contains(_captureCount)) return;
    triggerCaptureCountThreshold(_captureCount, _captureCount);
  }

  void _triggerEvent(String eventName, dynamic data) {
    final callbacks = _listeners[eventName] ?? [];
    if (callbacks.isEmpty) return;
    
    // 记录事件历史
    _eventHistory.add(EventRecord(eventName, data));
    if (_eventHistory.length > _maxHistorySize) {
      _eventHistory.removeAt(0);
    }
    
    // 触发所有监听器
    for (final callback in callbacks) {
      try {
        callback(data);
      } catch (e, stackTrace) {
        logger.e('事件回调执行失败：$eventName', error: e, stackTrace: stackTrace);
      }
    }
  }

  /// 获取事件历史
  List<EventRecord> getEventHistory({int? limit}) {
    if (limit == null) return List.unmodifiable(_eventHistory);
    final start = _eventHistory.length - limit.clamp(0, _eventHistory.length);
    return _eventHistory.sublist(start);
  }

  /// 获取所有监听器（只读）
  Map<String, List<EventCallback>> get listeners => Map.unmodifiable(_listeners);

  // ==================== HTTP 请求事件 ====================

  /// 监听 HTTP 请求事件
  /// [urlPattern] URL 正则表达式模式，匹配则触发
  void onHttpRequest(Pattern urlPattern, EventCallback callback) {
    final eventName = 'http_request:$urlPattern';
    addListener(eventName, callback);
  }

  /// 触发 HTTP 请求事件
  /// 已编译的事件正则缓存（eventName -> RegExp；非法正则为 null）。
  ///
  /// 这个方法在**每条请求**的转发路径上，旧实现每次都 `RegExp(patternStr)`
  /// 重新编译，监听器一多就是每条请求 N 次正则编译。
  final Map<String, RegExp?> _requestPatternCache = {};

  /// 用户在「事件监听」里登记的抓包数量阈值（`capture_threshold:N` 的 N）。
  /// 之前只有 addListener 记了名字、没有任何地方去数请求数，
  /// 于是「抓到第 N 个包时执行动作」永远不触发。现在随事件名自动登记。
  final Set<int> _captureThresholds = {};

  /// 本次抓包会话累计收到的请求数（`triggerCaptureStart` 时清零）。
  int _captureCount = 0;

  int get captureCount => _captureCount;

  void triggerHttpRequest(HttpRequest request) {
    if (_listeners.isEmpty) return;
    _countCapture();
    // 先快照：回调里可能调用 offHttpRequest/removeListener 改动 _listeners，
    // 直接 forEach 会抛 ConcurrentModificationError 并中断后面的监听器。
    final entries = _listeners.entries.toList();
    final url = request.requestUrl;
    for (final entry in entries) {
      final eventName = entry.key;
      if (!eventName.startsWith('http_request:')) continue;
      final patternStr = eventName.substring('http_request:'.length);
      final pattern = _requestPatternCache.putIfAbsent(patternStr, () {
        try {
          return RegExp(patternStr);
        } catch (e) {
          logger.w('无效的正则表达式：$patternStr', error: e);
          return null;
        }
      });
      if (pattern == null || !pattern.hasMatch(url)) continue;
      // 回调列表同样快照，并逐条隔离异常：一个监听器抛错不应让同一次请求
      // 的其它监听器全部失效。
      for (final callback in List<EventCallback>.from(entry.value)) {
        try {
          callback(request);
        } catch (e, st) {
          logger.e('HTTP 请求事件回调异常：$eventName', error: e, stackTrace: st);
        }
      }
    }
  }

  /// 监听特定 API 路径的请求
  void onApiRequest(String apiPath, EventCallback callback) {
    onHttpRequest(RegExp(r'.*' + RegExp.escape(apiPath) + r'.*'), callback);
  }

  /// 监听特定域名的请求
  void onDomainRequest(String domain, EventCallback callback) {
    onHttpRequest(RegExp(r'https?://' + RegExp.escape(domain)), callback);
  }

  // ==================== 网络状态事件 ====================

  /// 监听网络状态变化
  void onNetworkStatusChange(NetworkStatus status, EventCallback callback) {
    addListener('network_status:$status', callback);
  }

  /// 触发网络状态变化事件
  void triggerNetworkStatusChange(NetworkStatus status) {
    _triggerEvent('network_status:$status', {
      'type': 'networkStatus',
      'status': status.name,
      'timestamp': DateTime.now(),
    });
  }

  // ==================== 代理状态事件 ====================

  /// 监听代理状态变化
  void onProxyStatusChange(ProxyStatus status, EventCallback callback) {
    addListener('proxy_status:$status', callback);
  }

  /// 触发代理状态变化事件
  void triggerProxyStatusChange(ProxyStatus status) {
    _triggerEvent('proxy_status:$status', {
      'type': 'proxyStatus',
      'status': status.name,
      'timestamp': DateTime.now(),
    });
  }

  // ==================== 脚本事件 ====================

  /// 监听脚本执行事件
  void onScriptEvent(String scriptId, String eventType, EventCallback callback) {
    addListener('script:$scriptId:$eventType', callback);
  }

  /// 触发脚本执行事件
  void triggerScriptEvent(String scriptId, String eventType, dynamic data) {
    _triggerEvent('script:$scriptId:$eventType', {
      'scriptId': scriptId,
      'eventType': eventType,
      'data': data,
      'timestamp': DateTime.now()
    });
  }

  // ==================== 抓包事件 ====================

  /// 监听抓包开始事件
  void onCaptureStart(EventCallback callback) {
    addListener('capture_start', callback);
  }

  /// 触发抓包开始事件
  void triggerCaptureStart() {
    _captureCount = 0;
    _triggerEvent('capture_start', {'timestamp': DateTime.now()});
  }

  /// 监听抓包停止事件
  void onCaptureStop(EventCallback callback) {
    addListener('capture_stop', callback);
  }

  /// 触发抓包停止事件
  void triggerCaptureStop() {
    _triggerEvent('capture_stop', {'timestamp': DateTime.now()});
  }

  /// 监听抓包数量达到阈值事件
  void onCaptureCountThreshold(int threshold, EventCallback callback) {
    addListener('capture_threshold:$threshold', callback);
  }

  /// 触发抓包数量阈值事件
  void triggerCaptureCountThreshold(int count, int threshold) {
    _triggerEvent('capture_threshold:$threshold', {
      'count': count,
      'threshold': threshold,
      'timestamp': DateTime.now()
    });
  }
}

/// 使用示例
class McpEventAutomationExample {
  /// 示例：监听 API 请求并自动记录
  static void setupApiMonitoring() {
    final automation = McpEventAutomation();
    
    // 监听所有 /api/ 开头的请求
    automation.onApiRequest('/api/', (request) {
      // 修复：使用 request.requestUrl 替代 request.url
      final url = (request as HttpRequest).requestUrl;
      logger.i('检测到 API 请求：$url');
      // 这里可以添加自动保存、转发等逻辑
    });
    
    // 监听特定域名的请求
    automation.onDomainRequest('api.example.com', (request) {
      logger.i('检测到 example.com API 请求');
    });
  }

  /// 示例：监听网络状态变化
  static void setupNetworkMonitor() {
    final automation = McpEventAutomation();
    
    automation.onNetworkStatusChange(NetworkStatus.disconnected, (_) {
      logger.w('网络断开，暂停抓包');
      // 自动暂停抓包
    });
    
    automation.onNetworkStatusChange(NetworkStatus.connected, (_) {
      logger.i('网络已连接，恢复抓包');
      // 自动恢复抓包
    });
  }

  /// 示例：监听抓包数量
  static void setupCaptureThreshold(int threshold) {
    final automation = McpEventAutomation();
    
    automation.onCaptureCountThreshold(threshold, (data) {
      logger.w('抓包数量达到阈值：${data['count']}');
      // 可以自动清理旧数据或停止抓包
    });
  }

  /// 示例：监听代理状态
  static void setupProxyMonitor() {
    final automation = McpEventAutomation();
    
    automation.onProxyStatusChange(ProxyStatus.started, (_) {
      logger.i('代理已启动');
    });
    
    automation.onProxyStatusChange(ProxyStatus.stopped, (_) {
      logger.i('代理已停止');
    });
  }
}

/// 本地网络状态探测：只读 [NetworkInterface] 的地址集合，不产生任何流量。
///
/// MCP 的 `network_status` 事件此前没有触发源 —— UI 上能配「断网 / 连上 WiFi /
/// 切到移动网络」，但没有任何地方触发，等于摆设。这里不引 connectivity_plus
/// （要新增原生插件、还要处理它的权限），改用「本机地址集合变化」这个免费信号：
/// 断网 → 地址清空；换网 → 接口名或地址变了。
class NetworkStatusWatcher {
  NetworkStatusWatcher._();

  static final NetworkStatusWatcher instance = NetworkStatusWatcher._();

  static const Duration _interval = Duration(seconds: 20);

  Timer? _timer;
  String? _signature;
  bool _busy = false;
  void Function(NetworkStatus)? _onChanged;

  /// 幂等启动：只有在真的有人监听 `network_status:*` 时才会被调用。
  void ensureStarted(void Function(NetworkStatus) onChanged) {
    _onChanged = onChanged;
    if (_timer != null) return;
    unawaited(_tick(initial: true));
    _timer = Timer.periodic(_interval, (_) => unawaited(_tick()));
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _signature = null;
  }

  Future<void> _tick({bool initial = false}) async {
    if (_busy) return;
    _busy = true;
    try {
      final sig = await _signatureOf();
      final prev = _signature;
      _signature = sig;
      // 首次只建立基线，不触发：否则一启动就报「刚连上网络」。
      if (initial || prev == null || prev == sig) return;
      for (final st in _statusesBetween(prev, sig)) {
        _onChanged?.call(st);
      }
    } catch (e) {
      logger.w('[network] status watcher failed: $e');
    } finally {
      _busy = false;
    }
  }

  /// 接口名 + IPv4 地址；排序后拼成签名，便于直接字符串比较。
  Future<String> _signatureOf() async {
    final ifaces = await NetworkInterface.list(
      includeLoopback: false,
      includeLinkLocal: false,
      type: InternetAddressType.IPv4,
    );
    final parts = <String>[];
    for (final i in ifaces) {
      if (i.addresses.isEmpty) continue;
      parts.add('${i.name}=${i.addresses.map((a) => a.address).join(",")}');
    }
    parts.sort();
    return parts.join('|');
  }

  static bool _hasWifi(String sig) {
    final s = sig.toLowerCase();
    return s.contains('wlan') || s.contains('wifi') || s.contains('en0');
  }

  static bool _hasMobile(String sig) {
    final s = sig.toLowerCase();
    return s.contains('rmnet') ||
        s.contains('ccmni') ||
        s.contains('pdp') ||
        s.contains('cellular') ||
        s.contains('wwan');
  }

  List<NetworkStatus> _statusesBetween(String prev, String next) {
    final out = <NetworkStatus>[];
    if (prev.isEmpty && next.isNotEmpty) {
      out.add(NetworkStatus.connected);
    } else if (prev.isNotEmpty && next.isEmpty) {
      out.add(NetworkStatus.disconnected);
    }
    if (next.isNotEmpty) {
      if (_hasWifi(next) && !_hasWifi(prev)) out.add(NetworkStatus.wifi);
      if (_hasMobile(next) && !_hasMobile(prev)) out.add(NetworkStatus.mobile);
    }
    return out;
  }
}
