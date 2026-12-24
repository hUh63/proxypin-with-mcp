import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/util/tls.dart';

/// 上游 #1067：后量子 ClientHello（~2KB）在 MSS=1460 链路上被拆成多个 TCP 段。
/// 分片重组依赖这两个纯函数判断「开头像 TLS 握手记录」「首条 record 要多少字节」。
void main() {
  Uint8List bytes(List<int> values) => Uint8List.fromList(values);

  test('looksLikeHandshakeStart accepts short handshake prefixes', () {
    expect(TLS.looksLikeHandshakeStart(bytes([0x16])), isTrue);
    expect(TLS.looksLikeHandshakeStart(bytes([0x16, 0x03])), isTrue);
    expect(TLS.looksLikeHandshakeStart(bytes([0x16, 0x03, 0x01])), isTrue);
    expect(TLS.looksLikeHandshakeStart(bytes([0x16, 0x03, 0x03, 0x08, 0x00])), isTrue);
  });

  test('looksLikeHandshakeStart rejects non-TLS traffic', () {
    expect(TLS.looksLikeHandshakeStart(bytes([])), isFalse);
    expect(TLS.looksLikeHandshakeStart(bytes([0x47, 0x45, 0x54])), isFalse); // "GET"
    expect(TLS.looksLikeHandshakeStart(bytes([0x16, 0x02, 0x00])), isFalse);
    expect(TLS.looksLikeHandshakeStart(bytes([0x16, 0x03, 0x04])), isFalse);
  });

  test('recordTotalLength returns header + declared body length', () {
    // 0x0800 = 2048 字节 ClientHello body → 5 + 2048
    expect(TLS.recordTotalLength(bytes([0x16, 0x03, 0x01, 0x08, 0x00])), 2053);
    // 头部还没到齐
    expect(TLS.recordTotalLength(bytes([0x16, 0x03, 0x01])), isNull);
    // 声明 0 或超出 TLS 记录上限都是非法头
    expect(TLS.recordTotalLength(bytes([0x16, 0x03, 0x01, 0x00, 0x00])), isNull);
    expect(TLS.recordTotalLength(bytes([0x16, 0x03, 0x01, 0xff, 0xff])), isNull);
  });

  test('split 2KB ClientHello is detected as incomplete until the tail arrives', () {
    final hello = Uint8List(5 + 2048);
    hello.setRange(0, 5, [0x16, 0x03, 0x01, 0x08, 0x00]);
    final first = Uint8List.sublistView(hello, 0, 1460);
    final total = TLS.recordTotalLength(first);
    expect(total, 2053);
    expect(first.length < total!, isTrue);
    expect(hello.length >= total, isTrue);
  });
}
