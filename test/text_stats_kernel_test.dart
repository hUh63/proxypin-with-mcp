// 文本统计内核（`rust/src/textstats.rs`：pp_utf8_len / pp_text_stats / pp_text_structure）
// 与 Dart 实现的一致性对拍 + 写死的向量。
//
// 向量来源：独立 Python 模型 `tmp/textstats_model.py`（逐字符复刻 text_stats.dart，
// 先自检过 Dart 既有单测里写死的期望值：'a\nb\n' → 2 行 4 字符、
// 'hello world\n\nfoo bar' → 4 词 2 段 16 个非空白字符 等）。
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/rust_diff.dart';
import 'package:proxypin/utils/text_stats.dart';

/// TextStats 的 8 项摊平成数组，便于整条比对。
List<int> _flat(TextStats s) => [
      s.lines,
      s.words,
      s.chars,
      s.charsNoSpace,
      s.bytes,
      s.maxLineLength,
      s.longestLine,
      s.paragraphs,
    ];

int _kindOf(String nl) => switch (nl) {
      'lf' => 1,
      'crlf' => 2,
      'cr' => 3,
      'mixed' => 4,
      _ => 0,
    };

List<int> _flatStructure(TextStructure s) => [
      s.blankLines,
      s.trailingBlankLines,
      s.linesWithTrailingWhitespace,
      s.maxIndent,
      s.hasTabIndent ? 1 : 0,
      s.lfCount,
      s.crlfCount,
      s.crCount,
      _kindOf(s.newline),
    ];

void main() {
  group('TextStats 定格向量（Python 模型算出的期望值）', () {
    // [lines, words, chars, charsNoSpace, bytes, maxLineLength, longestLine, paragraphs]
    const cases = <List<Object>>[
      ['a\nb\n', [2, 2, 4, 2, 4, 1, 1, 1]],
      ['hello world\n\nfoo bar', [3, 4, 20, 16, 20, 11, 1, 2]],
      ['a', [1, 1, 1, 1, 1, 1, 1, 1]],
      ['\n', [1, 0, 1, 0, 1, 0, 1, 0]],
      ['\r\n', [1, 0, 2, 0, 2, 0, 1, 0]],
      ['a\r\nb', [2, 2, 4, 2, 4, 1, 1, 1]],
      ['   ', [1, 0, 3, 0, 3, 3, 1, 0]],
      ['a  \nb\n   \nc', [4, 3, 11, 3, 11, 3, 1, 2]],
      ['  a\n\tb', [2, 2, 6, 2, 6, 3, 1, 1]],
      ['a\n\n\n', [3, 1, 4, 1, 4, 1, 1, 1]],
      ['中文\n测试', [2, 2, 5, 4, 13, 2, 1, 1]],
      ['😀', [1, 1, 2, 2, 4, 2, 1, 1]],
      ['a😀b', [1, 1, 4, 4, 6, 4, 1, 1]],
      ['a\nb\r\nc\rd', [3, 3, 8, 4, 8, 2, 3, 1]],
      ['\t x', [1, 1, 3, 1, 3, 3, 1, 1]],
      ['ab\n\ncd\n\n\nef', [6, 3, 11, 6, 11, 2, 1, 3]],
      ['a\tb', [1, 2, 3, 2, 3, 3, 1, 1]],
      ['10\n2\n333', [3, 3, 8, 6, 8, 3, 3, 1]],
    ];
    test('TextStats.of', () {
      for (final c in cases) {
        final text = c[0] as String;
        expect(_flat(TextStats.of(text)), c[1], reason: text.codeUnits.toString());
      }
    });

    test('utf8LengthOf 与 TextStats.bytes 同口径', () {
      const utf8 = <List<Object>>[
        ['a\nb\n', 4],
        ['hello world\n\nfoo bar', 20],
        ['   ', 3],
        ['a  \nb\n   \nc', 11],
        ['中文\n测试', 13],
        ['😀', 4],
        ['a😀b', 6],
        ['ab\n\ncd\n\n\nef', 11],
        ['10\n2\n333', 8],
      ];
      for (final c in utf8) {
        final text = c[0] as String;
        expect(utf8LengthOf(text), c[1], reason: text.codeUnits.toString());
        expect(utf8LengthOfRange(text, 0, text.length), c[1]);
      }
    });

    test('utf8LengthOfRange 的区间口径（含代理对被劈开时）', () {
      const t = 'ab中文cd';
      expect(utf8LengthOfRange(t, 2, 4), 6);
      expect(utf8LengthOfRange(t, 0, t.length), utf8LengthOf(t));
      expect(utf8LengthOfRange(t, -5, 99), 10);
      expect(utf8LengthOfRange(t, 4, 0), 8); // 反序传参 = (0,4) = 'ab中文'
      // 'a😀b' 的第 1..2 个码元 = 半个代理对 → 孤立代理按 3 字节
      expect(utf8LengthOfRange('a😀b', 1, 2), 3);
      expect(utf8LengthOfRange('a😀b', 1, 3), 4);
    });

    test('TextStructure.of', () {
      // [blanks, trailingBlanks, linesWithTrailingWs, maxIndent, hasTab, lf, crlf, cr, kind]
      const cases = <List<Object>>[
        ['a\nb\n', [0, 0, 0, 0, 0, 2, 0, 0, 1]],
        ['hello world\n\nfoo bar', [1, 0, 0, 0, 0, 2, 0, 0, 1]],
        ['a', [0, 0, 0, 0, 0, 0, 0, 0, 0]],
        ['\n', [1, 1, 0, 0, 0, 1, 0, 0, 1]],
        ['\r\n', [1, 1, 0, 0, 0, 0, 1, 0, 2]],
        ['a\r\nb', [0, 0, 0, 0, 0, 0, 1, 0, 2]],
        ['   ', [1, 1, 0, 3, 0, 0, 0, 0, 0]],
        ['a  \nb\n   \nc', [1, 0, 1, 3, 0, 3, 0, 0, 1]],
        ['  a\n\tb', [0, 0, 0, 2, 1, 1, 0, 0, 1]],
        ['a\n\n\n', [2, 2, 0, 0, 0, 3, 0, 0, 1]],
        ['中文\n测试', [0, 0, 0, 0, 0, 1, 0, 0, 1]],
        ['😀', [0, 0, 0, 0, 0, 0, 0, 0, 0]],
        ['a\nb\r\nc\rd', [0, 0, 0, 0, 0, 1, 1, 1, 4]],
        ['\t x', [0, 0, 0, 2, 1, 0, 0, 0, 0]],
        ['ab\n\ncd\n\n\nef', [3, 0, 0, 0, 0, 5, 0, 0, 1]],
        ['10\n2\n333', [0, 0, 0, 0, 0, 2, 0, 0, 1]],
      ];
      for (final c in cases) {
        final text = c[0] as String;
        expect(_flatStructure(TextStructure.of(text)), c[1],
            reason: text.codeUnits.toString());
      }
    });
  });

  group('内核与 Dart 回退逐位一致', () {
    /// 一段「什么字符都有」的随机文本（固定种子，可复现）。
    String randomText(int seed, int len) {
      final rnd = Random(seed);
      const pool = [
        'a', 'b', ' ', '\t', '\n', '\r', '中', '文', '😀', '\u0301', '1', 'A', '\u{1F600}',
      ];
      final sb = StringBuffer();
      for (var i = 0; i < len; i++) {
        sb.write(pool[rnd.nextInt(pool.length)]);
      }
      return sb.toString();
    }

    /// 关掉内核跑一遍（强制 Dart 实现），再开回来。
    T withDartOnly<T>(T Function() body) {
      final keep = RustDiff.enabled;
      RustDiff.enabled = false;
      try {
        return body();
      } finally {
        RustDiff.enabled = keep;
      }
    }

    test('TextStats.of / ofRange', () {
      final corpus = <String>[
        '',
        'a',
        'a\n',
        '\r\n\r\n',
        'a  \nb\n   \nc',
        '中文\n测试\n\n😀 emoji',
        'hello world\n\nfoo bar',
        for (var s = 0; s < 40; s++) randomText(s, 1 + s * 7),
      ];
      for (final t in corpus) {
        final native = TextStats.of(t);
        final dart = withDartOnly(() => TextStats.of(t));
        expect(_flat(native), _flat(dart), reason: t.codeUnits.toString());
        // ofRange：随机截几段
        final n = t.length;
        for (final r in [
          [0, n],
          [0, n ~/ 2],
          [n ~/ 2, n],
          [n ~/ 3, (n * 2) ~/ 3],
        ]) {
          final a = TextStats.ofRange(t, r[0], r[1]);
          final b = withDartOnly(() => TextStats.ofRange(t, r[0], r[1]));
          expect(_flat(a), _flat(b), reason: '$a/$b @ ${t.codeUnits} ${r[0]}..${r[1]}');
        }
      }
    });

    test('utf8LengthOf / utf8LengthOfRange', () {
      final corpus = <String>[
        '',
        'abc',
        '中文测试',
        '😀😀😀',
        'a😀b中文\r\n',
        for (var s = 0; s < 40; s++) randomText(s + 100, 1 + s * 5),
      ];
      for (final t in corpus) {
        final a = utf8LengthOf(t);
        final b = withDartOnly(() => utf8LengthOf(t));
        expect(a, b, reason: t.codeUnits.toString());
        final n = t.length;
        for (var i = 0; i <= n; i++) {
          for (final j in [0, i, n]) {
            final x = utf8LengthOfRange(t, i, j);
            final y = withDartOnly(() => utf8LengthOfRange(t, i, j));
            expect(x, y, reason: '${t.codeUnits} [$i,$j)');
          }
        }
      }
    });

    test('TextStructure.of', () {
      final corpus = <String>[
        '',
        'a\nb\r\nc\rd',
        '   ',
        '  a\n\tb',
        'a  \nb\n   \nc',
        for (var s = 0; s < 40; s++) randomText(s + 200, 1 + s * 6),
      ];
      for (final t in corpus) {
        expect(_flatStructure(TextStructure.of(t)),
            _flatStructure(withDartOnly(() => TextStructure.of(t))),
            reason: t.codeUnits.toString());
      }
    });
  });
}
