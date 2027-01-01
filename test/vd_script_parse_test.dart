import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/vd_script.dart';

void main() {
  test('parses capture-driven steps', () {
    const body = 'launch com.a\n'
        'expect_status 200 /api/login 5000\n'
        'tap_text 登录\n';
    final r = VdScript.parse(body);
    expect(r.ok, true);
    expect(r.steps.map((e) => e.op).toList(), ['launch', 'expect_status', 'tap_text']);
    expect(r.steps[1].arg, '200 /api/login 5000');
  });

  test('keeps regex argument of text_from_request intact', () {
    const body = r'text_from_request /sms/code (\d{6})';
    final r = VdScript.parse(body);
    expect(r.ok, true);
    expect(r.steps.single.op, 'text_from_request');
    expect(r.steps.single.arg, r'/sms/code (\d{6})');
  });

  test('requires an argument for the new steps', () {
    expect(VdScript.parse('expect_status').ok, false);
    expect(VdScript.parse('text_from_request').ok, false);
    expect(VdScript.parse('wait_gone_text').ok, false);
  });

  test('parses wait_gone_text with label and timeout', () {
    final r = VdScript.parse('wait_gone_text 加载中 5000');
    expect(r.ok, true);
    expect(r.steps.single.op, 'wait_gone_text');
    expect(r.steps.single.arg, '加载中 5000');
  });

  test('parses overlay on/off', () {
    final r = VdScript.parse('overlay on\noverlay off');
    expect(r.ok, true);
    expect(r.steps.map((e) => e.op).toList(), ['overlay', 'overlay']);
    expect(VdScript.parse('overlay').ok, false);
  });

  test('unknown step is reported with its line', () {
    final r = VdScript.parse('tap_text 登录\nfoo bar\n');
    expect(r.ok, false);
    expect(r.error, contains('foo'));
  });

  test('parses longpress_text and still requires its argument', () {
    final r = VdScript.parse('longpress_text 消息 500');
    expect(r.ok, true);
    expect(r.steps.single.op, 'longpress_text');
    expect(r.steps.single.arg, '消息 500');
    expect(VdScript.parse('longpress_text').ok, false);
  });

  test('keeps optional swipe duration argument intact', () {
    final r = VdScript.parse('swipe 10 20 300 400 900');
    expect(r.ok, true);
    expect(r.steps.single.op, 'swipe');
    expect(r.steps.single.arg, '10 20 300 400 900');
  });
}
