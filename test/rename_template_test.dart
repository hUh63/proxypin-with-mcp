import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/utils/rename_template.dart';

void main() {
  group('RenameTemplate.expand', () {
    test('默认模板保持原名', () {
      expect(RenameTemplate.expand('{P}{S}', name: 'abc.txt'), 'abc.txt');
    });

    test('{P} 去掉扩展名、{S} 带点', () {
      expect(RenameTemplate.expand('{P}_v2{S}', name: 'main.dart'), 'main_v2.dart');
    });

    test('{F} 是完整原名', () {
      expect(RenameTemplate.expand('{F}.bak', name: 'a.json'), 'a.json.bak');
    });

    test('{N} 从给定数字开始递增', () {
      expect(RenameTemplate.expand('{P}_{1}{S}', name: 'x.txt', index: 0), 'x_1.txt');
      expect(RenameTemplate.expand('{P}_{1}{S}', name: 'x.txt', index: 4), 'x_5.txt');
      expect(RenameTemplate.expand('{0}{S}', name: 'x.txt', index: 10), '10.txt');
    });

    test('{zN} 从 N 开始并补零', () {
      expect(RenameTemplate.expand('{z8}', name: 'x', index: 0), '08');
      expect(RenameTemplate.expand('{z8}', name: 'x', index: 3), '11');
      // 至少两位，超过宽度自然增长
      expect(RenameTemplate.expand('{P}_{z2}{S}', name: 'x.txt', index: 0), 'x_02.txt');
      expect(RenameTemplate.expand('{z2}', name: 'x', index: 99), '101');
    });

    test('{T} 按时间格式展开', () {
      final t = DateTime(2026, 11, 30, 9, 5, 7);
      expect(
        RenameTemplate.expand('{T}{S}', name: 'a.md', time: t),
        '2026-11-30_09-05-07.md',
      );
      expect(
        RenameTemplate.expand('{T}', name: 'a', time: t, timePattern: 'yyyyMMdd'),
        '20261130',
      );
      // 年月日缩写 / 全名，以及 12 小时制 + 上午下午标记
      expect(
        RenameTemplate.formatTime(t, 'EEE, MMM d, yyyy h:mm a'),
        'Mon, Nov 30, 2026 9:05 AM',
      );
      expect(
        RenameTemplate.formatTime(t, 'EEEE MMMM HH:mm:ss'),
        'Monday November 09:05:07',
      );
      expect(RenameTemplate.formatTime(DateTime(2026, 1, 2, 0, 3, 4), 'h a'), '12 AM');
      expect(RenameTemplate.formatTime(t, 'SSS'), '000');
      // 不认识的字母原样输出，字面字符保留
      expect(RenameTemplate.formatTime(t, 'T_yyyy'), 'T_2026');
    });

    test('双扩展名只剥最后一个', () {
      expect(RenameTemplate.expand('{P}{S}', name: 'arch.tar.gz'), 'arch.tar.gz');
      expect(RenameTemplate.expand('{P}+{S}', name: 'arch.tar.gz'), 'arch.tar+.gz');
    });

    test('点开头的名字不算扩展名', () {
      expect(RenameTemplate.expand('{P}|{S}', name: '.env'), '.env|');
    });

    test('认不出的变量原样保留', () {
      expect(RenameTemplate.expand('{Q}-{P}', name: 'a.txt'), '{Q}-a');
    });

    test('空模板得到空串', () {
      expect(RenameTemplate.expand('', name: 'a.txt'), '');
    });
  });

  group('RenameTemplate.applyReplace', () {
    test('普通替换', () {
      expect(RenameTemplate.applyReplace('a-b-c', '-', '_'), 'a_b_c');
    });

    test('查找为空时原样返回', () {
      expect(RenameTemplate.applyReplace('abc', '', 'x'), 'abc');
    });

    test('正则替换支持分组引用', () {
      expect(
        RenameTemplate.applyReplace('img_001', r'img_(\d+)', r'pic-$1', regex: true),
        'pic-001',
      );
      expect(
        RenameTemplate.applyReplace('img_001', r'img_(\d+)', r'pic-${1}', regex: true),
        'pic-001',
      );
    });

    test('越界分组当空串', () {
      expect(RenameTemplate.applyReplace('ab', 'a(b)', r'$2', regex: true), '');
    });

    test('非法正则抛 FormatException', () {
      expect(
        () => RenameTemplate.applyReplace('a', '[', 'x', regex: true),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('RenameTemplate.validate', () {
    test('正常名字通过', () {
      expect(RenameTemplate.validate('a.txt'), isNull);
      expect(RenameTemplate.validate('中文 名.md'), isNull);
    });

    test('空名字', () {
      expect(RenameTemplate.validate('   '), 'empty');
    });

    test('非法字符', () {
      for (final bad in ['a/b', 'a\\b', 'a:b', 'a*b', 'a?b', 'a"b', 'a<b', 'a>b', 'a|b']) {
        expect(RenameTemplate.validate(bad), 'illegal', reason: bad);
      }
    });

    test('点与双点', () {
      expect(RenameTemplate.validate('.'), 'illegal');
      expect(RenameTemplate.validate('..'), 'illegal');
    });

    test('超长', () {
      expect(RenameTemplate.validate('a' * 241), 'tooLong');
    });
  });
}
