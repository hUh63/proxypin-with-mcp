/*
 * 长按选择交互状态机回归测试（参考图交互约定）：
 *  长按选中 → 菜单出现；滑动/点按钮 → 保持选中仅隐藏菜单；
 *  再长按/点已选中文本 → 菜单重现；点空白 → 取消选中。
 */

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/ui/component/long_press_selection.dart';

void main() {
  test('长按选中显示菜单，滑动只隐藏菜单保持选中', () {
    final s = LongPressSelectionState();
    expect(s.hasSelection, isFalse);
    expect(s.menuVisible, isFalse);

    s.onLongPressed();
    expect(s.hasSelection, isTrue);
    expect(s.menuVisible, isTrue);

    s.hideMenuKeepSelection();
    expect(s.hasSelection, isTrue, reason: '滑动不能取消选区');
    expect(s.menuVisible, isFalse);
  });

  test('菜单隐藏后点击已选中文本或再次长按，菜单重新出现', () {
    final s = LongPressSelectionState()..onLongPressed();
    s.hideMenuKeepSelection();
    s.onTapSelected();
    expect(s.hasSelection, isTrue);
    expect(s.menuVisible, isTrue);

    s.hideMenuKeepSelection();
    s.onSelectionChanged(true); // 再次长按选词
    expect(s.menuVisible, isTrue);
  });

  test('点击空白处取消选中并隐藏菜单，未选中时点击不算重显', () {
    final s = LongPressSelectionState()..onLongPressed();
    s.onTapBlank();
    expect(s.hasSelection, isFalse);
    expect(s.menuVisible, isFalse);

    s.onTapSelected();
    expect(s.menuVisible, isFalse, reason: '没有选区时点击不应弹出菜单');
  });

  test('底层选区消失时菜单连带收起', () {
    final s = LongPressSelectionState()..onLongPressed();
    s.onSelectionChanged(false);
    expect(s.hasSelection, isFalse);
    expect(s.menuVisible, isFalse);
  });
}
