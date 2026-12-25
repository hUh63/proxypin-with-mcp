/// 文本对比「相似度加权行配对」的 Rust 内核（`rust/src/lib.rs` 的 `pp_pair_lines`）。
///
/// 由 `hook/build.dart`（native_toolchain_rust）在各平台编译/打包为 code asset。
/// 若某个环境没构建出这个 asset（例如构建钩子不可用）或调用出错，[pairLines]
/// 返回 null，调用方回退原有纯 Dart 实现——功能不受影响。
@ffi.DefaultAsset('package:proxypin/proxypin_core.dart')
library;

import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

@ffi.Native<
    ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Size, ffi.Pointer<ffi.Uint8>, ffi.Size, ffi.Int32,
        ffi.Pointer<ffi.Int32>, ffi.Size)>(symbol: 'pp_pair_lines')
external int _ppPairLines(
  ffi.Pointer<ffi.Uint8> left,
  int leftLen,
  ffi.Pointer<ffi.Uint8> right,
  int rightLen,
  int similarity,
  ffi.Pointer<ffi.Int32> out,
  int outCapacity,
);

class RustDiff {
  RustDiff._();

  /// 一旦加载/调用失败就永久回退 Dart（不再尝试，避免每次 diff 都吃一次异常）。
  static bool _failed = false;

  /// 测试/基准用：设为 false 强制走 Dart 实现。
  static bool enabled = true;

  static bool get available => enabled && !_failed;

  /// 是否已发生过加载/调用失败（失败后永久回退 Dart）。测试用来确认内核真的被用上了。
  static bool get failed => _failed;

  /// 返回 null 表示不可用/失败，调用方应回退 Dart 实现。
  static List<({int left, int right})>? pairLines(
    List<String> left,
    List<String> right,
    int similarity,
  ) {
    if (!available) return null;
    try {
      return _call(left, right, similarity);
    } catch (_) {
      _failed = true;
      return null;
    }
  }

  static List<({int left, int right})>? _call(
    List<String> left,
    List<String> right,
    int similarity,
  ) {
    final m = left.length;
    final n = right.length;
    if (m == 0 || n == 0) return const <({int left, int right})>[];

    final leftBytes = _encodeLines(left);
    final rightBytes = _encodeLines(right);
    // 注意：package:ffi 的 Allocator.allocate<T>(byteCount) 参数是**字节数**，
    // Int32 输出缓冲要按 outCap * sizeof(Int32) 申请，少算会让 Rust 写穿堆。
    final outCap = (m < n ? m : n) * 2;
    final leftPtr = malloc.allocate<ffi.Uint8>(leftBytes.length);
    final rightPtr = malloc.allocate<ffi.Uint8>(rightBytes.length);
    final outPtr = malloc.allocate<ffi.Int32>(outCap * ffi.sizeOf<ffi.Int32>());
    try {
      leftPtr.asTypedList(leftBytes.length).setAll(0, leftBytes);
      rightPtr.asTypedList(rightBytes.length).setAll(0, rightBytes);
      final written = _ppPairLines(
          leftPtr, leftBytes.length, rightPtr, rightBytes.length, similarity, outPtr, outCap);
      if (written < 0) return null;
      final out = outPtr.asTypedList(outCap);
      final pairs = <({int left, int right})>[];
      for (var i = 0; i < written; i++) {
        pairs.add((left: out[i * 2], right: out[i * 2 + 1]));
      }
      return pairs;
    } finally {
      malloc.free(leftPtr);
      malloc.free(rightPtr);
      malloc.free(outPtr);
    }
  }

  /// 行列表编码：每行 `[u32 LE 长度][UTF-8 字节]`（与 Rust `parse_lines` 对应）。
  static Uint8List _encodeLines(List<String> lines) {
    final encoded = List<Uint8List>.generate(lines.length, (i) => utf8.encode(lines[i]));
    var total = 0;
    for (final b in encoded) {
      total += 4 + b.length;
    }
    final out = Uint8List(total);
    final bd = ByteData.sublistView(out);
    var pos = 0;
    for (final b in encoded) {
      bd.setUint32(pos, b.length, Endian.little);
      pos += 4;
      out.setRange(pos, pos + b.length, b);
      pos += b.length;
    }
    return out;
  }
}
