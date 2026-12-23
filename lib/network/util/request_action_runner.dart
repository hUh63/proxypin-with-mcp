import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_js/flutter_js.dart';
import 'package:proxypin/network/components/js/script_engine.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/util/logger.dart';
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

/// 把抓到的请求喂给用户自定义 JS 动作并执行（issue #1061）。
class RequestActionRunner {
  static const Duration timeout = Duration(seconds: 20);

  static Future<RequestActionResult> run(RequestAction action, HttpRequest request) async {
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
