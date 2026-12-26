import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/rust_diff.dart';
import 'package:proxypin/utils/text_diff.dart';

String _sig(List<LineDiff> diffs) =>
    diffs.map((d) => '${d.type.name}|${d.leftLine ?? ''}|${d.rightLine ?? ''}|${d.text}').join('\n');

String _run(String a, String b,
    {bool ignoreCase = false,
    bool ignoreWhitespace = false,
    bool ignoreTrailingWhitespace = false,
    bool ignoreBlankLines = false,
    bool ignoreComments = false,
    bool ignoreNumbers = false}) {
  return _sig(diffLines(a, b,
      ignoreCase: ignoreCase,
      ignoreWhitespace: ignoreWhitespace,
      ignoreTrailingWhitespace: ignoreTrailingWhitespace,
      ignoreBlankLines: ignoreBlankLines,
      ignoreComments: ignoreComments,
      ignoreNumbers: ignoreNumbers));
}

void _expectSame(String a, String b,
    {bool ignoreCase = false,
    bool ignoreWhitespace = false,
    bool ignoreTrailingWhitespace = false,
    bool ignoreBlankLines = false,
    bool ignoreComments = false,
    bool ignoreNumbers = false}) {
  RustDiff.enabled = true;
  final rust = _run(a, b,
      ignoreCase: ignoreCase,
      ignoreWhitespace: ignoreWhitespace,
      ignoreTrailingWhitespace: ignoreTrailingWhitespace,
      ignoreBlankLines: ignoreBlankLines,
      ignoreComments: ignoreComments,
      ignoreNumbers: ignoreNumbers);
  expect(RustDiff.failed, isFalse, reason: 'Rust 行级 diff 已回退 Dart（native asset 未加载或调用失败）');
  RustDiff.enabled = false;
  final dart = _run(a, b,
      ignoreCase: ignoreCase,
      ignoreWhitespace: ignoreWhitespace,
      ignoreTrailingWhitespace: ignoreTrailingWhitespace,
      ignoreBlankLines: ignoreBlankLines,
      ignoreComments: ignoreComments,
      ignoreNumbers: ignoreNumbers);
  RustDiff.enabled = true;
  expect(rust, dart, reason: 'a=${a.length} b=${b.length}');
}

void main() {
  test('Rust 行级 diff 与 Dart 实现逐条一致（固定用例）', () {
    final cases = <(String, String)>[
      ('', ''),
      ('a\nb\nc', 'a\nb\nc'),
      ('a\nb\nc', 'a\nx\nc'),
      ('a', 'a\nb'),
      ('a\nb', 'b'),
      ('a\nb\nc\nd\ne\nf', 'a\nc\ne\nf'),
      ('void main() {\n  print(1);\n}\n', 'void main() {\n  print(2);\n  print(3);\n}\n'),
      ('第一行\n第二行\n第三行', '第一行\n改了\n第三行'),
      ('x\n\n\n\ny', 'x\ny'),
      ('a\r\nb\r\nc\r\n', 'a\nb\nc\n'),
      ('\uFEFFheader\nbody', 'header\nbody'),
      ('A\nB', 'a\nb'),
      ('a b\tc', 'ab c'),
      ('x // old\ny', 'x // new\ny'),
      ('id=1\ntime=100', 'id=2\ntime=999'),
    ];
    for (final (a, b) in cases) {
      _expectSame(a, b);
      _expectSame(a, b, ignoreCase: true);
      _expectSame(a, b, ignoreWhitespace: true);
      _expectSame(a, b, ignoreTrailingWhitespace: true);
      _expectSame(a, b, ignoreBlankLines: true);
      _expectSame(a, b, ignoreComments: true);
      _expectSame(a, b, ignoreNumbers: true);
    }
  });

  test('Rust 行级 diff 与 Dart 实现随机对拍（120 组，多开关组合）', () {
    final rand = Random(20261227);
    String line() {
      const words = ['alpha', 'beta', 'gamma', 'delta', 'x', 'y', 'id=12', '  ', ''];
      final n = rand.nextInt(3);
      return List.generate(n, (_) => words[rand.nextInt(words.length)]).join(' ');
    }

    for (var k = 0; k < 120; k++) {
      final left = List.generate(rand.nextInt(40), (_) => line());
      final right = <String>[];
      for (final l in left) {
        final r = rand.nextInt(4);
        if (r == 0) {
          right.add(l);
        } else if (r == 1) {
          right.add('${l}x');
        } else if (r == 2) {
          right.add(l.toUpperCase());
        }
      }
      for (var i = 0; i < rand.nextInt(4); i++) {
        right.insert(rand.nextInt(right.length + 1), line());
      }
      final a = left.join('\n');
      final b = right.join('\n');
      _expectSame(a, b);
      if (k % 4 == 1) _expectSame(a, b, ignoreCase: true);
      if (k % 4 == 2) _expectSame(a, b, ignoreWhitespace: true);
      if (k % 4 == 3) _expectSame(a, b, ignoreBlankLines: true);
    }
  });

  test('ignoreLinePattern 仍走 Dart 回退且结果不变', () {
    const a = 'ts=2026-01-01 ok\nkeep\nmore';
    const b = 'ts=2026-01-02 ok\nkeep\nchanged';
    RustDiff.enabled = true;
    final rustMode = _sig(diffLines(a, b, ignoreLinePattern: RegExp(r'^ts=')));
    expect(RustDiff.failed, isFalse);
    RustDiff.enabled = false;
    final dartMode = _sig(diffLines(a, b, ignoreLinePattern: RegExp(r'^ts=')));
    RustDiff.enabled = true;
    expect(rustMode, dartMode);
  });

  test('行级 diff 基准：Rust 对比 Dart', () {
    final rand = Random(7);
    const words = ['alpha', 'beta', 'gamma', 'delta', 'epsilon', 'zeta', 'eta', 'theta'];
    String line(int i) => 'line $i ' + List.generate(6, (_) => words[rand.nextInt(words.length)]).join(' ');
    final leftLines = List.generate(1500, (i) => line(i));
    final rightLines = List<String>.from(leftLines);
    // 改 120 行、删 40 行、插 40 行
    for (var i = 0; i < 120; i++) {
      final idx = rand.nextInt(rightLines.length);
      rightLines[idx] = '${rightLines[idx]} changed';
    }
    for (var i = 0; i < 40; i++) {
      rightLines.removeAt(rand.nextInt(rightLines.length));
    }
    for (var i = 0; i < 40; i++) {
      rightLines.insert(rand.nextInt(rightLines.length + 1), line(9000 + i));
    }
    final a = leftLines.join('\n');
    final b = rightLines.join('\n');

    RustDiff.enabled = false;
    final sw = Stopwatch()..start();
    for (var i = 0; i < 3; i++) {
      diffLines(a, b);
    }
    sw.stop();
    final dartMs = sw.elapsedMicroseconds / 1000;

    RustDiff.enabled = true;
    final sw2 = Stopwatch()..start();
    for (var i = 0; i < 3; i++) {
      diffLines(a, b);
    }
    sw2.stop();
    final rustMs = sw2.elapsedMicroseconds / 1000;
    // ignore: avoid_print
    print('diffLines 3x (1500 lines): Dart ${dartMs.toStringAsFixed(1)}ms, Rust ${rustMs.toStringAsFixed(1)}ms '
        '(${(dartMs / (rustMs == 0 ? 0.001 : rustMs)).toStringAsFixed(2)}x)');

    expect(RustDiff.failed, isFalse);
    expect(rustMs, lessThanOrEqualTo(dartMs * 2 + 50));
  });
}
