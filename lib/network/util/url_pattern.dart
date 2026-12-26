import 'package:proxypin/network/util/logger.dart';

/// Shared URL wildcard-to-regex conversion utilities.
///
/// Many rule classes (rewrite, map, block, hosts, script, report-server, host-filter)
/// convert user-facing wildcard patterns (`*`, `?`) into [RegExp].
/// This file centralises that logic so changes to escaping or expansion
/// only need to happen in one place.
class UrlPattern {
  UrlPattern._();

  /// 永不匹配的正则。用户规则非法时的统一降级目标：
  /// 「这条规则不生效」远好过「在请求热路径上抛异常」。
  static final RegExp never = RegExp(r'(?!)');

  /// Convert a user-facing wildcard [pattern] to a [RegExp].
  ///
  /// `*` is expanded to `.*` and the first literal `?` is escaped to `\?`.
  /// 前缀 `re:` 表示用户写的就是正则（上游 #1056：需要精确路径 / 只匹配 /api/ 而不影响
  /// /api/others 这类诉求时，通配符表达不了，正则才能写清楚）。
  static const String regexPrefix = 're:';

  static bool isRegexPattern(String pattern) => pattern.startsWith(regexPrefix);

  static RegExp toRegExp(String pattern) {
    try {
      if (isRegexPattern(pattern)) {
        return RegExp(pattern.substring(regexPrefix.length));
      }
      return RegExp(toRegExpString(pattern));
    } catch (e) {
      // 同 toHostRegExp：非法规则退化为永不匹配，不要在请求路径上抛。
      logger.w('非法的 URL 匹配规则，按永不匹配处理: $pattern', error: e);
      return never;
    }
  }

  /// Return the regex source string for a wildcard [pattern]
  /// without wrapping it in [RegExp] — useful when callers
  /// need to cache or compare the raw string.
  static String toRegExpString(String pattern) {
    // 注意必须 replaceAll：旧实现只转义**第一个** `?`，规则里再出现问号
    // （`example.com/search?a=1&b=2?` 之类手工写的完整 URL）时，第二个 `?`
    // 会留在正则里变成「前一项可选」的量词，匹配结果完全错乱。
    return pattern.replaceAll("*", ".*").replaceAll('?', '\\?');
  }

  /// [toRegExpString] 的逆运算（显示用，上游 c0e2b479）：把存下来的正则源码还原成
  /// 用户写的通配符文本（`.*` → `*`、`\?` → `?`）。`re:` 正则规则原样返回。
  static String toWildcard(String source) {
    if (isRegexPattern(source)) return source;
    return source.replaceAll('.*', '*').replaceAll(r'\?', '?');
  }

  /// Simpler variant used by host / domain matching where only
  /// `*` → `.*` expansion is needed (no `?` escaping).
  static RegExp toHostRegExp(String pattern) {
    if (isRegexPattern(pattern)) {
      try {
        return RegExp(pattern.substring(regexPrefix.length));
      } catch (e) {
        logger.w('非法的 URL 匹配规则，按永不匹配处理: $pattern', error: e);
        return never;
      }
    }
    // 用户手写的规则可能不是合法正则（例如只写了个 `[`）。这里不能抛：
    // 它在每条请求的匹配路径上，抛一次就是一条异常 + 一段日志，且会连带
    // 拖慢整条链路。非法规则退化成「永不匹配」。
    try {
      return RegExp(pattern.replaceAll("*", ".*"));
    } catch (e) {
      logger.w('非法的 URL 匹配规则，按永不匹配处理: $pattern', error: e);
      return never;
    }
  }
}
