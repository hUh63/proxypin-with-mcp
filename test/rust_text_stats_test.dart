import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/rust_diff.dart';
import 'package:proxypin/utils/text_stats.dart';

String _sig(TextStats s) =>
    '${s.lines}|${s.words}|${s.chars}|${s.charsNoSpace}|${s.bytes}|${s.maxLineLength}|${s.longestLine}|${s.paragraphs}';

void main() {
  test('Rust 文档统计与 Dart 实现逐条一致', () {
    final samples = <String>[
      '',
      'a',
      'hello world',
      'a\nb\n',
      'a\n\nb',
      'ab\r\ncd\r\n',
      '  lead and trail  ',
      'tab\tseparated\twords',
      '中文😀x\n第二行\n\n第三段落',
      'lone \uD800 surrogate and \uDC00 low',
      '\n\n\n',
      'line1\nline2\nline3\nline4',
      List<String>.filled(50, 'word ').join(),
    ];
    final rnd = Random(17);
    const alphabet = ['a', ' ', '\t', '\n', '\r', '中', '😀', '0', '.', '\u00A0'];
    for (var i = 0; i < 200; i++) {
      final n = rnd.nextInt(80);
      final sb = StringBuffer();
      for (var j = 0; j < n; j++) {
        sb.write(alphabet[rnd.nextInt(alphabet.length)]);
      }
      samples.add(sb.toString());
    }
    for (final text in samples) {
      RustDiff.enabled = true;
      final rust = TextStats.of(text);
      expect(RustDiff.failed, isFalse, reason: 'Rust 文本统计已回退 Dart');
      RustDiff.enabled = false;
      final dart = TextStats.of(text);
      RustDiff.enabled = true;
      expect(_sig(rust), _sig(dart), reason: 'text=${text.length} ${text.replaceAll('\n', r'\\n')}');
    }
  });

  test('基准：Rust vs Dart 文档统计（约 500KB）', () {
    final unit = 'The quick brown fox 中文测试 1234567890\n';
    final sb = StringBuffer();
    while (sb.length < 500 * 1024) {
      sb.write(unit);
    }
    final text = sb.toString();
    final iters = text.length > 450000 ? 10 : 20;

    RustDiff.enabled = true;
    final warm = TextStats.of(text);
    expect(RustDiff.failed, isFalse);

    RustDiff.enabled = false;
    final swDart = Stopwatch()..start();
    for (var i = 0; i < iters; i++) {
      TextStats.of(text);
    }
    swDart.stop();

    RustDiff.enabled = true;
    final swRust = Stopwatch()..start();
    for (var i = 0; i < iters; i++) {
      TextStats.of(text);
    }
    swRust.stop();

    final dartMs = swDart.elapsedMicroseconds / 1000.0;
    final rustMs = swRust.elapsedMicroseconds / 1000.0;
    final speedup = rustMs > 0 ? dartMs / rustMs : 0.0;
    // ignore: avoid_print
    print('text stats x$iters (${text.length} chars): Dart ${dartMs.toStringAsFixed(1)}ms, '
        'Rust ${rustMs.toStringAsFixed(1)}ms (${speedup.toStringAsFixed(2)}x) lines=${warm.lines}');
    expect(swRust.elapsed, lessThan(const Duration(seconds: 30)));
  });
}
