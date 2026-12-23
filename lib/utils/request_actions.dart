import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 请求列表「自定义动作」（issue #1061）：
/// 用户配置一段 JS 脚本，长按/右键任意抓到的请求即可手动触发，
/// 脚本里能拿到 `request` 对象（url/method/headers/body）与 `context`，
/// 可用内置 fetch / console / clearRequests 等 API 做二次处理（推 Webhook、导出、签名…）。
class RequestAction {
  final String id;
  String name;
  String script;
  bool enabled;

  RequestAction({String? id, required this.name, required this.script, this.enabled = true})
      : id = id ?? newId();

  static String newId() => '${DateTime.now().microsecondsSinceEpoch}';

  factory RequestAction.fromJson(Map json) {
    return RequestAction(
      id: json['id']?.toString(),
      name: json['name']?.toString() ?? '',
      script: json['script']?.toString() ?? '',
      enabled: json['enabled'] != false,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'name': name,
      'script': script,
      'enabled': enabled,
    };
  }

  RequestAction copyWith({String? name, String? script, bool? enabled}) {
    return RequestAction(
      id: id,
      name: name ?? this.name,
      script: script ?? this.script,
      enabled: enabled ?? this.enabled,
    );
  }
}

/// 自定义动作的持久化（SharedPreferencesAsync，单键 JSON 数组，坏数据逐条容错）。
class RequestActionStore {
  static const String storageKey = 'request_actions_v1';

  static const String defaultScript = '''// 在请求列表里点「自定义动作」时手动执行；可用变量 request / context
// 可用 API：fetch(url, options)、console.log(...)、clearRequests()、require(url) 等
function onAction(context, request) {
  console.log(request.method, request.url);
  // 例：把请求信息推送到 Webhook
  // fetch('https://example.com/hook', {
  //   method: 'POST',
  //   headers: {'Content-Type': 'application/json'},
  //   body: JSON.stringify({url: request.url, method: request.method}),
  // });
  return { url: request.url, method: request.method };
}
''';

  static Future<List<RequestAction>> load() async {
    try {
      final raw = await SharedPreferencesAsync().getString(storageKey);
      if (raw == null || raw.isEmpty) return <RequestAction>[];
      final data = jsonDecode(raw);
      if (data is! List) return <RequestAction>[];
      final out = <RequestAction>[];
      for (final item in data) {
        if (item is Map) {
          try {
            out.add(RequestAction.fromJson(item));
          } catch (_) {}
        }
      }
      return out;
    } catch (_) {
      return <RequestAction>[];
    }
  }

  static Future<void> save(List<RequestAction> actions) async {
    try {
      await SharedPreferencesAsync()
          .setString(storageKey, jsonEncode(actions.map((e) => e.toJson()).toList()));
    } catch (_) {}
  }
}
