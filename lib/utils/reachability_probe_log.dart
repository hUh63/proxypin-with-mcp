import 'package:flutter/foundation.dart';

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
  }

  static void clear() {
    _items.clear();
    _total = 0;
    _reachable = 0;
    revision.value++;
  }
}
