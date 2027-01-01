// 「忽略数字」这条开关必须在两个入口都生效：
//   - 行级 diff（diffLines / diffLinesByPosition）
//   - 对齐行（alignedDiffRows → 并排视图）
//
// 之前 alignedDiffRows 调 diffLines 时漏传了 ignoreNumbers，于是并排视图里
// 「只差一个数字」的行照样标成修改，而差异块/摘要（走 diffLines）说它们相等——
// 同一份文本两个结论，扫一眼就是「对齐视图的差异条和红色对不上」。
import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/utils/text_diff.dart';

void main() {
  const a = 'ts=2024-01-01 id=1001\nname=proxypin\nline=3';
  const b = 'ts=2024-02-02 id=2002\nname=proxypin\nline=7';

  group('ignoreNumbers', () {
    test('diffLines：只差数字的行算相等', () {
      expect(diffLines(a, b).every((d) => d.type == LineDiffType.equal), isFalse);
      expect(diffLines(a, b, ignoreNumbers: true).every((d) => d.type == LineDiffType.equal), isTrue);
    });

    test('diffLinesByPosition：只差数字的行算相等', () {
      expect(diffLinesByPosition(a, b).every((d) => d.type == LineDiffType.equal), isFalse);
      expect(
          diffLinesByPosition(a, b, ignoreNumbers: true).every((d) => d.type == LineDiffType.equal),
          isTrue);
    });

    test('alignedDiffRows：并排行全部是 equal（不再标成修改）', () {
      final rows = alignedDiffRows(a, b, ignoreNumbers: true);
      expect(rows.length, 3);
      expect(rows.every((r) => r.type == DiffRowType.equal), isTrue);
      // 关掉开关时确实有差异，证明上面不是「永远相等」
      expect(alignedDiffRows(a, b).any((r) => r.type != DiffRowType.equal), isTrue);
    });

    test('alignedDiffRows(alignByLine: true) 同样生效', () {
      final rows = alignedDiffRows(a, b, alignByLine: true, ignoreNumbers: true);
      expect(rows.length, 3);
      expect(rows.every((r) => r.type == DiffRowType.equal), isTrue);
    });

    test('忽略数字只归一比较键，不改行号与显示文本', () {
      final rows = alignedDiffRows(a, b, ignoreNumbers: true);
      expect(rows[0].leftText, 'ts=2024-01-01 id=1001');
      expect(rows[0].leftLine, 1);
      expect(rows[0].rightLine, 1);
      // 注意：相等行的文本来自由 diffs 携带的那一份（= 左侧原文），
      // 所以这里只锁左文本与行号，不锁右文本。
    });
  });
}
