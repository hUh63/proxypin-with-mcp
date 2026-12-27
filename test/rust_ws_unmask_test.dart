import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/rust_diff.dart';
import 'package:proxypin/network/http/websocket.dart';

void main() {
  final decoder = WebSocketDecoder();

  test('Rust WebSocket 解掩码与 Dart 实现逐字节一致', () {
    final rnd = Random(5);
    final cases = <List<int>>[
      [],
      [0],
      [1, 2],
      [1, 2, 3],
      [1, 2, 3, 4],
      List<int>.generate(256, (i) => i),
      List<int>.generate(1001, (i) => (i * 13) & 0xff),
    ];
    for (var i = 0; i < 100; i++) {
      cases.add(List<int>.generate(rnd.nextInt(96), (_) => rnd.nextInt(256)));
    }
    for (final raw in cases) {
      final data = Uint8List.fromList(raw);
      final keys = [0, 0x37fa213d, 0xffffffff, rnd.nextInt(0x100000000)];
      for (final key in keys) {
        RustDiff.enabled = false;
        final dart = decoder.unmaskPayload(data, key);
        RustDiff.enabled = true;
        final rust = decoder.unmaskPayload(data, key);
        expect(RustDiff.failed, isFalse, reason: 'Rust 解掩码已回退 Dart');
        expect(rust, dart, reason: 'len=${raw.length} key=$key');
        // 再解一次应还原原文（XOR 自反）
        expect(decoder.unmaskPayload(rust, key), raw);
      }
    }
  });

  test('基准：Rust vs Dart WebSocket 解掩码（512KB）', () {
    final rnd = Random(9);
    final data = Uint8List.fromList(List<int>.generate(512 * 1024, (_) => rnd.nextInt(256)));
    const key = 0x37fa213d;
    const iters = 30;

    // 预热
    decoder.unmaskPayload(data, key);

    RustDiff.enabled = false;
    final swDart = Stopwatch()..start();
    for (var i = 0; i < iters; i++) {
      decoder.unmaskPayload(data, key);
    }
    swDart.stop();

    RustDiff.enabled = true;
    final swRust = Stopwatch()..start();
    for (var i = 0; i < iters; i++) {
      decoder.unmaskPayload(data, key);
    }
    swRust.stop();
    expect(RustDiff.failed, isFalse);

    final dartMs = swDart.elapsedMicroseconds / 1000.0;
    final rustMs = swRust.elapsedMicroseconds / 1000.0;
    final speedup = rustMs > 0 ? dartMs / rustMs : 0.0;
    // ignore: avoid_print
    print('ws unmask 512KB x$iters: Dart ${dartMs.toStringAsFixed(1)}ms, '
        'Rust ${rustMs.toStringAsFixed(1)}ms (${speedup.toStringAsFixed(2)}x)');
    expect(swRust.elapsed, lessThan(const Duration(seconds: 20)));
  });
}
