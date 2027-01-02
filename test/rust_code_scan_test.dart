import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/rust_diff.dart';
import 'package:proxypin/utils/code_lint.dart';

/// `pp_code_scan`（Rust 内核）必须与 `code_lint.dart::_scanDart`（Dart 回退）
/// **逐位一致**：掩码文本、标识符区间、行表、括号栈、诊断事件全部要对上。
///
/// 下面这份 `_refScan` 就是把 `_scanDart` 的状态机搬过来 + 额外记事件，
/// 用来当「可执行规格」；Rust 侧另有 547 条独立 Python 模型生成的向量
/// （`rust/src/codelint_vectors.txt`）做同样的事。

const int _lf = 10;
const int _quote = 0x22;
const int _apos = 0x27;
const int _backslash = 0x5c;

bool _idStart(int c) =>
    c == 0x24 || c == 0x5f || (c >= 0x41 && c <= 0x5a) || (c >= 0x61 && c <= 0x7a) || c > 0x7f;

bool _idPart(int c) => _idStart(c) || (c >= 0x30 && c <= 0x39);

bool _digit(int c) => c >= 0x30 && c <= 0x39;

bool _fullWidth(int c) =>
    c == 0xFF1B ||
    c == 0xFF0C ||
    c == 0xFF08 ||
    c == 0xFF09 ||
    c == 0xFF1D ||
    c == 0x201C ||
    c == 0x201D ||
    c == 0x2018 ||
    c == 0x2019 ||
    c == 0xFF5B ||
    c == 0xFF5D ||
    c == 0xFF05 ||
    c == 0xFF1A ||
    c == 0x3002 ||
    c == 0xFF01;

bool _regexStart(String src, int slash) {
  var k = slash - 1;
  while (k >= 0) {
    final c = src[k];
    if (c == ' ' || c == '\t' || c == '\n' || c == '\r') {
      k--;
      continue;
    }
    return '(,=:[!&|?{};+-*%~^<>'.contains(c);
  }
  return true;
}

int _skipRegex(String src, int start) {
  var i = start + 1;
  var inClass = false;
  while (i < src.length) {
    final c = src[i];
    if (c == '\\') {
      i += 2;
      continue;
    }
    if (c == '\n') return -1;
    if (c == '[') inClass = true;
    if (c == ']') inClass = false;
    if (c == '/' && !inClass) {
      i++;
      while (i < src.length && RegExp(r'[a-z]').hasMatch(src[i])) {
        i++;
      }
      return i;
    }
    i++;
  }
  return -1;
}

int _lineOfOffset(String src, int offset) {
  var line = 1;
  final limit = offset < src.length ? offset : src.length;
  for (var i = 0; i < limit; i++) {
    if (src.codeUnitAt(i) == _lf) line++;
  }
  return line;
}

({String masked, List<int> idents, List<int> lines, List<int> stack, List<int> events}) _refScan(
    String src, int flags, String blockOpen, String blockClose) {
  final n = src.length;
  final units = src.codeUnits.toList();
  final idents = <int>[];
  final stack = <int>[]; // 平铺的 (ch, at)
  final lines = <int>[];
  final events = <int>[];
  final pSlash = flags & 1 != 0;
  final pJs = flags & 2 != 0;
  final pSql = flags & 4 != 0;
  final pHash = flags & 8 != 0;
  final pBlock = flags & 16 != 0;
  final pVerb = flags & 32 != 0;
  final pApos = flags & 64 != 0;
  final pTriple = flags & 128 != 0;
  final pOpen = pBlock && blockOpen.isNotEmpty ? blockOpen : null;
  final pClose = pBlock && blockClose.isNotEmpty ? blockClose : null;
  var lineStartDepth = 0;
  var lineTop = 0;
  var i = 0;
  var inLineComment = false;
  String? blockEnd;

  void ev(int start, int len, int code, int p1, int p2, int p3) {
    events.addAll(<int>[start, len, code, p1, p2, p3]);
  }

  while (i < n) {
    final c = src.codeUnitAt(i);

    if (c == _lf) {
      lines.add(lineTop);
      lines.add(stack.length ~/ 2 - lineStartDepth);
      lineStartDepth = stack.length ~/ 2;
      lineTop = stack.isEmpty ? 0 : stack[stack.length - 2];
    }

    if (inLineComment) {
      if (c != _lf) units[i] = 32;
      else inLineComment = false;
      i++;
      continue;
    }

    if (blockEnd != null) {
      if (src.startsWith(blockEnd, i)) {
        for (var k = 0; k < blockEnd.length && i + k < n; k++) {
          units[i + k] = 32;
        }
        i += blockEnd.length;
        blockEnd = null;
        continue;
      }
      if (c != _lf) units[i] = 32;
      i++;
      continue;
    }

    if (pSlash && c == 0x2f && i + 1 < n) {
      final c2 = src.codeUnitAt(i + 1);
      if (c2 == 0x2f) {
        inLineComment = true;
        units[i] = 32;
        units[i + 1] = 32;
        i += 2;
        continue;
      }
      if (c2 == 0x2a && pOpen != null) {
        blockEnd = pClose;
        units[i] = 32;
        units[i + 1] = 32;
        i += 2;
        continue;
      }
      if (pJs && _regexStart(src, i)) {
        final end = _skipRegex(src, i);
        if (end > i) {
          i = end;
          continue;
        }
      }
    }
    if (pSql && c == 0x2d && i + 1 < n && src.codeUnitAt(i + 1) == 0x2d) {
      inLineComment = true;
      units[i] = 32;
      units[i + 1] = 32;
      i += 2;
      continue;
    }
    if (pHash && c == 0x23) {
      inLineComment = true;
      units[i] = 32;
      i++;
      continue;
    }
    if (pOpen != null && src.startsWith(pOpen, i)) {
      blockEnd = pClose;
      for (var k = 0; k < pOpen.length; k++) {
        units[i + k] = 32;
      }
      i += pOpen.length;
      continue;
    }

    if (pVerb && c == 0x40 && i + 1 < n && src.codeUnitAt(i + 1) == _quote) {
      final start = i;
      i += 2;
      var closed = false;
      while (i < n) {
        if (src.codeUnitAt(i) == _quote) {
          if (i + 1 < n && src.codeUnitAt(i + 1) == _quote) {
            i += 2;
            continue;
          }
          i++;
          closed = true;
          break;
        }
        i++;
      }
      if (!closed) ev(start, 2, 0, 0, 0, 0);
      continue;
    }

    if (c == _quote || c == _apos) {
      if (pApos && c == _apos && i + 1 < n && _idStart(src.codeUnitAt(i + 1))) {
        final next = i + 2 < n ? src.codeUnitAt(i + 2) : 32;
        if (next != _apos) {
          i++;
          continue;
        }
      }
      if (pTriple && i + 2 < n && src.codeUnitAt(i + 1) == c && src.codeUnitAt(i + 2) == c) {
        final start = i;
        i += 3;
        var closed = false;
        while (i < n) {
          final ch = src.codeUnitAt(i);
          if (ch == _backslash) {
            i += 2;
            continue;
          }
          if (ch == c && i + 2 < n && src.codeUnitAt(i + 1) == c && src.codeUnitAt(i + 2) == c) {
            i += 3;
            closed = true;
            break;
          }
          i++;
        }
        if (!closed) ev(start, 3, 1, 0, 0, 0);
        continue;
      }
      final start = i;
      i++;
      var closed = false;
      while (i < n) {
        final ch = src.codeUnitAt(i);
        if (ch == _backslash) {
          i += 2;
          continue;
        }
        if (ch == c) {
          if (pSql && i + 1 < n && src.codeUnitAt(i + 1) == c) {
            i += 2;
            continue;
          }
          i++;
          closed = true;
          break;
        }
        if (ch == _lf) break;
        i++;
      }
      if (!closed) ev(start, 1, 2, 0, 0, 0);
      continue;
    }

    if (_fullWidth(c)) ev(i, 1, 3, c, 0, 0);

    if (_idStart(c)) {
      final start = i;
      i++;
      while (i < n && _idPart(src.codeUnitAt(i))) {
        i++;
      }
      idents.addAll(<int>[start, i]);
      continue;
    }

    if (_digit(c)) {
      i++;
      while (i < n) {
        final ch = src.codeUnitAt(i);
        final ascii = (ch >= 0x30 && ch <= 0x39) ||
            (ch >= 0x61 && ch <= 0x7a) ||
            (ch >= 0x41 && ch <= 0x5a) ||
            ch == 0x5f;
        if (ascii || ch == 0x2e) {
          i++;
        } else {
          break;
        }
      }
      continue;
    }

    if (c == 0x7b || c == 0x28 || c == 0x5b) {
      stack.addAll(<int>[c, i]);
      i++;
      continue;
    }
    if (c == 0x7d || c == 0x29 || c == 0x5d) {
      if (stack.isEmpty) {
        ev(i, 1, 4, c, 0, 0);
      } else {
        final openCh = stack[stack.length - 2];
        final openAt = stack[stack.length - 1];
        stack.removeRange(stack.length - 2, stack.length);
        final want = openCh == 0x7b
            ? 0x7d
            : openCh == 0x28
                ? 0x29
                : 0x5d;
        if (c != want) ev(i, 1, 5, want, openCh, _lineOfOffset(src, openAt));
      }
      i++;
      continue;
    }

    i++;
  }

  return (
    masked: String.fromCharCodes(units),
    idents: idents,
    lines: lines,
    stack: stack,
    events: events,
  );
}

const List<String> _fixed = <String>[
  'int a = 1; // 注释 「」\n/* b */ (x [y { }',
  "fn f<'a>(x: &'a str) {}\n",
  'var re = /https?:\\/\\//;\nvar t = 1;\n',
  'class A {\n  string s = @"C:\\\\temp";\n}\n',
  'class A {\n  string s = @"unterminated\n',
  "var s = '''hi''';\n",
  "var s = '''unterminated\nvar t = 1;\n",
  '"""doc""" + """x\\""" + """y"""',
  "select * from t where a = 'it''s';\n",
  "-- 注释\nselect 'x' -- tail\n",
  '#!/bin/sh\n# 注释 )))\necho "hi"\n',
  '<!-- a --> <x> </x>\n<!-- ( [ { -->\n',
  '/* a /* b */ c */\n',
  '/* unclosed ( [ {\n// x\n',
  'a = "x\\"y"; b = \'z\\\\\'; c = "\\',
  '「」；，（）＝“”‘’｛｝％：。！',
  'x = （a，b）；\n',
  '} ) ] } ) ]',
  '{ ( [',
  '{ ) }',
  '([)]',
  '({[}])',
  '0x1F 1e3 1_000 3.14 .5 1..2 0xFFL',
  '\$a _b if_x 变量 123abc',
  'a😀b{😀}',
  '\r\n\r\n',
  '// only comment',
  '/a/[b]/c/gi; x = a / b / c;',
  'a = b / c // d\ne = f /g/ h',
  'return /re/g;\n',
  "it's fine; don't break",
  "a'",
  "'a'",
  "'''",
  'x = `tpl ${1 + 2}`;\n',
  '#include <x>\n#define Y(a) (a)\n',
  'a # comment (\n',
];

const List<List<Object>> _profiles = <List<Object>>[
  <Object>[0, '', ''],
  <Object>[1 | 16, '/*', '*/'],
  <Object>[1 | 2 | 16, '/*', '*/'],
  <Object>[1 | 2 | 16 | 128, '/*', '*/'],
  <Object>[1 | 16 | 32 | 64 | 128, '/*', '*/'],
  <Object>[8, '', ''],
  <Object>[4 | 8, '', ''],
  <Object>[1 | 4 | 16, '/*', '*/'],
  <Object>[16, '<!--', '-->'],
  <Object>[1 | 2 | 16 | 64 | 128, '/*', '*/'],
];

void main() {
  group('pp_code_scan 与 Dart 回退逐位一致', () {
    test('固定用例 × 全部画像', () {
      final saved = RustDiff.codeScanMinUnits;
      RustDiff.codeScanMinUnits = 0; // 测试里短文本也要走内核
      try {
        for (final src in _fixed) {
          for (final prof in _profiles) {
            final flags = prof[0] as int;
            final open = prof[1] as String;
            final close = prof[2] as String;
            final rust = RustDiff.codeScan(src, flags, open, close);
            expect(rust, isNotNull, reason: 'native asset 未加载（text=$src flags=$flags）');
            final ref = _refScan(src, flags, open, close);
            expect(rust!.masked, ref.masked, reason: 'masked: $src / flags=$flags');
            expect(rust.idents.toList(), ref.idents, reason: 'idents: $src / flags=$flags');
            expect(rust.lines.toList(), ref.lines, reason: 'lines: $src / flags=$flags');
            expect(rust.stack.toList(), ref.stack, reason: 'stack: $src / flags=$flags');
            expect(rust.events.toList(), ref.events, reason: 'events: $src / flags=$flags');
          }
        }
      } finally {
        RustDiff.codeScanMinUnits = saved;
      }
    });

    test('随机 fuzz（500 例）', () {
      final saved = RustDiff.codeScanMinUnits;
      RustDiff.codeScanMinUnits = 0;
      const alphabet = <String>[
        '/', '*', '\\', "'", '"', '`', '#', '-', '<', '!', '>', '(', ')', '[', ']', '{', '}', //
        ';', '.', ' ', 'a', '1', 'A', '\n', '\t', '\$', '@', '_', '中', '；', '，', '（', '）',
        '＝', '。', '！', '％', '：', '😀', '~', '?', '|', '&', '=',
      ];
      const frags = <String>['/*', '*/', '//', '<!--', '-->', "'''", '@"', "\\'", '/a/g', '--', '#', '；'];
      final rng = Random(0x1ce5ca);
      for (var k = 0; k < 500; k++) {
        final buf = StringBuffer();
        final len = 1 + rng.nextInt(40);
        for (var j = 0; j < len; j++) {
          buf.write(alphabet[rng.nextInt(alphabet.length)]);
        }
        if (rng.nextInt(10) < 3) buf.write(frags[rng.nextInt(frags.length)]);
        final src = buf.toString();
        final prof = _profiles[rng.nextInt(_profiles.length)];
        final flags = prof[0] as int;
        final open = prof[1] as String;
        final close = prof[2] as String;
        final rust = RustDiff.codeScan(src, flags, open, close);
        expect(rust, isNotNull, reason: 'native asset 未加载');
        final ref = _refScan(src, flags, open, close);
        expect(rust!.masked, ref.masked, reason: 'masked: $src / $flags');
        expect(rust.idents.toList(), ref.idents, reason: 'idents: $src / $flags');
        expect(rust.lines.toList(), ref.lines, reason: 'lines: $src / $flags');
        expect(rust.stack.toList(), ref.stack, reason: 'stack: $src / $flags');
        expect(rust.events.toList(), ref.events, reason: 'events: $src / $flags');
      }
      RustDiff.codeScanMinUnits = saved;
    });

    test('大输入（容量协商 -2 路径）', () {
      final saved = RustDiff.codeScanMinUnits;
      RustDiff.codeScanMinUnits = 0;
      final buf = StringBuffer();
      for (var k = 0; k < 2000; k++) {
        buf.write('  final value_$k = compute($k, "item"); // 注释\n');
      }
      final src = buf.toString();
      final rust = RustDiff.codeScan(src, 1 | 16, '/*', '*/');
      expect(rust, isNotNull, reason: 'native asset 未加载');
      final ref = _refScan(src, 1 | 16, '/*', '*/');
      expect(rust!.masked, ref.masked);
      expect(rust.idents.length, ref.idents.length);
      expect(rust.lines.length, ref.lines.length);
      expect(rust.events.toList(), ref.events);
      expect(rust.stack.toList(), ref.stack);
      RustDiff.codeScanMinUnits = saved;
    });

    test('短文本 / 非法块注释串 → 返回 null（调用方回退 Dart）', () {
      final saved = RustDiff.codeScanMinUnits;
      RustDiff.codeScanMinUnits = 256;
      try {
        expect(RustDiff.codeScan('a', 0, '', ''), isNull, reason: '短文本不走内核');
        RustDiff.codeScanMinUnits = 0;
        final big = 'x' * 600;
        expect(RustDiff.codeScan(big, 16, '', ''), isNull, reason: '有块注释标志但没有块注释串');
        expect(RustDiff.codeScan(big, 16, '/*', ''), isNull);
        expect(RustDiff.codeScan(big, 16, '/*', '*/'), isNotNull);
        // 非法标志位（内核自己也会拒）
        expect(RustDiff.codeScan(big, 0x4000, '', ''), isNull);
      } finally {
        RustDiff.codeScanMinUnits = saved;
      }
    });

    test('CodeLint.check：内核与 Dart 回退的诊断完全一致', () {
      final cases = <List<String>>[
        <String>['Dart', 'dart'], // 语言名 / key
        <String>['JavaScript', 'javascript'],
        <String>['C#', 'csharp'],
        <String>['Rust', 'rust'],
        <String>['Python', 'python'],
        <String>['Shell', 'bash'],
        <String>['Java', 'java'],
        <String>['CSS', 'css'],
        <String>['SQL', 'sql'],
      ];
      final sources = <String>[
        // 逐条都超过 256 个码元，保证真的走内核（短的那条另外验证走 Dart 也一致）
        "void main() {\n  final s = 'unterminated;\n  print(s);\n" + ('  // 注释行 x\n' * 40),
        'var re = /https?:\\/\\//;\nvar t = 1;\n' + ('  var a = 1; // 注释\n' * 40),
        'class A {\n  string s = @"C:\\\\temp";\n  string t = @"oops\n' + ('  int x = 1;\n' * 40),
        "fn f<'a>(x: &'a str) {}\n/* 注释\n" + ('  let a = 1;\n' * 40),
        'def f():\n    x = "abc\n    return x\n' + ('    y = 1  # 注释\n' * 40),
        'if [ -f x ]; then\n  echo hi\n' + ('  # 注释 )))\n' * 40),
        'public class A {\n  void f() {\n    int a = (1 + 2;\n' + ('    int b = 3;\n' * 40),
        'a {\n  color: red\n  margin: 0;\n' + ('  /* x */ padding: 1px;\n' * 40),
        'select * from t where a = \'x;\n-- 注释\n' + ('select 1;\n' * 40),
        'x = （1，2）；\n' + ('a = 1; // 注释\n' * 40),
      ];
      final savedMin = RustDiff.codeScanMinUnits;
      final savedEnabled = RustDiff.enabled;
      try {
        for (final c in cases) {
          for (final src in sources) {
            RustDiff.enabled = true;
            final withKernel =
                CodeLint.check(src, langLabel: c[0], langKey: c[1], chinese: false, styleRules: true);
            RustDiff.enabled = false;
            final without =
                CodeLint.check(src, langLabel: c[0], langKey: c[1], chinese: false, styleRules: true);
            RustDiff.enabled = true;
            expect(withKernel.diagnostics.length, without.diagnostics.length,
                reason: '诊断条数: ${c[0]} / $src');
            for (var k = 0; k < without.diagnostics.length; k++) {
              final a = withKernel.diagnostics[k];
              final b = without.diagnostics[k];
              expect(
                  <Object>[a.line, a.column, a.start, a.length, a.code, a.message, a.replacement ?? ''],
                  <Object>[b.line, b.column, b.start, b.length, b.code, b.message, b.replacement ?? ''],
                  reason: '${c[0]} 第 $k 条诊断: $src');
            }
          }
        }
      } finally {
        RustDiff.codeScanMinUnits = savedMin;
        RustDiff.enabled = savedEnabled;
      }
    });
  });
}
