// compareTables(ignoreRowOrder:) 的用例。
//
// 场景：两份从不同系统导出的表，内容基本一样、行顺序不同。
// 按行号对齐会把几乎每行都标成「变了」，看不出真正多了哪几行。
import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/rust_diff.dart';
import 'package:proxypin/utils/table_diff.dart';

TableDiffResult _cmp(String left, String right,
    {bool ignoreRowOrder = false,
    bool ignoreCase = false,
    String? key,
    Set<String> ignoreColumns = const <String>{}}) {
  return compareTables(
    parseTable(left),
    parseTable(right),
    keyColumn: key,
    ignoreCase: ignoreCase,
    ignoreWhitespace: false,
    ignoreRowOrder: ignoreRowOrder,
    ignoreColumns: ignoreColumns,
  );
}

void main() {
  test('行顺序不同：忽略行序后完全没有变化', () {
    const left = 'name,age\nTom,3\nAmy,4\nBob,5';
    const right = 'name,age\nBob,5\nTom,3\nAmy,4';
    final strict = _cmp(left, right);
    expect(strict.changedRowCount, greaterThan(0), reason: '按行号对齐会整片标红');
    final loose = _cmp(left, right, ignoreRowOrder: true);
    expect(loose.changedRowCount, 0);
    expect(loose.addedRows, 0);
    expect(loose.removedRows, 0);
  });

  test('忽略行序时多出来的行仍算新增', () {
    const left = 'name,age\nTom,3\nAmy,4';
    const right = 'name,age\nAmy,4\nTom,3\nZoe,9';
    final r = _cmp(left, right, ignoreRowOrder: true);
    expect(r.addedRows, 1);
    expect(r.removedRows, 0);
  });

  test('忽略行序时少掉的行仍算删除', () {
    const left = 'name,age\nTom,3\nAmy,4\nBob,5';
    const right = 'name,age\nAmy,4\nTom,3';
    final r = _cmp(left, right, ignoreRowOrder: true);
    expect(r.removedRows, 1);
    expect(r.addedRows, 0);
  });

  test('改了一个格子的行会被配对成「修改」，不是删+增', () {
    const left = 'name,age\nTom,3\nAmy,4';
    const right = 'name,age\nAmy,9\nTom,3';
    final r = _cmp(left, right, ignoreRowOrder: true);
    expect(r.addedRows, 0);
    expect(r.removedRows, 0);
    final changed = r.rows.where((x) => x.state == TableRowState.changed).toList();
    expect(changed.length, 1, reason: 'Amy 那行的 age 变了');
    expect(changed.first.changedColumns.isNotEmpty, true);
  });

  test('ignoreCase 也作用在忽略行序的签名上', () {
    const left = 'name,age\nTom,3';
    const right = 'name,age\ntom,3';
    expect(_cmp(left, right, ignoreRowOrder: true).changedRowCount, greaterThan(0));
    expect(_cmp(left, right, ignoreRowOrder: true, ignoreCase: true).changedRowCount, 0);
  });

  test('选了主键列时按主键对齐，忽略行序不参与', () {
    const left = 'id,name\n1,Tom\n2,Amy';
    const right = 'id,name\n2,Amy\n1,Tom';
    final r = _cmp(left, right, key: 'id', ignoreRowOrder: true);
    expect(r.changedRowCount, 0);
    expect(r.rowKey, 'id');
  });

  test('两边完全一样：忽略行序结果一致', () {
    const same = 'a,b\n1,2\n3,4';
    final r = _cmp(same, same, ignoreRowOrder: true);
    expect(r.identical, true);
  });

  test('列数不同（有一侧多一列）时不崩，只是配对变宽松', () {
    const left = 'a,b\n1,2';
    const right = 'a,b,c\n1,2,9';
    final r = _cmp(left, right, ignoreRowOrder: true);
    expect(r.rows.length, greaterThan(0));
  });

  group('忽略指定列', () {
    const left = 'id,ts,name\n1,2026-01-01,Tom\n2,2026-01-02,Amy';
    const right = 'id,ts,name\n1,2026-11-15,Tom\n2,2026-11-15,Amy';

    test('不忽略时，只有时间戳不同的行也算变了', () {
      expect(_cmp(left, right).changedRowCount, 2);
    });

    test('忽略 ts 列后，两行都没有变化', () {
      final r = _cmp(left, right, ignoreColumns: {'ts'});
      expect(r.changedRowCount, 0);
    });

    test('忽略列后单元格里的变化仍然被发现', () {
      const r2 = 'id,ts,name\n1,2026-11-15,Tommy\n2,2026-11-15,Amy';
      final r = _cmp(left, r2, ignoreColumns: {'ts'});
      expect(r.changedRowCount, 1, reason: 'Tom 改成了 Tommy');
    });

    test('忽略列 + 忽略行序可以一起用', () {
      const r3 = 'id,ts,name\n2,2026-11-15,Amy\n1,2026-11-15,Tom';
      final r = _cmp(left, r3, ignoreColumns: {'ts'}, ignoreRowOrder: true);
      expect(r.changedRowCount, 0);
    });

    test('忽略主键列不影响按主键对齐（主键仍用于配对）', () {
      const r4 = 'id,ts,name\n2,2026-11-15,Amy\n1,2026-11-15,Tom';
      final r = _cmp(left, r4, key: 'id', ignoreColumns: {'id', 'ts'});
      expect(r.changedRowCount, 0);
    });
  });

  group('忽略列：支持 #列号', () {
    // 表头重名是最能体现 #列号价值的地方：按名字忽略会连带忽略所有同名列，
    // 而 #N 只作用于指定那一列。
    const left = 'id,v,v\n1,A,B\n2,C,D\n';
    const right = 'id,v,v\n1,A,X\n2,C,Y\n'; // 只有第 3 列变了

    test('按名字忽略会同时忽略两列同名列 → 看不到任何差异', () {
      final r = _cmp(left, right, key: 'id', ignoreColumns: {'v'});
      expect(r.changedRowCount, 0);
    });

    test('按 #2 只忽略第一列 v，第 3 列的变化仍然被发现', () {
      final r = _cmp(left, right, key: 'id', ignoreColumns: {'#2'});
      expect(r.changedRowCount, 2);
    });

    test('按 #3 忽略真正变化的那一列 → 无差异', () {
      final r = _cmp(left, right, key: 'id', ignoreColumns: {'#3'});
      expect(r.changedRowCount, 0);
    });

    test('#1 忽略自增 id 列，按 name 对齐后无差异', () {
      const l = 'id,name\n1,tom\n2,amy\n';
      const rr = 'id,name\n9,tom\n8,amy\n';
      final r = _cmp(l, rr, key: 'name', ignoreColumns: {'#1'});
      expect(r.changedRowCount, 0);
    });

    test('越界 / 非法的 #N 不抛异常', () {
      final r = _cmp(left, right, key: 'id', ignoreColumns: {'#99', '#x', '#'});
      expect(r, isNotNull);
    });

    test('名字和列号可以混着用', () {
      final r = _cmp(left, right, key: 'id', ignoreColumns: {'#1', 'v'});
      expect(r.changedRowCount, 0);
    });
  });

  // ---------------------------------------------------------------------------
  // Rust 内核（pp_table_pair）：第二轮「按内容贪心配对行」的整数内核。
  // 期望值由独立 Python 模型（`table_pair_model.py`，逐行直译原 Dart 三重循环）
  // 算出来写死；同时拿「关掉内核的 Dart 回退」做逐条对拍。
  // ---------------------------------------------------------------------------
  group('按内容配对行（内核 vs Dart 回退）', () {
    String dump(TableDiffResult r) => [
          'key=${r.rowKey}',
          for (final c in r.columns)
            'col ${c.name} ${c.leftIndex}/${c.rightIndex} ${c.state.name} ${c.changedCells}',
          for (final x in r.rows)
            'row ${x.leftIndex}/${x.rightIndex} ${x.state.name} ${x.changedColumns.join("+")}',
          'summary ${r.changedRowCount}/${r.addedRows}/${r.removedRows}/${r.changedColumnCount}',
        ].join(' | ');

    TableDiffResult run(String l, String r,
        {bool ignoreCase = false,
        bool ignoreWhitespace = false,
        Set<String> ignoreColumns = const <String>{},
        String? key}) {
      return compareTables(
        parseTable(l),
        parseTable(r),
        keyColumn: key,
        ignoreCase: ignoreCase,
        ignoreWhitespace: ignoreWhitespace,
        ignoreRowOrder: true,
        ignoreColumns: ignoreColumns,
      );
    }

    TableDiffResult dartOnly(String l, String r,
        {bool ignoreCase = false,
        bool ignoreWhitespace = false,
        Set<String> ignoreColumns = const <String>{},
        String? key}) {
      final keep = RustDiff.enabled;
      RustDiff.enabled = false;
      try {
        return run(l, r,
            ignoreCase: ignoreCase,
            ignoreWhitespace: ignoreWhitespace,
            ignoreColumns: ignoreColumns,
            key: key);
      } finally {
        RustDiff.enabled = keep;
      }
    }

    test('行序不同 + 改一格 → 配对成「修改」（Python 模型期望值）', () {
      const l = 'name,age,city\nTom,3,NY\nAmy,4,LA\nBob,5,SF';
      const r = 'name,age,city\nBob,5,SF\nTom,3,BJ\nAmy,4,LA';
      final res = run(l, r);
      expect(res.rows.map((x) => [x.leftIndex, x.rightIndex, x.state.name, x.changedColumns]).toList(), [
        [0, 1, 'changed', [2]],
        [1, 2, 'unchanged', []],
        [2, 0, 'unchanged', []],
      ]);
      expect(dump(res), dump(dartOnly(l, r)));
    });

    test('相似度不到一半 → 配不上（删 + 增），50% 时刚好配上', () {
      const l = 'name,age\nTom,3\nAmy,4\nBob,5';
      const r = 'name,age\nAmy,4\nTom,9\nZoe,1';
      final res = run(l, r);
      expect(res.rows.map((x) => [x.leftIndex, x.rightIndex, x.state.name, x.changedColumns]).toList(), [
        [0, 1, 'changed', [1]],
        [1, 0, 'unchanged', []],
        [2, -1, 'removed', []],
        [-1, 2, 'added', []],
      ]);
      expect(dump(res), dump(dartOnly(l, r)));
    });

    test('三列表：2/3 列相同 → 配上并指出变化的列', () {
      const l = 'a,b,c\nx,y,z\n1,2,3\np,q,r';
      const r = 'a,b,c\nu,v,w\n1,2,3\np,q,zz';
      final res = run(l, r);
      expect(res.rows.map((x) => [x.leftIndex, x.rightIndex, x.state.name, x.changedColumns]).toList(), [
        [0, -1, 'removed', []],
        [1, 1, 'unchanged', []],
        [2, 2, 'changed', [2]],
        [-1, 0, 'added', []],
      ]);
      expect(dump(res), dump(dartOnly(l, r)));
    });

    test('忽略大小写 + 忽略空白：归一化后一致的行直接配对', () {
      const l = 'name,note\nTom,"A  B"\nAmy,x';
      const r = 'name,note\nAmy,x\nTom,"a b"';
      final res = run(l, r, ignoreCase: true, ignoreWhitespace: true);
      expect(res.rows.map((x) => [x.leftIndex, x.rightIndex, x.state.name]).toList(), [
        [0, 1, 'unchanged'],
        [1, 0, 'unchanged'],
      ]);
      expect(dump(res), dump(dartOnly(l, r, ignoreCase: true, ignoreWhitespace: true)));
    });

    test('被忽略的列既不参与相似度、也不会出现在 changedColumns 里', () {
      const l = 'name,note\nTom,A\nAmy,B';
      const r = 'name,note\nAmy,B2\nTom,A';
      final res = run(l, r, ignoreColumns: {'note'});
      expect(res.rows.map((x) => [x.leftIndex, x.rightIndex, x.state.name]).toList(), [
        [0, 1, 'unchanged'],
        [1, 0, 'unchanged'],
      ]);
      expect(dump(res), dump(dartOnly(l, r, ignoreColumns: {'note'})));
    });

    test('随机表：内核与 Dart 回退逐位一致（含重复行 / 空表 / 行列不等长）', () {
      // 固定种子的伪随机，保证可复现。
      var seed = 0x2545F491;
      int next() {
        seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF;
        return seed;
      }

      const pool = ['', 'a', 'A', ' a ', 'a  b', 'b', 'x', '中', '中 文', '1', '10'];
      String mkTable(int rows, int cols) {
        final sb = StringBuffer();
        sb.write([for (var c = 0; c < cols; c++) 'h$c'].join(','));
        for (var i = 0; i < rows; i++) {
          sb.write('\n');
          // 每行 85% 概率给足列数，剩下故意少几列（parseTable 会补齐，但直接构造
          // TableData 时不会 —— 这里主要压在「补齐后仍有空单元格」的路径上）。
          final w = next() % 10 < 8 ? cols : (next() % (cols + 1));
          sb.write([for (var c = 0; c < w; c++) pool[next() % pool.length]].join(','));
        }
        return sb.toString();
      }

      for (var round = 0; round < 60; round++) {
        final cols = 1 + next() % 4;
        final l = mkTable(next() % 7, cols);
        final r = mkTable(next() % 7, cols);
        final ignoreCase = next() % 2 == 0;
        final ignoreWhitespace = next() % 2 == 0;
        final ignored = <String>{if (next() % 5 == 0) 'h0'};
        final a = run(l, r,
            ignoreCase: ignoreCase, ignoreWhitespace: ignoreWhitespace, ignoreColumns: ignored);
        final b = dartOnly(l, r,
            ignoreCase: ignoreCase, ignoreWhitespace: ignoreWhitespace, ignoreColumns: ignored);
        expect(dump(a), dump(b), reason: 'L=$l\nR=$r');
      }
    });
  });
}
