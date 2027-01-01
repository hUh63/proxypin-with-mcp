// 「忽略行正则 / 忽略区域」这一轮下沉到了 Rust 内核：Dart 只负责把「哪一行要忽略」
// 算成每行 1 字节的掩码（正则只能在 Dart 侧匹配），行键归一化之后的 Patience Diff、
// 锚点切分、LIS、lookahead 全部在内核里跑。
//
// 这里锁两件事：
//   ① 掩码走内核的结果与纯 Dart 回退实现逐条一致（RustDiff.enabled = false 对拍）；
//   ② 掩码语义没跑偏：整段忽略区域、只在一侧出现的忽略行、CRLF、行首 BOM。
import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/rust_diff.dart';
import 'package:proxypin/utils/text_diff.dart';

String _sig(
  String left,
  String right, {
  RegExp? pattern,
  RegExp? regionBegin,
  RegExp? regionEnd,
  bool ignoreCase = false,
  bool ignoreWhitespace = false,
  bool ignoreBlankLines = false,
}) {
  final diffs = diffLines(
    left,
    right,
    ignoreCase: ignoreCase,
    ignoreWhitespace: ignoreWhitespace,
    ignoreBlankLines: ignoreBlankLines,
    ignoreLinePattern: pattern,
    ignoreRegionBegin: regionBegin,
    ignoreRegionEnd: regionEnd,
  );
  return diffs
      .map((d) => '${d.type.name}|${d.leftLine}|${d.rightLine}|${d.text}')
      .join('\n');
}

int _changes(String a, String b, {RegExp? pattern, RegExp? begin, RegExp? end}) {
  final diffs = diffLines(a, b, ignoreLinePattern: pattern, ignoreRegionBegin: begin, ignoreRegionEnd: end);
  final s = diffStats(buildDiffBlocks(diffs));
  return s.added + s.deleted + s.modified;
}

void main() {
  tearDown(() {
    RustDiff.enabled = true;
  });

  group('掩码内核与 Dart 回退逐条对拍', () {
    test('忽略行正则', () {
      final cases = <List<String>>[
        ['id=1 time=10:00\nbody=A\n', 'id=1 time=10:05\nbody=A\n'],
        ['x\ntime=1\ny\n', 'x\ny\n'],
        ['foo\nbar\ntime=1', 'foo\nbaz\ntime=2'],
        ['ts=1\nts=2\n', 'ts=9\nts=8\n'],
        ['a\r\nts=1\r\nb\r\n', 'a\nts=2\nb\n'],
        ['\uFEFFts=1\na\n', 'ts=2\na\n'],
        ['', 'ts=1\n'],
        ['ts=1\n', ''],
      ];
      for (final c in cases) {
        RustDiff.enabled = true;
        final kernel = _sig(c[0], c[1], pattern: RegExp(r'^ts=|time='));
        RustDiff.enabled = false;
        final dart = _sig(c[0], c[1], pattern: RegExp(r'^ts=|time='));
        expect(kernel, dart, reason: 'l=${c[0]} r=${c[1]}');
      }
    });

    test('忽略区域（begin/end）', () {
      const left = 'head\n// BEGIN GENERATED\nfoo=1\nfoo=2\n// END GENERATED\ntail\n';
      const right = 'head\n// BEGIN GENERATED\nbar=9\n// END GENERATED\ntail\n';
      final begin = RegExp(r'BEGIN GENERATED');
      final end = RegExp(r'END GENERATED');
      RustDiff.enabled = true;
      final kernel = _sig(left, right, regionBegin: begin, regionEnd: end);
      RustDiff.enabled = false;
      final dart = _sig(left, right, regionBegin: begin, regionEnd: end);
      expect(kernel, dart);
    });

    test('忽略区域 + 忽略行正则 + 忽略大小写同时开', () {
      const left = 'head\n// BEGIN\nfoo=1\nts=10\n// END\ntail\n';
      const right = 'HEAD\n// BEGIN\nFOO=2\nTS=99\n// END\nTAIL\n';
      String run() => _sig(
            left,
            right,
            pattern: RegExp(r'^ts=', caseSensitive: false),
            regionBegin: RegExp(r'BEGIN'),
            regionEnd: RegExp(r'END'),
            ignoreCase: true,
          );
      RustDiff.enabled = true;
      final kernel = run();
      RustDiff.enabled = false;
      final dart = run();
      expect(kernel, dart);
    });
  });

  group('掩码语义', () {
    test('两侧都命中的忽略区域整段算相等', () {
      const left = 'head\n// BEGIN\nfoo=1\nfoo=2\n// END\ntail\n';
      const right = 'head\n// BEGIN\nbar=9\n// END\ntail\n';
      expect(
          _changes(left, right,
              begin: RegExp(r'BEGIN'), end: RegExp(r'END')),
          0);
    });

    test('忽略区域只在一侧出现：算增/删（不会静默吞掉）', () {
      const left = 'head\n// BEGIN\nfoo=1\n// END\ntail\n';
      const right = 'head\ntail\n';
      expect(
          _changes(left, right, begin: RegExp(r'BEGIN'), end: RegExp(r'END')),
          greaterThan(0));
    });

    test('行首 BOM 与行尾 CR 都不影响掩码匹配', () {
      expect(_changes('ts=1\r\nbody\r\n', 'ts=2\nbody\n', pattern: RegExp(r'^ts=')), 0);
      expect(_changes('\uFEFFts=1\nbody\n', 'ts=2\nbody\n', pattern: RegExp(r'^ts=')), 0);
    });

    test('内核确实被调用（没有因为掩码回退 Dart）', () {
      RustDiff.enabled = true;
      final diffs = diffLines('a\nts=1\nb\n', 'a\nts=2\nb\n', ignoreLinePattern: RegExp(r'^ts='));
      expect(diffs.every((d) => d.type == LineDiffType.equal), isTrue);
      expect(RustDiff.failed, isFalse,
          reason: '带忽略行正则的场景不该再回退 Dart 实现');
    });
  });
}
