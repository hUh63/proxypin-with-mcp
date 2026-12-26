/// 从选中的文本里提取第一个 http(s) 链接（upstream #1073「在浏览器打开」）。
///
/// - 整个选区去掉首尾空白 / 包裹标点 / 句尾标点后本身就是链接 → 直接返回；
/// - 否则在选区里找第一个 `http(s)://...` 子串；
/// - `www.xxx` 开头的补上 `https://`；
/// 找不到返回 null。
String? extractUrlFromSelection(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return null;
  final direct = _normalizeUrl(s);
  if (direct != null) return direct;
  final m = _httpUrlRe.firstMatch(s);
  if (m != null) {
    // 正则前面的那一位可能是分隔符（空格/中文/冒号…），从 "http" 处截断。
    final hit = m.group(0)!;
    final at = hit.toLowerCase().indexOf('http');
    return _normalizeUrl(at > 0 ? hit.substring(at) : hit);
  }
  final w = _wwwRe.firstMatch(s);
  if (w != null) return _normalizeUrl(w.group(0)!);
  return null;
}

/// 链接主体：不含空白与包裹标点，避免把紧邻的引号/括号/中文标点吞进链接。
final RegExp _httpUrlRe =
    RegExp(r'''(?:^|[^A-Za-z0-9])https?://[^\s"'<>`（）\[\]【】「」『』《》，。；、]+''', caseSensitive: false);
final RegExp _wwwRe = RegExp(r'''www\.[A-Za-z0-9\-._~:/?#\[\]@!$&'()*+,;=%]+''', caseSensitive: false);

const String _leadWrappers = '([{<"\'（「『《【';
const String _trailWrappers = '.,;:!?)]}>\'"。，；：！？、）］」』》】';

/// 规整候选：剥包裹/句尾标点、补 `https://`、校验 scheme + host。
String? _normalizeUrl(String raw) {
  var s = raw.trim();
  var changed = true;
  while (changed) {
    changed = false;
    while (s.isNotEmpty && _leadWrappers.contains(s[0])) {
      s = s.substring(1);
      changed = true;
    }
    while (s.isNotEmpty && _trailWrappers.contains(s[s.length - 1])) {
      s = s.substring(0, s.length - 1);
      changed = true;
    }
  }
  if (s.isEmpty) return null;
  if (s.toLowerCase().startsWith('www.')) s = 'https://$s';
  final uri = Uri.tryParse(s);
  if (uri == null) return null;
  final scheme = uri.scheme.toLowerCase();
  if ((scheme != 'http' && scheme != 'https') || uri.host.isEmpty) return null;
  return s;
}
