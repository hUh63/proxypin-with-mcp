import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/virtual_display.dart';

void main() {
  test('parses token/port/locked from host state', () {
    final st = VirtualDisplayState.parse('display=3\npid=1234\nwidth=720\nheight=1280\n'
        'dpi=320\nlocked=1\nport=41234\ntoken=abcdef0123456789\n');
    expect(st.displayId, 3);
    expect(st.pid, 1234);
    expect(st.width, 720);
    expect(st.height, 1280);
    expect(st.dpi, 320);
    expect(st.locked, isTrue);
    expect(st.port, 41234);
    expect(st.token, 'abcdef0123456789');
  });

  test('old state without token still parses (empty token)', () {
    final st = VirtualDisplayState.parse('display=2\nwidth=1080\nheight=1920\ndpi=480\n');
    expect(st.displayId, 2);
    expect(st.token, '');
    expect(st.port, 0);
    expect(st.locked, isFalse);
  });

  group('isUsableState（status() 的 displayId>0 校验）', () {
    test('alive 且 displayId>0 才可用', () {
      expect(
          VirtualDisplay.isUsableState(VirtualDisplayState.parse(
              'display=4\npid=1000\nalive=1\n')),
          isTrue);
    });

    test('resize 失败写出的 display=-1 但 pid 存活必须判为不可用', () {
      expect(
          VirtualDisplay.isUsableState(VirtualDisplayState.parse(
              'display=-1\npid=1000\nalive=1\n')),
          isFalse);
      expect(
          VirtualDisplay.isUsableState(VirtualDisplayState.parse('display=0\npid=1000\nalive=1\n')),
          isFalse);
    });

    test('缺 displayId 或 alive=0 不可用', () {
      expect(VirtualDisplay.isUsableState(null), isFalse);
      expect(VirtualDisplay.isUsableState(VirtualDisplayState.parse('pid=1000\nalive=1\n')),
          isFalse);
      expect(VirtualDisplay.isUsableState(VirtualDisplayState.parse('display=3\npid=1000\nalive=0\n')),
          isFalse);
    });
  });

  group('treeHasText（wait_text 的 JSON 快路径）', () {
    const tree = '[{"text":"Sign in","contentDesc":"","clickable":true,"centerX":100,"centerY":200},'
        '{"text":"登录","contentDesc":"login button","centerX":50,"centerY":60}]';

    test('ASCII 短词命中且确认（不走转义歧义路径）', () {
      expect(VirtualDisplay.treeHasText(tree, 'sign in'), isTrue);
      expect(VirtualDisplay.treeHasText(tree, 'SIGN'), isTrue);
      expect(VirtualDisplay.treeHasText(tree, 'login button'), isTrue);
    });

    test('不含该文字返回 false（原文快路径直接排除）', () {
      expect(VirtualDisplay.treeHasText(tree, 'register'), isFalse);
      expect(VirtualDisplay.treeHasText(tree, 'checkout'), isFalse);
    });

    test('键名不算命中（"text" / "clickable" 是 JSON 键）', () {
      expect(VirtualDisplay.treeHasText(tree, 'clickable'), isFalse);
      expect(VirtualDisplay.treeHasText(tree, '"text"'), isFalse);
      expect(VirtualDisplay.treeHasText(tree, 'centerX'), isFalse);
    });

    test('中文/含引号的文案走解析路径也能匹配', () {
      expect(VirtualDisplay.treeHasText(tree, '登录'), isTrue);
      expect(VirtualDisplay.treeHasText(tree, '登'), isTrue);
      expect(VirtualDisplay.treeHasText(tree, '登出'), isFalse);
    });

    test('树不可用返回 null，空 needle 返回 true', () {
      expect(VirtualDisplay.treeHasText(null, 'x'), isNull);
      expect(VirtualDisplay.treeHasText(tree, '   '), isTrue);
    });
  });
}
