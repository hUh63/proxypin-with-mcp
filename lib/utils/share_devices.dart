import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/ui/component/device.dart';

/// 快捷分享（手机 → 电脑 / 手机 → 手机）来源设备的登记表。
///
/// 上游 #1018：电脑在抓手机流量的同时自己也在上网，两种请求混在一起时
/// 用户"不知道关键词只能一个个找"。这里只记录**本次会话里实际收到过**的
/// 设备名，供请求列表的筛选器使用——不做持久化，也不主动扫描局域网。
class ShareDevices {
  /// 本机流量在筛选里的键（空串，和历史数据里没有 shareDevice 的老记录区分开）
  static const String localKey = '';

  /// 推送进来但没带设备名的老客户端
  static const String unknownKey = '?';

  static final Set<String> _seen = <String>{};

  /// 设备集合变化时 +1，UI 可以监听它决定是否显示「来源」筛选段
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  static Set<String> get all => _seen;

  /// 本机设备名（发送给接收端作来源标识）。预热前是 hostname 兜底值。
  static String _localLabel = Platform.localHostname;

  static Future<void>? _warmUp;

  static String get localLabel => _localLabel;

  /// 解析一次真实设备名（手机型号 / 电脑名）。启动时调一次即可，失败保持兜底值。
  static Future<void> warmUp() {
    return _warmUp ??= DeviceUtils.deviceName().then((name) {
      final value = name.trim();
      if (value.isNotEmpty) _localLabel = value;
    }).catchError((Object _) {});
  }

  static bool get isEmpty => _seen.isEmpty;

  /// 收到一条推送时登记设备名
  static void note(String? name) {
    final device = (name ?? '').trim();
    if (device.isEmpty) return;
    if (_seen.add(device)) revision.value++;
  }

  static void clear() {
    if (_seen.isEmpty) return;
    _seen.clear();
    revision.value++;
  }

  /// 取一条请求的来源键：本机 → [localKey]，推送 → 设备名（缺失时 [unknownKey]）
  static String keyOf(HttpRequest request) {
    if (request.attributes['quickShare'] != true) return localKey;
    final device = request.attributes['shareDevice']?.toString().trim();
    return (device == null || device.isEmpty) ? unknownKey : device;
  }

  /// 取一条请求的来源设备名；本机返回 null（界面上不需要显示）
  static String? nameOf(HttpRequest request) {
    final key = keyOf(request);
    if (key == localKey) return null;
    return key;
  }
}
