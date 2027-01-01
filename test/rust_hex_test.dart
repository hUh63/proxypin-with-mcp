/*
 * Rust 十六进制编码内核（pp_hex_encode / pp_hex_encode_sep）的对拍与基准。
 *
 *  - 与 Dart 旧实现（逐字节 toRadixString + padLeft）逐字符一致；
 *  - HexUtils.bytesToHex / hex_viewer.formatHex 走后端内核且结果不变；
 *  - 打印 64KiB 数据上的耗时对比（CI 日志可见收益）。
 */

import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/rust_diff.dart';
import 'package:proxypin/network/util/lang.dart';
import 'package:proxypin/ui/content/hex_viewer.dart' show formatHex;

String _dartHex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

String _dartHexSpaced(List<int> bytes) =>
    bytes.map((b) => '${b.toRadixString(16).padLeft(2, '0')} ').join();

/// 旧版 formatHex（逐字节格式化），用于逐字符对拍。
String _legacyFormatHex(List<int> data, int bytesPerRow) {
  final buffer = StringBuffer();
  for (int i = 0; i < data.length; i += bytesPerRow) {
    for (int j = 0; j < bytesPerRow; j++) {
      if (i + j < data.length) {
        buffer.write(data[i + j].toRadixString(16).padLeft(2, '0'));
      } else {
        buffer.write('  ');
      }
      buffer.write(' ');
    }
    buffer.write('    ');
    for (int j = 0; j < bytesPerRow && i + j < data.length; j++) {
      final byte = data[i + j];
      buffer.write(byte >= 32 && byte <= 126 ? String.fromCharCode(byte) : '.');
    }
    buffer.writeln();
  }
  return buffer.toString();
}

void main() {
  test('Rust hexEncode 与 Dart 逐字符一致', () {
    final cases = <List<int>>[
      <int>[],
      [0],
      [0, 15, 16, 255],
      List<int>.generate(256, (i) => i),
    ];
    final rnd = Random(17);
    for (var i = 0; i < 200; i++) {
      cases.add(Uint8List.fromList(List<int>.generate(rnd.nextInt(200), (_) => rnd.nextInt(256))));
    }
    for (final data in cases) {
      RustDiff.enabled = true;
      final rust = RustDiff.hexEncode(data);
      expect(rust, isNotNull);
      expect(RustDiff.failed, isFalse);
      expect(rust, _dartHex(data), reason: 'len=${data.length}');
      final spaced = RustDiff.hexEncodeSpaced(data);
      expect(spaced, _dartHexSpaced(data), reason: 'spaced len=${data.length}');
    }
  });

  test('HexUtils.bytesToHex / formatHex 接入后端结果不变', () {
    final rnd = Random(23);
    for (var i = 0; i < 60; i++) {
      final data = Uint8List.fromList(List<int>.generate(rnd.nextInt(140), (_) => rnd.nextInt(256)));
      expect(HexUtils.bytesToHex(data), _dartHex(data));
      for (final perRow in [1, 8, 16, 17, 32]) {
        expect(formatHex(data, perRow), _legacyFormatHex(data, perRow),
            reason: 'len=${data.length} perRow=$perRow');
      }
    }
    // 空输入
    expect(formatHex(Uint8List(0), 16), '');
    expect(HexUtils.bytesToHex(const []), '');
  });

  test('回退路径（内核关闭）结果同样一致', () {
    final data = Uint8List.fromList(List<int>.generate(50, (i) => (i * 7) & 0xff));
    RustDiff.enabled = false;
    expect(RustDiff.hexEncode(data), isNull);
    expect(HexUtils.bytesToHex(data), _dartHex(data));
    expect(formatHex(data, 16), _legacyFormatHex(data, 16));
    RustDiff.enabled = true;
  });

  test('基准：64KiB 十六进制编码 Dart vs Rust', () {
    final data = Uint8List.fromList(List<int>.generate(64 * 1024, (i) => (i * 31 + 7) & 0xff));
    const iters = 20;
    // 预热
    RustDiff.hexEncode(data);
    _dartHex(data);

    final swDart = Stopwatch()..start();
    for (var i = 0; i < iters; i++) {
      _dartHex(data);
    }
    swDart.stop();

    RustDiff.enabled = true;
    final swRust = Stopwatch()..start();
    for (var i = 0; i < iters; i++) {
      RustDiff.hexEncode(data);
    }
    swRust.stop();
    expect(RustDiff.failed, isFalse);

    final swDartFmt = Stopwatch()..start();
    for (var i = 0; i < iters; i++) {
      _legacyFormatHex(data, 16);
    }
    swDartFmt.stop();
    final swRustFmt = Stopwatch()..start();
    for (var i = 0; i < iters; i++) {
      formatHex(data, 16);
    }
    swRustFmt.stop();

    final dartMs = swDart.elapsedMicroseconds / 1000.0;
    final rustMs = swRust.elapsedMicroseconds / 1000.0;
    final dartFmtMs = swDartFmt.elapsedMicroseconds / 1000.0;
    final rustFmtMs = swRustFmt.elapsedMicroseconds / 1000.0;
    // ignore: avoid_print
    print('hex encode 64KiB x$iters: Dart ${dartMs.toStringAsFixed(1)}ms, '
        'Rust ${rustMs.toStringAsFixed(1)}ms (${(dartMs / rustMs).toStringAsFixed(2)}x); '
        'formatHex: Dart ${dartFmtMs.toStringAsFixed(1)}ms, '
        'Rust ${rustFmtMs.toStringAsFixed(1)}ms (${(dartFmtMs / rustFmtMs).toStringAsFixed(2)}x)');
    expect(swRust.elapsed, lessThan(const Duration(seconds: 20)));
  });
}
