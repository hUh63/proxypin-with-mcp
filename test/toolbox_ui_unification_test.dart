// 老式 UI 页面统一到工具基座（ToolActionBar / ToolPillTabs / ToolSectionCard）
// 的结构守卫测试：不启动 Flutter 引擎，只读源码断言改造约束不被回退。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String _src(String path) => File(path).readAsStringSync();

void main() {
  const timestampPath = 'lib/ui/toolbox/timestamp.dart';
  const encoderPath = 'lib/ui/toolbox/encoder.dart';
  const hashPath = 'lib/ui/toolbox/hash_page.dart';
  const devToolsPath = 'lib/ui/toolbox/dev_tools.dart';
  const netToolsPath = 'lib/ui/toolbox/net_tools.dart';
  const logViewerPath = 'lib/ui/component/log_viewer_page.dart';

  const allPaths = [
    timestampPath,
    encoderPath,
    hashPath,
    devToolsPath,
    netToolsPath,
    logViewerPath,
  ];

  group('时间戳页：定时器必须可关、时间显示局部重建', () {
    test('Timer 持有引用并在 dispose 中 cancel', () {
      final src = _src(timestampPath);
      expect(src.contains('Timer? _ticker;'), isTrue, reason: '应保留 Timer 字段引用');
      expect(src.contains('_ticker = Timer.periodic('), isTrue, reason: '定时器应赋值给字段');
      expect(src.contains('_ticker?.cancel()'), isTrue, reason: 'dispose 必须 cancel 定时器');
    });

    test('当前时间戳走 ValueNotifier 局部重建', () {
      final src = _src(timestampPath);
      expect(src.contains('ValueNotifier<String>'), isTrue);
      expect(src.contains('ValueListenableBuilder'), isTrue);
      expect(src.contains('ToolActionBar'), isTrue);
      expect(src.contains('ToolSectionCard'), isTrue);
    });
  });

  group('老 TabBar 页面已统一为 ToolPillTabs + ToolActionBar + ToolSectionCard', () {
    for (final path in [encoderPath, hashPath, devToolsPath, netToolsPath]) {
      test('$path 不再使用 TabBar / TabController', () {
        final src = _src(path);
        expect(src.contains('TabBar('), isFalse, reason: '$path 不应再出现 TabBar');
        expect(src.contains('TabBarView'), isFalse, reason: '$path 不应再出现 TabBarView');
        expect(src.contains('TabController'), isFalse, reason: '$path 不应再声明 TabController');
      });

      test('$path 使用胶囊切换 + 统一工具条 + 统一卡片', () {
        final src = _src(path);
        expect(src.contains('ToolPillTabs'), isTrue, reason: '$path 应有 ToolPillTabs');
        expect(src.contains('ToolActionBar'), isTrue, reason: '$path 应有 ToolActionBar');
        expect(src.contains('ToolSectionCard'), isTrue, reason: '$path 应有 ToolSectionCard');
        expect(src.contains("component/tool_action_bar.dart"), isTrue, reason: '$path 应导入基座');
      });
    }

    test('hash_page 三个子页共用一份 ToolActionBar', () {
      final src = _src(hashPath);
      expect(RegExp('ToolActionBar\\(').allMatches(src).length, 1, reason: '只应有一条工具条');
      expect(src.contains('ToolPillTabs'), isTrue);
    });

    test('net_tools 五个 Tab 都挂上运行/停止/复制/清空动作', () {
      final src = _src(netToolsPath);
      expect('ToolPillTabs'.allMatches(src).isNotEmpty, isTrue);
      expect(RegExp('ToolActionBar\\(').allMatches(src).length, 5, reason: '5 个 Tab 各一条工具条');
      expect(src.contains('badge:'), isTrue, reason: '耗时/命中用角标呈现');
      expect(src.contains('ToolIcons.copy'), isTrue);
    });
  });

  group('日志页收敛到统一工具条', () {
    test('级别过滤改胶囊、筛选动作进工具条、列表用 builder', () {
      final src = _src(logViewerPath);
      expect(src.contains('FilterChip'), isFalse, reason: '级别过滤不应再用 FilterChip');
      expect(src.contains('ToolPillTabs'), isTrue);
      expect(src.contains('ToolActionBar'), isTrue);
      expect(src.contains('ListView.builder'), isTrue);
      expect(src.contains('PopupMenuButton'), isFalse, reason: '搜索/导出/清除已收敛到工具条');
      expect(src.contains('selected:'), isTrue, reason: '自动滚动/录制用 selected 态');
    });
  });

  group('全量约束', () {
    for (final path in allPaths) {
      test('$path 不写死颜色常量', () {
        expect(_src(path).contains('Colors.'), isFalse, reason: '$path 应统一使用 colorScheme');
      });
    }

    test('时间戳页以外不再有裸跑的 Timer.periodic', () {
      for (final path in [encoderPath, hashPath, devToolsPath, netToolsPath]) {
        expect(_src(path).contains('Timer.periodic'), isFalse, reason: '$path 不应有裸定时器');
      }
    });
  });
}
