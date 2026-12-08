import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/utils/text_stats.dart';

void main() {
  group('TextStructure', () {
    test('空文本', () {
      final s = TextStructure.of('');
      expect(s.newline, 'none');
      expect(s.blankLines, 0);
      expect(s.trailingBlankLines, 0);
    });

    test('末尾换行不额外算一行', () {
      expect(TextStructure.of('a\n').blankLines, 0);
      expect(TextStructure.of('a\nb').blankLines, 0);
      expect(TextStructure.of('a\n\n').blankLines, 1);
    });

    test('CRLF 计数与风格', () {
      final s = TextStructure.of('a\r\nb\r\n');
      expect(s.newline, 'crlf');
      expect(s.crlfCount, 2);
      expect(s.lfCount, 0);
      // 行尾 \r 不该被算成「行尾空白」
      expect(s.linesWithTrailingWhitespace, 0);
    });

    test('混合换行与孤立 CR', () {
      final s = TextStructure.of('a\nb\r\nc\rd');
      expect(s.newline, 'mixed');
      expect(s.lfCount, 1);
      expect(s.crlfCount, 1);
      expect(s.crCount, 1);
    });

    test('行尾空白与全空白行', () {
      final s = TextStructure.of('a  \nb\n   \nc');
      expect(s.blankLines, 1);
      expect(s.linesWithTrailingWhitespace, 1);
    });

    test('缩进与 Tab', () {
      final s = TextStructure.of('  a\n\tb');
      expect(s.maxIndent, 2);
      expect(s.hasTabIndent, isTrue);
      expect(TextStructure.of('a\nb').hasTabIndent, isFalse);
    });

    test('末尾空行', () {
      final s = TextStructure.of('a\n\n\n');
      expect(s.blankLines, 2);
      expect(s.trailingBlankLines, 2);
    });

    test('全空白文本算空行', () {
      final s = TextStructure.of('   ');
      expect(s.blankLines, 1);
    });

    test('toJson 字段齐全', () {
      final j = TextStructure.of('a\nb').toJson();
      expect(j['newline'], 'lf');
      expect((j['newline_counts'] as Map)['lf'], 1);
      expect(j.containsKey('max_indent'), isTrue);
    });
  });

  group('TextStats（既有行为不被破坏）', () {
    test('空文本', () {
      final s = TextStats.of('');
      expect(s.lines, 0);
      expect(s.chars, 0);
      expect(s.bytes, 0);
    });

    test('行数与字符数', () {
      final s = TextStats.of('a\nb\n');
      expect(s.lines, 2);
      expect(s.chars, 4);
      expect(s.toJson()['lines'], 2);
    });

    test('中文与 emoji 的字节数', () {
      expect(TextStats.of('中文').bytes, 6);
      expect(TextStats.of('😀').bytes, 4);
      // 代理对在 Dart 里占 2 个 code unit
      expect(TextStats.of('😀').chars, 2);
    });

    test('词数与段落', () {
      final s = TextStats.of('hello world\n\nfoo bar');
      expect(s.words, 4);
      expect(s.paragraphs, 2);
      // hello(5) + world(5) + foo(3) + bar(3)
      expect(s.charsNoSpace, 16);
    });
  });

  group('utf8LengthOf / utf8LengthOfRange', () {
    test('纯 ASCII', () {
      expect(utf8LengthOf('hello'), 5);
    });

    test('中文', () {
      expect(utf8LengthOf('你好'), 6);
    });

    test('与 TextStats.bytes 一致', () {
      for (final t in ['', 'abc', '中文', 'a😀b', 'a\r\nb']) {
        expect(utf8LengthOf(t), TextStats.of(t).bytes, reason: t);
      }
    });

    test('区间统计不影响全文', () {
      const t = 'ab中文cd';
      expect(utf8LengthOfRange(t, 2, 4), 6);
      expect(utf8LengthOfRange(t, 0, t.length), utf8LengthOf(t));
    });

    test('区间越界自动收敛、反向传参也对', () {
      expect(utf8LengthOfRange('abc', -5, 99), 3);
      expect(utf8LengthOfRange('abc', 3, 999), 0);
      expect(utf8LengthOfRange('abc', 3, 0), 3);
    });

    test('代理对不被劈成两半计算', () {
      const t = 'a😀b';
      expect(utf8LengthOfRange(t, 1, 3), 4);
    });
  });

  group('formatBytes / formatCount', () {
    test('三档单位', () {
      expect(TextStats.formatBytes(0), '0 B');
      expect(TextStats.formatBytes(1023), '1023 B');
      expect(TextStats.formatBytes(1536), '1.5 KB');
      expect(TextStats.formatBytes(1024 * 1024 * 2), '2.0 MB');
    });

    test('千分位', () {
      expect(TextStats.formatCount(999), '999');
      expect(TextStats.formatCount(1234), '1,234');
      expect(TextStats.formatCount(1234567), '1,234,567');
    });
  });
}
