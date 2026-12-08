/// 把「单条忽略正则」与「多条忽略规则」合成一个 pattern。
///
/// 对比引擎只接受一个 `ignoreLinePattern`，所以多条规则要拼成 `(?:a)|(?:b)`。
/// 这里刻意对每条做独立校验：**坏的那条跳过，好的继续生效** ——
/// 「我加了 3 条规则，其中 1 条打错了就全都不生效」是比「少忽略一条」更糟的体验。
/// 对话框侧已经在添加时校验，这里的容错主要针对手改配置文件的情况。
///
/// 返回 null 表示没有任何可用规则（引擎据此完全跳过这一层判断）。
RegExp? buildIgnorePattern({
  String single = '',
  List<String> rules = const <String>[],
}) {
  final parts = <String>[];
  void addOne(String src) {
    if (src.isEmpty) return;
    try {
      // 先单独编译一次：非法规则在这里就被丢掉，不会污染合成后的整体。
      RegExp(src);
    } catch (_) {
      return;
    }
    // 每条都包一层非捕获组：规则里自带 `|` 时不会把相邻规则「劈开」。
    parts.add('(?:$src)');
  }

  addOne(single);
  for (final r in rules) {
    addOne(r);
  }
  if (parts.isEmpty) return null;
  try {
    return RegExp(parts.join('|'));
  } catch (_) {
    return null;
  }
}


/// 从若干「被忽略的行」反推一条候选正则。
///
/// 典型场景：用户在对比页长按忽略了 5 行，它们都以 `2026-12-08 12:00:0`
/// 开头 —— 他真正想要的就是「忽略以这个前缀开头的行」。这里取最长公共
/// 前缀（≥ 4 字符才算有信息量）生成 `^前缀.*`；前缀不够长时退而看公共后缀；
/// 都不够就返回 null，让用户自己写。
///
/// 返回的是**正则源码**（已转义），可直接放进规则列表。
String? suggestIgnoreRuleFromLines(List<String> lines) {
  final items = [for (final l in lines) if (l.trim().isNotEmpty) l];
  if (items.isEmpty) return null;
  if (items.length == 1) {
    // 只有一行：整行精确匹配（否则单行反推出来的 `^.*$` 会吞掉一切）。
    return '^${RegExp.escape(items.first.trim())}\$';
  }

  final first = items.first;
  var pre = first;
  for (final s in items.skip(1)) {
    var i = 0;
    final max = pre.length < s.length ? pre.length : s.length;
    while (i < max && pre.codeUnitAt(i) == s.codeUnitAt(i)) {
      i++;
    }
    pre = pre.substring(0, i);
    if (pre.isEmpty) break;
  }
  if (pre.length >= 4) {
    return '^${RegExp.escape(pre)}.*';
  }

  var suf = items.first;
  for (final s in items.skip(1)) {
    var i = 0;
    final max = suf.length < s.length ? suf.length : s.length;
    while (i < max &&
        suf.codeUnitAt(suf.length - 1 - i) == s.codeUnitAt(s.length - 1 - i)) {
      i++;
    }
    suf = suf.substring(suf.length - i);
    if (suf.isEmpty) break;
  }
  if (suf.length >= 4) {
    return '.*${RegExp.escape(suf)}\$';
  }
  return null;
}
