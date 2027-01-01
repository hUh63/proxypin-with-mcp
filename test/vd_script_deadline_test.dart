import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/virtual_display.dart';
import 'package:proxypin/native/vd_script.dart';

void main() {
  test('脚本总超时下沉到 wait，不会睡满步骤自己的时长', () async {
    final sw = Stopwatch()..start();
    final r = await VdScriptRunner.run(
      [const VdStep('wait', '60000')],
      timeout: const Duration(milliseconds: 250),
    );
    expect(r.ok, isFalse);
    expect(r.error, contains('timeout'));
    expect(r.steps.single.ok, isFalse);
    expect(sw.elapsedMilliseconds, lessThan(2000));
  });

  test('wait_text 也受总 deadline 约束，不超出脚本剩余预算', () async {
    final sw = Stopwatch()..start();
    final r = await VdScriptRunner.run(
      [const VdStep('wait_text', '不存在的文案 60000')],
      timeout: const Duration(milliseconds: 300),
    );
    expect(r.ok, isFalse);
    expect(sw.elapsedMilliseconds, lessThan(2000));
  });

  test('VirtualDisplay.stop() 取消在途脚本等待', () async {
    Future<void>.delayed(const Duration(milliseconds: 80), () => VirtualDisplay.stop());
    final sw = Stopwatch()..start();
    final r = await VdScriptRunner.run(
      [const VdStep('wait', '60000')],
      timeout: const Duration(seconds: 30),
    );
    expect(r.ok, isFalse);
    expect(r.error, contains('cancelled'));
    expect(sw.elapsedMilliseconds, lessThan(2000));
  });

  test('waitForText / waitForChange 支持外部取消回调', () async {
    var cancel = false;
    Future<void>.delayed(const Duration(milliseconds: 80), () => cancel = true);
    final r = await VdScriptRunner.waitForText(
      'anything',
      timeoutMs: 60000,
      isCancelled: () {
        if (cancel) throw const VdScriptCanceled();
      },
    );
    expect(r.ok, isFalse);
  });

  test('captureSince 默认不设固定 limit 才不会漏匹配', () {
    // 无抓包容器时安全返回空列表；签名支持不传 limit
    expect(VdScriptRunner.captureSince(0), isEmpty);
    expect(VdScriptRunner.captureSince(0, limit: 10), isEmpty);
  });
}
