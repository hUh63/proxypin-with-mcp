/// 批量重命名的模板展开（纯 Dart，无第三方依赖，可单测）。
///
/// 模板变量（照 MT 管理器的习惯）：
/// - `{P}` 原名（去掉最后一个扩展名），`abc.txt` → `abc`
/// - `{S}` 扩展名（含点），`abc.txt` → `.txt`；没有扩展名时是空串
/// - `{F}` 完整原名（含扩展名）
/// - `{N}` / `{zN}` 递增序号：其中的数字 N 是**起始值**，第 i 个文档取 `N + i`；
///   带 `z` 的至少补到两位（`{z8}` → 08、09、10，`{z2}` → 02、03）
/// - `{T}` 时间，按 [timePattern] 格式化
///
/// 认不出的 `{...}` 原样保留。
class RenameTemplate {
  const RenameTemplate._();

  static const String defaultPattern = '{P}{S}';
  static const String defaultTimePattern = 'yyyy-MM-dd_HH-mm-ss';

  /// 组 1 = 整个标记体（`P` / `1` / `z2`），组 2 = 数字部分（没有就是 null）。
  static final RegExp _token = RegExp(r'\{([A-Za-z]?(\d+)|[A-Za-z])\}');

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

  // ---------- 时间格式化 ----------
  //
  // 不用 intl：DateFormat 在某些 locale 数据没初始化时直接抛
  // （纯 Dart 单测里就是这种情况），而这里只需要几个固定英文词表。

  static const List<String> _monthShort = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  static const List<String> _monthLong = [
    'January', 'February', 'March', 'April', 'May', 'June', 'July', 'August',
    'September', 'October', 'November', 'December',
  ];
  static const List<String> _weekShort = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
  static const List<String> _weekLong = [
    'Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday',
  ];

  /// 时间格式化：支持 y/M/d/H/h/m/s/S/a/E/Q/z/Z 这几类标记，其余字符原样输出。
  static String formatTime(DateTime time, String pattern) {
    final p = pattern.trim().isEmpty ? defaultTimePattern : pattern.trim();
    final buf = StringBuffer();
    var i = 0;
    while (i < p.length) {
      final ch = p.codeUnitAt(i);
      final isLetter = (ch >= 0x41 && ch <= 0x5A) || (ch >= 0x61 && ch <= 0x7A);
      if (!isLetter) {
        buf.writeCharCode(ch);
        i++;
        continue;
      }
      final start = i;
      while (i < p.length && p.codeUnitAt(i) == ch) {
        i++;
      }
      buf.write(_renderToken(String.fromCharCode(ch), i - start, time));
    }
    return buf.toString();
  }

  static String _renderToken(String ch, int n, DateTime t) {
    switch (ch) {
      case 'y':
        return n <= 2
            ? (t.year % 100).toString().padLeft(2, '0')
            : t.year.toString().padLeft(4, '0');
      case 'M':
        if (n >= 4) return _monthLong[t.month - 1];
        if (n == 3) return _monthShort[t.month - 1];
        return n == 2 ? t.month.toString().padLeft(2, '0') : '${t.month}';
      case 'd':
        return n == 2 ? t.day.toString().padLeft(2, '0') : '${t.day}';
      case 'H':
        return n == 2 ? t.hour.toString().padLeft(2, '0') : '${t.hour}';
      case 'h':
        final h12 = t.hour % 12 == 0 ? 12 : t.hour % 12;
        return n == 2 ? h12.toString().padLeft(2, '0') : '$h12';
      case 'm':
        return n == 2 ? t.minute.toString().padLeft(2, '0') : '${t.minute}';
      case 's':
        return n == 2 ? t.second.toString().padLeft(2, '0') : '${t.second}';
      case 'S':
        final ms = t.millisecond.toString().padLeft(3, '0');
        return ms.substring(0, n < 1 ? 1 : (n > 3 ? 3 : n));
      case 'a':
        return t.hour < 12 ? 'AM' : 'PM';
      case 'E':
        return n >= 4 ? _weekLong[t.weekday % 7] : _weekShort[t.weekday % 7];
      case 'Q':
        final q = ((t.month - 1) ~/ 3) + 1;
        return n >= 3 ? 'Q$q' : '$q';
      case 'z':
        return t.timeZoneName;
      case 'Z':
        final off = t.timeZoneOffset;
        final sign = off.isNegative ? '-' : '+';
        final abs = off.abs();
        final hh = abs.inHours.toString().padLeft(2, '0');
        final mm = (abs.inMinutes % 60).toString().padLeft(2, '0');
        return n >= 3 ? '$sign$hh:$mm' : '$sign$hh$mm';
    }
    return ch * n;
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
