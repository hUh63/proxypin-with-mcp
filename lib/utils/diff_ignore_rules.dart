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
