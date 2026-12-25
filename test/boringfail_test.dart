import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/asymmetric/api.dart';
import 'package:proxypin/network/util/cert/boringfail.dart';
import 'package:proxypin/network/util/cert/x509.dart';
import 'package:proxypin/network/util/crypto.dart';

/// 上游 #1068 / CVE-2026-114015：畸形叶子证书与 TLS 1.2 ClientHello 的纯函数部分。
class _Tlv {
  final int tag;
  final int contentStart;
  final int length;

  _Tlv(this.tag, this.contentStart, this.length);

  int get end => contentStart + length;
}

_Tlv _readTlv(Uint8List data, int offset) {
  var tag = data[offset];
  var pos = offset + 1;
  var length = data[pos++];
  if ((length & 0x80) != 0) {
    var count = length & 0x7f;
    length = 0;
    for (var i = 0; i < count; i++) {
      length = (length << 8) | data[pos++];
    }
  }
  return _Tlv(tag, pos, length);
}

List<_Tlv> _children(Uint8List data, int start, int end) {
  var result = <_Tlv>[];
  var pos = start;
  while (pos < end) {
    var item = _readTlv(data, pos);
    result.add(item);
    pos = item.end;
  }
  return result;
}

void main() {
  test('buildClientHello is a valid TLS 1.2 ClientHello record', () {
    final hello = BoringfailCert.buildClientHello('example.com');
    expect(hello[0], 0x16); // handshake
    expect(hello[1], 0x03);
    expect(hello[5], 0x01); // ClientHello
    final recordLen = (hello[3] << 8) | hello[4];
    expect(recordLen, hello.length - 5);
  });

  test('buildClientHello without SNI keeps extension list valid', () {
    final hello = BoringfailCert.buildClientHello('127.0.0.1', includeSni: false);
    expect(hello[0], 0x16);
    expect(hello.length, greaterThan(60));
  });

  test('normalizeHost lowercases and strips trailing dots', () {
    expect(BoringfailCert.normalizeHost(' Example.COM.. '), 'example.com');
    expect(BoringfailCert.normalizeHost(null), '');
  });

  test('malformed leaf has 40-byte serial and only empty extensions', () {
    final template = X509Utils.x509CertificateFromPem(File('assets/certs/ca.crt').readAsStringSync());
    final keys = CryptoUtils.generateRSAKeyPair();
    final pem = BoringfailCert.buildMalformedLeafPem(
      ' Example.COM. ',
      template: template,
      publicKey: keys.publicKey as RSAPublicKey,
      privateKey: keys.privateKey as RSAPrivateKey,
    );
    final der = CryptoUtils.getBytesFromPEMString(pem);
    final top = _readTlv(der, 0);
    final topKids = _children(der, top.contentStart, top.end);
    final tbs = topKids.first;
    final kids = _children(der, tbs.contentStart, tbs.end);
    final serialIndex = kids.first.tag == 0xA0 ? 1 : 0;
    expect(kids[serialIndex].length, BoringfailCert.malformedSerialLength);
    final extensions = kids.where((k) => k.tag == 0xA3).toList();
    expect(extensions.length, 1);
    expect(extensions.single.length, 2);
    expect(der[extensions.single.contentStart], 0x30);
    expect(der[extensions.single.contentStart + 1], 0x00);
  });
}
