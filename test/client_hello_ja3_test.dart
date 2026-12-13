import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/util/cert/emudhra.dart';
import 'package:proxypin/network/util/cert/ja3_registry.dart';
import 'package:proxypin/network/util/cert/legacy_chain_selector.dart';
import 'package:proxypin/network/util/client_hello.dart';

/// 构造一个最小但完整的 TLS ClientHello（含 server_name / supported_groups / ec_point_formats）
List<int> _u16(int value) => [value >> 8, value & 0xff];

List<int> _u16Vector(List<int> values) => [..._u16(values.length * 2), ...values.expand(_u16)];

/// 构造一个最小但完整的 TLS ClientHello（含 server_name / supported_groups / ec_point_formats）
Uint8List buildClientHello({
  List<int> cipherSuites = const [0x1301, 0x1302],
  List<int> extensionTypes = const [0, 10, 11],
  List<int> supportedGroups = const [0x001d, 0x0017],
  List<int> ecPointFormats = const [0],
  int version = 0x0303,
}) {
  final ext = BytesBuilder();
  for (final type in extensionTypes) {
    final List<int> value;
    if (type == 10) {
      value = _u16Vector(supportedGroups);
    } else if (type == 11) {
      value = [ecPointFormats.length, ...ecPointFormats];
    } else {
      value = const [0, 0];
    }
    ext.add(_u16(type));
    ext.add(_u16(value.length));
    ext.add(value);
  }

  final extensions = ext.toBytes();
  final body = <int>[
    ..._u16(version),
    ...List<int>.filled(32, 0x2a),
    0, // session_id
    ..._u16Vector(cipherSuites),
    1, 0, // compression methods
    ..._u16(extensions.length),
    ...extensions,
  ];

  return Uint8List.fromList([
    0x16, 0x03, 0x01,
    ..._u16(body.length + 4),
    0x01,
    body.length >> 16, (body.length >> 8) & 0xff, body.length & 0xff,
    ...body,
  ]);
}

void main() {
  group('TlsClientHello.parse / JA3', () {
    test('解析完整 ClientHello 并算出标准 JA3', () {
      final hello = TlsClientHello.parse(buildClientHello());
      expect(hello, isNotNull);
      expect(hello!.version, 0x0303);
      expect(hello.cipherSuites, [4865, 4866]);
      expect(hello.extensions, [0, 10, 11]);
      expect(hello.supportedGroups, [29, 23]);
      expect(hello.ecPointFormats, [0]);
      expect(hello.ja3, '771,4865-4866,0-10-11,29-23,0');
      expect(hello.ja3Hash, hasLength(32));
      expect(hello.ja3Hash, hello.ja3Hash.toLowerCase());
    });

    test('GREASE 值不进指纹（同一客户端换 GREASE 后 JA3 不变）', () {
      final plain = TlsClientHello.parse(buildClientHello())!;
      final greased =
          TlsClientHello.parse(buildClientHello(cipherSuites: const [0x0a0a, 0x1301, 0x1302]))!;
      expect(greased.ja3, plain.ja3);
      expect(greased.ja3Hash, plain.ja3Hash);
    });

    test('指纹随扩展/曲线变化而变化', () {
      final a = TlsClientHello.parse(buildClientHello())!;
      final b = TlsClientHello.parse(buildClientHello(supportedGroups: const [0x0017]))!;
      expect(b.ja3Hash, isNot(a.ja3Hash));
    });

    test('非 ClientHello / 截断 / 空数据返回 null，不抛异常', () {
      expect(TlsClientHello.parse(Uint8List(0)), isNull);
      expect(TlsClientHello.parse(Uint8List.fromList([1, 2, 3])), isNull);
      expect(TlsClientHello.parse(Uint8List.fromList(List<int>.filled(64, 0))), isNull);
      final full = buildClientHello();
      expect(TlsClientHello.parse(Uint8List.sublistView(full, 0, 20)), isNull);
    });
  });

  group('LegacyChainSelector / Ja3Registry（auto 学习）', () {
    setUp(() {
      Ja3Registry.samples.clear();
      Ja3Registry.rules.clear();
      Ja3Registry.autoLearn = true;
    });

    test('关闭模式永远用普通 CA', () {
      expect(LegacyChainSelector.resolve(EmudhraChains.off), isNull);
    });

    test('固定链直接返回该链', () {
      final first = EmudhraChains.all.first.id;
      expect(LegacyChainSelector.resolve(first), first);
    });

    test('首次见到的指纹先走普通 CA，不做猜测', () {
      final hello = TlsClientHello.parse(buildClientHello())!;
      expect(LegacyChainSelector.resolve(EmudhraChains.auto, clientHello: hello), isNull);
    });

    test('拒过一次后按链轮换，并通过两次后固化规则', () {
      final hello = TlsClientHello.parse(buildClientHello())!;
      Ja3Registry.recordReject(hello, userAgent: 'Dalvik/1.6.0', sni: 'api.example.com');

      final firstChain = EmudhraChains.all.first.id;
      expect(LegacyChainSelector.resolve(EmudhraChains.auto, clientHello: hello), firstChain);

      // 第一条链被拒 → 换下一条
      Ja3Registry.recordReject(hello, chainId: firstChain);
      expect(LegacyChainSelector.resolve(EmudhraChains.auto, clientHello: hello),
          EmudhraChains.all[1].id);

      // 第二条链连续两次通过 → 固化成规则
      Ja3Registry.recordAccept(hello, chainId: EmudhraChains.all[1].id);
      expect(Ja3Registry.rules[hello.ja3Hash], isNull, reason: '一次通过还不够');
      Ja3Registry.recordAccept(hello, chainId: EmudhraChains.all[1].id);
      expect(Ja3Registry.rules[hello.ja3Hash]?.chainId, EmudhraChains.all[1].id);
      expect(Ja3Registry.rules[hello.ja3Hash]?.source, 'learned');

      // 固化后即使样本清空也直连该链
      Ja3Registry.samples.remove(hello.ja3Hash);
      expect(LegacyChainSelector.resolve(EmudhraChains.auto, clientHello: hello),
          EmudhraChains.all[1].id);
    });

    test('普通 CA 通过会清掉试探记录（自愈，不留错误结论）', () {
      final hello = TlsClientHello.parse(buildClientHello())!;
      Ja3Registry.recordReject(hello, chainId: EmudhraChains.all.first.id);
      Ja3Registry.recordAccept(hello);
      final sample = Ja3Registry.samples[hello.ja3Hash]!;
      expect(sample.reject, 0);
      expect(sample.tried, isEmpty);
      expect(LegacyChainSelector.resolve(EmudhraChains.auto, clientHello: hello), isNull);
    });

    test('关掉自动试探后 auto 只用手动规则', () {
      final hello = TlsClientHello.parse(buildClientHello())!;
      Ja3Registry.recordReject(hello);
      Ja3Registry.setAutoLearn(false);
      expect(LegacyChainSelector.resolve(EmudhraChains.auto, clientHello: hello), isNull);
      Ja3Registry.setRule(hello.ja3Hash, EmudhraChains.all[2].id);
      expect(LegacyChainSelector.resolve(EmudhraChains.auto, clientHello: hello),
          EmudhraChains.all[2].id);
    });

    test('识别证书类 TLS alert，忽略普通网络错误', () {
      expect(Ja3Registry.isCertificateRejection(Exception('TLSV1_ALERT_UNKNOWN_CA')), isTrue);
      expect(Ja3Registry.isCertificateRejection(Exception('bad_certificate')), isTrue);
      expect(Ja3Registry.isCertificateRejection(Exception('Connection reset by peer')), isFalse);
    });
  });
}
