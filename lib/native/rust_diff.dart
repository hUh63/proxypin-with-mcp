/// 文本对比「相似度加权行配对」的 Rust 内核（`rust/src/lib.rs` 的 `pp_pair_lines`）。
///
/// 由 `hook/build.dart`（native_toolchain_rust）在各平台编译/打包为 code asset。
/// 若某个环境没构建出这个 asset（例如构建钩子不可用）或调用出错，各静态方法
/// 返回 null，调用方回退原有纯 Dart 实现——功能不受影响。
@ffi.DefaultAsset('package:proxypin/proxypin_core.dart')
library;

import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

@ffi.Native<
    ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Size, ffi.Pointer<ffi.Uint8>, ffi.Size, ffi.Int32,
        ffi.Int32, ffi.Pointer<ffi.Int32>, ffi.Size)>(symbol: 'pp_pair_lines_v2')
external int _ppPairLinesV2(
  ffi.Pointer<ffi.Uint8> left,
  int leftLen,
  ffi.Pointer<ffi.Uint8> right,
  int rightLen,
  int flags,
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
    symbol: 'pp_hex_decode')
external int _ppHexDecode(
  ffi.Pointer<ffi.Uint8> input,
  int inLen,
  ffi.Pointer<ffi.Uint8> out,
  int outCapacity,
);

@ffi.Native<ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Size, ffi.Pointer<ffi.Uint8>, ffi.Size)>(
    symbol: 'pp_hex_encode')
external int _ppHexEncode(
  ffi.Pointer<ffi.Uint8> input,
  int inLen,
  ffi.Pointer<ffi.Uint8> out,
  int outCapacity,
);

@ffi.Native<
    ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Size, ffi.Uint8, ffi.Pointer<ffi.Uint8>, ffi.Size)>(
    symbol: 'pp_hex_encode_sep')
external int _ppHexEncodeSep(
  ffi.Pointer<ffi.Uint8> input,
  int inLen,
  int sep,
  ffi.Pointer<ffi.Uint8> out,
  int outCapacity,
);

@ffi.Native<
    ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Size, ffi.Pointer<ffi.Uint8>, ffi.Size)>(
    symbol: 'pp_hpack_huffman_encode')
external int _ppHpackHuffmanEncode(
  ffi.Pointer<ffi.Uint8> input,
  int inLen,
  ffi.Pointer<ffi.Uint8> out,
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

@ffi.Native<
    ffi.Int32 Function(ffi.Int32, ffi.Pointer<ffi.Uint8>, ffi.Size, ffi.Pointer<ffi.Uint8>)>(
    symbol: 'pp_hash_hex')
external int _ppHashHex(
  int alg,
  ffi.Pointer<ffi.Uint8> input,
  int len,
  ffi.Pointer<ffi.Uint8> out,
);

@ffi.Native<ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Size, ffi.Pointer<ffi.Uint32>)>(
    symbol: 'pp_crc32')
external int _ppCrc32(
  ffi.Pointer<ffi.Uint8> input,
  int len,
  ffi.Pointer<ffi.Uint32> out,
);

@ffi.Native<ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Size, ffi.Pointer<ffi.Uint8>)>(
    symbol: 'pp_ntlm_hex')
external int _ppNtlmHex(
  ffi.Pointer<ffi.Uint8> input,
  int len,
  ffi.Pointer<ffi.Uint8> out,
);

@ffi.Native<
    ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Size, ffi.Int32, ffi.Pointer<ffi.Uint8>, ffi.Size)>(
    symbol: 'pp_json_format')
external int _ppJsonFormat(
  ffi.Pointer<ffi.Uint8> input,
  int len,
  int pretty,
  ffi.Pointer<ffi.Uint8> out,
  int outCap,
);

@ffi.Native<
    ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Size, ffi.Pointer<ffi.Uint8>, ffi.Size,
        ffi.Pointer<ffi.Int32>, ffi.Size)>(symbol: 'pp_find_all')
external int _ppFindAll(
  ffi.Pointer<ffi.Uint8> hay,
  int hayLen,
  ffi.Pointer<ffi.Uint8> needle,
  int needleLen,
  ffi.Pointer<ffi.Int32> out,
  int outCapacity,
);

@ffi.Native<
    ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Size, ffi.Pointer<ffi.Uint8>, ffi.Size,
        ffi.Pointer<ffi.Uint8>, ffi.Size)>(symbol: 'pp_json_path')
external int _ppJsonPath(
  ffi.Pointer<ffi.Uint8> json,
  int jsonLen,
  ffi.Pointer<ffi.Uint8> path,
  int pathLen,
  ffi.Pointer<ffi.Uint8> out,
  int outCap,
);

@ffi.Native<
    ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Size, ffi.Int32, ffi.Pointer<ffi.Int32>,
        ffi.Size)>(symbol: 'pp_proto_dump')
external int _ppProtoDump(
  ffi.Pointer<ffi.Uint8> data,
  int dataLen,
  int startDepth,
  ffi.Pointer<ffi.Int32> out,
  int outNodesCapacity,
);

@ffi.Native<
    ffi.Int32 Function(
        ffi.Pointer<ffi.Uint16>,
        ffi.Size,
        ffi.Int32,
        ffi.Pointer<ffi.Uint32>,
        ffi.Size,
        ffi.Pointer<ffi.Uint32>,
        ffi.Size,
        ffi.Pointer<ffi.Uint16>,
        ffi.Size)>(symbol: 'pp_csv_records')
external int _ppCsvRecords(
  ffi.Pointer<ffi.Uint16> text,
  int textLen,
  int delim,
  ffi.Pointer<ffi.Uint32> rows,
  int rowsCapacity,
  ffi.Pointer<ffi.Uint32> ends,
  int endsCapacity,
  ffi.Pointer<ffi.Uint16> blob,
  int blobCapacity,
);

@ffi.Native<
    ffi.Int32 Function(ffi.Pointer<ffi.Uint16>, ffi.Size, ffi.Int32, ffi.Pointer<ffi.Uint16>,
        ffi.Size)>(symbol: 'pp_zh_map')
external int _ppZhMap(
  ffi.Pointer<ffi.Uint16> input,
  int inLen,
  int toTrad,
  ffi.Pointer<ffi.Uint16> out,
  int outCapacity,
);

@ffi.Native<ffi.Int32 Function(ffi.Pointer<ffi.Uint16>, ffi.Size)>(symbol: 'pp_zh_looks_trad')
external int _ppZhLooksTrad(
  ffi.Pointer<ffi.Uint16> input,
  int inLen,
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

@ffi.Native<
    ffi.Int32 Function(
        ffi.Int32,
        ffi.Int32,
        ffi.Int32,
        ffi.Pointer<ffi.Uint32>,
        ffi.Pointer<ffi.Uint32>,
        ffi.Pointer<ffi.Uint32>,
        ffi.Pointer<ffi.Uint32>,
        ffi.Pointer<ffi.Int32>,
        ffi.Size)>(symbol: 'pp_table_pair')
external int _ppTablePair(
  int nl,
  int nr,
  int cols,
  ffi.Pointer<ffi.Uint32> leftIds,
  ffi.Pointer<ffi.Uint32> rightIds,
  ffi.Pointer<ffi.Uint32> mask,
  ffi.Pointer<ffi.Uint32> matched,
  ffi.Pointer<ffi.Int32> out,
  int outCap,
);

@ffi.Native<ffi.Int64 Function(ffi.Pointer<ffi.Uint16>, ffi.Size, ffi.Size, ffi.Size)>(
    symbol: 'pp_utf8_len')
external int _ppUtf8Len(
  ffi.Pointer<ffi.Uint16> units,
  int len,
  int start,
  int end,
);

@ffi.Native<
    ffi.Int32 Function(
        ffi.Pointer<ffi.Uint16>, ffi.Size, ffi.Size, ffi.Size, ffi.Pointer<ffi.Int64>)>(
    symbol: 'pp_text_stats')
external int _ppTextStats(
  ffi.Pointer<ffi.Uint16> units,
  int len,
  int start,
  int end,
  ffi.Pointer<ffi.Int64> out,
);

@ffi.Native<ffi.Int32 Function(ffi.Pointer<ffi.Uint16>, ffi.Size, ffi.Pointer<ffi.Int64>)>(
    symbol: 'pp_text_structure')
external int _ppTextStructure(
  ffi.Pointer<ffi.Uint16> units,
  int len,
  ffi.Pointer<ffi.Int64> out,
);

@ffi.Native<
    ffi.Int32 Function(
        ffi.Pointer<ffi.Uint16>,
        ffi.Size,
        ffi.Int32,
        ffi.Uint32,
        ffi.Int32,
        ffi.Uint32,
        ffi.Int32,
        ffi.Pointer<ffi.Int32>,
        ffi.Size,
        ffi.Pointer<ffi.Int32>,
        ffi.Size,
        ffi.Pointer<ffi.Int32>,
        ffi.Size,
        ffi.Pointer<ffi.Int32>,
        ffi.Size,
        ffi.Pointer<ffi.Int32>)>(symbol: 'pp_code_scan')
external int _ppCodeScan(
  ffi.Pointer<ffi.Uint16> units,
  int len,
  int flags,
  int blockOpen,
  int blockOpenLen,
  int blockClose,
  int blockCloseLen,
  ffi.Pointer<ffi.Int32> outEvents,
  int eventsCap,
  ffi.Pointer<ffi.Int32> outIdents,
  int identsCap,
  ffi.Pointer<ffi.Int32> outLines,
  int linesCap,
  ffi.Pointer<ffi.Int32> outStack,
  int stackCap,
  ffi.Pointer<ffi.Int32> outCounts,
);

@ffi.Native<
    ffi.Int32 Function(
        ffi.Pointer<ffi.Uint16>,
        ffi.Size,
        ffi.Pointer<ffi.Uint16>,
        ffi.Size,
        ffi.Pointer<ffi.Int32>,
        ffi.Size,
        ffi.Pointer<ffi.Int32>,
        ffi.Size,
        ffi.Int32,
        ffi.Pointer<ffi.Int32>,
        ffi.Size,
        ffi.Pointer<ffi.Int32>)>(symbol: 'pp_line_lint_scan')
external int _ppLineLintScan(
  ffi.Pointer<ffi.Uint16> src,
  int srcLen,
  ffi.Pointer<ffi.Uint16> masked,
  int maskLen,
  ffi.Pointer<ffi.Int32> tops,
  int topsLen,
  ffi.Pointer<ffi.Int32> deltas,
  int deltasLen,
  int flags,
  ffi.Pointer<ffi.Int32> outEvents,
  int outCap,
  ffi.Pointer<ffi.Int32> outCount,
);

@ffi.Native<
    ffi.Int32 Function(ffi.Pointer<ffi.Uint16>, ffi.Size, ffi.Pointer<ffi.Int32>, ffi.Size,
        ffi.Pointer<ffi.Int32>)>(symbol: 'pp_control_paren_scan')
external int _ppControlParenScan(
  ffi.Pointer<ffi.Uint16> masked,
  int maskLen,
  ffi.Pointer<ffi.Int32> outEvents,
  int outCap,
  ffi.Pointer<ffi.Int32> outCount,
);

@ffi.Native<
    ffi.Int32 Function(
        ffi.Pointer<ffi.Uint16>,
        ffi.Size,
        ffi.Pointer<ffi.Uint16>,
        ffi.Size,
        ffi.Int32,
        ffi.Int32,
        ffi.Int32,
        ffi.Pointer<ffi.Int32>,
        ffi.Size,
        ffi.Pointer<ffi.Uint8>,
        ffi.Int32,
        ffi.Pointer<ffi.Int32>,
        ffi.Size,
        ffi.Pointer<ffi.Int32>)>(symbol: 'pp_table_compare')
external int _ppTableCompare(
  ffi.Pointer<ffi.Uint16> left,
  int leftLen,
  ffi.Pointer<ffi.Uint16> right,
  int rightLen,
  int leftCells,
  int rightCells,
  int ncols,
  ffi.Pointer<ffi.Int32> pairs,
  int nPairs,
  ffi.Pointer<ffi.Uint8> colMask,
  int flags,
  ffi.Pointer<ffi.Int32> outChanged,
  int outCap,
  ffi.Pointer<ffi.Int32> outCounts,
);

/// `pp_code_scan` 的结果视图（**指向 RustDiff 的复用缓冲区**，只能在下一次
/// `RustDiff.codeScan` 调用之前消费完；调用方同步消费，不要存起来）。
class RustCodeScan {
  /// 注释已被换成空格的掩码文本（字符串本身是新分配的，可自由持有）。
  final String masked;

  /// 诊断事件：`[start, len, code, p1, p2, p3]` 一组，见 `code_lint.dart::_emitKernelEvents`。
  final Int32List events;

  /// 标识符区间：`[start, end, ...]`。
  final Int32List idents;

  /// 行表：`[lineTop, lineDelta, ...]`。
  final Int32List lines;

  /// 循环结束后还留在栈里的开括号：`[ch, at, ...]`（栈底在前）。
  final Int32List stack;

  const RustCodeScan(this.masked, this.events, this.idents, this.lines, this.stack);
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

  /// v2 行配对内核：归一化（flags 同 [diffLines]）+ 锚点切分 + 对角带 DP，
  /// 大块不再按位置硬配，严格保留相似度阈值。返回 null 表示不可用，调用方回退 Dart。
  static List<({int left, int right})>? pairLinesV2(
    List<String> left,
    List<String> right,
    int flags,
    int similarity,
  ) {
    if (!available) return null;
    try {
      return _callPairV2(left, right, flags, similarity);
    } catch (_) {
      _failed = true;
      return null;
    }
  }

  static List<({int left, int right})>? _callPairV2(
    List<String> left,
    List<String> right,
    int flags,
    int similarity,
  ) {
    final m = left.length;
    final n = right.length;
    if (m == 0 || n == 0) return const <({int left, int right})>[];
    final leftBytes = _encodeLines(left);
    final rightBytes = _encodeLines(right);
    final outCap = (m < n ? m : n) * 2;
    final leftPtr = _pairLeftBuf.ensure(leftBytes.length);
    final rightPtr = _pairRightBuf.ensure(rightBytes.length);
    final outPtr = _pairOutBuf.ensure(outCap);
    leftPtr.asTypedList(leftBytes.length).setAll(0, leftBytes);
    rightPtr.asTypedList(rightBytes.length).setAll(0, rightBytes);
    final written = _ppPairLinesV2(
      leftPtr, leftBytes.length, rightPtr, rightBytes.length, flags, similarity, outPtr, outCap);
    if (written < 0) return null;
    final out = outPtr.asTypedList(outCap);
    final pairs = <({int left, int right})>[];
    for (var i = 0; i < written; i++) {
      pairs.add((left: out[i * 2], right: out[i * 2 + 1]));
    }
    return pairs;
  }

  // 行级 diff / 行配对复用缓冲：与 diffChars 同样的「鱼和熊掌」思路——
  // 输入本来就是 Dart 的字符串列表，跨 FFI 只差拷贝，把 malloc/free 摊销掉。
  static final _ReusableByteBuf _pairLeftBuf = _ReusableByteBuf();
  static final _ReusableByteBuf _pairRightBuf = _ReusableByteBuf();
  static final _ReusableInt32Buf _pairOutBuf = _ReusableInt32Buf();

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

  static final _ReusableByteBuf _diffLeftBuf = _ReusableByteBuf();
  static final _ReusableByteBuf _diffRightBuf = _ReusableByteBuf();
  static final _ReusableInt32Buf _diffOutBuf = _ReusableInt32Buf();

  static RustLineDiff _callLines(List<String> left, List<String> right, int flags) {
    final m = left.length;
    final n = right.length;
    if (m == 0 && n == 0) return RustLineDiff(Int32List(0));
    final leftBytes = _encodeLines(left);
    final rightBytes = _encodeLines(right);
    // 最多 m + n 个三元组（每行恰好出现一次）。
    final outCap = m + n;
    final leftPtr = _diffLeftBuf.ensure(leftBytes.isEmpty ? 1 : leftBytes.length);
    final rightPtr = _diffRightBuf.ensure(rightBytes.isEmpty ? 1 : rightBytes.length);
    final outPtr = _diffOutBuf.ensure(outCap * 3);
    if (leftBytes.isNotEmpty) leftPtr.asTypedList(leftBytes.length).setAll(0, leftBytes);
    if (rightBytes.isNotEmpty) rightPtr.asTypedList(rightBytes.length).setAll(0, rightBytes);
    final written =
        _ppDiffLines(leftPtr, leftBytes.length, rightPtr, rightBytes.length, flags, outPtr, outCap);
    if (written < 0) {
      throw StateError('pp_diff_lines returned $written');
    }
    final view = outPtr.asTypedList(written * 3);
    return RustLineDiff(Int32List.fromList(view));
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

  // diff_chars 复用缓冲：对比页每条修改行都会调一次，省掉每次 malloc/free；
  // 输入直接用 String.codeUnits 视图写进原生缓冲，不再先 Uint16List.fromList 拷一份。
  static ffi.Pointer<ffi.Uint16>? _charA;
  static int _charACap = 0;
  static ffi.Pointer<ffi.Uint16>? _charB;
  static int _charBCap = 0;
  static ffi.Pointer<ffi.Int32>? _charOut;
  static int _charOutCap = 0;

  static RustCharDiff _callChars(String left, String right) {
    final aUnits = left.codeUnits;
    final bUnits = right.codeUnits;
    final aLen = aUnits.length;
    final bLen = bUnits.length;
    // 输出最多：2 个计数 + 左右各 2 个 i32 / 每字符（区间数 ≤ 字符数）。
    final outCap = 2 + 2 * (aLen + bLen);
    if (_charA == null || _charACap < aLen) {
      if (_charA != null) malloc.free(_charA!);
      final cap = aLen < 16 ? 16 : aLen;
      _charA = malloc.allocate<ffi.Uint16>(cap * ffi.sizeOf<ffi.Uint16>());
      _charACap = cap;
    }
    if (_charB == null || _charBCap < bLen) {
      if (_charB != null) malloc.free(_charB!);
      final cap = bLen < 16 ? 16 : bLen;
      _charB = malloc.allocate<ffi.Uint16>(cap * ffi.sizeOf<ffi.Uint16>());
      _charBCap = cap;
    }
    if (_charOut == null || _charOutCap < outCap) {
      if (_charOut != null) malloc.free(_charOut!);
      final cap = outCap + 16;
      _charOut = malloc.allocate<ffi.Int32>(cap * ffi.sizeOf<ffi.Int32>());
      _charOutCap = cap;
    }
    if (aLen > 0) _charA!.asTypedList(aLen).setAll(0, aUnits);
    if (bLen > 0) _charB!.asTypedList(bLen).setAll(0, bUnits);
    final written = _ppDiffChars(_charA!, aLen, _charB!, bLen, _charOut!, outCap);
    if (written < 2) {
      throw StateError('pp_diff_chars returned $written');
    }
    final out = _charOut!.asTypedList(written);
    final leftCount = out[0];
    final leftRanges = <({int start, int end})>[];
    var p = 1;
    for (var i = 0; i < leftCount; i++) {
      leftRanges.add((start: out[p], end: out[p + 1]));
      p += 2;
    }
    final rightCount = out[p];
    p += 1;
    final rightRanges = <({int start, int end})>[];
    for (var i = 0; i < rightCount; i++) {
      rightRanges.add((start: out[p], end: out[p + 1]));
      p += 2;
    }
    return RustCharDiff(leftRanges, rightRanges);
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

  /// 字节 → 小写十六进制字符串（`pp_hex_encode`，每字节 2 个 ASCII 字符）。
  ///
  /// 内核不可用/失败返回 null（调用方回退 Dart）。hex dump 热路径用：
  /// `byte.toRadixString(16).padLeft(2, '0')` 逐字节拼字符串在 64KB 帧上要十几毫秒。
  static String? hexEncode(List<int> input) {
    if (!available) return null;
    try {
      final len = input.length;
      if (len == 0) return '';
      final inPtr = _hexInBuf.ensure(len);
      final src = inPtr.asTypedList(len);
      if (input is Uint8List) {
        src.setRange(0, len, input);
      } else {
        for (var i = 0; i < len; i++) {
          src[i] = input[i] & 0xff;
        }
      }
      final outCap = len * 2;
      final outPtr = _hexOutBuf.ensure(outCap);
      final n = _ppHexEncode(inPtr, len, outPtr, outCap);
      if (n < 0) throw StateError('pp_hex_encode returned $n');
      // 输出全是 ASCII，直接按字节构造字符串（避免 utf8.decode 的校验开销）。
      return String.fromCharCodes(outPtr.asTypedList(n));
    } catch (_) {
      _failed = true;
      return null;
    }
  }

  static final _ReusableByteBuf _hexInBuf = _ReusableByteBuf();
  static final _ReusableByteBuf _hexOutBuf = _ReusableByteBuf();

  /// 带分隔符的小写十六进制（每字节 `hh<sep>`，共 3×len 个字符）。
  ///
  /// hex dump 每行按 3×下标切片即可，不用再逐字节格式化。内核不可用/失败返回 null。
  static String? hexEncodeSpaced(List<int> input, {int sep = 0x20}) {
    if (!available) return null;
    try {
      final len = input.length;
      if (len == 0) return '';
      final inPtr = _hexInBuf.ensure(len);
      final src = inPtr.asTypedList(len);
      if (input is Uint8List) {
        src.setRange(0, len, input);
      } else {
        for (var i = 0; i < len; i++) {
          src[i] = input[i] & 0xff;
        }
      }
      final outCap = len * 3;
      final outPtr = _hexOutBuf.ensure(outCap);
      final n = _ppHexEncodeSep(inPtr, len, sep & 0xff, outPtr, outCap);
      if (n < 0) throw StateError('pp_hex_encode_sep returned $n');
      return String.fromCharCodes(outPtr.asTypedList(n));
    } catch (_) {
      _failed = true;
      return null;
    }
  }

  static final _ReusableByteBuf _hexDecInBuf = _ReusableByteBuf();
  static final _ReusableByteBuf _hexDecOutBuf = _ReusableByteBuf();

  /// 十六进制字符串 → 字节（与 `HexUtils.decode` 语义完全一致：忽略空格、
  /// 大小写不敏感、奇数长度前补 0）。
  ///
  /// 返回 null 表示内核不可用或含非法字符，调用方回退 Dart（由 Dart 抛 FormatException）。
  static Uint8List? hexDecode(String hex) {
    if (!available) return null;
    try {
      final units = hex.codeUnits;
      final len = units.length;
      if (len == 0) return Uint8List(0);
      final inPtr = _hexDecInBuf.ensure(len);
      final src = inPtr.asTypedList(len);
      for (var i = 0; i < len; i++) {
        final c = units[i];
        if (c > 127) return null; // 非 ASCII：交给 Dart 抛 FormatException
        src[i] = c;
      }
      final outCap = (len + 1) ~/ 2;
      final outPtr = _hexDecOutBuf.ensure(outCap);
      final n = _ppHexDecode(inPtr, len, outPtr, outCap);
      if (n < 0) return null;
      return Uint8List.fromList(outPtr.asTypedList(n));
    } catch (_) {
      _failed = true;
      return null;
    }
  }

  /// HPACK / QPACK 静态 Huffman 编码（RFC 7541 附录 B，与 Dart `HuffmanEncoder.encode` 逐字节等价）。
  ///
  /// 返回 null 表示内核不可用/失败，调用方回退 Dart 实现。
  static Uint8List? huffmanEncode(List<int> input) {
    if (!available) return null;
    try {
      final data = input is Uint8List ? input : Uint8List.fromList(input);
      return _callHuffmanEncode(data);
    } catch (_) {
      _failed = true;
      return null;
    }
  }

  static ffi.Pointer<ffi.Uint8>? _huffEncIn;
  static int _huffEncInCap = 0;
  static ffi.Pointer<ffi.Uint8>? _huffEncOut;
  static int _huffEncOutCap = 0;

  static Uint8List _callHuffmanEncode(Uint8List input) {
    if (input.isEmpty) return Uint8List(0);
    if (_huffEncIn == null || _huffEncInCap < input.length) {
      if (_huffEncIn != null) malloc.free(_huffEncIn!);
      _huffEncIn = malloc.allocate<ffi.Uint8>(input.length);
      _huffEncInCap = input.length;
    }
    _huffEncIn!.asTypedList(input.length).setRange(0, input.length, input);
    // 常见头部文本编码后比原文更短；冷门字节最多 30 位/字节（3.75×），先给 2×+16，-2 再翻倍。
    var outCap = input.length * 2 + 16;
    for (var attempt = 0; attempt < 4; attempt++) {
      if (_huffEncOut == null || _huffEncOutCap < outCap) {
        if (_huffEncOut != null) malloc.free(_huffEncOut!);
        _huffEncOut = malloc.allocate<ffi.Uint8>(outCap);
        _huffEncOutCap = outCap;
      }
      final n = _ppHpackHuffmanEncode(_huffEncIn!, input.length, _huffEncOut!, outCap);
      if (n >= 0) return Uint8List.fromList(_huffEncOut!.asTypedList(n));
      if (n == -2 && attempt < 3) {
        outCap *= 2;
        continue;
      }
      throw StateError('pp_hpack_huffman_encode: rc=$n');
    }
    throw StateError('pp_hpack_huffman_encode: retry exhausted');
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

  // 哈希 / CRC32 复用缓冲（文件哈希、字典破解每个候选都调，绝不能每次 malloc/free）。
  static final _ReusableByteBuf _hashInBuf = _ReusableByteBuf();
  static ffi.Pointer<ffi.Uint8>? _hashOut;
  static final _ReusableByteBuf _crcInBuf = _ReusableByteBuf();
  static ffi.Pointer<ffi.Uint32>? _crcOut;

  /// 算法编号：1 = MD5，2 = SHA-1，3 = SHA-256，4 = SHA-512。
  static const int hashAlgMd5 = 1;
  static const int hashAlgSha1 = 2;
  static const int hashAlgSha256 = 3;
  static const int hashAlgSha512 = 4;

  /// 计算哈希并返回小写十六进制字符串；内核不可用/失败返回 null（调用方回退 Dart）。
  static String? hashHex(int alg, List<int> input) {
    if (!available) return null;
    try {
      return _callHashHex(alg, input);
    } catch (_) {
      _failed = true;
      return null;
    }
  }

  static String _callHashHex(int alg, List<int> input) {
    final len = input.length;
    final ptr = _hashInBuf.ensure(len);
    if (len > 0) {
      final dst = ptr.asTypedList(len);
      if (input is Uint8List) {
        dst.setRange(0, len, input);
      } else {
        for (var i = 0; i < len; i++) {
          dst[i] = input[i] & 0xff;
        }
      }
    }
    final out = _hashOut ??= malloc.allocate<ffi.Uint8>(129);
    final n = _ppHashHex(alg, ptr, len, out);
    if (n <= 0) throw StateError('pp_hash_hex returned $n');
    // hex 输出全是 ASCII，直接按字节构造字符串（避免 utf8.decode 的校验开销）。
    return String.fromCharCodes(out.asTypedList(n));
  }

  /// 标准 CRC-32（IEEE 802.3）。建议直接传 `Uint8List`（零拷贝进复用缓冲）。
  /// 返回 null 表示内核不可用/失败，调用方回退 Dart 实现。
  static int? crc32(List<int> bytes, {int offset = 0, int? length}) {
    if (!available) return null;
    try {
      return _callCrc32(bytes, offset, length);
    } catch (_) {
      _failed = true;
      return null;
    }
  }

  static int _callCrc32(List<int> bytes, int offset, int? length) {
    if (offset < 0 || offset > bytes.length) throw RangeError.range(offset, 0, bytes.length);
    final end = length == null ? bytes.length : offset + length;
    if (end < offset || end > bytes.length) throw RangeError.range(end, offset, bytes.length);
    final count = end - offset;
    final ptr = _crcInBuf.ensure(count);
    if (count > 0) {
      final dst = ptr.asTypedList(count);
      if (bytes is Uint8List) {
        dst.setRange(0, count, bytes, offset);
      } else {
        for (var i = 0; i < count; i++) {
          dst[i] = bytes[offset + i] & 0xff;
        }
      }
    }
    final out = _crcOut ??= malloc.allocate<ffi.Uint32>(ffi.sizeOf<ffi.Uint32>());
    final rc = _ppCrc32(ptr, count, out);
    if (rc != 0) throw StateError('pp_crc32 returned $rc');
    return out.value & 0xffffffff;
  }

  static final _ReusableByteBuf _jsonInBuf = _ReusableByteBuf();
  static ffi.Pointer<ffi.Uint8>? _jsonOut;
  static int _jsonOutCap = 0;

  /// JSON 美化/压缩（保留 number/string 原始 token 文本）。
  /// 非法 JSON 或内核不可用返回 null（调用方回退 JSON.pretty/compact）。
  /// 注意：仅在非热路径/一次处理大文本时用，内部会 utf8.encode 一次。
  static String? jsonFormat(String input, {bool pretty = false}) {
    if (!available || input.isEmpty) return null;
    try {
      final bytes = utf8.encode(input);
      if (bytes.isEmpty) return null;
      final inPtr = _jsonInBuf.ensure(bytes.length);
      inPtr.asTypedList(bytes.length).setRange(0, bytes.length, bytes);
      var cap = bytes.length * 2 + 1024;
      for (var attempt = 0; attempt < 6; attempt++) {
        if (_jsonOut == null || _jsonOutCap < cap) {
          if (_jsonOut != null) malloc.free(_jsonOut!);
          _jsonOut = malloc.allocate<ffi.Uint8>(cap);
          _jsonOutCap = cap;
        }
        final n = _ppJsonFormat(inPtr, bytes.length, pretty ? 1 : 0, _jsonOut!, cap);
        if (n >= 0) return utf8.decode(_jsonOut!.asTypedList(n));
        if (n == -2) {
          cap *= 2;
          continue;
        }
        // -1：非法 JSON，不标记内核失败
        return null;
      }
      return null;
    } catch (_) {
      _failed = true;
      return null;
    }
  }

  /// NTLM 摘要：输入是 UTF-16LE 字节（偶数长度），返回 32 位小写 hex；
  /// 内核不可用/失败返回 null（调用方回退 pointycastle MD4）。
  static String? ntlmHex(List<int> utf16le) {
    if (!available) return null;
    try {
      final len = utf16le.length;
      final ptr = _hashInBuf.ensure(len);
      if (len > 0) {
        final dst = ptr.asTypedList(len);
        if (utf16le is Uint8List) {
          dst.setRange(0, len, utf16le);
        } else {
          for (var i = 0; i < len; i++) {
            dst[i] = utf16le[i] & 0xff;
          }
        }
      }
      final out = _hashOut ??= malloc.allocate<ffi.Uint8>(129);
      final n = _ppNtlmHex(ptr, len, out);
      if (n <= 0) throw StateError('pp_ntlm_hex returned $n');
      return String.fromCharCodes(out.asTypedList(n));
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

  // ---- v2 扩展内核：非重叠字节定位 / JSONPath 切片 / protobuf 盲解 ----

  static final _ReusableByteBuf _faHayBuf = _ReusableByteBuf();
  static final _ReusableByteBuf _faNeedleBuf = _ReusableByteBuf();
  static final _ReusableInt32Buf _faOutBuf = _ReusableInt32Buf();

  /// 非重叠查找 [needle] 在 [hay] 中的全部起始位置；null = 不可用/失败（调用方回退）。
  /// 单次 memcpy + 原生扫描，替代 Dart 侧 O(n·m) 的逐字节朴素搜索。
  static List<int>? findAll(Uint8List hay, Uint8List needle) {
    if (!available || needle.isEmpty) return null;
    if (hay.isEmpty) return const <int>[];
    try {
      final hayPtr = _faHayBuf.ensure(hay.length);
      hayPtr.asTypedList(hay.length).setRange(0, hay.length, hay);
      final ndPtr = _faNeedleBuf.ensure(needle.length);
      ndPtr.asTypedList(needle.length).setRange(0, needle.length, needle);
      var cap = 64;
      for (var attempt = 0; attempt < 12; attempt++) {
        final outPtr = _faOutBuf.ensure(cap);
        final n = _ppFindAll(hayPtr, hay.length, ndPtr, needle.length, outPtr, cap);
        if (n == -2) {
          cap *= 2;
          continue;
        }
        if (n < 0) return null;
        if (n == 0) return const <int>[];
        return List<int>.from(outPtr.asTypedList(n));
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  static final _ReusableByteBuf _jpJsonBuf = _ReusableByteBuf();
  static final _ReusableByteBuf _jpPathBuf = _ReusableByteBuf();
  static ffi.Pointer<ffi.Uint8>? _jpOut;
  static int _jpOutCap = 0;

  /// 极简 JSONPath 求值：返回命中值的**原文 JSON 切片**列表。
  /// null = JSON 非法或内核不可用（调用方回退 Dart 的 jsonDecode 路径，保留报错文案）。
  static List<String>? jsonPath(String raw, String path) {
    if (!available || raw.isEmpty) return null;
    try {
      final jb = utf8.encode(raw);
      final pb = utf8.encode(path);
      final jp = _jpJsonBuf.ensure(jb.length);
      jp.asTypedList(jb.length).setRange(0, jb.length, jb);
      final pp = _jpPathBuf.ensure(pb.isEmpty ? 1 : pb.length);
      if (pb.isNotEmpty) pp.asTypedList(pb.length).setRange(0, pb.length, pb);
      var cap = jb.length + 64;
      for (var attempt = 0; attempt < 8; attempt++) {
        if (_jpOut == null || _jpOutCap < cap) {
          if (_jpOut != null) malloc.free(_jpOut!);
          _jpOut = malloc.allocate<ffi.Uint8>(cap);
          _jpOutCap = cap;
        }
        final n = _ppJsonPath(jp, jb.length, pp, pb.length, _jpOut!, cap);
        if (n == -2) {
          cap *= 2;
          continue;
        }
        if (n < 0) return null;
        if (n == 0) return const <String>[];
        final out = _jpOut!.asTypedList(cap);
        final hits = <String>[];
        var pos = 0;
        for (var k = 0; k < n; k++) {
          if (pos + 4 > cap) return null;
          final len = out[pos] | (out[pos + 1] << 8) | (out[pos + 2] << 16) | (out[pos + 3] << 24);
          pos += 4;
          if (len < 0 || pos + len > cap) return null;
          hits.add(utf8.decode(Uint8List.sublistView(out, pos, pos + len)));
          pos += len;
        }
        return hits;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  static final _ReusableByteBuf _pdInBuf = _ReusableByteBuf();
  static final _ReusableInt32Buf _pdOutBuf = _ReusableInt32Buf();

  /// protobuf wire format 盲解：返回扁平节点流 `[depth, fieldNo, wireType, kind, lo, hi]`（每节点 6 个 i32）。
  /// null = 不可用/失败（调用方回退 Dart 实现）。
  static Int32List? protoDump(Uint8List data, {int startDepth = 0}) {
    if (!available) return null;
    try {
      if (data.isEmpty) return Int32List(0);
      final inPtr = _pdInBuf.ensure(data.length);
      inPtr.asTypedList(data.length).setRange(0, data.length, data);
      var cap = 64;
      for (var attempt = 0; attempt < 10; attempt++) {
        final outPtr = _pdOutBuf.ensure(cap * 6);
        final n = _ppProtoDump(inPtr, data.length, startDepth, outPtr, cap);
        if (n == -2) {
          cap *= 2;
          continue;
        }
        if (n < 0) return null;
        if (n == 0) return Int32List(0);
        return Int32List.fromList(outPtr.asTypedList(n * 6));
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  // ---- v1.69 文本工具内核：CSV 记录切分 / 简繁单字映射 ----

  static final _ReusableUint16Buf _csvTextBuf = _ReusableUint16Buf();
  static final _ReusableUint32Buf _csvRowsBuf = _ReusableUint32Buf();
  static final _ReusableUint32Buf _csvEndsBuf = _ReusableUint32Buf();
  static final _ReusableUint16Buf _csvBlobBuf = _ReusableUint16Buf();

  /// CSV/TSV 记录切分，与 `table_diff.dart::_splitRecords` **逐位等价**：
  /// 引号只在单元格开头才生效（`ab"cd` 里的引号是普通字符）、`""` 折成一个字面引号、
  /// 引号内的分隔符与换行不切分、引号外的 `\r` 丢弃（引号内保留）、
  /// 末尾没有换行时补一行、「以换行结尾」不多出空行。
  ///
  /// [delim] 必须是单个 UTF-16 code unit —— Dart 侧是 `text[i] == delim`（单字符比较），
  /// 多字符分隔符永远匹配不上，这里直接返回 null 让调用方走原实现。
  /// null = 不可用/失败（调用方回退 Dart 实现）。
  static List<List<String>>? csvRecords(String text, String delim) {
    if (!available || text.isEmpty || delim.length != 1) return null;
    try {
      final n = text.length;
      final textPtr = _csvTextBuf.ensure(n);
      textPtr.asTypedList(n).setRange(0, n, text.codeUnits);
      var rowsCap = 32;
      var endsCap = 128;
      for (var attempt = 0; attempt < 6; attempt++) {
        // rows 容量至少给 3：返回 -2 时内核要把「所需尺寸」三个数写回 rows[0..3]
        final rowsCapArg = rowsCap < 3 ? 3 : rowsCap;
        final rowsPtr = _csvRowsBuf.ensure(rowsCapArg);
        final endsPtr = _csvEndsBuf.ensure(endsCap);
        final blobPtr = _csvBlobBuf.ensure(n);
        final r = _ppCsvRecords(
            textPtr, n, delim.codeUnitAt(0), rowsPtr, rowsCapArg, endsPtr, endsCap, blobPtr, n);
        if (r == -2) {
          // 容量不足：内核把所需尺寸写回 rows[0..3]（行数 / 单元格数 / 字符数）
          final need = rowsPtr.asTypedList(3);
          rowsCap = need[0] < 1 ? 1 : need[0];
          endsCap = need[1] < 1 ? 1 : need[1];
          continue;
        }
        if (r < 0) return null;
        if (r == 0) return <List<String>>[];
        final counts = rowsPtr.asTypedList(r);
        final ends = endsPtr.asTypedList(endsCap);
        final blob = blobPtr.asTypedList(n);
        final out = <List<String>>[];
        var idx = 0;
        for (var row = 0; row < r; row++) {
          final cells = counts[row];
          final line = <String>[];
          for (var k = 0; k < cells; k++) {
            final endOff = ends[idx];
            final startOff = idx == 0 ? 0 : ends[idx - 1];
            line.add(startOff == endOff ? '' : String.fromCharCodes(blob, startOff, endOff));
            idx++;
          }
          out.add(line);
        }
        return out;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  static final _ReusableUint16Buf _zhInBuf = _ReusableUint16Buf();
  static final _ReusableUint16Buf _zhOutBuf = _ReusableUint16Buf();

  /// 简繁单字映射（与 `ZhConvert._map` 逐位等价，长度恒等）。
  /// [toTraditional] true = 简→繁，false = 繁→简。
  /// null = 不可用/失败（调用方回退 Dart 实现）。
  static String? zhConvert(String input, {required bool toTraditional}) {
    if (!available || input.isEmpty) return null;
    try {
      final n = input.length;
      final inPtr = _zhInBuf.ensure(n);
      inPtr.asTypedList(n).setRange(0, n, input.codeUnits);
      final outPtr = _zhOutBuf.ensure(n);
      final r = _ppZhMap(inPtr, n, toTraditional ? 1 : 0, outPtr, n);
      if (r != n) return null;
      return String.fromCharCodes(outPtr.asTypedList(n));
    } catch (_) {
      return null;
    }
  }

  /// 是否「看起来像繁体」（与 `ZhConvert.looksTraditional` 等价：命中任一简→繁表的键）。
  /// null = 不可用/失败（调用方回退 Dart 实现）。
  static bool? zhLooksTraditional(String input) {
    if (!available) return null;
    if (input.isEmpty) return false;
    try {
      final n = input.length;
      final inPtr = _zhInBuf.ensure(n);
      inPtr.asTypedList(n).setRange(0, n, input.codeUnits);
      final r = _ppZhLooksTrad(inPtr, n);
      if (r < 0) return null;
      return r == 1;
    } catch (_) {
      return null;
    }
  }

  // ---- v1.70 表格按内容配对行 / 文本统计内核 ----

  static final _ReusableUint32Buf _tpLeftBuf = _ReusableUint32Buf();
  static final _ReusableUint32Buf _tpRightBuf = _ReusableUint32Buf();
  static final _ReusableUint32Buf _tpMaskBuf = _ReusableUint32Buf();
  static final _ReusableUint32Buf _tpMatchedBuf = _ReusableUint32Buf();
  static final _ReusableInt32Buf _tpOutBuf = _ReusableInt32Buf();

  /// 表格「按内容贪心配对行」的内核（`table_diff.dart::_alignRowsIgnoreOrder` 第二轮）。
  ///
  /// 入参是**已经归一化并编号**的整数矩阵 —— 归一化（`\s+` 折叠 / trim / toLowerCase）
  /// 的语义只有 Dart 说了算，这里只比 u32，两边不可能分叉。
  ///
  /// 返回长度 [nl] 的列表，元素 `(bestJ, same, changed)`：bestJ = -1 表示这行没配上，
  /// [changed] 是「值不一样的对齐列下标」（升序）。[matchedIn] 是右侧候选行已有的
  /// 占用标记（长度 [nr]），内核按顺序处理、就地占用，返回前把它回填进同一个列表。
  ///
  /// null = 不可用/失败（调用方回退 Dart 三重循环）。
  static List<({int bestJ, int same, List<int> changed})>? tablePairRows({
    required int nl,
    required int nr,
    required int cols,
    required Uint32List leftIds,
    required Uint32List rightIds,
    required Uint32List mask,
    required Uint32List matchedIn,
  }) {
    if (!available) return null;
    if (nl < 0 || nr < 0 || cols < 0) return null;
    if (leftIds.length < nl * cols) return null;
    if (rightIds.length < nr * cols) return null;
    if (mask.length < cols || matchedIn.length < nr) return null;
    if (nl == 0) return const <({int bestJ, int same, List<int> changed})>[];
    try {
      final stride = 3 + cols;
      final need = nl * stride;
      final lPtr = _tpLeftBuf.ensure(nl * cols);
      if (nl * cols > 0) lPtr.asTypedList(nl * cols).setAll(0, leftIds);
      final rPtr = _tpRightBuf.ensure(nr * cols);
      if (nr * cols > 0) rPtr.asTypedList(nr * cols).setAll(0, rightIds);
      final mPtr = _tpMaskBuf.ensure(cols);
      if (cols > 0) mPtr.asTypedList(cols).setAll(0, mask);
      final mtPtr = _tpMatchedBuf.ensure(nr);
      // 占用标记必须拷进去：缓冲是复用的，上一次调用的残留会被内核当成「已占用」。
      if (nr > 0) mtPtr.asTypedList(nr).setAll(0, matchedIn);
      final outPtr = _tpOutBuf.ensure(need);
      final r = _ppTablePair(
        nl,
        nr,
        cols,
        lPtr,
        rPtr,
        mPtr,
        nr > 0 ? mtPtr : ffi.nullptr,
        outPtr,
        need,
      );
      if (r != nl) return null;
      if (nr > 0) {
        final seen = mtPtr.asTypedList(nr);
        for (var i = 0; i < nr; i++) {
          matchedIn[i] = seen[i];
        }
      }
      final out = outPtr.asTypedList(need);
      final res = <({int bestJ, int same, List<int> changed})>[];
      for (var i = 0; i < nl; i++) {
        final base = i * stride;
        final k = out[base + 2];
        // 没变化 / 没配上的行不给新 list（多数行都落在这一支）。
        final changed = k == 0
            ? const <int>[]
            : <int>[for (var t = 0; t < k; t++) out[base + 3 + t]];
        res.add((bestJ: out[base], same: out[base + 1], changed: changed));
      }
      return res;
    } catch (_) {
      _failed = true;
      return null;
    }
  }

  static final _ReusableUint16Buf _tsInBuf = _ReusableUint16Buf();
  static final _ReusableInt64Buf _tsOutBuf = _ReusableInt64Buf();

  /// 少于这么多个码元时不走内核：一次 FFI 往返 + 码元拷贝的固定开销（百纳秒级）
  /// 在几十个字符的短文本上比 Dart 循环还贵，而 `utf8LengthOf` 会在
  /// 「每条消息体 / 每条抓包记录」这种小字符串上被高频调用。
  static const int _utf8MinUnits = 64;

  /// `[start, end)` 区间的 UTF-8 字节数（与 Dart `utf8LengthOfRange` 逐位一致）。
  ///
  /// 区间由调用方先 clamp 好（越界 / 反序过不了内核的入参校验 → 返回 null 回退）。
  /// 返回 null 表示「没走内核」（不可用 / 太短 / 入参非法），调用方走 Dart 实现。
  static int? utf8Length(String text, int start, int end) {
    if (!available) return null;
    if (end - start < _utf8MinUnits) return null;
    try {
      final n = text.length;
      final inPtr = _tsInBuf.ensure(n);
      if (n > 0) inPtr.asTypedList(n).setRange(0, n, text.codeUnits);
      final r = _ppUtf8Len(inPtr, n, start, end);
      return r < 0 ? null : r;
    } catch (_) {
      _failed = true;
      return null;
    }
  }

  /// 文档统计 8 项（与 Dart `TextStats.of` / `ofRange` 逐位一致）：
  /// `[行数, 词数, 字符数, 去空白字符数, 字节数, 最长行长, 最长行号, 段落数]`。
  static List<int>? textStats(String text, int start, int end) {
    if (!available) return null;
    try {
      final n = text.length;
      final inPtr = _tsInBuf.ensure(n);
      if (n > 0) inPtr.asTypedList(n).setRange(0, n, text.codeUnits);
      final outPtr = _tsOutBuf.ensure(8);
      final r = _ppTextStats(inPtr, n, start, end, outPtr);
      if (r != 0) return null;
      final v = outPtr.asTypedList(8);
      return <int>[for (var i = 0; i < 8; i++) v[i]];
    } catch (_) {
      _failed = true;
      return null;
    }
  }

  /// 结构统计 9 项（与 Dart `TextStructure.of` 逐位一致）：
  /// `[空行数, 末尾连续空行数, 行尾带空白的行数, 最大缩进, Tab 缩进(0/1),
  ///   LF 数, CRLF 数, CR 数, 换行风格码]`；风格码 0=none 1=lf 2=crlf 3=cr 4=mixed。
  static List<int>? textStructure(String text) {
    if (!available) return null;
    try {
      final n = text.length;
      final inPtr = _tsInBuf.ensure(n);
      if (n > 0) inPtr.asTypedList(n).setRange(0, n, text.codeUnits);
      final outPtr = _tsOutBuf.ensure(9);
      final r = _ppTextStructure(inPtr, n, outPtr);
      if (r != 0) return null;
      final v = outPtr.asTypedList(9);
      return <int>[for (var i = 0; i < 9; i++) v[i]];
    } catch (_) {
      _failed = true;
      return null;
    }
  }

  static final _ReusableUint16Buf _csInBuf = _ReusableUint16Buf();
  static final _ReusableInt32Buf _csEventsBuf = _ReusableInt32Buf();
  static final _ReusableInt32Buf _csIdentsBuf = _ReusableInt32Buf();
  static final _ReusableInt32Buf _csLinesBuf = _ReusableInt32Buf();
  static final _ReusableInt32Buf _csStackBuf = _ReusableInt32Buf();
  static final _ReusableInt32Buf _csCountsBuf = _ReusableInt32Buf();

  /// 少于这么多个码元时不走内核：一次 FFI 往返 + 3 张表重建的固定开销
  /// 在几百字符的短文本上比 Dart 循环还贵。测试可以把它设成 0 来跑小用例。
  static int codeScanMinUnits = 256;

  /// `pp_code_scan`：`code_lint.dart::_scanAndCheck` 的词法/掩码扫描
  /// （Dart 那份状态机的逐位等价实现，向量见 `rust/src/codelint_vectors.txt`）。
  ///
  /// [flags] 位：1=slashComment、2=jsRegex、4=sqlComment、8=hashComment、
  /// 16=blockComment（此时 [blockOpen]/[blockClose] 必须给，且是 ≤4 字节的 ASCII）、
  /// 32=atVerbatim、64=rustApostrophe、128=tripleQuote。
  ///
  /// 返回 null 表示「没走内核 / 入参不合适 / 调用失败」，调用方回退 Dart 实现。
  /// 结果里的表是复用缓冲的视图，**下一次调用前**必须消费完。
  static RustCodeScan? codeScan(String src, int flags, String blockOpen, String blockClose) {
    if (!available) return null;
    final n = src.length;
    if (n < codeScanMinUnits) return null;
    var openLen = 0;
    var closeLen = 0;
    var openPack = 0;
    var closePack = 0;
    if ((flags & 16) != 0) {
      openLen = blockOpen.length;
      closeLen = blockClose.length;
      if (openLen == 0 || openLen > 4 || closeLen == 0 || closeLen > 4) return null;
      for (var k = 0; k < openLen; k++) {
        final c = blockOpen.codeUnitAt(k);
        if (c > 0xff) return null;
        openPack |= c << (8 * k);
      }
      for (var k = 0; k < closeLen; k++) {
        final c = blockClose.codeUnitAt(k);
        if (c > 0xff) return null;
        closePack |= c << (8 * k);
      }
    }
    try {
      var evCap = 512;
      var idCap = 512;
      var lnCap = 128;
      var stCap = 64;
      for (var attempt = 0; attempt < 4; attempt++) {
        final inPtr = _csInBuf.ensure(n);
        inPtr.asTypedList(n).setRange(0, n, src.codeUnits);
        final evPtr = _csEventsBuf.ensure(evCap);
        final idPtr = _csIdentsBuf.ensure(idCap);
        final lnPtr = _csLinesBuf.ensure(lnCap);
        final stPtr = _csStackBuf.ensure(stCap);
        final cntPtr = _csCountsBuf.ensure(4);
        final r = _ppCodeScan(inPtr, n, flags, openPack, openLen, closePack, closeLen, //
            evPtr, evCap, idPtr, idCap, lnPtr, lnCap, stPtr, stCap, cntPtr);
        final cnt = cntPtr.asTypedList(4);
        if (r == 0) {
          return RustCodeScan(
            String.fromCharCodes(inPtr.asTypedList(n)),
            evPtr.asTypedList(cnt[0]),
            idPtr.asTypedList(cnt[1]),
            lnPtr.asTypedList(cnt[2]),
            stPtr.asTypedList(cnt[3]),
          );
        }
        if (r != -2) return null;
        // 缓冲区不够：按内核报的需求扩容后重试（输入缓冲要重新填，因为上一轮已被掩码）。
        if (cnt[0] > evCap) evCap = cnt[0];
        if (cnt[1] > idCap) idCap = cnt[1];
        if (cnt[2] > lnCap) lnCap = cnt[2];
        if (cnt[3] > stCap) stCap = cnt[3];
      }
      return null;
    } catch (_) {
      _failed = true;
      return null;
    }
  }
  // ---- v1.71 行级检查 / 控制关键字 / 表格逐格比较 ----

  static final _ReusableUint16Buf _llSrcBuf = _ReusableUint16Buf();
  static final _ReusableUint16Buf _llMaskBuf = _ReusableUint16Buf();
  static final _ReusableInt32Buf _llTopsBuf = _ReusableInt32Buf();
  static final _ReusableInt32Buf _llDeltasBuf = _ReusableInt32Buf();
  static final _ReusableInt32Buf _llOutBuf = _ReusableInt32Buf();
  static final _ReusableInt32Buf _llCntBuf = _ReusableInt32Buf();
  static final _ReusableUint16Buf _cpInBuf = _ReusableUint16Buf();
  static final _ReusableInt32Buf _cpOutBuf = _ReusableInt32Buf();
  static final _ReusableInt32Buf _cpCntBuf = _ReusableInt32Buf();
  static final _ReusableUint16Buf _tcLeftBuf = _ReusableUint16Buf();
  static final _ReusableUint16Buf _tcRightBuf = _ReusableUint16Buf();
  static final _ReusableInt32Buf _tcPairsBuf = _ReusableInt32Buf();
  static final _ReusableInt32Buf _tcOutBuf = _ReusableInt32Buf();
  static final _ReusableInt32Buf _tcCountsBuf = _ReusableInt32Buf();
  static final _ReusableByteBuf _tcMaskBuf = _ReusableByteBuf();

  /// 少于这么多个码元时不走 `pp_line_lint_scan` / `pp_control_paren_scan`：
  /// 一次 FFI 往返 + 两份码元拷贝的固定开销在几百字符的短文本上比 Dart 循环还贵。
  /// 测试可以把它设成 0，让最小用例也走内核。
  static int lineScanMinUnits = 512;

  /// `pp_line_lint_scan`：`code_lint.dart` 里「分号 / `case` 冒号 / 缩进」三段
  /// 按行扫整篇文本的检查（Dart 那三份 `split('\n')` 都下沉到了内核）。
  ///
  /// [flags] 位：1 = 分号、2 = `case` 冒号、4 = 缩进（混合制表符）、8 = 块缩进、
  /// 16 = 样式（行尾空白 / 连续空行）、32 = 预处理指令配对（`#if` / `#region`）。
  /// [lineTops] / [lineDeltas] 是 `codeScan` 行表拆出来的两列（`lineDelta[l]` =
  /// 第 l 行的栈深变化，`lineTop[l]` = 第 l 行行首的栈顶括号字符）。
  ///
  /// 返回 `[offset, len, kind, p1, ...]` 的**复用缓冲区视图**（下一次调用
  /// `lineScan` / `controlParenScan` 之前必须消费完）。kind：
  /// 0 = 缺分号、1 = 缺 `{`（类型声明）、2 = `case` 缺冒号、3 = 混合缩进、
  /// 4 = 块缩进（此时 `p1` 是这一行的原始长度）、5 = 行尾空白（`len` = 尾随空白
  /// 个数）、6 = 连续空行（`len` = 0）、7 = 多余的 `#endif`、8 = 多余的
  /// `#endregion`（两者 `len` = 整个匹配长度）、9 = 未闭合的 `#if`（`len` = 3）、
  /// 10 = 未闭合的 `#region`（`len` = 7）。
  ///
  /// null = 没走内核 / 入参不合适 / 调用失败，**调用方必须回退 Dart 实现**。
  static Int32List? lineScan(
    String src,
    String masked,
    List<int> lineTops,
    List<int> lineDeltas,
    int flags,
  ) {
    if (!available) return null;
    final n = src.length;
    if (n != masked.length) return null;
    if (n < lineScanMinUnits) return null;
    try {
      var outCap = 256;
      for (var attempt = 0; attempt < 6; attempt++) {
        final sPtr = _llSrcBuf.ensure(n);
        if (n > 0) sPtr.asTypedList(n).setRange(0, n, src.codeUnits);
        final mPtr = _llMaskBuf.ensure(n);
        if (n > 0) mPtr.asTypedList(n).setRange(0, n, masked.codeUnits);
        final tLen = lineTops.length;
        final dLen = lineDeltas.length;
        final tPtr = _llTopsBuf.ensure(tLen);
        if (tLen > 0) tPtr.asTypedList(tLen).setAll(0, lineTops);
        final dPtr = _llDeltasBuf.ensure(dLen);
        if (dLen > 0) dPtr.asTypedList(dLen).setAll(0, lineDeltas);
        final outPtr = _llOutBuf.ensure(outCap);
        final cntPtr = _llCntBuf.ensure(1);
        final r = _ppLineLintScan(
            sPtr, n, mPtr, n, tPtr, tLen, dPtr, dLen, flags, outPtr, outCap, cntPtr);
        if (r == 0) return outPtr.asTypedList(cntPtr.asTypedList(1)[0]);
        if (r != -2) return null; // -1 入参非法 / -3 含非 ASCII 空白 → 回退 Dart
        final need = cntPtr.asTypedList(1)[0];
        if (need <= outCap) return null;
        outCap = need;
      }
      return null;
    } catch (_) {
      _failed = true;
      return null;
    }
  }

  /// `pp_control_paren_scan`：`_checkControlParens`（`if` / `while` / … 后面没有
  /// 跟 `(`）。返回 `[start, len, ...]` 的**复用缓冲区视图**（下一次调用
  /// `lineScan` / `controlParenScan` 之前消费完；关键字本身由调用方从 [masked]
  /// 的 `start..start+len` 取）。null = 回退 Dart 实现。
  static Int32List? controlParenScan(String masked) {
    if (!available) return null;
    final n = masked.length;
    if (n < lineScanMinUnits) return null;
    try {
      var outCap = 64;
      for (var attempt = 0; attempt < 6; attempt++) {
        final mPtr = _cpInBuf.ensure(n);
        if (n > 0) mPtr.asTypedList(n).setRange(0, n, masked.codeUnits);
        final outPtr = _cpOutBuf.ensure(outCap);
        final cntPtr = _cpCntBuf.ensure(1);
        final r = _ppControlParenScan(mPtr, n, outPtr, outCap, cntPtr);
        if (r == 0) return outPtr.asTypedList(cntPtr.asTypedList(1)[0]);
        if (r != -2) return null;
        final need = cntPtr.asTypedList(1)[0];
        if (need <= outCap) return null;
        outCap = need;
      }
      return null;
    } catch (_) {
      _failed = true;
      return null;
    }
  }

  /// 少于这么多格（行对数 × 列数）时不走 `pp_table_compare`：内核要把单元格拷进
  /// 扁平缓冲，小表上这笔固定开销比 Dart 循环还贵。测试可以把它设成 0。
  static int tableCompareMinCells = 2048;

  /// `pp_table_compare`：表格「逐行对 × 逐格」比较（`table_diff.dart` 的
  /// `_alignRowsByPosition` / `_alignRowsByKey`）。向量见
  /// `rust/src/tablecmp_vectors.txt`。
  ///
  /// 单元格块由调用方按「对齐后的列顺序」铺平：每格 `[u32 长度][utf16]`
  /// （u32 小端、拆成两个 u16）。[flags] 位：1 = 忽略空白（`\s+` → 单空格 +
  /// 两端 trim）、2 = 忽略大小写（内核只折叠 ASCII；文本里出现可能有大小写映射
  /// 的非 ASCII 字符时内核回 `-3`，这里返回 null 让调用方回退）。
  ///
  /// [pairs] 是 `[leftRow, rightRow]` 一串，任一侧 -1 = 该行只在另一侧存在。
  /// [colMask] 每列 1 字节：1 = 参与比较。
  ///
  /// 返回与行对等长的「变化列下标」列表；null = 没走内核 / 入参不合适 /
  /// 调用失败，**调用方必须回退 Dart 实现**。
  static List<List<int>>? tableCompareCells({
    required Uint16List leftCells,
    required int leftRows,
    required Uint16List rightCells,
    required int rightRows,
    required Int32List pairs,
    required int ncols,
    required Uint8List colMask,
    required int flags,
  }) {
    if (!available) return null;
    final nPairs = pairs.length ~/ 2;
    if (nPairs == 0 || ncols <= 0) return const <List<int>>[];
    if (colMask.length < ncols) return null;
    if (nPairs * ncols < tableCompareMinCells) return null;
    try {
      final lPtr = _tcLeftBuf.ensure(leftCells.length);
      if (leftCells.isNotEmpty) lPtr.asTypedList(leftCells.length).setAll(0, leftCells);
      final rPtr = _tcRightBuf.ensure(rightCells.length);
      if (rightCells.isNotEmpty) rPtr.asTypedList(rightCells.length).setAll(0, rightCells);
      final pPtr = _tcPairsBuf.ensure(pairs.length);
      pPtr.asTypedList(pairs.length).setAll(0, pairs);
      final maskPtr = _tcMaskBuf.ensure(ncols);
      maskPtr.asTypedList(ncols).setAll(0, colMask);
      final cntPtr = _tcCountsBuf.ensure(nPairs);
      var outCap = nPairs * 2;
      for (var attempt = 0; attempt < 6; attempt++) {
        final outPtr = _tcOutBuf.ensure(outCap);
        final r = _ppTableCompare(
            lPtr,
            leftCells.length,
            rPtr,
            rightCells.length,
            leftRows,
            rightRows,
            ncols,
            pPtr,
            nPairs,
            maskPtr,
            flags,
            outPtr,
            outCap,
            cntPtr);
        if (r == 0) {
          final counts = cntPtr.asTypedList(nPairs);
          var total = 0;
          for (var i = 0; i < nPairs; i++) {
            total += counts[i];
          }
          final out = outPtr.asTypedList(total);
          final res = <List<int>>[];
          var p = 0;
          for (var i = 0; i < nPairs; i++) {
            final k = counts[i];
            if (k <= 0) {
              res.add(const <int>[]);
              continue;
            }
            res.add(<int>[for (var t = 0; t < k; t++) out[p + t]]);
            p += k;
          }
          return res;
        }
        if (r != -2) return null; // -1 入参非法 / -3 含特殊字符 → 回退 Dart
        final counts = cntPtr.asTypedList(nPairs);
        var need = 0;
        for (var i = 0; i < nPairs; i++) {
          need += counts[i];
        }
        if (need <= outCap) return null;
        outCap = need;
      }
      return null;
    } catch (_) {
      _failed = true;
      return null;
    }
  }

}

/// 复用原生缓冲：只增不减（上限随最大输入走），避免每次调用都 malloc/free。
class _ReusableByteBuf {
  ffi.Pointer<ffi.Uint8>? _ptr;
  int _cap = 0;

  ffi.Pointer<ffi.Uint8> ensure(int n) {
    final need = n < 16 ? 16 : n;
    if (_ptr == null || _cap < need) {
      if (_ptr != null) malloc.free(_ptr!);
      _ptr = malloc.allocate<ffi.Uint8>(need);
      _cap = need;
    }
    return _ptr!;
  }
}

class _ReusableInt32Buf {
  ffi.Pointer<ffi.Int32>? _ptr;
  int _cap = 0;

  ffi.Pointer<ffi.Int32> ensure(int count) {
    final need = count < 16 ? 16 : count;
    if (_ptr == null || _cap < need) {
      if (_ptr != null) malloc.free(_ptr!);
      _ptr = malloc.allocate<ffi.Int32>(need * ffi.sizeOf<ffi.Int32>());
      _cap = need;
    }
    return _ptr!;
  }
}

class _ReusableUint16Buf {
  ffi.Pointer<ffi.Uint16>? _ptr;
  int _cap = 0;

  ffi.Pointer<ffi.Uint16> ensure(int count) {
    final need = count < 16 ? 16 : count;
    if (_ptr == null || _cap < need) {
      if (_ptr != null) malloc.free(_ptr!);
      _ptr = malloc.allocate<ffi.Uint16>(need * ffi.sizeOf<ffi.Uint16>());
      _cap = need;
    }
    return _ptr!;
  }
}

class _ReusableUint32Buf {
  ffi.Pointer<ffi.Uint32>? _ptr;
  int _cap = 0;

  ffi.Pointer<ffi.Uint32> ensure(int count) {
    final need = count < 16 ? 16 : count;
    if (_ptr == null || _cap < need) {
      if (_ptr != null) malloc.free(_ptr!);
      _ptr = malloc.allocate<ffi.Uint32>(need * ffi.sizeOf<ffi.Uint32>());
      _cap = need;
    }
    return _ptr!;
  }
}

class _ReusableInt64Buf {
  ffi.Pointer<ffi.Int64>? _ptr;
  int _cap = 0;

  ffi.Pointer<ffi.Int64> ensure(int count) {
    final need = count < 16 ? 16 : count;
    if (_ptr == null || _cap < need) {
      if (_ptr != null) malloc.free(_ptr!);
      _ptr = malloc.allocate<ffi.Int64>(need * ffi.sizeOf<ffi.Int64>());
      _cap = need;
    }
    return _ptr!;
  }
}
