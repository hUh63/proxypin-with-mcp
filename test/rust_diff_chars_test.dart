import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/rust_diff.dart';
import 'package:proxypin/utils/text_diff.dart';

bool _sameRanges(List<({int start, int end})> a, List<({int start, int end})> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i].start != b[i].start || a[i].end != b[i].end) return false;
  }
  return true;
}

bool _same(CharDiff a, CharDiff b) => _sameRanges(a.leftRanges, b.leftRanges) && _sameRanges(a.rightRanges, b.rightRanges);

/// Rust 版（enabled=true）与 Dart 版（enabled=false）各算一次并比对。
void _expectSame(String left, String right) {
  RustDiff.enabled = true;
  final rust = diffChars(left, right);
  expect(RustDiff.failed, isFalse, reason: 'Rust 字符级 diff 已回退 Dart（native asset 未加载或调用失败）');
  RustDiff.enabled = false;
  final dart = diffChars(left, right);
  RustDiff.enabled = true;
  expect(_same(rust, dart), isTrue, reason: 'left=${left.length} right=${right.length}');
}

void main() {
  test('Rust 字符级 LCS 与 Dart 实现逐条一致（固定用例）', () {
    final cases = <(String, String)>[
      ('', ''),
      ('', 'abc'),
      ('abc', ''),
      ('abc', 'abc'),
      ('abc', 'axc'),
      ('abcdef', 'abXYef'),
      ('var count = 1;', 'var count = 2;'),
      ('var count = 1;', 'var total = 99;'),
      ('中文内容一，测试', '中文内容二，测试'),
      ('a😀b', 'a😃b'), // emoji（代理对）按 UTF-16 code unit 处理
      ('x' * 120, 'y' * 120), // 公共前缀/后缀都没有
      ('prefix ${'a' * 60} middle ${'b' * 60} suffix', 'prefix ${'a' * 60} 变更 ${'b' * 60} suffix'),
    ];
    for (final (l, r) in cases) {
      _expectSame(l, r);
    }
  });

  test('Rust 字符级 LCS 与 Dart 实现随机对拍（200 组）', () {
    final rand = Random(20261227);
    for (var k = 0; k < 200; k++) {
      final la = rand.nextInt(70);
      final lb = rand.nextInt(70);
      final alpha = 2 + rand.nextInt(6);
      String gen(int n) => List.generate(n, (_) => String.fromCharCode(97 + rand.nextInt(alpha))).join();
      _expectSame(gen(la), gen(lb));
    }
    // 大中段（DP 走满 250k 格）：验证 u16 DP 与 Dart Int32 DP 结果一致
    final a = '哈' * 500;
    final b = '${'哈' * 250}咪${'哈' * 249}';
    _expectSame(a, b);
  });

  test('字符级 diff 基准：Rust 对比 Dart', () {
    // 两行 2000 字符、中段 800×800（64 万格 DP），模拟「一行里改了一小段」的典型场景。
    final base = List.generate(2000, (i) => String.fromCharCode(0x4e00 + (i * 7) % 200)).join();
    final changed = base.substring(0, 600) + ('测' * 800) + base.substring(1400);

    RustDiff.enabled = false;
    final sw = Stopwatch()..start();
    for (var i = 0; i < 5; i++) {
      diffChars(base, changed);
    }
    sw.stop();
    final dartMs = sw.elapsedMicroseconds / 1000;

    RustDiff.enabled = true;
    final sw2 = Stopwatch()..start();
    for (var i = 0; i < 5; i++) {
      diffChars(base, changed);
    }
    sw2.stop();
    final rustMs = sw2.elapsedMicroseconds / 1000;
    // ignore: avoid_print
    print('diffChars 5x: Dart ${dartMs.toStringAsFixed(1)}ms, Rust ${rustMs.toStringAsFixed(1)}ms '
        '(${(dartMs / (rustMs == 0 ? 0.001 : rustMs)).toStringAsFixed(2)}x)');

    expect(RustDiff.failed, isFalse);
    // 只做宽松断言（CI 机器抖动），收益看上面的打印。
    expect(rustMs, lessThanOrEqualTo(dartMs * 2 + 50));
  });
}
