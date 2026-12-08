import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/utils/diff_ignore_rules.dart';

/// 「忽略规则」合成逻辑的边界。
///
/// 这块最容易出的错是「一条打错，全部失效」——用户在对话框里加了 5 条规则，
/// 其中一条手滑打成 `[`，结果所有规则静默失灵，看起来像「忽略规则功能坏了」。
void main() {
  group('buildIgnorePattern', () {
    test('没有任何规则时返回 null（引擎完全跳过这一层）', () {
      expect(buildIgnorePattern(), isNull);
      expect(buildIgnorePattern(single: '', rules: const []), isNull);
      expect(buildIgnorePattern(rules: const ['', '']), isNull);
    });

    test('单条忽略正则生效', () {
      final re = buildIgnorePattern(single: r'^\d{4}-\d{2}-\d{2}');
      expect(re, isNotNull);
      expect(re!.hasMatch('2026-12-08 12:00:00 INFO start'), isTrue);
      expect(re.hasMatch('ERROR something'), isFalse);
    });

    test('多条规则全部生效', () {
      final re = buildIgnorePattern(rules: const [r'^\[INFO\]', r'traceId=\w+']);
      expect(re, isNotNull);
      expect(re!.hasMatch('[INFO] boot'), isTrue);
      expect(re.hasMatch('req traceId=abc123 done'), isTrue);
      expect(re.hasMatch('WARN disk full'), isFalse);
    });

    test('单条与多条一起生效', () {
      final re = buildIgnorePattern(single: 'ping', rules: const ['pong']);
      expect(re, isNotNull);
      expect(re!.hasMatch('ping'), isTrue);
      expect(re.hasMatch('pong'), isTrue);
      expect(re.hasMatch('pang'), isFalse);
    });

    test('规则里的 | 不会破坏其它规则', () {
      // 合成后是 (?:AB|CD)|(?:EF)：三个分支都该命中，别的都不该。
      final re = buildIgnorePattern(rules: const ['AB|CD', 'EF']);
      expect(re, isNotNull);
      expect(re!.hasMatch('AB'), isTrue);
      expect(re.hasMatch('CD'), isTrue);
      expect(re.hasMatch('EF'), isTrue);
      expect(re.hasMatch('AF'), isFalse);
      expect(re.hasMatch('CE'), isFalse);
    });

    test('锚点规则各自独立（不会互相污染）', () {
      final re = buildIgnorePattern(rules: const [r'^A$', r'^B$']);
      expect(re, isNotNull);
      expect(re!.hasMatch('A'), isTrue);
      expect(re.hasMatch('B'), isTrue);
      expect(re.hasMatch('AB'), isFalse);
      expect(re.hasMatch('XA'), isFalse);
    });

    test('坏规则被跳过，好规则仍然生效', () {
      // `[` 是未闭合字符类，单独编译必失败。
      final re = buildIgnorePattern(rules: const ['[', r'^OK']);
      expect(re, isNotNull, reason: '一条坏规则不该让整组失效');
      expect(re!.hasMatch('OK done'), isTrue);
      expect(re.hasMatch('anything'), isFalse);
    });

    test('全是坏规则时返回 null', () {
      // `[` 未闭合字符类、`)` 无配对：两者单独编译都会抛。
      expect(buildIgnorePattern(rules: const ['[', ')']), isNull);
    });

    test('空字符串规则被忽略，不影响其它规则', () {
      final re = buildIgnorePattern(rules: const ['', '^X', '']);
      expect(re, isNotNull);
      expect(re!.hasMatch('X'), isTrue);
      // 空规则若被当成 `(?:)` 会匹配一切，这里必须不成立。
      expect(re.hasMatch('Y'), isFalse);
    });
  });
}
