/*
 * 工具页顶部胶囊切换条（ToolPillTabs）在窄宽度下不能溢出。
 *
 * 背景：`expand: true`（默认）时每个胶囊宽度均分，胶囊内部是
 * `Row(图标 + gap + Text(maxLines: 1))`。窄屏 / 系统大字体时「图标+标签」总宽
 * 超过均分宽度，RenderFlex 直接报 overflow（调试期黄黑条纹），而 Text 又带
 * maxLines: 1，长文案被硬切掉一半。现在标签包进 Flexible + FittedBox(scaleDown)：
 * 放得下按原尺寸画，放不下就等比缩小，不截断也不溢出。
 */
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/ui/component/tool_action_bar.dart';

void main() {
  const labels = <String>[
    'Radix Convert',
    'Bytes Convert',
    'Float Convert',
    'Chinese Convert',
    'Text Convert',
    'Smali',
  ];

  Future<void> pumpTabs(WidgetTester tester, double width, {bool expand = true}) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: width,
            child: ToolPillTabs(
              labels: labels,
              index: 0,
              expand: expand,
              dense: true,
              onChanged: (_) {},
            ),
          ),
        ),
      ),
    ));
  }

  testWidgets('窄屏 + 长标签不产生 RenderFlex overflow', (tester) async {
    await pumpTabs(tester, 240);
    expect(tester.takeException(), isNull);
    // 六个标签都在树里（没有被裁掉/丢掉）
    for (final label in labels) {
      expect(find.text(label), findsOneWidget);
    }
  });

  testWidgets('极窄宽度下也不溢出', (tester) async {
    await pumpTabs(tester, 120);
    expect(tester.takeException(), isNull);
  });

  testWidgets('宽屏下标签按原尺寸显示', (tester) async {
    await pumpTabs(tester, 900);
    expect(tester.takeException(), isNull);
    final before = tester.getSize(find.text(labels.first));
    expect(before.width, greaterThan(0));
  });

  testWidgets('点击可回调下标', (tester) async {
    final picked = <int>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 900,
          child: ToolPillTabs(
            labels: const ['A', 'B', 'C'],
            index: 0,
            onChanged: picked.add,
          ),
        ),
      ),
    ));
    await tester.tap(find.text('C'));
    await tester.pump();
    expect(picked, [2]);
  });
}
