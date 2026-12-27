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

@ffi.Native<
    ffi.Int32 Function(ffi.Pointer<ffi.Uint16>, ffi.Size, ffi.Pointer<ffi.Uint16>, ffi.Size,
        ffi.Pointer<ffi.Int32>, ffi.Size)>(symbol: 'pp_diff_chars')
external int _ppDiffChars(
  ffi.Pointer<ffi.Uint16> a,
  int aLen,
  ffi.Pointer<ffi.Uint16> b,
  int bLen,
  ffi.Pointer<ffi.Int32> out,
  int outCapacity,
);

@ffi.Native<
    ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Size, ffi.Pointer<ffi.Uint8>, ffi.Size, ffi.Int32,
        ffi.Pointer<ffi.Int32>, ffi.Size)>(symbol: 'pp_diff_lines')
external int _ppDiffLines(
  ffi.Pointer<ffi.Uint8> left,
  int leftLen,
  ffi.Pointer<ffi.Uint8> right,
  int rightLen,
  int flags,
  ffi.Pointer<ffi.Int32> out,
  int outCapacity,
);

@ffi.Native<ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Size, ffi.Pointer<ffi.Uint8>, ffi.Size)>(
    symbol: 'pp_hpack_huffman_decode')
external int _ppHpackHuffmanDecode(
  ffi.Pointer<ffi.Uint8> input,
  int inLen,
  ffi.Pointer<ffi.Uint8> out,
  int outCapacity,
);

@ffi.Native<ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Size, ffi.Uint32, ffi.Pointer<ffi.Uint8>)>(
    symbol: 'pp_ws_unmask')
external int _ppWsUnmask(
  ffi.Pointer<ffi.Uint8> input,
  int len,
  int maskingKey,
  ffi.Pointer<ffi.Uint8> out,
);

@ffi.Native<ffi.Int32 Function(ffi.Pointer<ffi.Uint16>, ffi.Size, ffi.Pointer<ffi.Int64>)>(symbol: 'pp_text_stats')
external int _ppTextStats(
  ffi.Pointer<ffi.Uint16> input,
  int len,
  ffi.Pointer<ffi.Int64> out,
);

/// 行级 diff（Patience Diff）结果：三元组 `[type, aIdx, bIdx]` 平铺在 [triples] 里。
/// type：0 = equal，1 = insert，2 = delete；缺失的一侧为 -1。
class RustLineDiff {
  final Int32List triples;

  const RustLineDiff(this.triples);
}

/// 字符级 LCS 差异（与 `text_diff.dart` 的 `diffChars` 返回值同形）。
class RustCharDiff {
  /// 左侧被删除/改动的半开区间 `[start, end)`。
  final List<({int start, int end})> leftRanges;

  /// 右侧被新增/改动的半开区间 `[start, end)`。
  final List<({int start, int end})> rightRanges;

  const RustCharDiff(this.leftRanges, this.rightRanges);
}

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

  /// 行级 Patience Diff（含归一化，与 Dart `diffLines` 算法主体逐条等价）。
  ///
  /// [flags] 位：1=忽略大小写、2=忽略空白、4=忽略行尾空白、8=忽略空白行、
  /// 16=忽略注释、32=忽略数字（与 `rust/src/lib.rs` 的 `DIFF_FLAG_*` 对应）。
  /// 返回 null 表示不可用/失败，调用方应回退 Dart 实现。
  static RustLineDiff? diffLines(List<String> left, List<String> right, int flags) {
    if (!available) return null;
    try {
      return _callLines(left, right, flags);
    } catch (_) {
      _failed = true;
      return null;
    }
  }

  static RustLineDiff _callLines(List<String> left, List<String> right, int flags) {
    final m = left.length;
    final n = right.length;
    if (m == 0 && n == 0) return RustLineDiff(Int32List(0));
    final leftBytes = _encodeLines(left);
    final rightBytes = _encodeLines(right);
    // 最多 m + n 个三元组（每行恰好出现一次）。
    final outCap = m + n;
    final leftPtr = malloc.allocate<ffi.Uint8>(leftBytes.isEmpty ? 1 : leftBytes.length);
    final rightPtr = malloc.allocate<ffi.Uint8>(rightBytes.isEmpty ? 1 : rightBytes.length);
    final outPtr = malloc.allocate<ffi.Int32>(outCap * 3 * ffi.sizeOf<ffi.Int32>());
    try {
      if (leftBytes.isNotEmpty) leftPtr.asTypedList(leftBytes.length).setAll(0, leftBytes);
      if (rightBytes.isNotEmpty) rightPtr.asTypedList(rightBytes.length).setAll(0, rightBytes);
      final written =
          _ppDiffLines(leftPtr, leftBytes.length, rightPtr, rightBytes.length, flags, outPtr, outCap);
      if (written < 0) {
        throw StateError('pp_diff_lines returned $written');
      }
      final view = outPtr.asTypedList(written * 3);
      return RustLineDiff(Int32List.fromList(view));
    } finally {
      malloc.free(leftPtr);
      malloc.free(rightPtr);
      malloc.free(outPtr);
    }
  }

  /// 字符级 LCS（UTF-16 code unit 级，与 Dart `diffChars` 逐条等价）。
  /// 返回 null 表示不可用/失败，调用方应回退 Dart 实现。
  static RustCharDiff? diffChars(String left, String right) {
    if (!available) return null;
    try {
      return _callChars(left, right);
    } catch (_) {
      _failed = true;
      return null;
    }
  }

  static RustCharDiff _callChars(String left, String right) {
    final a = Uint16List.fromList(left.codeUnits);
    final b = Uint16List.fromList(right.codeUnits);
    // 输出最多：2 个计数 + 左右各 2 个 i32 / 每字符（区间数 ≤ 字符数）。
    final outCap = 2 + 2 * (a.length + b.length);
    final aPtr = a.isEmpty ? ffi.nullptr.cast<ffi.Uint16>() : malloc.allocate<ffi.Uint16>(a.length * ffi.sizeOf<ffi.Uint16>());
    final bPtr = b.isEmpty ? ffi.nullptr.cast<ffi.Uint16>() : malloc.allocate<ffi.Uint16>(b.length * ffi.sizeOf<ffi.Uint16>());
    final outPtr = malloc.allocate<ffi.Int32>(outCap * ffi.sizeOf<ffi.Int32>());
    try {
      if (a.isNotEmpty) aPtr.asTypedList(a.length).setAll(0, a);
      if (b.isNotEmpty) bPtr.asTypedList(b.length).setAll(0, b);
      final written = _ppDiffChars(aPtr, a.length, bPtr, b.length, outPtr, outCap);
      if (written < 2) {
        throw StateError('pp_diff_chars returned $written');
      }
      final out = outPtr.asTypedList(outCap);
      final leftCount = out[0];
      final left = <({int start, int end})>[];
      var p = 1;
      for (var i = 0; i < leftCount; i++) {
        left.add((start: out[p], end: out[p + 1]));
        p += 2;
      }
      final rightCount = out[p];
      p += 1;
      final right = <({int start, int end})>[];
      for (var i = 0; i < rightCount; i++) {
        right.add((start: out[p], end: out[p + 1]));
        p += 2;
      }
      return RustCharDiff(left, right);
    } finally {
      if (a.isNotEmpty) malloc.free(aPtr);
      if (b.isNotEmpty) malloc.free(bPtr);
      malloc.free(outPtr);
    }
  }

  // 复用缓冲（HPACK 每条 header 都会调用，避免每次都 malloc/free）。
  static ffi.Pointer<ffi.Uint8>? _huffIn;
  static int _huffInCap = 0;
  static ffi.Pointer<ffi.Uint8>? _huffOut;
  static int _huffOutCap = 0;

  /// HPACK 静态 Huffman 解码（RFC 7541 附录 B，与 Dart `HuffmanDecoder.decode` 逐条等价）。
  ///
  /// 返回 null 表示内核不可用/失败，调用方应回退 Dart 实现；
  /// 否则 `error == 0` 时 [bytes] 是解码结果，`error < 0` 与 Rust 返回码对应：
  /// -1 = 出现整个 EOS 编码、-3 = 尾部残留超过 7 位、-4 = 尾部填充不是全 1（或无效编码路径）。
  static ({Uint8List? bytes, int error})? huffmanDecode(Uint8List input) {
    if (!available) return null;
    try {
      return _callHuffman(input);
    } catch (_) {
      _failed = true;
      return null;
    }
  }

  static ({Uint8List? bytes, int error}) _callHuffman(Uint8List input) {
    final inCap = input.isEmpty ? 1 : input.length;
    if (_huffIn == null || _huffInCap < inCap) {
      if (_huffIn != null) malloc.free(_huffIn!);
      _huffIn = malloc.allocate<ffi.Uint8>(inCap);
      _huffInCap = inCap;
    }
    if (input.isNotEmpty) _huffIn!.asTypedList(input.length).setRange(0, input.length, input);
    // 最短码 5 位 → 最大膨胀 8/5 = 1.6×，2×+16 一定够；-2 时再翻倍重试一次。
    var outCap = input.length * 2 + 16;
    for (var attempt = 0; attempt < 2; attempt++) {
      if (_huffOut == null || _huffOutCap < outCap) {
        if (_huffOut != null) malloc.free(_huffOut!);
        _huffOut = malloc.allocate<ffi.Uint8>(outCap);
        _huffOutCap = outCap;
      }
      final n = _ppHpackHuffmanDecode(_huffIn!, input.length, _huffOut!, outCap);
      if (n >= 0) {
        return (bytes: Uint8List.fromList(_huffOut!.asTypedList(n)), error: 0);
      }
      if (n == -2 && attempt == 0) {
        outCap *= 2;
        continue;
      }
      if (n == -2) throw StateError('pp_hpack_huffman_decode: capacity');
      return (bytes: null, error: n);
    }
    throw StateError('pp_hpack_huffman_decode: retry exhausted');
  }

  // WebSocket 解掩码复用缓冲（帧大小可能到几 MB，避免每次 malloc/free）。
  static ffi.Pointer<ffi.Uint8>? _maskIn;
  static int _maskInCap = 0;
  static ffi.Pointer<ffi.Uint8>? _maskOut;
  static int _maskOutCap = 0;

  /// WebSocket 客户端帧解掩码（RFC 6455 §5.3，与 Dart `unmaskPayload` 逐字节等价）。
  ///
  /// [maskingKey] 为按大端读出的 32 位掩码键（与 `ByteData.getUint32` 默认大端一致）。
  /// 返回 null 表示内核不可用/失败，调用方应回退 Dart 实现。
  static Uint8List? wsUnmask(Uint8List input, int maskingKey) {
    if (!available) return null;
    try {
      return _callUnmask(input, maskingKey);
    } catch (_) {
      _failed = true;
      return null;
    }
  }

  static Uint8List _callUnmask(Uint8List input, int maskingKey) {
    final len = input.length;
    if (len == 0) return Uint8List(0);
    if (_maskIn == null || _maskInCap < len) {
      if (_maskIn != null) malloc.free(_maskIn!);
      _maskIn = malloc.allocate<ffi.Uint8>(len);
      _maskInCap = len;
    }
    if (_maskOut == null || _maskOutCap < len) {
      if (_maskOut != null) malloc.free(_maskOut!);
      _maskOut = malloc.allocate<ffi.Uint8>(len);
      _maskOutCap = len;
    }
    _maskIn!.asTypedList(len).setRange(0, len, input);
    final rc = _ppWsUnmask(_maskIn!, len, maskingKey & 0xffffffff, _maskOut!);
    if (rc != 0) throw StateError('pp_ws_unmask returned $rc');
    return Uint8List.fromList(_maskOut!.asTypedList(len));
  }

  // 文档统计复用缓冲。
  static ffi.Pointer<ffi.Uint16>? _statsIn;
  static int _statsInCap = 0;
  static ffi.Pointer<ffi.Int64>? _statsOut;

  /// 文档统计（与 Dart `TextStats.of` 逐条等价）。
  ///
  /// 返回 `[lines, words, charsNoSpace, utf8Bytes, maxLineLength, longestLine, paragraphs]`；
  /// null 表示内核不可用/失败，调用方应回退 Dart 实现。
  static List<int>? textStats(String text) {
    if (!available) return null;
    try {
      final len = text.length;
      if (len == 0) return const <int>[0, 0, 0, 0, 0, 0, 0];
      // 注意：package:ffi 2.x 的 allocate<T>(byteCount) 参数是**字节数**（不是元素个数）
      final need = len * ffi.sizeOf<ffi.Uint16>();
      if (_statsIn == null || _statsInCap < need) {
        if (_statsIn != null) malloc.free(_statsIn!);
        _statsIn = malloc.allocate<ffi.Uint16>(need);
        _statsInCap = need;
      }
      if (_statsOut == null) {
        _statsOut = malloc.allocate<ffi.Int64>(7 * ffi.sizeOf<ffi.Int64>());
      }
      _statsIn!.asTypedList(len).setRange(0, len, text.codeUnits);
      final rc = _ppTextStats(_statsIn!, len, _statsOut!);
      if (rc != 0) throw StateError('pp_text_stats returned $rc');
      final out = _statsOut!.asTypedList(7);
      return <int>[out[0], out[1], out[2], out[3], out[4], out[5], out[6]];
    } catch (_) {
      _failed = true;
      return null;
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
