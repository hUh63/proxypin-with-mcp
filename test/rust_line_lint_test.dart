import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/rust_diff.dart';
import 'package:proxypin/utils/code_lint.dart';

/// `pp_line_lint_scan` / `pp_control_paren_scan`（Rust 内核）必须与
/// `code_lint.dart` 里的 Dart 回退**逐字段一致**：分号、`case` 冒号、缩进、
/// 控制关键字缺括号这四类诊断的 `line / column / start / length / severity /
/// code / message / suggestion / replacement` 全部要对上。
///
/// 内核侧另有 260 条（行级）+ 200 条（控制关键字）独立 Python 模型生成的向量
/// （`rust/src/linelint_vectors.txt` / `rust/src/ctrlparen_vectors.txt`）做同样的事。

/// 把一份报告摊成「可逐字段比较」的字符串列表。
List<String> _diags(LintReport r) => <String>[
      for (final d in r.diagnostics)
        '${d.line}:${d.column}:${d.start}:${d.length}:${d.severity.index}:'
            '${d.code}:${d.message}|${d.suggestion ?? ''}|${d.replacement ?? ''}',
    ];

void main() {
  final savedMin = RustDiff.lineScanMinUnits;

  tearDown(() {
    RustDiff.lineScanMinUnits = savedMin;
    RustDiff.enabled = true;
  });

  group('pp_line_lint_scan 与 Dart 回退一致', () {
    test('内核真的被用上了（短文本也强制走内核）', () {
      RustDiff.lineScanMinUnits = 0;
      final src = 'int a = 1\nint b = 2;\n' + ('  int c = 3;\n' * 30);
      final scan = RustDiff.codeScan(src, 1 | 16, '/*', '*/');
      expect(scan, isNotNull, reason: 'native asset 未加载（pp_code_scan）');
      final tops = <int>[];
      final deltas = <int>[];
      for (var k = 0; k + 1 < scan!.lines.length; k += 2) {
        tops.add(scan.lines[k]);
        deltas.add(scan.lines[k + 1]);
      }
      final ev = RustDiff.lineScan(src, scan.masked, tops, deltas, 1 | 2 | 4 | 8);
      expect(ev, isNotNull, reason: 'native asset 未加载（pp_line_lint_scan）');
      expect(ev!.length % 4, 0, reason: '事件表是 [offset, len, kind, p1] 四元组');
      // 第一行少了分号 → 至少有一条缺分号事件
      expect(ev.where((v) => v == 0).isNotEmpty, isTrue);
    });

    test('含非 ASCII 空白时内核主动放弃 → 返回 null（回退 Dart）', () {
      RustDiff.lineScanMinUnits = 0;
      final src = 'int a\u3000= 1\nint b = 2;\n' + ('  int c = 3;\n' * 30);
      final scan = RustDiff.codeScan(src, 1 | 16, '/*', '*/');
      expect(scan, isNotNull);
      final ev = RustDiff.lineScan(src, scan!.masked, const <int>[], const <int>[], 1 | 2);
      expect(ev, isNull, reason: '全角空格属于「非 ASCII 空白」，字段语义交给 Dart');
      // 但整体检查结果仍然要和「强制 Dart」一致
      RustDiff.lineScanMinUnits = 0;
      final withKernel = CodeLint.check(src, langLabel: 'Dart', langKey: 'dart', chinese: false, styleRules: true);
      RustDiff.enabled = false;
      final fallback = CodeLint.check(src, langLabel: 'Dart', langKey: 'dart', chinese: false, styleRules: true);
      expect(_diags(withKernel), _diags(fallback));
    });

    test('固定用例 × 多种语言：诊断逐字段一致', () {
      RustDiff.lineScanMinUnits = 0;
      final langs = <List<String>>[
        <String>['Dart', 'dart'],
        <String>['C#', 'csharp'],
        <String>['Java', 'java'],
        <String>['JavaScript', 'javascript'],
        <String>['Rust', 'rust'],
        <String>['Python', 'python'],
        <String>['Kotlin', 'kotlin'],
        <String>['Go', 'go'],
        <String>['C', 'c'],
      ];
      final sources = <String>[
        'int a = 1\nint b = 2;\nfoo(bar)\n',
        'class Foo\n{\n  void bar()\n  {\n    int a = 1\n  }\n}\n',
        'public class A\nnamespace B\nenum C\nstruct D\n',
        'switch (v) {\ncase 1\n  break\ncase 2:\n  break\n}\n',
        'if x\nwhile y\nfor z\nforeach w\n',
        'else if x\n{ y = 1 }\n',
        'var re = /a/g;\nif (re) { }\n',
        'template<class T>\nwhere T : class\nvoid f()\n',
        'def f():\n    x = 1\n  y = 2\n',
        'if a:\nb = 1\n  c = 2\n',
        '  \tmixed\n\t  mixed2\n    fine\n',
        'Console.W\nSystem.Console\ncons\n',
        'class A :\n  base(x)\n{\n}\n',
        '@Override\n#region X\nint z = 3\n#endif\n',
        'do\n  x = 1\nwhile (0)\n',
        'x = obj.if;\nelse if x\nfor(;;){}\n',
        'a = 1 // 注释\n/* 块注释\n   还在注释里 */\nb = 2\n',
        // 长文本（超过 512 码元的真实内核门槛）
        'void main() {\n'
            '  int a = 1\n'
            '  if (a > 0) {\n'
            '    print(a)\n'
            '  }\n'
            '  switch (a) {\n'
            '  case 1\n'
            '    break;\n'
            '  }\n'
            '}\n'
            '${'  final value = compute(i, "item-1");\n' * 40}',
      ];
      var checked = 0;
      for (final lang in langs) {
        for (final src in sources) {
          RustDiff.enabled = true;
          final withKernel =
              CodeLint.check(src, langLabel: lang[0], langKey: lang[1], chinese: false, styleRules: true);
          RustDiff.enabled = false;
          final fallback =
              CodeLint.check(src, langLabel: lang[0], langKey: lang[1], chinese: false, styleRules: true);
          RustDiff.enabled = true;
          expect(_diags(withKernel), _diags(fallback), reason: '${lang[0]} / $src');
          checked++;
        }
      }
      expect(checked, langs.length * sources.length);
    });

    test('四个内核事件都会被映射成对应诊断', () {
      RustDiff.lineScanMinUnits = 0;
      // 缺分号 + 缺 `{` + case 缺冒号（C# 的 p.indented=false，缩进检查本来就不跑）
      const src = 'public class A\ncase 1\n  \tx = 1\nint y = 2\n';
      final r = CodeLint.check(src, langLabel: 'C#', langKey: 'csharp', chinese: false, styleRules: true);
      final codes = r.diagnostics.map((d) => d.code).toSet();
      expect(codes.contains('missing-semicolon'), isTrue, reason: '$codes');
      expect(codes.contains('type-body'), isTrue, reason: '$codes');
      expect(codes.contains('case-colon'), isTrue, reason: '$codes');
      // 关掉内核必须给出完全一样的结果
      RustDiff.enabled = false;
      final f = CodeLint.check(src, langLabel: 'C#', langKey: 'csharp', chinese: false, styleRules: true);
      expect(_diags(r), _diags(f));
      // 混合缩进只在缩进敏感语言上检查（缩进事件 kind=3 由 flags 4 驱动）
      const py = 'def f():\n  \tx = 1\n  y = 2\n';
      RustDiff.enabled = true;
      final r2 = CodeLint.check(py, langLabel: 'Python', langKey: 'python', chinese: false, styleRules: true);
      final c2 = r2.diagnostics.map((d) => d.code).toSet();
      expect(c2.contains('mixed-indent'), isTrue, reason: '$c2');
      RustDiff.enabled = false;
      final f2 = CodeLint.check(py, langLabel: 'Python', langKey: 'python', chinese: false, styleRules: true);
      expect(_diags(r2), _diags(f2));
      RustDiff.enabled = true;
    });

    test('块缩进（上一行以 : 结尾）在两条路径上给出同样的建议', () {
      RustDiff.lineScanMinUnits = 0;
      const src = 'if x:\nvalue = 1\nnext = 2\n';
      final withKernel = CodeLint.check(src, langLabel: 'Python', langKey: 'python', chinese: false, styleRules: true);
      RustDiff.enabled = false;
      final fallback = CodeLint.check(src, langLabel: 'Python', langKey: 'python', chinese: false, styleRules: true);
      expect(_diags(withKernel), _diags(fallback));
      final block = withKernel.diagnostics.where((d) => d.code == 'block-indent').toList();
      expect(block.isNotEmpty, isTrue, reason: '上一行以 : 结尾，这一行没缩进应该报');
      if (block.isNotEmpty) {
        expect(block.first.replacement, isNotNull);
        expect(block.first.replacement!.startsWith(' '), isTrue);
      }
    });

    test('随机 fuzz（120 例）：分号 / case / 缩进 / 括号 逐字段一致', () {
      RustDiff.lineScanMinUnits = 0;
      const alphabet = <String>[
        'a', 'b', 'x', '1', ' ', '  ', '\t', '\n', '\n', '{', '}', '(', ')', '[', ']',
        ';', ':', '.', '?', '=', '+', '#', '@', '"', "'", '-', '/', '*', '\$', '_',
      ];
      const frags = <String>[
        'case ', 'case 1', 'default', 'if ', 'if(', 'while ', 'else ', 'do ', 'try',
        'public class ', 'struct ', 'class B', 'Console.W', 'label:', 'return x', '=>',
        '// c', '/* c */', '  \t', 'tab\there', 'else if x',
      ];
      final rng = Random(0x1a2b3c);
      var checked = 0;
      for (var k = 0; k < 120; k++) {
        final buf = StringBuffer();
        final len = 1 + rng.nextInt(60);
        for (var j = 0; j < len; j++) {
          buf.write(alphabet[rng.nextInt(alphabet.length)]);
        }
        if (rng.nextInt(10) < 4) buf.write(frags[rng.nextInt(frags.length)]);
        final src = buf.toString();
        final lang = <List<String>>[
          <String>['Dart', 'dart'],
          <String>['C#', 'csharp'],
          <String>['Python', 'python'],
        ][rng.nextInt(3)];
        RustDiff.enabled = true;
        final withKernel =
            CodeLint.check(src, langLabel: lang[0], langKey: lang[1], chinese: false, styleRules: true);
        RustDiff.enabled = false;
        final fallback =
            CodeLint.check(src, langLabel: lang[0], langKey: lang[1], chinese: false, styleRules: true);
        RustDiff.enabled = true;
        expect(_diags(withKernel), _diags(fallback), reason: '${lang[0]} / $src');
        checked++;
      }
      expect(checked, 120);
    });
  });

  group('样式（_checkStyle）与预处理配对（_checkPreprocessor）内核路径', () {
    test('内核真的被用上了：pp_line_lint_scan 的 flags 16/32 给出对应事件', () {
      RustDiff.lineScanMinUnits = 0;
      final src = 'int a = 1;   \n\n\n\n#if A\n#endif\n#region R\n'
          '${'int b = 2;\n' * 30}';
      final scan = RustDiff.codeScan(src, 1 | 16, '/*', '*/');
      expect(scan, isNotNull, reason: 'native asset 未加载（pp_code_scan）');
      // 样式：行尾空白 + 连续空行
      final style = RustDiff.lineScan(src, scan!.masked, const <int>[], const <int>[], 16);
      expect(style, isNotNull, reason: 'native asset 未加载（pp_line_lint_scan F_STYLE）');
      final kinds = <int>[for (var k = 0; k + 3 < style!.length; k += 4) style[k + 2]];
      expect(kinds.contains(5), isTrue, reason: '行尾空白事件（kind 5）: $kinds');
      expect(kinds.contains(6), isTrue, reason: '连续空行事件（kind 6）: $kinds');
      // 预处理：#region 没有 #endregion → kind 10（未闭合，len 固定 7）
      final pre = RustDiff.lineScan(src, scan.masked, const <int>[], const <int>[], 32);
      expect(pre, isNotNull);
      final pk = <int>[for (var k = 0; k + 3 < pre!.length; k += 4) pre[k + 2]];
      expect(pk.contains(10), isTrue, reason: '未闭合 #region（kind 10）: $pk');
    });

    test('样式：固定用例两条路径逐字段一致', () {
      RustDiff.lineScanMinUnits = 0;
      final cases = <String>[
        'int a = 1;   \nint b = 2;\t\n',
        'a\r\nb  \r\nc\r\n',
        '\n\n\n\nint x = 1;\n',
        'int a = 1;  \n\n\n\n\nb = 2;\n',
        '   \n\t\n  \nint ok = 1;\n',
        'no newline at eof',
        '',
        'only trailing spaces   ',
      ];
      for (final src in cases) {
        for (final lang in <List<String>>[
          <String>['Dart', 'dart'],
          <String>['Python', 'python'],
          <String>['JavaScript', 'javascript'],
        ]) {
          RustDiff.enabled = true;
          final withKernel =
              CodeLint.check(src, langLabel: lang[0], langKey: lang[1], chinese: false, styleRules: true);
          RustDiff.enabled = false;
          final fallback =
              CodeLint.check(src, langLabel: lang[0], langKey: lang[1], chinese: false, styleRules: true);
          RustDiff.enabled = true;
          expect(_diags(withKernel), _diags(fallback), reason: '${lang[0]} / $src');
          final codes = withKernel.diagnostics.map((d) => d.code).toSet();
          if (src.endsWith(' ')) {
            expect(codes.contains('trailing-space'), isTrue, reason: '行尾空白: $src');
          }
          if (!src.isEmpty && !src.endsWith('\n')) {
            expect(codes.contains('eof-newline'), isTrue, reason: '末尾无换行: $src');
          }
        }
      }
    });

    test('样式：长文本 + 随机（80 例）两条路径一致', () {
      RustDiff.lineScanMinUnits = 0;
      final rng = Random(0x5701e);
      const frags = <String>[
        'int a = 1;', 'int b = 2;   ', 'x = 1;\t', '  indented', '\t  mixed',
        '', '', '', '', '   ', '\t', 'a\r', 'b  \r', '// c', 'return x',
      ];
      for (var k = 0; k < 80; k++) {
        final n = 1 + rng.nextInt(24);
        final buf = StringBuffer();
        for (var j = 0; j < n; j++) {
          buf.write(frags[rng.nextInt(frags.length)]);
          if (j + 1 < n) buf.write('\n');
        }
        if (rng.nextBool()) buf.write('\n');
        final src = buf.toString();
        RustDiff.enabled = true;
        final withKernel =
            CodeLint.check(src, langLabel: 'Dart', langKey: 'dart', chinese: false, styleRules: true);
        RustDiff.enabled = false;
        final fallback =
            CodeLint.check(src, langLabel: 'Dart', langKey: 'dart', chinese: false, styleRules: true);
        RustDiff.enabled = true;
        expect(_diags(withKernel), _diags(fallback), reason: 'src=${src.replaceAll('\n', '⏎')}');
      }
    });

    test('预处理配对：固定用例 + 随机（60 例）两条路径一致', () {
      RustDiff.lineScanMinUnits = 0;
      final cases = <String>[
        '#if A\n#endif\n#region R\n#endregion\nint a = 1;\n',
        '  #endif\n#endif\n#endregion\nint a = 1;\n',
        '  #ifdef X\n#region Y\n#else\n#elif Z\nint a = 1;\n',
        '#if A\n#if B\n#endif\n#region\nint a = 1;\n',
        '#ifx\n#ifdefx\n#if\n#endif\nint a = 1;\n',
        'x = 1 #endif\n#endif\nint a = 1;\n',
        '#if A\nint a = 1;   \n\n\n\n#endif\n#region R\n',
        '#region top\n#if X\n#endif\n#endregion\n',
      ];
      for (final src in cases) {
        RustDiff.enabled = true;
        final withKernel =
            CodeLint.check(src, langLabel: 'C#', langKey: 'csharp', chinese: false, styleRules: true);
        RustDiff.enabled = false;
        final fallback =
            CodeLint.check(src, langLabel: 'C#', langKey: 'csharp', chinese: false, styleRules: true);
        RustDiff.enabled = true;
        expect(_diags(withKernel), _diags(fallback), reason: src.replaceAll('\n', '⏎'));
        final pre = withKernel.diagnostics.where((d) => d.code == 'unclosed-preproc').toList();
        if (src.contains('#if A') && src.contains('#region R') && !src.contains('#endregion')) {
          expect(pre.isNotEmpty, isTrue, reason: '未闭合的 #region 要报: $src');
        }
      }
      final rng = Random(0xc0ffee);
      const frags = <String>[
        '#if A', '#ifdef B', '#ifndef C', '#endif', '#else', '#elif D', '#region R',
        '#endregion', '  #endif', '\t#region X', 'x = 1', 'int a = 1;', '  #if Q',
        '#ifx', '#endregion ', '',
      ];
      for (var k = 0; k < 60; k++) {
        final n = 1 + rng.nextInt(16);
        final buf = StringBuffer();
        for (var j = 0; j < n; j++) {
          buf.write(frags[rng.nextInt(frags.length)]);
          buf.write('\n');
        }
        final src = buf.toString();
        RustDiff.enabled = true;
        final withKernel =
            CodeLint.check(src, langLabel: 'C#', langKey: 'csharp', chinese: false, styleRules: true);
        RustDiff.enabled = false;
        final fallback =
            CodeLint.check(src, langLabel: 'C#', langKey: 'csharp', chinese: false, styleRules: true);
        RustDiff.enabled = true;
        expect(_diags(withKernel), _diags(fallback), reason: src.replaceAll('\n', '⏎'));
      }
    });

    test('_checkBlockPairs 逐行扫描与 anchored 收尾：bash / lua / vb 双路径一致', () {
      RustDiff.lineScanMinUnits = 0;
      final samples = <List<String>>[
        <String>['bash', 'bash', 'if [ -f x ]; then\n  echo hi\nfi\nfor i in 1 2; do\necho \$i\ndone\n'],
        <String>['bash', 'bash', 'if true\n  echo hi\n'],
        <String>['bash', 'bash', 'if true; then\n  fi\nfi\n'],
        <String>['lua', 'lua', 'if x then\n  for i=1,10 do\n  end\n'],
        <String>['lua', 'lua', 'repeat\n  x = 1\nuntil y\n'],
        <String>['Visual Basic', 'vb', 'Public Sub Foo()\n  If x Then\n  End If\n'],
        <String>['Visual Basic', 'vb', 'Sub Bar\nEnd Sub\n'],
        <String>['Ruby', 'ruby', 'def foo\n  if x\n    y\n  end\n'],
        <String>['Ruby', 'ruby', 'x = 1 if y\n'],
        <String>['Fortran', 'fortran', 'do i = 1, 10\nend do\n'],
      ];
      for (final s in samples) {
        // 注意：_checkBlockPairs 与内核路径无关，这里锁的是「Dart 侧零分配改造后
        // 结果不变」—— 两条路径（内核 on / off）的整份诊断必须仍然逐字段一致。
        RustDiff.enabled = true;
        final withKernel =
            CodeLint.check(s[2], langLabel: s[0], langKey: s[1], chinese: false, styleRules: true);
        RustDiff.enabled = false;
        final fallback =
            CodeLint.check(s[2], langLabel: s[0], langKey: s[1], chinese: false, styleRules: true);
        RustDiff.enabled = true;
        expect(_diags(withKernel), _diags(fallback), reason: '${s[1]} / ${s[2]}');
      }
    });
  });

  group('pp_control_paren_scan 与 Dart 回退一致', () {
    test('固定用例', () {
      const cases = <String>[
        'if (a) {}\nwhile x {}\n',
        'x = obj.if;\nelse if x\nfor(;;){}\n',
        'switch x\n',
        'lock o {}\n',
        'do x; while y\n',
        'int if_count = 0;\nif  \t x\n',
        'if\nwhile\n',
        'switch (v) {\n  case 1:\n}\n',
      ];
      for (final src in cases) {
        final r = CodeLint.check(src, langLabel: 'C#', langKey: 'csharp', chinese: false, styleRules: true);
        RustDiff.enabled = false;
        final f = CodeLint.check(src, langLabel: 'C#', langKey: 'csharp', chinese: false, styleRules: true);
        RustDiff.enabled = true;
        expect(_diags(r), _diags(f), reason: src);
      }
    });

    test('controlParenScan 直接调用：短文本返回 null，够长时与 Dart 数出来的一致', () {
      RustDiff.lineScanMinUnits = 512;
      expect(RustDiff.controlParenScan('if x'), isNull, reason: '短文本不走内核');
      RustDiff.lineScanMinUnits = 0;
      final src = 'if (a) {}\nwhile x {}\n' + ('for (int i = 0; i < n; i++) {}\n' * 20);
      final scan = RustDiff.codeScan(src, 1 | 16, '/*', '*/');
      expect(scan, isNotNull, reason: 'native asset 未加载（pp_code_scan）');
      final ev = RustDiff.controlParenScan(scan!.masked);
      expect(ev, isNotNull, reason: 'native asset 未加载（pp_control_paren_scan）');
      expect(ev!.length, 2, reason: '只有 while x 一处');
      expect(ev[0], scan.masked.indexOf('while'));
      expect(ev[1], 5);
    });
  });
}
