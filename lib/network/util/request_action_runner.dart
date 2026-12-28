import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_js/flutter_js.dart';
import 'package:proxypin/network/components/js/script_engine.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/http/http_headers.dart' as http_headers;
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/utils/curl.dart';
import 'package:proxypin/utils/request_actions.dart';

/// 一次自定义动作的执行结果（console 日志 + 返回值/错误）。
class RequestActionResult {
  final bool ok;
  final List<String> logs;
  final String? output;
  final String? error;

  const RequestActionResult({required this.ok, this.logs = const [], this.output, this.error});

  Map<String, dynamic> toJson() => {
        'ok': ok,
        'logs': logs,
        if (output != null) 'output': output,
        if (error != null) 'error': error,
      };
}

/// 把抓到的请求喂给用户自定义动作并执行（issue #1061）。
class RequestActionRunner {
  static const Duration timeout = Duration(seconds: 20);

  static Future<RequestActionResult> run(RequestAction action, HttpRequest request) async {
    switch (action.type) {
      case RequestActionType.script:
        return _runScript(action, request);
      case RequestActionType.webhook:
        return _runWebhook(action, request);
      case RequestActionType.replayProxy:
        return _runReplayProxy(action, request);
    }
  }

  static Future<RequestActionResult> _runScript(RequestAction action, HttpRequest request) async {
    final logs = <String>[];
    JavascriptRuntime? rt;
    try {
      final jsRequest = jsonEncode(await JavaScriptEngine.convertJsRequest(request));
      final ctx = jsonEncode({
        'scriptName': action.name,
        'os': Platform.operatingSystem,
        'requestId': request.requestId,
      });
      rt = await JavaScriptEngine.getJavaScript(consoleLog: (dynamic args) => _collectLog(args, logs));
      final script = action.script;
      final body = "var request = $jsRequest, context = $ctx;\n$script\n"
          ";(typeof onAction === 'function' ? onAction(context, request) : "
          "(typeof onRequest === 'function' ? onRequest(context, request) : undefined))";
      final jsResult = await rt.evaluateAsync(body).timeout(timeout);
      final result = await JavaScriptEngine.jsResultResolve(rt, jsResult);
      String? output;
      if (result != null) {
        try {
          output = result is String ? result : jsonEncode(result);
        } catch (_) {
          output = '$result';
        }
      }
      return RequestActionResult(ok: true, logs: logs, output: output);
    } on TimeoutException {
      return RequestActionResult(ok: false, logs: logs, error: 'timeout after ${timeout.inSeconds}s');
    } catch (e, s) {
      logger.w('custom request action "${action.name}" failed', error: e, stackTrace: s);
      return RequestActionResult(ok: false, logs: logs, error: '$e');
    } finally {
      try {
        rt?.dispose();
      } catch (_) {}
    }
  }

  static Future<RequestActionResult> _runWebhook(RequestAction action, HttpRequest request) async {
    final logs = <String>[];
    final uri = Uri.tryParse(action.endpoint.trim());
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return RequestActionResult(ok: false, logs: logs, error: 'invalid webhook url');
    }
    final method = action.method.trim().isEmpty ? 'POST' : action.method.trim().toUpperCase();
    final client = HttpClient()
      ..findProxy = ((_) => 'DIRECT')
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final ioReq = await client.openUrl(method, uri);
      ioReq.headers.set(HttpHeaders.userAgentHeader, 'ProxyPin-RequestAction');
      final extra = parseHeaders(action.headersText);
      var hasContentType = false;
      extra.forEach((k, v) {
        if (k.toLowerCase() == 'content-type') hasContentType = true;
        ioReq.headers.set(k, v);
      });
      final bodyText = renderTemplate(action, request);
      if (!hasContentType && bodyText.trim().isNotEmpty) {
        ioReq.headers.contentType = ContentType.json;
      }
      if (bodyText.isNotEmpty) ioReq.add(utf8.encode(bodyText));
      final resp = await ioReq.close().timeout(timeout);
      final status = resp.statusCode;
      await resp.drain<void>();
      logs.add('$method ${uri.toString()} → HTTP $status');
      final ok = status >= 200 && status < 400;
      return RequestActionResult(ok: ok, logs: logs, output: 'HTTP $status', error: ok ? null : 'HTTP $status');
    } on TimeoutException {
      return RequestActionResult(ok: false, logs: logs, error: 'timeout after ${timeout.inSeconds}s');
    } catch (e, s) {
      logger.w('custom request action webhook "${action.name}" failed', error: e, stackTrace: s);
      return RequestActionResult(ok: false, logs: logs, error: '$e');
    } finally {
      client.close(force: true);
    }
  }

  static Future<RequestActionResult> _runReplayProxy(RequestAction action, HttpRequest request) async {
    final logs = <String>[];
    final addr = action.endpoint.trim();
    if (!addr.contains(':') || addr.startsWith(':')) {
      return RequestActionResult(ok: false, logs: logs, error: 'invalid proxy address');
    }
    final uri = Uri.tryParse(request.requestUrl);
    if (uri == null) {
      return RequestActionResult(ok: false, logs: logs, error: 'invalid request url');
    }
    final client = HttpClient()
      ..findProxy = ((_) => 'PROXY $addr')
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final ioReq = await client.openUrl(request.methodLabel, uri);
      request.headers.forEach((name, values) {
        final lower = name.toLowerCase();
        if (lower == 'content-length' ||
            lower == 'transfer-encoding' ||
            lower == 'connection' ||
            lower == 'proxy-connection' ||
            lower == 'host') {
          return;
        }
        for (final v in values) {
          ioReq.headers.add(name, v);
        }
      });
      final body = request.body;
      if (body != null && body.isNotEmpty) ioReq.add(body);
      final resp = await ioReq.close().timeout(timeout);
      final status = resp.statusCode;
      await resp.drain<void>();
      logs.add('${request.methodLabel} ${request.requestUrl} → HTTP $status (via $addr)');
      return RequestActionResult(ok: status > 0, logs: logs, output: 'HTTP $status');
    } on TimeoutException {
      return RequestActionResult(ok: false, logs: logs, error: 'timeout after ${timeout.inSeconds}s');
    } catch (e, s) {
      logger.w('custom request action replay-proxy "${action.name}" failed', error: e, stackTrace: s);
      return RequestActionResult(ok: false, logs: logs, error: '$e');
    } finally {
      client.close(force: true);
    }
  }

  /// 解析 "Key: Value" 行（# 开头忽略）。
  static Map<String, String> parseHeaders(String text) {
    final result = <String, String>{};
    for (final raw in text.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final idx = line.indexOf(':');
      if (idx <= 0) continue;
      final key = line.substring(0, idx).trim();
      final value = line.substring(idx + 1).trim();
      if (key.isNotEmpty) result[key] = value;
    }
    return result;
  }

  static Map<String, dynamic> _headersToMap(http_headers.HttpHeaders headers) {
    final map = <String, dynamic>{};
    headers.forEach((name, values) {
      map[name] = values.length == 1 ? values.first : List<String>.of(values);
    });
    return map;
  }

  /// 用请求数据渲染 webhook 模板；模板为空时输出默认 JSON 摘要。
  static String renderTemplate(RequestAction action, HttpRequest request) {
    final requestMap = <String, dynamic>{
      'method': request.methodLabel,
      'url': request.requestUrl,
      'headers': _headersToMap(request.headers),
      'body': request.bodyAsString,
    };
    final resp = request.response;
    final responseMap = resp == null
        ? null
        : <String, dynamic>{
            'statusCode': resp.status.code,
            'headers': _headersToMap(resp.headers),
            'body': resp.bodyAsString,
          };
    final requestText = jsonEncode(requestMap);
    final responseText = responseMap == null ? '' : jsonEncode(responseMap);
    final tpl = action.bodyTemplate;
    if (tpl.trim().isEmpty) {
      return jsonEncode({
        'action': action.name,
        'request': requestMap,
        'response': responseMap,
      });
    }
    String curl = '';
    try {
      curl = curlRequest(request);
    } catch (_) {}
    return tpl
        .replaceAll('{{url}}', request.requestUrl)
        .replaceAll('{{method}}', request.methodLabel)
        .replaceAll('{{curl}}', curl)
        .replaceAll('{{request}}', requestText)
        .replaceAll('{{response}}', responseText.isEmpty ? 'null' : responseText)
        .replaceAll('{{name}}', action.name);
  }

  /// console 回调参数形如 [level, a, b, ...]，去掉首项 level 后拼成一行。
  static dynamic _collectLog(dynamic args, List<String> logs) {
    try {
      if (args is List) {
        final list = List<dynamic>.from(args);
        if (list.isNotEmpty) list.removeAt(0);
        logs.add(list.join(' '));
      } else {
        logs.add('$args');
      }
    } catch (_) {}
    return null;
  }
}
