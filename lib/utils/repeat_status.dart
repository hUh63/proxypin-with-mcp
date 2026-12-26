import 'dart:io';

/// 「自定义重放 - 收到指定状态码自动停止」(upstream #1071) 的纯函数工具。
///
/// 规则文本用逗号/分号/空白分隔，支持：
/// - 精确状态码：`200`
/// - 整百通配：`2xx`（200-299）、`4xx`、`5xx`
/// - 区间：`200-299`
/// - `*`：任意响应
/// 空字符串 / 全是空 token → 不启用。
const String kRepeatStopStatusKey = 'stopStatus';

bool repeatStopStatusEnabled(String raw) => raw.trim().isNotEmpty;

/// [statusCode] 是否命中 [raw] 里的自动停止规则。
bool repeatStopStatusMatches(String raw, int statusCode) {
  for (final token in raw.split(RegExp(r'[,;\s，；、]+'))) {
    final t = token.trim().toLowerCase();
    if (t.isEmpty) continue;
    if (t == '*') return true;
    if (t.length == 3 && _isDigits(t)) {
      if (int.parse(t) == statusCode) return true;
      continue;
    }
    if (t.length == 3 && _isDigits(t.substring(0, 1)) && t.endsWith('xx')) {
      if (statusCode ~/ 100 == int.parse(t[0])) return true;
      continue;
    }
    final dash = t.indexOf('-');
    if (dash > 0 && dash < t.length - 1) {
      final a = int.tryParse(t.substring(0, dash));
      final b = int.tryParse(t.substring(dash + 1));
      if (a != null && b != null && statusCode >= a && statusCode <= b) return true;
    }
  }
  return false;
}

bool _isDigits(String s) {
  for (final c in s.codeUnits) {
    if (c < 0x30 || c > 0x39) return false;
  }
  return true;
}

/// 从一次重放的返回值里取 HTTP 状态码；取不到（回调没返回响应）返回 null。
///
/// 重放回调因调用点不同可能返回 `HttpResponse` / `HttpResponse?` / `Future<int>` / void，
/// 都宽容处理；`HttpStatus` 之类的对象暂不识别（按取不到处理）。
int? repeatStatusCodeOf(Object? result) {
  if (result == null) return null;
  if (result is int) return result;
  try {
    final dynamic d = result;
    final dynamic status = d.status;
    if (status != null) {
      final dynamic code = status.code;
      if (code is int) return code;
    }
  } catch (_) {}
  return null;
}
