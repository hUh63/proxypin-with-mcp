import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/rust_diff.dart';
import 'package:proxypin/network/http/h2/hpack/huffman_table.dart';

bool _tryDecode(List<int> data, void Function(List<int>) onOk) {
  try {
    onOk(http2HuffmanCodec.decode(data));
    return true;
  } catch (_) {
    return false;
  }
}

void main() {
  test('Rust HPACK Huffman 解码与 Dart 实现逐条一致（合法编码）', () {
    // 用 codec 的 encoder 编码，Rust 解码后应与原文相同。
    final samples = <List<int>>[
      <int>[],
      'www.example.com'.codeUnits,
      'no-cache'.codeUnits,
      'gzip, deflate, br'.codeUnits,
      'text/html; charset=utf-8'.codeUnits,
      List<int>.generate(256, (i) => i), // 全字节值
      List<int>.generate(1000, (i) => (i * 37) & 0xff),
    ];
    final rnd = Random(7);
    for (var i = 0; i < 200; i++) {
      samples.add(List<int>.generate(rnd.nextInt(48), (_) => rnd.nextInt(256)));
    }
    for (final raw in samples) {
      final encoded = http2HuffmanCodec.encode(raw).cast<int>();
      RustDiff.enabled = true;
      final rust = http2HuffmanCodec.decode(encoded);
      expect(RustDiff.failed, isFalse, reason: 'Rust Huffman 已回退 Dart');
      RustDiff.enabled = false;
      final dart = http2HuffmanCodec.decode(encoded);
      RustDiff.enabled = true;
      expect(rust, dart, reason: 'raw.length=${raw.length}');
      expect(rust, raw, reason: '往返不一致 raw.length=${raw.length}');
    }
  });

  test('Rust HPACK Huffman 解码与 Dart 对非法输入判定一致', () {
    final rnd = Random(11);
    final cases = <List<int>>[
      [0xff, 0xff, 0xff, 0xff],
      [0xff],
      [0x00],
      [0x00, 0x00],
      [0xf1, 0xe3, 0xc2],
    ];
    for (var i = 0; i < 400; i++) {
      cases.add(List<int>.generate(1 + rnd.nextInt(8), (_) => rnd.nextInt(256)));
    }
    for (final data in cases) {
      List<int>? dartOut;
      RustDiff.enabled = false;
      final dartOk = _tryDecode(data, (v) => dartOut = v);
      RustDiff.enabled = true;
      List<int>? rustOut;
      final rustOk = _tryDecode(data, (v) => rustOut = v);
      RustDiff.enabled = true;
      // Dart 的树没有空子节点（前缀码完整），两侧判定应一致；若 Dart 因 null 断言抛错则 Rust 更严格也无妨。
      if (dartOk) {
        expect(rustOk, isTrue, reason: 'data=$data');
        expect(rustOut, dartOut, reason: 'data=$data');
      }
    }
  });

  test('基准：Rust vs Dart HPACK Huffman 解码', () {
    final rnd = Random(3);
    // 典型 HPACK 头部：若干条 20~40 字节的 name/value（ASCII 为主）。
    final headers = List<List<int>>.generate(48, (i) => [
      ...('x-custom-header-${i % 7}: ').codeUnits,
      ...List<int>.generate(28, (_) => 32 + rnd.nextInt(95)),
    ]);
    final encoded = headers.map((h) => http2HuffmanCodec.encode(h)).toList();
    const iters = 300;

    // 预热
    for (final e in encoded) {
      http2HuffmanCodec.decode(e);
    }

    RustDiff.enabled = false;
    final swDart = Stopwatch()..start();
    for (var r = 0; r < iters; r++) {
      for (final e in encoded) {
        http2HuffmanCodec.decode(e);
      }
    }
    swDart.stop();

    RustDiff.enabled = true;
    final swRust = Stopwatch()..start();
    for (var r = 0; r < iters; r++) {
      for (final e in encoded) {
        http2HuffmanCodec.decode(e);
      }
    }
    swRust.stop();
    expect(RustDiff.failed, isFalse);

    final dartMs = swDart.elapsedMicroseconds / 1000.0;
    final rustMs = swRust.elapsedMicroseconds / 1000.0;
    final speedup = rustMs > 0 ? dartMs / rustMs : 0.0;
    // ignore: avoid_print
    print('hpack huffman decode x${iters * encoded.length}: Dart ${dartMs.toStringAsFixed(1)}ms, '
        'Rust ${rustMs.toStringAsFixed(1)}ms (${speedup.toStringAsFixed(2)}x)');
    expect(swRust.elapsed, lessThan(const Duration(seconds: 20)));
  });

  test('Rust HPACK Huffman 编码与 Dart 实现逐字节一致', () {
    final samples = <List<int>>[
      <int>[],
      'www.example.com'.codeUnits,
      'no-cache'.codeUnits,
      'custom-key'.codeUnits,
      'custom-value'.codeUnits,
      'gzip, deflate, br'.codeUnits,
      'text/html; charset=utf-8'.codeUnits,
      List<int>.generate(256, (i) => i),
      List<int>.generate(1000, (i) => (i * 37) & 0xff),
    ];
    final rnd = Random(5);
    for (var i = 0; i < 300; i++) {
      samples.add(List<int>.generate(rnd.nextInt(64), (_) => rnd.nextInt(256)));
    }
    for (final raw in samples) {
      RustDiff.enabled = true;
      final rust = RustDiff.huffmanEncode(raw);
      expect(rust, isNotNull, reason: 'Rust Huffman 编码不可用');
      expect(RustDiff.failed, isFalse);
      RustDiff.enabled = false;
      final dart = http2HuffmanCodec.encode(raw).cast<int>();
      RustDiff.enabled = true;
      expect(rust, dart, reason: 'raw.length=${raw.length}');
      // 编码 → 解码往返
      expect(http2HuffmanCodec.decode(rust!), raw, reason: '往返不一致 raw.length=${raw.length}');
    }
  });

  test('基准：Rust vs Dart HPACK Huffman 编码', () {
    final rnd = Random(9);
    final headers = List<List<int>>.generate(48, (i) => [
      ...('x-custom-header-${i % 7}: ').codeUnits,
      ...List<int>.generate(28, (_) => 32 + rnd.nextInt(95)),
    ]);
    const iters = 300;
    for (final h in headers) {
      http2HuffmanCodec.encode(h);
    }
    RustDiff.enabled = false;
    final swDart = Stopwatch()..start();
    for (var r = 0; r < iters; r++) {
      for (final h in headers) {
        http2HuffmanCodec.encode(h);
      }
    }
    swDart.stop();
    RustDiff.enabled = true;
    final swRust = Stopwatch()..start();
    for (var r = 0; r < iters; r++) {
      for (final h in headers) {
        http2HuffmanCodec.encode(h);
      }
    }
    swRust.stop();
    expect(RustDiff.failed, isFalse);
    final dartMs = swDart.elapsedMicroseconds / 1000.0;
    final rustMs = swRust.elapsedMicroseconds / 1000.0;
    final speedup = rustMs > 0 ? dartMs / rustMs : 0.0;
    // ignore: avoid_print
    print('hpack huffman encode x${iters * headers.length}: Dart ${dartMs.toStringAsFixed(1)}ms, '
        'Rust ${rustMs.toStringAsFixed(1)}ms (${speedup.toStringAsFixed(2)}x)');
    expect(swRust.elapsed, lessThan(const Duration(seconds: 20)));
  });
}
