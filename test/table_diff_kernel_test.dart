import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/rust_diff.dart';
import 'package:proxypin/utils/table_diff.dart';

/// `pp_table_compare`（Rust 内核）必须与 `table_diff.dart` 里的 Dart 回退
/// **逐字段一致**：`compareTables` 的列状态、每行的状态与「变化列下标」都要对上。
///
/// 内核侧另有 200 条独立 Python 模型生成的向量（`rust/src/tablecmp_vectors.txt`）。
///
/// 注意：内核只在「勾了忽略大小写 / 忽略空白」时启用（`_compareChangedCells` 里
/// 两个都没勾就直接走 Dart —— 那时 Dart 的 `==` 最快，内核还要多拷一份单元格）。

/// 把一份对比结果摊成「可逐字段比较」的字符串列表。
List<String> _dump(TableDiffResult r) => <String>[
      'key=${r.rowKey}',
      'cols=${r.columns.map((c) => '${c.name}/${c.leftIndex}/${c.rightIndex}/${c.state.index}/${c.changedCells}').join('|')}',
      for (final row in r.rows)
        'row ${row.leftIndex}/${row.rightIndex}/${row.state.index}/'
            '${row.changedColumns.join(",")}',
    ];

TableData _table(List<List<String>> rows, List<String> headers) =>
    TableData(headers: headers, rows: rows, delimiter: ',');

void main() {
  final savedMin = RustDiff.tableCompareMinCells;

  tearDown(() {
    RustDiff.tableCompareMinCells = savedMin;
    RustDiff.enabled = true;
  });

  group('pp_table_compare 与 Dart 回退一致', () {
    test('固定用例：忽略大小写 / 忽略空白 / 两者 / 都不勾', () {
      final left = _table(<List<String>>[
        <String>['1', '  Alice ', ' 12 ', 'a b'],
        <String>['2', 'BOB', '13', ' x  y '],
        <String>['3', 'carol', '14', 'z'],
      ], <String>['id', 'name', 'age', 'note']);
      final right = _table(<List<String>>[
        <String>['1', 'alice', '12', 'a  b'],
        <String>['2', 'Bob', ' 13 ', 'x y'],
        <String>['3', 'CAROL', '14', 'Z'],
      ], <String>['id', 'name', 'age', 'note']);
      for (final ignoreCase in <bool>[false, true]) {
        for (final ignoreWhitespace in <bool>[false, true]) {
          // 强制小表也走内核
          RustDiff.tableCompareMinCells = 0;
          RustDiff.enabled = true;
          final withKernel = compareTables(left, right,
              ignoreCase: ignoreCase, ignoreWhitespace: ignoreWhitespace);
          RustDiff.enabled = false;
          final fallback = compareTables(left, right,
              ignoreCase: ignoreCase, ignoreWhitespace: ignoreWhitespace);
          RustDiff.enabled = true;
          expect(_dump(withKernel), _dump(fallback),
              reason: 'ignoreCase=$ignoreCase ignoreWhitespace=$ignoreWhitespace');
        }
      }
    });

    test('主键对齐 + 忽略列 + 增删行/列', () {
      final left = _table(<List<String>>[
        <String>['1', 'Alice', 'ts-1'],
        <String>['2', 'Bob', 'ts-2'],
        <String>['3', 'Carol', 'ts-3'],
      ], <String>['id', 'name', 'stamp']);
      final right = _table(<List<String>>[
        <String>['2', 'bob', 'ts-9'],
        <String>['1', 'ALICE', 'ts-8'],
        <String>['4', 'Dave', 'ts-4'],
      ], <String>['id', 'name', 'stamp']);
      RustDiff.tableCompareMinCells = 0;
      RustDiff.enabled = true;
      final withKernel = compareTables(left, right,
          keyColumn: 'id', ignoreCase: true, ignoreWhitespace: true, ignoreColumns: <String>{'stamp'});
      RustDiff.enabled = false;
      final fallback = compareTables(left, right,
          keyColumn: 'id', ignoreCase: true, ignoreWhitespace: true, ignoreColumns: <String>{'stamp'});
      RustDiff.enabled = true;
      expect(_dump(withKernel), _dump(fallback));
    });

    test('列名对不上（按列下标忽略）+ 只忽略空白', () {
      final left = _table(<List<String>>[
        <String>[' a ', '1'],
        <String>[' b ', '2'],
      ], <String>['名称', '时间']);
      final right = _table(<List<String>>[
        <String>['a', 'x'],
        <String>['  b', 'y'],
      ], <String>['name', 'timestamp']);
      RustDiff.tableCompareMinCells = 0;
      RustDiff.enabled = true;
      final withKernel = compareTables(left, right, ignoreWhitespace: true, ignoreColumns: <String>{'#2'});
      RustDiff.enabled = false;
      final fallback = compareTables(left, right, ignoreWhitespace: true, ignoreColumns: <String>{'#2'});
      RustDiff.enabled = true;
      expect(_dump(withKernel), _dump(fallback));
    });

    test('含带大小写映射的非 ASCII（É）→ 内核回 -3 回退 Dart，结果仍一致', () {
      final left = _table(<List<String>>[
        <String>['É', 'b'],
        <String>['café', 'd'],
      ], <String>['k', 'v']);
      final right = _table(<List<String>>[
        <String>['é', 'B'],
        <String>['CAFÉ', 'D'],
      ], <String>['k', 'v']);
      RustDiff.tableCompareMinCells = 0;
      RustDiff.enabled = true;
      final withKernel = compareTables(left, right, ignoreCase: true, ignoreWhitespace: true);
      RustDiff.enabled = false;
      final fallback = compareTables(left, right, ignoreCase: true, ignoreWhitespace: true);
      RustDiff.enabled = true;
      expect(_dump(withKernel), _dump(fallback));
    });

    test('中文表格（无大小写映射）照样走内核且结果一致', () {
      final left = _table(<List<String>>[
        <String>['订单  1', '张三'],
        <String>['订单 2', ' 李四 '],
      ], <String>['标题', '姓名']);
      final right = _table(<List<String>>[
        <String>['订单 1', '张三'],
        <String>['订单  2', '李四'],
      ], <String>['标题', '姓名']);
      RustDiff.tableCompareMinCells = 0;
      RustDiff.enabled = true;
      final withKernel = compareTables(left, right, ignoreCase: true, ignoreWhitespace: true);
      RustDiff.enabled = false;
      final fallback = compareTables(left, right, ignoreCase: true, ignoreWhitespace: true);
      RustDiff.enabled = true;
      expect(_dump(withKernel), _dump(fallback));
    });

    test('随机 fuzz（60 例）：两条路径逐字段一致', () {
      final pool = <String>[
        '', 'a', 'A', ' a ', 'a  b', 'a\tb', '  ', 'x', 'xx', 'a b ', ' a\tb', '1', '2',
        'hello', 'HELLO', ' hello ', 'a\nb', '中文 表', '订单  1', '订单 1',
      ];
      final rng = Random(0x5eed);
      var checked = 0;
      for (var k = 0; k < 60; k++) {
        final ncols = 1 + rng.nextInt(4);
        final nrows = 1 + rng.nextInt(5);
        final headers = <String>[for (var c = 0; c < ncols; c++) 'c$c'];
        final left = _table(<List<String>>[
          for (var r = 0; r < nrows; r++) <String>[for (var c = 0; c < ncols; c++) pool[rng.nextInt(pool.length)]],
        ], headers);
        final right = _table(<List<String>>[
          for (var r = 0; r < 1 + rng.nextInt(5); r++)
            <String>[for (var c = 0; c < ncols; c++) pool[rng.nextInt(pool.length)]],
        ], headers);
        final ignoreCase = rng.nextBool();
        final ignoreWhitespace = rng.nextBool();
        RustDiff.tableCompareMinCells = 0;
        RustDiff.enabled = true;
        final withKernel = compareTables(left, right,
            ignoreCase: ignoreCase, ignoreWhitespace: ignoreWhitespace);
        RustDiff.enabled = false;
        final fallback = compareTables(left, right,
            ignoreCase: ignoreCase, ignoreWhitespace: ignoreWhitespace);
        RustDiff.enabled = true;
        expect(_dump(withKernel), _dump(fallback),
            reason: 'ignoreCase=$ignoreCase ignoreWhitespace=$ignoreWhitespace');
        checked++;
      }
      expect(checked, 60);
    });

    test('不勾任何宽松选项时不走内核（tableCompareCells 门槛之外也有明确短路）', () {
      final left = _table(<List<String>>[
        <String>['a', 'b'],
      ], <String>['x', 'y']);
      final right = _table(<List<String>>[
        <String>['a', 'c'],
      ], <String>['x', 'y']);
      RustDiff.tableCompareMinCells = 0;
      final r = compareTables(left, right);
      expect(r.rows.first.changedColumns, <int>[1]);
    });
  });
}
