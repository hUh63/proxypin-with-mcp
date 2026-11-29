import 'package:intl/intl.dart';

/// 批量重命名的模板展开（纯 Dart，可单测）。
///
/// 模板变量（照 MT 管理器的习惯）：
/// - `{P}` 原名（去掉最后一个扩展名），`abc.txt` → `abc`
/// - `{S}` 扩展名（含点），`abc.txt` → `.txt`；没有扩展名时是空串
/// - `{F}` 完整原名（含扩展名）
/// - `{N}` / `{zN}` 递增序号：其中的数字 N 是**起始值**，第 i 个文档取 `N + i`；
///   带 `z` 的至少补到两位（`{z8}` → 08、09、10，`{z2}` → 02、03）
/// - `{T}` 时间，按 [timePattern] 格式化
///
/// 认不出的 `{...}` 原样保留（模板里写成 `{{` 也一样，不做转义处理）。
class RenameTemplate {
  const RenameTemplate._();

  static const String defaultPattern = '{P}{S}';
  static const String defaultTimePattern = 'yyyy-MM-dd_HH-mm-ss';

  static final RegExp _token = RegExp(r'\{([A-Za-z](\d+)?)\}');

  /// 把一份模板套到一个文件名上。
  static String expand(
    String template, {
    required String name,
    int index = 0,
    DateTime? time,
    String timePattern = defaultTimePattern,
  }) {
    final dot = name.lastIndexOf('.');
    // `.env` 这种以点开头的名字，点不算扩展名分隔符。
    final hasExt = dot > 0 && dot < name.length - 1;
    final base = hasExt ? name.substring(0, dot) : name;
    final ext = hasExt ? name.substring(dot) : '';
    final t = time ?? DateTime.now();

    return template.replaceAllMapped(_token, (m) {
      final body = m.group(1)!;
      final digits = m.group(2);
      if (digits != null) {
        // {N} 从 N 开始递增；{zN} 同上但至少补到两位（8 → 08、09、10）。
        final start = int.tryParse(digits) ?? 0;
        final value = start + index;
        if (body.toLowerCase().startsWith('z')) {
          final width = digits.length < 2 ? 2 : digits.length;
          return value.toString().padLeft(width, '0');
        }
        return '$value';
      }
      switch (body) {
        case 'P':
          return base;
        case 'S':
          return ext;
        case 'F':
          return name;
        case 'T':
          return formatTime(t, timePattern);
      }
      return m.group(0)!;
    });
  }

  /// 批量改名时叠加的「查找 / 替换」，正则模式下替换串支持 `$1` 这类分组引用。
  ///
  /// 正则非法时抛 [FormatException]，调用方应先校验再批量应用。
  static String applyReplace(
    String text,
    String find,
    String replace, {
    bool regex = false,
  }) {
    if (find.isEmpty) return text;
    if (regex) {
      final re = RegExp(find);
      return text.replaceAllMapped(re, (m) => _expandGroups(replace, m));
    }
    return text.replaceAll(find, replace);
  }

  static String _expandGroups(String replace, Match m) {
    if (!replace.contains(r'$')) return replace;
    return replace.replaceAllMapped(RegExp(r'\$(\d+)|\$\{(\d+)\}'), (g) {
      final n = int.tryParse(g.group(1) ?? g.group(2) ?? '');
      if (n == null || n > m.groupCount) return '';
      return m.group(n) ?? '';
    });
  }

  /// 时间格式化：走 intl，pattern 非法时退回原文而不是抛异常。
  static String formatTime(DateTime time, String pattern) {
    final p = pattern.trim().isEmpty ? defaultTimePattern : pattern.trim();
    try {
      return DateFormat(p, 'en').format(time);
    } catch (_) {
      return DateFormat(defaultTimePattern, 'en').format(time);
    }
  }

  /// 文件名里不允许出现的字符（跨平台取最严的一套）。
  static final RegExp illegalChars = RegExp(r'[\\/:*?"<>|\x00-\x1F]');

  /// 名字是否可用：非空、不含非法字符、不是 `.` / `..`。
  static String? validate(String name) {
    final n = name.trim();
    if (n.isEmpty) return 'empty';
    if (n == '.' || n == '..') return 'illegal';
    if (illegalChars.hasMatch(n)) return 'illegal';
    if (n.length > 240) return 'tooLong';
    return null;
  }
}
