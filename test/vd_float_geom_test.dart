/*
 * 悬浮小窗几何夹取（纯函数）：小屏 / 分屏 / 折叠屏半屏 / 横屏浮窗时
 * 「上界 = 屏幕宽 - 16」这类表达式可能小于下界，`num.clamp` 会直接抛
 * ArgumentError（整棵 OverlayEntry 构建失败 = 红屏）。
 */
import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/ui/mobile/setting/vd_float_window.dart';

void main() {
  test('区间正常时与 clamp 等价', () {
    expect(clampVdFloatValue(10, 0, 100), 10);
    expect(clampVdFloatValue(-5, 0, 100), 0);
    expect(clampVdFloatValue(150, 0, 100), 100);
    expect(clampVdFloatValue(0, 0, 0), 0);
  });

  test('上界小于下界（窄屏 / 横屏）时按下界，不抛 ArgumentError', () {
    // 以前的写法：(_resizeBaseW).clamp(140.0, screen.width - 16)
    expect(clampVdFloatValue(200, 140, 100), 140);
    expect(clampVdFloatValue(120, 140, 100), 140);
    // 同一批表达式的实际取值：screen.height 只有 260（横屏浮窗）时 260 - 120 = 140 < 160
    expect(clampVdFloatValue(330, 160, 140), 160);
  });

  test('最小值以上的正常值不被抬高', () {
    expect(clampVdFloatValue(300, 140, 600), 300);
  });
}
