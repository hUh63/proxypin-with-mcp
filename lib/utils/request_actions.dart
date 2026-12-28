import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 自定义动作类型（issue #1061）：
///  - script      ：内嵌 JS 脚本（onAction(context, request)）
///  - webhook     ：把请求摘要 / 模板推送到指定 URL（飞书/钉钉/企业微信…）
///  - replayProxy ：通过指定的上游代理重放这条请求（不动全局外部代理设置）
enum RequestActionType { script, webhook, replayProxy }

/// 请求列表「自定义动作」（issue #1061）：
/// 用户配置一个动作，长按/右键任意抓到的请求即可手动触发。
class RequestAction {
  final String id;
  String name;
  RequestActionType type;
  String script;
  String endpoint;
  String method;
  String headersText;
  String bodyTemplate;
  bool enabled;

  RequestAction({
    String? id,
    required this.name,
    this.type = RequestActionType.script,
    this.script = '',
    this.endpoint = '',
    this.method = 'POST',
    this.headersText = '',
    this.bodyTemplate = '',
    this.enabled = true,
  }) : id = id ?? newId();

  static String newId() => '${DateTime.now().microsecondsSinceEpoch}';

  factory RequestAction.fromJson(Map json) {
    final typeName = '${json['type'] ?? ''}'.trim();
    final type = RequestActionType.values.firstWhere(
      (e) => e.name == typeName,
      orElse: () => RequestActionType.script,
    );
    final method = '${json['method'] ?? 'POST'}'.trim();
    return RequestAction(
      id: json['id']?.toString(),
      name: json['name']?.toString() ?? '',
      type: type,
      script: json['script']?.toString() ?? '',
      endpoint: json['endpoint']?.toString() ?? '',
      method: method.isEmpty ? 'POST' : method,
      headersText: json['headersText']?.toString() ?? '',
      bodyTemplate: json['bodyTemplate']?.toString() ?? '',
      enabled: json['enabled'] != false,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'name': name,
      'type': type.name,
      'script': script,
      'endpoint': endpoint,
      'method': method,
      'headersText': headersText,
      'bodyTemplate': bodyTemplate,
      'enabled': enabled,
    };
  }

  RequestAction copyWith({
    String? name,
    RequestActionType? type,
    String? script,
    String? endpoint,
    String? method,
    String? headersText,
    String? bodyTemplate,
    bool? enabled,
  }) {
    return RequestAction(
      id: id,
      name: name ?? this.name,
      type: type ?? this.type,
      script: script ?? this.script,
      endpoint: endpoint ?? this.endpoint,
      method: method ?? this.method,
      headersText: headersText ?? this.headersText,
      bodyTemplate: bodyTemplate ?? this.bodyTemplate,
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
