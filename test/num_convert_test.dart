/*
 * 进制/字节/浮点互转的回归。
 *
 * 重点：hexToDouble 的 float64 分支以前没有上界检查 —— 17 位以上的 hex 会被
 * BigInt.toInt() 静默截成 64 位，`0x10000000000000001` 截成 1 之后
 * setUint64(0, 1) 照样成功，于是「非法输入」被解成一个看似正常的 double
 * （4.9e-324），调用方永远拿不到 null。float32 分支本来就有检查，这里补齐。
 */
import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/utils/num_convert.dart';

void main() {
  group('NumConvert.hexToDouble', () {
    test('float32 位模式', () {
      expect(NumConvert.hexToDouble('40490FDB', asFloat32: true), closeTo(3.1415927, 1e-6));
      expect(NumConvert.hexToDouble('7FC00000', asFloat32: true)!.isNaN, isTrue);
      expect(NumConvert.hexToDouble('FF800000', asFloat32: true), double.negativeInfinity);
    });

    test('float64 位模式', () {
      expect(NumConvert.hexToDouble('3FF0000000000000'), 1.0);
      expect(NumConvert.hexToDouble('400921FB54442D18'), closeTo(3.141592653589793, 1e-15));
    });

    test('超长 hex 返回 null，而不是截断后的假值', () {
      // 2^64 + 1：截断成 1 之后会解出 4.9e-324
      expect(NumConvert.hexToDouble('10000000000000001'), isNull);
      expect(NumConvert.hexToDouble('FFFFFFFFFFFFFFFFF'), isNull);
      expect(NumConvert.hexToDouble('FF00000000000000', asFloat32: true), isNull);
    });

    test('非法输入返回 null', () {
      expect(NumConvert.hexToDouble(''), isNull);
      expect(NumConvert.hexToDouble('zzzz'), isNull);
    });
  });

  group('NumConvert.radix', () {
    test('常见进制与前后缀', () {
      expect(NumConvert.radix('0x1F', from: 16, to: 10), '31');
      expect(NumConvert.radix('255', from: 10, to: 16), 'FF');
      expect(NumConvert.radix('-10', from: 10, to: 2), '-1010');
    });

    test('非法输入返回 null', () {
      expect(NumConvert.radix('', from: 10, to: 16), isNull);
      expect(NumConvert.radix('12', from: 2, to: 10), isNull);
    });
  });
}
