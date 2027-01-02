import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/ui/component/mcp_tool_groups.dart';

/// `groupMcpTools` 的纯逻辑口径（不依赖 Flutter 渲染）。
///
/// 分组函数是设置页「边打字边过滤」的热路径：分组前缀正则已经是模块级常量，
/// 这里锁住它的匹配语义，避免以后又被塞回循环里或者改坏前缀规则。
void main() {
  Map<String, dynamic> tool(String name, String description) => {
        'name': name,
        'description': description,
      };

  test('按描述里的 [group] 前缀分组并按组名排序', () {
    final groups = groupMcpTools([
      tool('a', '[rules] 查看规则'),
      tool('b', '[capture] 开始抓包'),
      tool('c', '[analyze] 分析流量'),
    ]);
    expect(groups.map((g) => g.name).toList(), ['analyze', 'capture', 'rules']);
    expect(groups.first.tools.single['name'], 'c');
  });

  test('组内保持原始顺序', () {
    final groups = groupMcpTools([
      tool('z', '[rules] 第一条'),
      tool('a', '[rules] 第二条'),
    ]);
    expect(groups.single.tools.map((t) => t['name']).toList(), ['z', 'a']);
  });

  test('没有前缀或前缀不是小写字母下划线时归到 other', () {
    final groups = groupMcpTools([
      tool('a', '没有分组'),
      tool('b', '[Bad] 大写不算'),
      tool('c', ''),
    ]);
    expect(groups.single.name, 'other');
    expect(groups.single.tools.length, 3);
  });

  test('query 命中 name / note / description 任一即可', () {
    final tools = [
      tool('capture_start', '[capture] 开始抓包'),
      tool('rules_list', '[rules] 查看规则'),
    ];
    expect(groupMcpTools(tools, query: 'CAPTURE').single.tools.single['name'], 'capture_start');
    expect(groupMcpTools(tools, query: '查看规则').single.tools.single['name'], 'rules_list');
    expect(
      groupMcpTools(tools, query: '抓包宝').isEmpty, // 中文备注靠 noteOf 参与匹配
      isTrue,
    );
    expect(
      groupMcpTools(tools, query: '抓包宝', noteOf: (n) => n == 'capture_start' ? '抓包宝典' : '').single.tools.single['name'],
      'capture_start',
    );
  });

  test('query 首尾空白被忽略，全空白等于不过滤', () {
    final tools = [tool('a', '[rules] x'), tool('b', '[capture] y')];
    expect(groupMcpTools(tools, query: '   ').length, 2);
    expect(groupMcpTools(tools, query: '  rules  ').single.name, 'rules');
  });

  test('空工具表返回空列表', () {
    expect(groupMcpTools(const []).isEmpty, isTrue);
  });
}
