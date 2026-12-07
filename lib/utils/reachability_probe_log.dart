import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 一次 ICMP 可达性探测的记录。
class ProbeRecord {
  const ProbeRecord({
    required this.ip,
    required this.ok,
    required this.latencyMs,
    required this.at,
  });

  final String ip;
  final bool ok;
  final int latencyMs;
  final DateTime at;
}

/// ICMP 可达性探测的会话内历史。
///
/// 为什么要有它：抓包里 ping 不通时，「到底是我们没探 / 探了但对方禁 ICMP /
/// 真的不可达」三种情况从界面上完全无法区分。原生侧现在每探一次都会回传结果
/// （[MethodChannel] `com.proxy/toFlutter` 的 `reachabilityProbe`），这里留一份
/// 环形记录供设置页展示。
///
/// 只存在内存里：探测是高频且低价值的运行时事实，为它引入写盘不划算；
/// 统计口径是「本次运行期间」。
class ReachabilityProbeLog {
  ReachabilityProbeLog._();

  /// 最多保留多少条明细。
  static const int maxItems = 100;

  static final List<ProbeRecord> _items = <ProbeRecord>[];
  static int _total = 0;
  static int _reachable = 0;

  /// UI 监听用：每来一条记录就自增，避免轮询。
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  static List<ProbeRecord> get items => List<ProbeRecord>.unmodifiable(_items);
  static int get total => _total;
  static int get reachable => _reachable;
  static int get unreachable => _total - _reachable;

  /// 平均耗时（只算有回复的那些，无回复的超时值没有横向可比性）。
  static int get avgLatencyMs {
    var sum = 0;
    var n = 0;
    for (final r in _items) {
      if (r.ok) {
        sum += r.latencyMs;
        n++;
      }
    }
    return n == 0 ? 0 : (sum / n).round();
  }

  static void add(String ip, bool ok, int latencyMs) {
    _total++;
    if (ok) _reachable++;
    _items.insert(0, ProbeRecord(
      ip: ip,
      ok: ok,
      latencyMs: latencyMs,
      at: DateTime.now(),
    ));
    if (_items.length > maxItems) {
      _items.removeRange(maxItems, _items.length);
    }
    revision.value++;
    // 探测是高频事件，写盘按 3 秒合并（一次 ping 扫描能刷出上百条，
    // 每条都写一次 SharedPreferences 就是纯粹的 IO 浪费）。
    _schedulePersist();
  }

  static const String _prefsKey = 'reachability_probe_log_v1';
  static Timer? _persistTimer;

  static void _schedulePersist() {
    _persistTimer?.cancel();
    _persistTimer = Timer(const Duration(seconds: 3), () {
      _persistTimer = null;
      unawaited(_persist());
    });
  }

  static Future<void> _persist() async {
    try {
      final list = _items
          .map((r) => {
                'ip': r.ip,
                'ok': r.ok,
                'ms': r.latencyMs,
                'at': r.at.millisecondsSinceEpoch,
              })
          .toList();
      await SharedPreferencesAsync().setString(_prefsKey, jsonEncode(list));
    } catch (_) {}
  }

  /// 从本地偏好加载（Android 路径；iOS 的记录在 VPN 扩展的共享存储里）。
  static Future<void> loadPersisted() async {
    try {
      final raw = await SharedPreferencesAsync().getString(_prefsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      final list = <ProbeRecord>[];
      for (final e in decoded) {
        if (e is! Map) continue;
        final ip = e['ip'];
        final ok = e['ok'];
        if (ip is! String || ok is! bool) continue;
        final ms = e['ms'];
        final at = e['at'];
        list.add(ProbeRecord(
          ip: ip,
          ok: ok,
          latencyMs: ms is int ? ms : 0,
          at: at is int ? DateTime.fromMillisecondsSinceEpoch(at) : DateTime.now(),
        ));
      }
      if (list.isNotEmpty) replaceAll(list);
    } catch (_) {}
  }

  /// 页面/启动时调用的统一入口：iOS 读共享存储，其它平台读本地偏好。
  static Future<void> refresh() async {
    if (Platform.isIOS) {
      await loadShared();
    } else {
      await loadPersisted();
    }
  }

  /// iOS 的探测发生在 VPN 扩展进程里，扩展写的是 App Group 的共享 defaults，
  /// 这里读回来展示（Android 是原生实时推送，不走这条路径）。
  static Future<void> loadShared() async {
    if (!Platform.isIOS) return;
    try {
      final raw = await const MethodChannel('com.proxypin/method')
          .invokeMethod<List<dynamic>>('getReachabilityProbeLog');
      if (raw == null) return;
      final list = <ProbeRecord>[];
      for (final e in raw) {
        if (e is! Map) continue;
        final ip = e['ip'];
        final ok = e['ok'];
        if (ip is! String || ok is! bool) continue;
        final ms = e['latencyMs'];
        final at = e['at'];
        list.add(ProbeRecord(
          ip: ip,
          ok: ok,
          latencyMs: ms is int ? ms : 0,
          at: at is num
              ? DateTime.fromMillisecondsSinceEpoch(at.toInt())
              : DateTime.now(),
        ));
      }
      replaceAll(list);
    } catch (_) {
      // 老版本 App / 扩展没跑过：读不到就不显示，不打扰。
    }
  }

  /// 整体替换（用于从共享存储加载）。
  static void replaceAll(List<ProbeRecord> list) {
    _items
      ..clear()
      ..addAll(list);
    if (_items.length > maxItems) {
      _items.removeRange(maxItems, _items.length);
    }
    _total = _items.length;
    _reachable = _items.where((r) => r.ok).length;
    revision.value++;
  }

  static void clear() {
    _items.clear();
    _total = 0;
    _reachable = 0;
    revision.value++;
    // 清空要立刻落盘，否则 3 秒内的下一批 add 会把旧数据又写回去。
    _persistTimer?.cancel();
    _persistTimer = null;
    unawaited(_persist());
  }
}
