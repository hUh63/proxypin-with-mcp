import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/rust_diff.dart';
import 'package:proxypin/utils/text_diff.dart';

List<String> _sig(List<LineDiff> diffs) =>
    [for (final d in diffs) '${d.type.name}|${d.leftLine}|${d.rightLine}|${d.text}'];

void main() {
  test('Rust 内核 code asset 真正被调用（没有回退 Dart）', () {
    // 构建钩子 hook/build.dart 会把 rust/ 编成 code asset；调一次带相似行的 diff，
    // 失败会被 RustDiff 捕获并回退 Dart（failed 置 true）。这里断言没回退。
    RustDiff.enabled = true;
    final out = diffLines('alpha beta gamma\nalpha beta delta', 'alpha beta gamma!\nalpha beta epsilon');
    expect(out, isNotEmpty);
    expect(RustDiff.failed, isFalse,
        reason: 'native_toolchain_rust 构建的 proxypin_core 未加载，pairLines 已回退 Dart 实现');
  });

  test('Rust 相似度加权行配对与 Dart 实现结果逐条一致', () {
    final cases = <(String, String)>[
      // 相似行 + 完全不同的行
      (
        'void main() {\n'
            '  print("hello world");\n'
            '  final x = 1;\n'
            '  final y = 2;\n'
            '  print("done");\n'
            '}\n',
        'void main() {\n'
            '  print("hello world!");\n'
            '  final x = 10;\n'
            '  final y = 20;\n'
            '  print("done");\n'
            '}\n',
      ),
      // 整段重写：没有任何相似对（maxSim < similarity 的早退路径）
      (
        'aaaa bbbb cccc dddd eeee\n1111 2222 3333 4444 5555\nzzzz zzzz zzzz zzzz zzzz',
        'pppp qqqq rrrr ssss tttt\n9999 8888 7777 6666 5555\nxxxx xxxx xxxx xxxx xxxx',
      ),
      // 中文 / 空行 / 尾部空行
      (
        '第一行中文内容\n\n第二行中文内容，有更多文字\n\n第三行',
        '第一行中文内容！\n\n第二行中文内容，有更多的文字\n\n第四行',
      ),
      // 超长行（>2000 字符走「共同前缀比例」粗分路径）
      ('${'x' * 2500}alpha${'y' * 200}', '${'x' * 2500}beta${'y' * 200}'),
      // 顺序交叉：加权 LCS 要保序（不交叉配对）
      (
        'alpha line one\nalpha line two\nalpha line three',
        'alpha line three!\nalpha line one!\nalpha line two!',
      ),
      // 仅空白差异（验证忽略开关下归一化后的 key 交给 Rust 依然一致）
      ('if (x) {\n  run();\n}', 'if (x) {\n\trun();\n}'),
    ];

    for (final (left, right) in cases) {
      for (final ignoreWs in [false, true]) {
        RustDiff.enabled = false;
        final dartOut = diffLines(left, right, ignoreWhitespace: ignoreWs);
        RustDiff.enabled = true;
        if (!RustDiff.available) break;
        final rustOut = diffLines(left, right, ignoreWhitespace: ignoreWs);
        expect(_sig(rustOut), _sig(dartOut),
            reason: 'left=$left right=$right ignoreWhitespace=$ignoreWs');
      }
    }
    RustDiff.enabled = true;
  });

  test('Rust 行配对收益基准（110×110 行的相似度矩阵 + DP）', () {
    // 两侧没有完全相同的行 → Patience 无锚点，整段落入 _pairLines(110,110)=12100 格。
    // 每行约 100 字符，正是「大块改写」这种最吃 CPU 的场景。
    final left = [
      for (var i = 0; i < 110; i++)
        'final result$i = computeSomething($i, "alpha beta gamma delta $i"); // padding text to make the line longer'
    ].join('\n');
    final right = [
      for (var i = 0; i < 110; i++)
        'final result$i = computeSomething($i + 1, "alpha beta gamma epsilon $i"); // padding text to make the line longer'
    ].join('\n');

    RustDiff.enabled = false;
    diffLines(left, right); // warmup (Dart JIT)
    final sw = Stopwatch()..start();
    final dartOut = diffLines(left, right);
    sw.stop();
    final dartMs = sw.elapsedMicroseconds / 1000.0;

    RustDiff.enabled = true;
    if (!RustDiff.available) {
      // ignore: avoid_print
      print('[rust_pair_lines] Rust 内核不可用，跳过基准对比（Dart ${dartMs.toStringAsFixed(1)}ms）');
      return;
    }
    diffLines(left, right); // warmup (asset 首次绑定)
    sw
      ..reset()
      ..start();
    final rustOut = diffLines(left, right);
    sw.stop();
    final rustMs = sw.elapsedMicroseconds / 1000.0;

    expect(_sig(rustOut), _sig(dartOut));
    final speedup = rustMs > 0 ? dartMs / rustMs : 0.0;
    // ignore: avoid_print
    print('[rust_pair_lines] 110×110 rows: Dart ${dartMs.toStringAsFixed(1)}ms, '
        'Rust ${rustMs.toStringAsFixed(1)}ms, speedup ${speedup.toStringAsFixed(1)}x');

    // 宽松断言：只防「Rust 路径反而退化到不可接受」，避免 CI 抖动导致假红。
    expect(rustMs, lessThan(dartMs * 2 + 100));
  });
}
