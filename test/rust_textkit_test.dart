import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/rust_diff.dart';
import 'package:proxypin/utils/table_diff.dart';
import 'package:proxypin/utils/zh_convert.dart';

/// Dart 参考实现：和 `table_diff.dart::_splitRecords` 一模一样的状态机
/// （Rust 内核 `pp_csv_records` 必须和它逐位一致）。
List<List<String>> _refSplitRecords(String text, String delim) {
  final rows = <List<String>>[];
  var row = <String>[];
  final cell = StringBuffer();
  var inQuote = false;
  var i = 0;
  final n = text.length;
  while (i < n) {
    final ch = text[i];
    if (inQuote) {
      if (ch == '"') {
        if (i + 1 < n && text[i + 1] == '"') {
          cell.write('"');
          i += 2;
          continue;
        }
        inQuote = false;
        i++;
        continue;
      }
      cell.write(ch);
      i++;
      continue;
    }
    if (ch == '"' && cell.isEmpty) {
      inQuote = true;
      i++;
      continue;
    }
    if (ch == delim) {
      row.add(cell.toString());
      cell.clear();
      i++;
      continue;
    }
    if (ch == '\r') {
      i++;
      continue;
    }
    if (ch == '\n') {
      row.add(cell.toString());
      cell.clear();
      rows.add(row);
      row = <String>[];
      i++;
      continue;
    }
    cell.write(ch);
    i++;
  }
  if (cell.isNotEmpty || row.isNotEmpty) {
    row.add(cell.toString());
    rows.add(row);
  }
  return rows;
}

void main() {
  group('pp_csv_records（Rust）与 Dart 参考实现一致', () {
    test('固定用例：引号 / CRLF / 空行 / 未闭合引号 / 非 ASCII', () {
      const fixed = <String>[
        'a,b\nc,d',
        'a,b\n1,"x\ny"\n',
        'a,b\r\nc,d\r\n',
        'a,b\n"unclosed',
        ',,,',
        '\n',
        'a\n\n',
        'a\r\n',
        '\r\r',
        '"say ""hi"""',
        '"ab"cd,e',
        'ab"cd,e',
        '"",x',
        '"a\r\nb",c',
        '|a|b|',
        'a,b,',
        '姓名,年龄\n张三,30\n😀,1',
        'x',
      ];
      for (final t in fixed) {
        for (final d in const [',', '\t', ';', '|', '"', '\n', '\r']) {
          final rust = RustDiff.csvRecords(t, d);
          expect(rust, isNotNull, reason: 'native asset 未加载: $t (delim=$d)');
          expect(rust, _refSplitRecords(t, d), reason: 'text=$t delim=$d');
        }
      }
    });

    test('不适用的输入返回 null（调用方回退 Dart）', () {
      // 空串
      expect(RustDiff.csvRecords('', ','), isNull);
      // 多字符分隔符：Dart 侧 `text[i] == delim` 永远不成立，内核直接不接
      expect(RustDiff.csvRecords('a||b', '||'), isNull);
    });

    test('随机对拍 2000 例（含代理对 / 引号 / 分隔符 / CR / LF）', () {
      final rnd = Random(20270169);
      const alphabet = <String>['a', 'b', ',', '"', '\r', '\n', '中', '😀', ' ', '\t'];
      const delims = <String>[',', '\t', ';', '|', '"', '\n', '\r'];
      var checked = 0;
      for (var k = 0; k < 2000; k++) {
        final len = rnd.nextInt(48);
        final sb = StringBuffer();
        for (var i = 0; i < len; i++) {
          sb.write(alphabet[rnd.nextInt(alphabet.length)]);
        }
        final text = sb.toString();
        if (text.isEmpty) continue;
        final d = delims[rnd.nextInt(delims.length)];
        final rust = RustDiff.csvRecords(text, d);
        expect(rust, isNotNull, reason: 'native asset 未加载: $text');
        expect(RustDiff.failed, isFalse);
        expect(rust, _refSplitRecords(text, d), reason: 'text=${text.codeUnits} delim=$d');
        checked++;
      }
      expect(checked, greaterThan(1900));
    });
  });

  group('parseTable 走内核后语义不变', () {
    test('BOM + 基本解析', () {
      final t = parseTable('\uFEFFid,name\n1,Tom');
      expect(t.delimiter, ',');
      expect(t.headers, ['id', 'name']);
      expect(t.rows, [
        ['1', 'Tom'],
      ]);
    });

    test('CRLF 与尾随换行', () {
      final t = parseTable('a,b\r\nc,d\r\n');
      expect(t.headers, ['a', 'b']);
      expect(t.rows, [
        ['c', 'd'],
      ]);
    });

    test('引号内的换行不断行（含尾随换行）', () {
      final t = parseTable('a,b\n1,"x\ny"\n');
      expect(t.headers, ['a', 'b']);
      expect(t.rows, [
        ['1', 'x\ny'],
      ]);
    });

    test('中间的空行被丢掉', () {
      final t = parseTable('a,b\n1,2\n\n3,4');
      expect(t.rows, [
        ['1', '2'],
        ['3', '4'],
      ]);
    });

    test('未闭合引号：剩余内容作为最后一个单元格', () {
      final t = parseTable('a,b\n"unclosed');
      expect(t.headers, ['a', 'b']);
      expect(t.rows, [
        ['unclosed', ''],
      ]);
    });

    test('多字符分隔符走 Dart 回退：整行不切', () {
      final t = parseTable('a||b||c\n1||2||3', delimiter: '||');
      expect(t.delimiter, '||');
      expect(t.headers, ['a||b||c']);
      expect(t.rows, [
        ['1||2||3'],
      ]);
    });

    test('列数按最宽的行补齐，缺的表头用「列N」', () {
      final t = parseTable('h1,h2\n1,2,3');
      expect(t.headers, ['h1', 'h2', '列3']);
      expect(t.rows, [
        ['1', '2', '3'],
      ]);
    });

    test('管道分隔的 markdown 表（首尾空单元格）', () {
      final t = parseTable('|a|b|\n|1|2|', delimiter: '|');
      expect(t.headers, ['列1', 'a', 'b', '列4']);
      expect(t.rows, [
        ['', '1', '2', ''],
      ]);
    });

    test('整行都是空白字符时按全空行丢弃', () {
      final t = parseTable('  ,  \n1,2');
      expect(t.headers, ['1', '2']);
      expect(t.rows, isEmpty);
    });

    test('空文本', () {
      final t = parseTable('');
      expect(t.headers, isEmpty);
      expect(t.rows, isEmpty);
      expect(t.delimiter, ',');
    });

    test('TSV 自动识别', () {
      final t = parseTable('a\tb\n1\t2');
      expect(t.delimiter, '\t');
      expect(t.headers, ['a', 'b']);
      expect(t.rows, [
        ['1', '2'],
      ]);
    });

    test('「忽略大小写 + 忽略空白」的按位置比较不受影响', () {
      final l = parseTable('id,name\n1,"A  B"');
      final r = parseTable('id,name\n1,"a b"');
      final res = compareTables(l, r, ignoreCase: true, ignoreWhitespace: true);
      expect(res.identical, isTrue);
    });
  });

  group('pp_zh_map（Rust）与 ZhConvert 语义一致', () {
    test('固定映射（期望值由 Dart 表逐位算出）', () {
      expect(ZhConvert.toTraditional('汉字转换后台发'), '漢字轉換後台發');
      expect(ZhConvert.toSimplified('漢字轉換後台發'), '汉字转换后台发');
      expect(ZhConvert.toTraditional('繁體中文测试'), '繁體中文測試');
      expect(ZhConvert.toSimplified('繁體中文測試'), '繁体中文测试');
      expect(ZhConvert.toTraditional('台'), '台');
      expect(ZhConvert.toTraditional('繁'), '繁');
      expect(ZhConvert.tableSize, 2553);
    });

    test('原样透传：空串 / ASCII / emoji / 孤立代理项', () {
      expect(ZhConvert.toTraditional(''), '');
      expect(ZhConvert.toSimplified(''), '');
      expect(ZhConvert.toTraditional('abc123 !'), 'abc123 !');
      expect(ZhConvert.toSimplified('abc123 !'), 'abc123 !');
      expect(ZhConvert.toTraditional('😀🚀'), '😀🚀');
      expect(ZhConvert.toSimplified('😀🚀'), '😀🚀');
      // 孤立代理项（0xD83D 单放）也要原样带过去，长度不变
      final lone = String.fromCharCode(0xD83D) + '中' + String.fromCharCode(0xDE00);
      expect(ZhConvert.toTraditional(lone).length, lone.length);
      expect(ZhConvert.toTraditional(lone), lone);
      expect(ZhConvert.toSimplified(lone), lone);
    });

    test('长度恒等（单字一一映射）', () {
      const s = '中文 abc 😀 漢字 简体字 轉換';
      expect(ZhConvert.toTraditional(s).length, s.length);
      expect(ZhConvert.toSimplified(s).length, s.length);
    });

    test('looksTraditional 只看「有没有命中简→繁表的键」', () {
      expect(ZhConvert.looksTraditional(''), isFalse);
      expect(ZhConvert.looksTraditional('hello 123'), isFalse);
      expect(ZhConvert.looksTraditional('汉字'), isTrue);
      expect(ZhConvert.looksTraditional('简体'), isTrue);
      expect(ZhConvert.looksTraditional('漢字'), isFalse);
      expect(ZhConvert.looksTraditional('繁體'), isFalse);
      expect(ZhConvert.looksTraditional('😀漢'), isFalse);
    });
  });
}
