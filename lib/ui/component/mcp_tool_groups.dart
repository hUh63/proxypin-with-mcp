/// MCP 工具表的展示分组。
///
/// `McpServer` 会给每条工具描述加一个 `[group] ` 前缀（capture / rules /
/// device / analyze …）。设置页直接拿这个前缀分组，不需要再维护一份
/// 「工具名 → 分组」的映射 —— 工具表变了分组自动跟着变。
library;

class McpToolGroup {
  final String name;
  final List<Map<String, dynamic>> tools;

  const McpToolGroup(this.name, this.tools);
}

/// 工具描述里的 `[group] ` 前缀。提成常量：分组函数是「每次设置页搜索敲一个字
/// 就重新跑一遍」的热路径，原来每个工具都 new 一个 RegExp。
final RegExp _kGroupPrefix = RegExp(r'^\[([a-z_]+)\]');

/// 按 `[group]` 前缀分组（组内保持原顺序），并按组名排序。
///
/// [query] 非空时只保留「名字 / 备注 / 描述」命中的工具；
/// [noteOf] 提供本地化备注（中文名），参与搜索匹配。
List<McpToolGroup> groupMcpTools(
  List<Map<String, dynamic>> tools, {
  String query = '',
  String Function(String name)? noteOf,
}) {
  final q = query.trim().toLowerCase();
  final buckets = <String, List<Map<String, dynamic>>>{};
  for (final t in tools) {
    final name = (t['name'] as String?) ?? '';
    final desc = (t['description'] as String?) ?? '';
    if (q.isNotEmpty &&
        !name.toLowerCase().contains(q) &&
        !(noteOf?.call(name) ?? '').toLowerCase().contains(q) &&
        !desc.toLowerCase().contains(q)) {
      continue;
    }
    final group = _kGroupPrefix.firstMatch(desc)?.group(1) ?? 'other';
    (buckets[group] ??= <Map<String, dynamic>>[]).add(t);
  }
  final keys = buckets.keys.toList()..sort();
  return [for (final k in keys) McpToolGroup(k, buckets[k]!)];
}
