/*
 * Copyright 2026 Hongen Wang All rights reserved.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      https://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:proxypin/native/rust_diff.dart';

// 行级文本对比：Patience Diff（错位时用 lookahead 兜底）。
//
// LCS 会跨远距离匹配（左第 1 行的 `abc` 跟右第 80 行的 `abc` 算公共行），
// 让用户看到"行号错开几十行"的错位结果，对人工对比反直觉。
// 改用 Bram Cohen 的 Patience Diff：
//
//   1. 切公共前缀 / 后缀，直接 emit equal；
//   2. 在剩下的中间段里，找"在两边各自唯一、且都出现"的行作锚点；
//   3. 锚点按 a-index 排序后对 b-index 求 LIS——LIS 上的锚点保证两边顺序一致；
//   4. 用这些锚点把段切短，递归对比每个子段；
//   5. 找不到锚点的小段退化成"双指针 + 短窗前瞻"。
//
// 行配对（块内的删除行 ↔ 新增行）不再"按位置硬配"，而是按**内容相似度**做
// 加权 LCS 配对：只有足够像的两行才算「修改」，否则拆成「删除 + 新增」。
// 这样 `1111` 不会配到 `222`（相似度 0）上，而是配到更像的 `11` 上。
//
// 比较时可选忽略大小写 / 忽略空白（用归一化的 key 比较，显示仍是原文）。

/// 前瞻窗口：基线段（无锚点）里发现错位时往前找几行。
/// Patience 切完之后段通常不长，4 已经够用；调大对工程不敏感。
const int _lookahead = 4;

/// 行配对的相似度阈值（千分比）：两行字符 LCS 占比达到 50% 才认为「同一行的改写」。
const int _pairSimilarity = 500;

/// 配对 DP 的规模上限：块太大时退化为按位置配对，避免 O(m²n²) 卡顿。
const int _pairMaxCells = 20000;

final RegExp _whiteSpace = RegExp(r'\s+');

enum LineDiffType { equal, insert, delete }

class LineDiff {
  final LineDiffType type;
  final String text;

  /// 该行在左侧文本里的 1-based 行号；insert 类型为 null
  final int? leftLine;

  /// 该行在右侧文本里的 1-based 行号；delete 类型为 null
  final int? rightLine;

  const LineDiff(this.type, this.text, {this.leftLine, this.rightLine});
}

/// 归一化 key：仅用于「是否相同」的比较，不改变显示文本。
/// 算出一段文本里「落在忽略区域内」的行号（0-based，含起止行）。
///
/// 单行正则忽略（[diffLines] 的 `ignoreLinePattern`）只能按行模式匹配，
/// 遇到「从 GENERATED 标记到 END GENERATED」这种整段模板代码就没办法。
/// 这里的语义是开关式：命中 [begin] 的那一行起、到命中 [end] 的那一行止都忽略；
/// 同一行同时命中 begin/end 时按单行区间处理；end 一直没出现则忽略到文件尾。
Set<int> ignoredRegionLines(String text, RegExp begin, RegExp end) {
  if (text.isEmpty) return const <int>{};
  final lines = text.split('\n');
  final out = <int>{};
  var inside = false;
  for (var i = 0; i < lines.length; i++) {
    // 去掉行尾 \r：CRLF 文件里每行都以 \r 结尾，`^// region$` 这类锚点正则会匹配不上
    var line = lines[i];
    if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
    if (!inside) {
      if (!begin.hasMatch(line)) continue;
      out.add(i);
      if (!end.hasMatch(line)) inside = true; // 单行区间（begin 与 end 同一行）
    } else {
      out.add(i);
      if (end.hasMatch(line)) inside = false;
    }
  }
  return out;
}

/// 连续数字（时间戳、请求 id、行号…）在「忽略数字」模式下归一成同一个占位符。
final RegExp _digits = RegExp(r'\d+');

String _normKey(String s, bool ignoreCase, bool ignoreWhitespace,
    [bool ignoreTrailingWhitespace = false,
    bool ignoreBlankLines = false,
    bool ignoreComments = false,
    RegExp? ignoreLinePattern,
    bool ignoreNumbers = false]) {
  var k = s;
  // 全部忽略开关都关着时的快速路径：只去尾 \r 和行首 BOM。
  //
  // 这条路径覆盖大多数情况（默认设置），而它省掉的是每个行 3~4 次开关判断 +
  // 一次全行扫 BOM 的 contains。三万行 × 每行 1KB 的文本，光这一项就能省几十毫秒。
  // 注意 BOM 这里只看行首：全文本扫描留到慢路径里，那里的语义本来就是「去掉所有
  // U+FEFF」（真正要排查零宽字符的场景有「特殊字符检测」专门做）。
  if (!ignoreCase &&
      !ignoreWhitespace &&
      !ignoreTrailingWhitespace &&
      !ignoreBlankLines &&
      !ignoreComments &&
      !ignoreNumbers &&
      ignoreLinePattern == null) {
    if (k.endsWith('\r')) k = k.substring(0, k.length - 1);
    if (k.isNotEmpty && k.codeUnitAt(0) == 0xFEFF) k = k.substring(1);
    return k;
  }
  // 行尾 \r / 行首 BOM 先归一：CRLF 文件里每行都以 \r 结尾，若不先剥掉，
  // 带 `$` 锚点的 ignoreLinePattern 永远匹配不上，行尾空白判断也会被 \r 干扰。
  if (k.endsWith('\r')) k = k.substring(0, k.length - 1);
  if (k.contains('\uFEFF')) k = k.replaceAll('\uFEFF', '');
  // 忽略匹配某模式的行（Beyond Compare 的「忽略不重要的差异」）：
  // 典型用法是日志/抓包对比时忽略带时间戳、请求 id 的那些行。
  if (ignoreLinePattern != null && ignoreLinePattern.hasMatch(k)) return '';
  // 忽略注释：整行注释当作空行，行尾 ` //` 之后丢掉。
  // 只做这两种最常见的形式，不做跨行块注释（对纯文本对比来说误伤比收益大）。
  if (ignoreComments) {
    k = _stripCommentForCompare(k);
    if (k.trim().isEmpty) return '';
  }
  // 忽略空白行：整篇的空行都归一成空串，于是「一边多几个空行」不再算差异。
  // 只影响比较用的 key，显示仍是原文（Beyond Compare 的「忽略空白行」）。
  if (ignoreBlankLines && k.trim().isEmpty) return '';
  // 忽略数字（Beyond Compare 的同名规则）：日志里的时间戳、自增 id、耗时数字
  // 全归成 `#`，于是「同一行只差一个数字」不再算差异。
  if (ignoreNumbers) k = k.replaceAll(_digits, '#');
  if (ignoreWhitespace) {
    k = k.replaceAll(_whiteSpace, '');
  } else if (ignoreTrailingWhitespace) {
    k = k.trimRight();
  }
  if (ignoreCase) k = k.toLowerCase();
  return k;
}

/// 忽略行掩码：每行 1 字节，非 0 表示「这一行的比较键当空串」。
///
/// 语义与 [_normKey] 里 `ignoreLinePattern` / 忽略区域两条分支逐行一致：先剥行尾 `\r`
/// 与行内所有 BOM（`_normKey` 的慢路径就是这么做的），再用正则匹配；落在
/// [regionLines]（0-based 行号，见 [ignoredRegionLines]）里的行无条件忽略。
/// 长度恒等于 [lines] 的行数 —— 内核侧要求一一对应，否则按无掩码处理。
Uint8List _ignoreMask(List<String> lines, RegExp? pattern, Set<int> regionLines) {
  final mask = Uint8List(lines.length);
  if (pattern == null) {
    for (final i in regionLines) {
      if (i >= 0 && i < mask.length) mask[i] = 1;
    }
    return mask;
  }
  for (var i = 0; i < lines.length; i++) {
    if (regionLines.contains(i)) {
      mask[i] = 1;
      continue;
    }
    var k = lines[i];
    if (k.endsWith('\r')) k = k.substring(0, k.length - 1);
    if (k.contains('\uFEFF')) k = k.replaceAll('\uFEFF', '');
    if (pattern.hasMatch(k)) mask[i] = 1;
  }
  return mask;
}

/// 去掉每行末尾的 `\r`（CRLF 文件的残留）。
///
/// 行数不变，只让「显示文本」与「字符级高亮」干净：不剥的话，同内容的 CRLF 行与
/// LF 行虽然比较键相同（[_normKey] 已处理），但对齐视图行尾会多出一个不可见字符，
/// 字符级 diff 还会把它标成「改动了最后一个字符」。
List<String> _stripTrailingCr(List<String> raw) {
  var any = false;
  for (final l in raw) {
    if (l.endsWith('\r')) {
      any = true;
      break;
    }
  }
  if (!any) return raw;
  final out = <String>[];
  for (final l in raw) {
    out.add(l.endsWith('\r') ? l.substring(0, l.length - 1) : l);
  }
  return out;
}

/// 对比用的注释剥离（粗略）：整行注释清空，行尾 ` //` 之后丢掉。
String _stripCommentForCompare(String s) {
  final t = s.trimLeft();
  if (t.startsWith('//') || t.startsWith('*') || t.startsWith('#')) return '';
  final i = s.indexOf(' //');
  return i < 0 ? s : s.substring(0, i);
}

/// 计算两段文本的行级差异，按出现顺序返回。
List<LineDiff> diffLines(String left, String right,
    {bool ignoreCase = false,
    bool ignoreWhitespace = false,
    bool ignoreTrailingWhitespace = false,
    bool ignoreBlankLines = false,
    bool ignoreComments = false,
    RegExp? ignoreLinePattern,
    RegExp? ignoreRegionBegin,
    RegExp? ignoreRegionEnd,
    bool ignoreNumbers = false}) {
  // 用 split('\n') 而不是 LineSplitter：保留尾部空行的差异（"a\n" vs "a"）
  final a = _stripTrailingCr(left.split('\n'));
  final b = _stripTrailingCr(right.split('\n'));
  // 忽略区域按行号处理：命中的行 key 归一成空串，于是「两侧同一段模板」
  // 天然配对成 equal；只有一侧有这段时才算增/删。
  final hasRegion = ignoreRegionBegin != null && ignoreRegionEnd != null;
  final aIgn = hasRegion ? ignoredRegionLines(left, ignoreRegionBegin, ignoreRegionEnd) : const <int>{};
  final bIgn = hasRegion ? ignoredRegionLines(right, ignoreRegionBegin, ignoreRegionEnd) : const <int>{};
  final out = <LineDiff>[];
  // Rust 内核快路径（lib/native/rust_diff.dart）：行级 Patience Diff 主体（含归一化），
  // 语义与下面的 Dart 实现逐条等价。
  //
  // 「忽略行正则 / 忽略区域」现在也走内核：正则匹配只能在 Dart 侧做（Rust 零依赖，
  // 没有正则），所以这里把它算成「每行 1 字节」的掩码传进去，命中行的比较键由内核
  // 当空串处理 —— 与 [_normKey] 返回 `''` 完全等价，而 Patience Diff 的锚点切分、
  // LIS、lookahead 与随后 `buildDiffBlocks` 的相似度配对全留在内核里。
  final maskA = (hasRegion || ignoreLinePattern != null)
      ? _ignoreMask(a, ignoreLinePattern, aIgn)
      : null;
  final maskB = (hasRegion || ignoreLinePattern != null)
      ? _ignoreMask(b, ignoreLinePattern, bIgn)
      : null;
  final rust = RustDiff.diffLines(
      a,
      b,
      (ignoreCase ? 1 : 0) |
          (ignoreWhitespace ? 2 : 0) |
          (ignoreTrailingWhitespace ? 4 : 0) |
          (ignoreBlankLines ? 8 : 0) |
          (ignoreComments ? 16 : 0) |
          (ignoreNumbers ? 32 : 0),
      maskLeft: maskA,
      maskRight: maskB);
  if (rust != null) {
    final t = rust.triples;
    for (var i = 0; i + 2 < t.length; i += 3) {
      final type = t[i];
      if (type == 0) {
        final ai = t[i + 1];
        final bi = t[i + 2];
        out.add(LineDiff(LineDiffType.equal, a[ai], leftLine: ai + 1, rightLine: bi + 1));
      } else if (type == 1) {
        final bi = t[i + 2];
        out.add(LineDiff(LineDiffType.insert, b[bi], rightLine: bi + 1));
      } else {
        final ai = t[i + 1];
        out.add(LineDiff(LineDiffType.delete, a[ai], leftLine: ai + 1));
      }
    }
    if (!ignoreBlankLines) return out;
    return _dropBlankOnlyDiffs(out, a, b, ignoreCase, ignoreWhitespace, ignoreTrailingWhitespace,
        ignoreComments, ignoreLinePattern, ignoreNumbers);
  }
  // 仅在 Rust 快路径不可用时才在 Dart 侧归一化；
  // 快路径内部由 Rust 的 Keys::build_masked 一次完成，避免每次 diff 白算两份全量行键。
  final aK = <String>[];
  for (var i = 0; i < a.length; i++) {
    aK.add(aIgn.contains(i)
        ? ''
        : _normKey(a[i], ignoreCase, ignoreWhitespace, ignoreTrailingWhitespace, ignoreBlankLines,
            ignoreComments, ignoreLinePattern, ignoreNumbers));
  }
  final bK = <String>[];
  for (var i = 0; i < b.length; i++) {
    bK.add(bIgn.contains(i)
        ? ''
        : _normKey(b[i], ignoreCase, ignoreWhitespace, ignoreTrailingWhitespace, ignoreBlankLines,
            ignoreComments, ignoreLinePattern, ignoreNumbers));
  }
  // 归一化后逐行相同 → 全 equal，不必进算法。
  //
  // 这一条不只是省时间：它让「只差大小写 / 空白 / 数字 / 注释」的两份文件**瞬间**
  // 出结果（正是那些忽略开关的典型用法）。走完整流程要先建锚点表、跑 LIS，
  // 几万行时是几百毫秒的白工，最后结果还是「全部相同」。
  if (aK.length == bK.length) {
    var allSame = true;
    for (var i = 0; i < aK.length; i++) {
      if (aK[i] != bK[i]) {
        allSame = false;
        break;
      }
    }
    if (allSame) {
      for (var i = 0; i < a.length; i++) {
        out.add(LineDiff(LineDiffType.equal, a[i], leftLine: i + 1, rightLine: i + 1));
      }
      return out;
    }
  }
  // 行键的哈希只算一遍：锚点查找每层递归都要给这段文本建索引，
  // 现算的话同一行会被反复哈希（大文件上是几十毫秒级别）。
  final aH = List<int>.generate(aK.length, (i) => aK[i].hashCode, growable: false);
  final bH = List<int>.generate(bK.length, (i) => bK[i].hashCode, growable: false);
  _diffRange(a, aK, aH, b, bK, bH, 0, a.length, 0, b.length, out);
  if (!ignoreBlankLines && ignoreLinePattern == null) return out;
  // 「忽略空白行」必须在 diff 之后再做一遍：把整段「只涉及空行」的增删丢掉。
  // 只在 _normKey 里归一成空串是不够的——那样「右边多两行空行」仍然会算出两处增行，
  // 只是两行内容都成了空串（第一版就栽在这，用例才把它抓出来）。
  return _dropBlankOnlyDiffs(out, a, b, ignoreCase, ignoreWhitespace,
      ignoreTrailingWhitespace, ignoreComments, ignoreLinePattern, ignoreNumbers);
}

/// 丢掉「一整段差异里全是空行」的那些段。
List<LineDiff> _dropBlankOnlyDiffs(List<LineDiff> diffs, List<String> a, List<String> b,
    bool ignoreCase, bool ignoreWhitespace, bool ignoreTrailingWhitespace, bool ignoreComments,
    RegExp? ignoreLinePattern, bool ignoreNumbers) {
  bool isBlank(LineDiff d) =>
      _normKey(d.text, ignoreCase, ignoreWhitespace, ignoreTrailingWhitespace,
          true, ignoreComments, ignoreLinePattern, ignoreNumbers)
          .isEmpty;
  final out = <LineDiff>[];
  var i = 0;
  while (i < diffs.length) {
    if (diffs[i].type == LineDiffType.equal) {
      out.add(diffs[i]);
      i++;
      continue;
    }
    final start = i;
    while (i < diffs.length && diffs[i].type != LineDiffType.equal) {
      i++;
    }
    // 段内保留非空行；整段都是空行时整段丢弃（= 这段本来就没差异）。
    for (var k = start; k < i; k++) {
      if (!isBlank(diffs[k])) out.add(diffs[k]);
    }
  }
  return out;
}

void _diffRange(List<String> a, List<String> aK, List<int> aH, List<String> b, List<String> bK,
    List<int> bH, int aLo, int aHi, int bLo, int bHi, List<LineDiff> out) {
  // 1. 公共前缀
  while (aLo < aHi && bLo < bHi && aK[aLo] == bK[bLo]) {
    out.add(LineDiff(LineDiffType.equal, a[aLo], leftLine: aLo + 1, rightLine: bLo + 1));
    aLo++;
    bLo++;
  }
  // 2. 公共后缀（先记长度，最后 emit）
  var suffix = 0;
  while (aLo < aHi - suffix && bLo < bHi - suffix && aK[aHi - 1 - suffix] == bK[bHi - 1 - suffix]) {
    suffix++;
  }
  final aEnd = aHi - suffix;
  final bEnd = bHi - suffix;

  // 3. 中间段：找锚点切分
  if (aLo < aEnd || bLo < bEnd) {
    final anchors = _findAnchors(aK, aH, aLo, aEnd, bK, bH, bLo, bEnd);
    if (anchors.isEmpty) {
      _lookaheadDiff(a, aK, b, bK, aLo, aEnd, bLo, bEnd, out);
    } else {
      var prevA = aLo, prevB = bLo;
      for (final anchor in anchors) {
        _diffRange(a, aK, aH, b, bK, bH, prevA, anchor.aIdx, prevB, anchor.bIdx, out);
        out.add(LineDiff(
          LineDiffType.equal,
          a[anchor.aIdx],
          leftLine: anchor.aIdx + 1,
          rightLine: anchor.bIdx + 1,
        ));
        prevA = anchor.aIdx + 1;
        prevB = anchor.bIdx + 1;
      }
      _diffRange(a, aK, aH, b, bK, bH, prevA, aEnd, prevB, bEnd, out);
    }
  }

  // 4. 公共后缀
  for (var k = 0; k < suffix; k++) {
    out.add(LineDiff(
      LineDiffType.equal,
      a[aEnd + k],
      leftLine: aEnd + k + 1,
      rightLine: bEnd + k + 1,
    ));
  }
}

class _Anchor {
  final int aIdx;
  final int bIdx;
  const _Anchor(this.aIdx, this.bIdx);
}

/// 在 [aLo,aHi) × [bLo,bHi) 内找"两边各自唯一且都出现"的行，作为对齐锚点。
/// 返回的锚点已按 a-index 升序排列，且对应的 b-index 也单调递增（LIS 保证）。
List<_Anchor> _findAnchors(List<String> aK, List<int> aH, int aLo, int aHi, List<String> bK,
    List<int> bH, int bLo, int bHi) {
  // 一侧已经没有行就不可能有「两边都出现」的锚点，别白建两张表。
  if (aLo >= aHi || bLo >= bHi) return const [];

  // 只记「恰好出现一次」的行：值直接是下标，出现第二次就挪进 multi 集合。
  //
  // 原来是 Map<hash, List<int>>，每个不同行都要分配一个 List —— 几万行的文件
  // 就是几万个小对象，而锚点查找在每层递归都要重建一遍。现在每个不同行只占
  // 一个 int 条目，且哈希撞车时两种写法都会把它判成「不唯一」，语义完全一致。
  final aSingle = <int, int>{};
  final aMulti = <int>{};
  for (var i = aLo; i < aHi; i++) {
    final h = aH[i];
    if (aMulti.contains(h)) continue;
    final cur = aSingle[h];
    if (cur == null) {
      aSingle[h] = i;
    } else {
      aSingle.remove(h);
      aMulti.add(h);
    }
  }
  final bSingle = <int, int>{};
  final bMulti = <int>{};
  for (var i = bLo; i < bHi; i++) {
    final h = bH[i];
    if (bMulti.contains(h)) continue;
    final cur = bSingle[h];
    if (cur == null) {
      bSingle[h] = i;
    } else {
      bSingle.remove(h);
      bMulti.add(h);
    }
  }

  // 遍历较小的那张表：两侧行数差一个量级时（左边 3 行 / 右边 3 万行），
  // 这一步能省掉绝大部分查找。
  final fromA = aSingle.length <= bSingle.length;
  final small = fromA ? aSingle : bSingle;
  final large = fromA ? bSingle : aSingle;
  final candidates = <_Anchor>[];
  small.forEach((h, smallIdx) {
    final largeIdx = large[h];
    if (largeIdx == null) return;
    final ai = fromA ? smallIdx : largeIdx;
    final bi = fromA ? largeIdx : smallIdx;
    // 哈希撞车时内容可能不同：确认一次（这才是「同一行」的最终判据）。
    if (aK[ai] != bK[bi]) return;
    candidates.add(_Anchor(ai, bi));
  });
  if (candidates.isEmpty) return const [];

  candidates.sort((x, y) => x.aIdx.compareTo(y.aIdx));
  return _longestIncreasingSubsequence(candidates);
}

/// 在按 a-index 排序的候选里，找 b-index 严格递增的最长子序列。
/// 这是 Patience Sort 的标准用法：O(n log n)，并通过 prev 指针重建子序列。
List<_Anchor> _longestIncreasingSubsequence(List<_Anchor> sortedByA) {
  final n = sortedByA.length;
  if (n == 0) return const [];

  // tailIdx[k] = 长度 (k+1) 的递增子序列里 b-index 最小的那条所在的 sortedByA 下标
  final tailIdx = <int>[];
  final prev = List<int>.filled(n, -1);

  for (var i = 0; i < n; i++) {
    final bv = sortedByA[i].bIdx;
    var lo = 0, hi = tailIdx.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (sortedByA[tailIdx[mid]].bIdx < bv) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    if (lo > 0) prev[i] = tailIdx[lo - 1];
    if (lo == tailIdx.length) {
      tailIdx.add(i);
    } else {
      tailIdx[lo] = i;
    }
  }

  // 从最后一条 tail 顺着 prev 重建
  final result = <_Anchor>[];
  var k = tailIdx.last;
  while (k >= 0) {
    result.add(sortedByA[k]);
    k = prev[k];
  }
  return result.reversed.toList();
}

/// 段内没有锚点时的兜底：双指针 + 短窗前瞻。
/// 不等时在 [_lookahead]² 个候选 (di, dj) 里找最近匹配点；找不到就当作"同行修改"。
void _lookaheadDiff(List<String> a, List<String> aK, List<String> b, List<String> bK, int aLo, int aHi, int bLo,
    int bHi, List<LineDiff> out) {
  var i = aLo, j = bLo;
  while (i < aHi && j < bHi) {
    if (aK[i] == bK[j]) {
      out.add(LineDiff(LineDiffType.equal, a[i], leftLine: i + 1, rightLine: j + 1));
      i++;
      j++;
      continue;
    }
    int bestDi = -1, bestDj = -1, bestSum = 1 << 30;
    for (var sum = 1; sum <= _lookahead * 2 && sum < bestSum; sum++) {
      for (var di = 0; di <= sum; di++) {
        final dj = sum - di;
        if (di > _lookahead || dj > _lookahead) continue;
        final ii = i + di;
        final jj = j + dj;
        if (ii >= aHi || jj >= bHi) continue;
        if (aK[ii] == bK[jj]) {
          bestDi = di;
          bestDj = dj;
          bestSum = sum;
          break;
        }
      }
    }
    if (bestDi >= 0) {
      for (var x = 0; x < bestDi; x++) {
        out.add(LineDiff(LineDiffType.delete, a[i], leftLine: i + 1));
        i++;
      }
      for (var x = 0; x < bestDj; x++) {
        out.add(LineDiff(LineDiffType.insert, b[j], rightLine: j + 1));
        j++;
      }
    } else {
      out.add(LineDiff(LineDiffType.delete, a[i], leftLine: i + 1));
      out.add(LineDiff(LineDiffType.insert, b[j], rightLine: j + 1));
      i++;
      j++;
    }
  }
  while (i < aHi) {
    out.add(LineDiff(LineDiffType.delete, a[i], leftLine: i + 1));
    i++;
  }
  while (j < bHi) {
    out.add(LineDiff(LineDiffType.insert, b[j], rightLine: j + 1));
    j++;
  }
}

// ---------- 行配对（按相似度） ----------

/// 字符级 LCS 的暂存 buffer。
///
/// [_pairLines] 最多会算两万次相似度；原来每次都 new 两个 `List.filled(bn+1, 0)`
/// —— 四万次分配。DP 的每一行都会把 1..bn 全部覆盖、且 cur[0] 每轮置 0，
/// 所以 buffer 只要「够长」就能一直复用，残留值永远不会被读到。
class _SimilarityScratch {
  List<int> _prev = Int32List(0);
  List<int> _cur = Int32List(0);

  void ensure(int need) {
    if (_prev.length >= need) return;
    // Int32List 新建即全 0；扩容时才分配，整个 _pairLines 最多几次。
    _prev = Int32List(need);
    _cur = Int32List(need);
  }

  List<int> get prev => _prev;
  List<int> get cur => _cur;
}

/// 两行的相似度（千分比，0..1000）：字符级 LCS 长度占较长行长度的比例。
int _similarityScore(String l, String r, [_SimilarityScratch? scratch]) {
  if (l == r) return 1000;
  final a = l.codeUnits;
  final b = r.codeUnits;
  final m = a.length;
  final n = b.length;
  if (m == 0 || n == 0) return 0;
  // 超长行（压缩后的 JS/CSS 一行十几万字符）做字符级 LCS 是 O(m·n)：10⁵×10⁵
  // 直接把 isolate 卡死。这类行反正整行都算「修改」，配不配对结果一样，
  // 用「共同前缀比例」给个粗分即可。
  if (m > 2000 || n > 2000) {
    final lim = m < n ? m : n;
    var same = 0;
    while (same < lim && a[same] == b[same]) {
      same++;
    }
    return (same * 1000) ~/ lim;
  }
  // 先剥公共前缀 / 公共后缀。
  //
  // LCS 的标准性质：a[0] == b[0] 时一定存在某个最长公共子序列把它包含在内，
  // 所以剥掉前后缀不改变 LCS 长度，只是把 DP 的规模缩小。代码行往往共享一大截
  // 缩进和标识符，剥完经常只剩几个字符 —— 而 _pairLines 要对每一对删除行 × 新增行
  // 调这个函数（最多 2 万次），单这一处就能把配对阶段从秒级压到几十毫秒。
  var prefix = 0;
  final lim = m < n ? m : n;
  while (prefix < lim && a[prefix] == b[prefix]) {
    prefix++;
  }
  var suffix = 0;
  while (suffix < lim - prefix && a[m - 1 - suffix] == b[n - 1 - suffix]) {
    suffix++;
  }
  final am = m - prefix - suffix;
  final bn = n - prefix - suffix;
  var lcs = prefix + suffix;
  if (am > 0 && bn > 0) {
    // 两个 buffer 交替用；同一轮 _pairLines 里复用，避免每对行都分配。
    // 超长行（>2000）走上面的粗分路径，bn+1 不会超过 2001。
    scratch?.ensure(bn + 1);
    var prev = scratch?.prev ?? List<int>.filled(bn + 1, 0);
    var cur = scratch?.cur ?? List<int>.filled(bn + 1, 0);
    // 复用的 buffer 里留着上一次调用最后一轮的值：DP 第一行必须全 0，
    // 不清零会算出「串味」的相似度（不同长度的右行交替时必现）。
    // 只清 prev：cur 的 1..bn 每轮都会被覆盖，且 cur[0] 每轮显式置 0。
    if (scratch != null) prev.fillRange(0, bn + 1, 0);
    for (var i = 1; i <= am; i++) {
      final ai = a[prefix + i - 1];
      cur[0] = 0;
      for (var j = 1; j <= bn; j++) {
        if (ai == b[prefix + j - 1]) {
          cur[j] = prev[j - 1] + 1;
        } else {
          cur[j] = cur[j - 1] > prev[j] ? cur[j - 1] : prev[j];
        }
      }
      final t = prev;
      prev = cur;
      cur = t;
    }
    lcs += prev[bn];
  }
  final denom = m > n ? m : n;
  return (lcs * 1000) ~/ denom;
}

/// 在一段「删除行 × 新增行」之间做**相似度加权 LCS 配对**：
/// 保序（不交叉），只把相似度 ≥ [_pairSimilarity] 的行配成「修改」。
List<({int left, int right})> _pairLines(List<String> leftTexts,
    List<String> rightTexts, bool ignoreCase, bool ignoreWhitespace,
    [bool ignoreTrailingWhitespace = false,
    bool ignoreBlankLines = false,
    bool ignoreComments = false,
    int similarity = _pairSimilarity,
    bool ignoreNumbers = false]) {
  final m = leftTexts.length;
  final n = rightTexts.length;
  if (m == 0 || n == 0) return const <({int left, int right})>[];

  final flags = (ignoreCase ? 1 : 0) |
      (ignoreWhitespace ? 2 : 0) |
      (ignoreTrailingWhitespace ? 4 : 0) |
      (ignoreBlankLines ? 8 : 0) |
      (ignoreComments ? 16 : 0) |
      (ignoreNumbers ? 32 : 0);
  // Rust 内核一次完成归一化 + 锚点切分 + 对角带 DP，彻底取代旧版「大块按位置硬配」。
  final rustPairs = RustDiff.pairLinesV2(leftTexts, rightTexts, flags, similarity);
  if (rustPairs != null) return rustPairs;

  // 纯 Dart 回退：语义与 pp_pair_lines_v2 一致（公共前后缀 + 对角带分块阈值 DP）。
  final lk = leftTexts
      .map((s) => _normKey(s, ignoreCase, ignoreWhitespace, ignoreTrailingWhitespace,
          ignoreBlankLines, ignoreComments, null, ignoreNumbers))
      .toList();
  final rk = rightTexts
      .map((s) => _normKey(s, ignoreCase, ignoreWhitespace, ignoreTrailingWhitespace,
          ignoreBlankLines, ignoreComments, null, ignoreNumbers))
      .toList();
  return _pairLinesFallback(lk, rk, similarity);
}

/// 纯 Dart 回退配对：公共前后缀 + 沿对角线的分块相似度 DP。
/// 每块严格控制规模，绝不按位置无条件硬配。
List<({int left, int right})> _pairLinesFallback(
    List<String> lk, List<String> rk, int similarity) {
  final m = lk.length;
  final n = rk.length;
  final pairs = <({int left, int right})>[];
  var alo = 0, blo = 0;
  while (alo < m && blo < n && lk[alo] == rk[blo]) {
    pairs.add((left: alo, right: blo));
    alo++;
    blo++;
  }
  var suffix = 0;
  while (alo < m - suffix && blo < n - suffix && lk[m - 1 - suffix] == rk[n - 1 - suffix]) {
    suffix++;
  }
  final aend = m - suffix;
  final bend = n - suffix;
  if (alo < aend || blo < bend) {
    final am = aend - alo;
    final bn = bend - blo;
    final cells = am * bn;
    if (cells <= _pairMaxCells) {
      pairs.addAll(_pairBlockDart(lk, rk, alo, aend, blo, bend, similarity));
    } else {
      final steps = math.sqrt(cells / _pairMaxCells).ceil().clamp(2, 4096).toInt();
      for (var rs = 0; rs < steps; rs++) {
        final ra = alo + (rs * am) ~/ steps;
        final rb = alo + ((rs + 1) * am) ~/ steps;
        for (var cs = (rs - 1).clamp(0, steps - 1); cs <= (rs + 1).clamp(0, steps - 1); cs++) {
          final ca = blo + (cs * bn) ~/ steps;
          final cb = blo + ((cs + 1) * bn) ~/ steps;
          pairs.addAll(_pairBlockDart(lk, rk, ra, rb, ca, cb, similarity));
        }
      }
      pairs.sort((x, y) => x.left == y.left ? x.right.compareTo(y.right) : x.left.compareTo(y.left));
    }
  }
  for (var k = suffix - 1; k >= 0; k--) {
    pairs.add((left: aend + k, right: bend + k));
  }
  // 相邻对角带可能给同一行多个候选：贪心保留严格递增的一对一配对。
  pairs.sort((x, y) => x.left == y.left ? x.right.compareTo(y.right) : x.left.compareTo(y.left));
  final oneToOne = <({int left, int right})>[];
  var lastL = -1;
  var lastR = -1;
  for (final p in pairs) {
    if (p.left > lastL && p.right > lastR) {
      oneToOne.add(p);
      lastL = p.left;
      lastR = p.right;
    }
  }
  return oneToOne;
}

List<({int left, int right})> _pairBlockDart(List<String> lk, List<String> rk,
    int alo, int ahi, int blo, int bhi, int similarity) {
  final m = ahi - alo;
  final n = bhi - blo;
  if (m <= 0 || n <= 0) return const <({int left, int right})>[];
  final scratch = _SimilarityScratch();
  final sim = Int32List(m * n);
  var maxSim = 0;
  for (var i = 0; i < m; i++) {
    final lki = lk[alo + i];
    final li = lki.length;
    final rowBase = i * n;
    for (var j = 0; j < n; j++) {
      final rkj = rk[blo + j];
      int v;
      if (lki == rkj) {
        v = 1000;
      } else {
        final lj = rkj.length;
        final shorter = li < lj ? li : lj;
        final longer = li > lj ? li : lj;
        v = longer == 0 || (shorter * 1000) ~/ longer < similarity
            ? 0
            : _similarityScore(lki, rkj, scratch);
      }
      sim[rowBase + j] = v;
      if (v > maxSim) maxSim = v;
    }
  }
  if (maxSim < similarity) return const <({int left, int right})>[];
  final stride = n + 1;
  final dp = Int32List((m + 1) * stride);
  for (var i = 1; i <= m; i++) {
    final rowBase = i * stride;
    final prevBase = (i - 1) * stride;
    final simBase = (i - 1) * n;
    for (var j = 1; j <= n; j++) {
      final up = dp[prevBase + j];
      final left = dp[rowBase + j - 1];
      var best = up > left ? up : left;
      final s = sim[simBase + j - 1];
      if (s >= similarity) {
        final diag = dp[prevBase + j - 1] + s;
        if (diag > best) best = diag;
      }
      dp[rowBase + j] = best;
    }
  }
  final pairs = <({int left, int right})>[];
  var i = m, j = n;
  while (i > 0 && j > 0) {
    final rowBase = i * stride;
    final prevBase = (i - 1) * stride;
    final s = sim[(i - 1) * n + j - 1];
    if (s >= similarity && dp[rowBase + j] == dp[prevBase + j - 1] + s) {
      pairs.add((left: alo + i - 1, right: blo + j - 1));
      i--;
      j--;
    } else if (dp[prevBase + j] >= dp[rowBase + j - 1]) {
      i--;
    } else {
      j--;
    }
  }
  return pairs.reversed.toList();
}

/// 字符级差异：标记"两条配对的差异行"中各自被改动的字符范围。
///
/// 给 [diffLines] 出来的"连续 delete + 连续 insert"块在 UI 层做行配对后，
/// 把每对 (left, right) 喂进来：返回左字符串中"被删除/改动"的字符段，
/// 和右字符串中"被新增/改动"的字符段。range 用 [start, end) 半开区间。
class CharDiff {
  /// 在 left 字符串里被改动 / 删除的字符范围（[start, end) 半开）。
  final List<({int start, int end})> leftRanges;

  /// 在 right 字符串里被改动 / 新增的字符范围（[start, end) 半开）。
  final List<({int start, int end})> rightRanges;

  const CharDiff({required this.leftRanges, required this.rightRanges});
}

/// 字符级 LCS 回溯。作用在 utf16 code units 上：
/// 直接用 String.codeUnits 比较避免 emoji / 中文之类多字节字符被中间切开（Dart String
/// 索引本就是 utf16，所以 codeUnits 跟 substring 索引天然一致）。
CharDiff diffChars(String left, String right) {
  if (left == right) {
    return const CharDiff(
      leftRanges: <({int start, int end})>[],
      rightRanges: <({int start, int end})>[],
    );
  }
  // Rust 内核快路径（lib/native/rust_diff.dart）：UTF-16 code unit 级 LCS 回溯，
  // 语义与下面的 Dart 实现逐条等价；不可用时自动回退。
  final rust = RustDiff.diffChars(left, right);
  if (rust != null) return CharDiff(leftRanges: rust.leftRanges, rightRanges: rust.rightRanges);

  final a = left.codeUnits;
  final b = right.codeUnits;
  final m = a.length;
  final n = b.length;

  // 1) 先剥掉公共前缀 / 后缀，只对中间真正不同的部分做 LCS。
  //    改一个变量的行（`var count = 1;` → `var count = 2;`）能砍掉九成以上的 DP 单元格，
  //    而「整行都没变」的极端情况（只差行尾空白）几乎瞬间返回。
  final maxAffix = m < n ? m : n;
  var pre = 0;
  while (pre < maxAffix && a[pre] == b[pre]) {
    pre++;
  }
  var suf = 0;
  while (suf < maxAffix - pre && a[m - 1 - suf] == b[n - 1 - suf]) {
    suf++;
  }
  final am = m - pre - suf; // 左中段长度
  final bn = n - pre - suf; // 右中段长度

  final leftPos = <int>[];
  final rightPos = <int>[];

  if (am == 0 || bn == 0) {
    // 一侧中段是空的：整段都是纯删除或纯新增，不用跑 DP。
    for (var i = 0; i < am; i++) {
      leftPos.add(pre + i);
    }
    for (var j = 0; j < bn; j++) {
      rightPos.add(pre + j);
    }
  } else if (am * bn > _diffCharsMaxCells) {
    // 2) 中段还是太大（两行都接近 3000 字符）：退化成「整段替换」。
    //    这种规模下继续做 LCS 要几百毫秒，字符级高亮反而不值得。
    for (var i = 0; i < am; i++) {
      leftPos.add(pre + i);
    }
    for (var j = 0; j < bn; j++) {
      rightPos.add(pre + j);
    }
  } else {
    // 3) 扁平 Int32List：原来 `List.generate(m+1, List.filled(n+1))` 是「列表的列表」，
    //    3000 字符的行要 3001 个 List 对象 + 9M 个装箱 int（几十 MB），且缓存极不友好。
    final stride = bn + 1;
    final dp = Int32List((am + 1) * stride);
    for (var i = 0; i < am; i++) {
      final ai = a[pre + i];
      final rowBase = (i + 1) * stride;
      final prevBase = i * stride;
      for (var j = 0; j < bn; j++) {
        if (ai == b[pre + j]) {
          dp[rowBase + j + 1] = dp[prevBase + j] + 1;
        } else {
          final up = dp[prevBase + j + 1];
          final leftValue = dp[rowBase + j];
          dp[rowBase + j + 1] = up >= leftValue ? up : leftValue;
        }
      }
    }
    var i = am, j = bn;
    while (i > 0 && j > 0) {
      if (a[pre + i - 1] == b[pre + j - 1]) {
        i--;
        j--;
      } else if (dp[(i - 1) * stride + j] >= dp[i * stride + j - 1]) {
        leftPos.add(pre + i - 1);
        i--;
      } else {
        rightPos.add(pre + j - 1);
        j--;
      }
    }
    while (i > 0) {
      leftPos.add(pre + i - 1);
      i--;
    }
    while (j > 0) {
      rightPos.add(pre + j - 1);
      j--;
    }
  }

  return CharDiff(leftRanges: _mergeAdjacent(leftPos), rightRanges: _mergeAdjacent(rightPos));
}

/// 字符级 LCS 的单元格上限（中段 m×n）。超过就退化成整段替换。
///
/// 4M 个 Int32 单元格 = 16MB 临时内存、手机上几十毫秒；再大就不值当了。
const int _diffCharsMaxCells = 4000000;

/// 把递减的位置列表合并成连续区间。`positions` 由回溯产生，是降序排列的索引。
List<({int start, int end})> _mergeAdjacent(List<int> positions) {
  if (positions.isEmpty) return const [];
  positions.sort();
  final ranges = <({int start, int end})>[];
  var start = positions.first;
  var prev = start;
  for (var k = 1; k < positions.length; k++) {
    final p = positions[k];
    if (p == prev + 1) {
      prev = p;
    } else {
      ranges.add((start: start, end: prev + 1));
      start = p;
      prev = p;
    }
  }
  ranges.add((start: start, end: prev + 1));
  return ranges;
}

/// 一段连续的差异（相邻的 delete / insert 行聚合而成），供 UI 做导航、
/// 整块替换与「新增 / 修改 / 删除」分类。[leftStart] / [rightStart] 是块在
/// 左 / 右文本里的 0-based 起始行号（纯增块的 [leftLines] 为空，反之亦然）。
class DiffBlock {
  /// 块在左文本里的起始行号（0-based）。
  final int leftStart;

  /// 块在右文本里的起始行号（0-based）。
  final int rightStart;

  /// 被删除行的 0-based 行号（按出现顺序）。
  final List<int> leftLines;

  /// 被新增行的 0-based 行号（按出现顺序）。
  final List<int> rightLines;

  /// 相似度配对结果：**在本块 [leftLines] / [rightLines] 里的下标**。
  /// 只有它非空，块才算「修改」块；未出现在配对里的行分别算纯删除 / 纯新增。
  final List<({int left, int right})> pairs;

  const DiffBlock({
    required this.leftStart,
    required this.rightStart,
    required this.leftLines,
    required this.rightLines,
    this.pairs = const <({int left, int right})>[],
  });

  /// 存在相似度配对的行 —— 视为「修改」块。
  bool get isModify => pairs.isNotEmpty;

  /// 左右配对（同行修改）的行数。
  int get pairedCount => pairs.length;

  /// 本块第 [i] 个删除行（[leftLines] 下标）配对到的新增行下标；未配对返回 null。
  int? rightLocalOfLeft(int i) {
    for (final p in pairs) {
      if (p.left == i) return p.right;
    }
    return null;
  }

  /// 本块第 [j] 个新增行（[rightLines] 下标）配对到的删除行下标；未配对返回 null。
  int? leftLocalOfRight(int j) {
    for (final p in pairs) {
      if (p.right == j) return p.left;
    }
    return null;
  }
}

/// 把 [diffLines] 的结果按「连续的差异行」聚合为一个个 [DiffBlock]，并对每个
/// 块内做相似度配对（[ignoreCase] / [ignoreWhitespace] 一起参与配对判定）。
/// 这是 UI 侧「新增 / 修改 / 删除」分类与上一处 / 下一处导航的唯一真源。
List<DiffBlock> buildDiffBlocks(List<LineDiff> diffs,
    {bool ignoreCase = false,
    bool ignoreWhitespace = false,
    bool ignoreTrailingWhitespace = false,
    bool ignoreBlankLines = false,
    bool ignoreComments = false,
    int pairSimilarity = _pairSimilarity,
    bool ignoreNumbers = false}) {
  final blocks = <DiffBlock>[];
  List<int>? leftLines;
  List<int>? rightLines;
  List<String>? leftTexts;
  List<String>? rightTexts;
  int? leftStart;
  int? rightStart;
  var li = 0, ri = 0;

  void flush() {
    if (leftLines != null) {
      final pairs = _pairLines(leftTexts ?? const [], rightTexts ?? const [],
          ignoreCase, ignoreWhitespace, ignoreTrailingWhitespace, ignoreBlankLines,
          ignoreComments, pairSimilarity, ignoreNumbers);
      blocks.add(DiffBlock(
        leftStart: leftStart!,
        rightStart: rightStart!,
        leftLines: leftLines!,
        rightLines: rightLines!,
        pairs: pairs,
      ));
    }
    leftLines = null;
    rightLines = null;
    leftTexts = null;
    rightTexts = null;
    leftStart = null;
    rightStart = null;
  }

  for (final d in diffs) {
    switch (d.type) {
      case LineDiffType.equal:
        flush();
        li++;
        ri++;
      case LineDiffType.delete:
        leftLines ??= <int>[];
        rightLines ??= <int>[];
        leftTexts ??= <String>[];
        rightTexts ??= <String>[];
        leftStart ??= li;
        rightStart ??= ri;
        leftLines!.add(li);
        leftTexts!.add(d.text);
        li++;
      case LineDiffType.insert:
        leftLines ??= <int>[];
        rightLines ??= <int>[];
        leftTexts ??= <String>[];
        rightTexts ??= <String>[];
        leftStart ??= li;
        rightStart ??= ri;
        rightLines!.add(ri);
        rightTexts!.add(d.text);
        ri++;
    }
  }
  flush();
  return blocks;
}

/// 对比统计：新增 / 删除 / 修改（修改 = 块内相似度配对成功的行数）。
class DiffStats {
  final int added;
  final int deleted;
  final int modified;

  const DiffStats({required this.added, required this.deleted, required this.modified});

  bool get identical => added == 0 && deleted == 0 && modified == 0;
}

DiffStats diffStats(List<DiffBlock> blocks) {
  var added = 0, deleted = 0, modified = 0;
  for (final b in blocks) {
    // 配对数是「块内相似度配对成功的行数」，理论上不超过两侧行数里的较小者。
    // 忽略开关、超长行退化配对等路径下它有可能被算多，一旦算多
    // `rightLines.length - paired` 就成了负数 —— 界面上会显示「新增 -1」这种鬼东西。
    final cap = b.leftLines.length < b.rightLines.length
        ? b.leftLines.length
        : b.rightLines.length;
    final paired = b.pairedCount > cap ? cap : b.pairedCount;
    modified += paired;
    added += b.rightLines.length - paired;
    deleted += b.leftLines.length - paired;
  }
  return DiffStats(added: added, deleted: deleted, modified: modified);
}

/// 对齐行的类型（用于「并排对齐视图」）。
enum DiffRowType { equal, modified, added, deleted }

/// 「并排对齐视图」的一行：左右各一格，缺失侧为 null（对应空白占位）。
class DiffRow {
  final DiffRowType type;
  final int? leftLine; // 1-based
  final String? leftText;
  final int? rightLine; // 1-based
  final String? rightText;

  /// 非 null 表示这是「折叠未变区域」的摘要行：值是它所代表的原始行区间起点
  /// （在未折叠的行列表里的下标），点击它即展开这一段。见 UI 侧 `_visibleRows`。
  final int? foldFrom;

  const DiffRow(this.type, this.leftLine, this.leftText, this.rightLine, this.rightText,
      {this.foldFrom});

  /// 是否是「N 行未变」的折叠摘要行（可点击展开）。
  bool get isFold => foldFrom != null;
}

/// **按行号对齐**（Beyond Compare 的 Alignment → 按位置 / WinMerge 的「不自动对齐」）：
/// 不做 LCS 匹配，直接「左第 i 行 ↔ 右第 i 行」对照。
///
/// 与 [diffLines] 的差别正是它的用处：内容对齐会为了「让相同的行配对」把整段挪位，
/// 于是「在第 3 行插了一行」会让下面几百行全部错开、看上去像全改了；按行号对齐时
/// 行号严格一一对应，只有真正内容不同的那几行是红的 —— 改配置、改注释、改一列数值
/// 这种「结构没动」的对比，这个视角更好读。
///
/// 内容不同的同一行输出成相邻的 delete + insert，交给 [buildDiffBlocks] /
/// [alignedDiffRows] 时仍会被配对成「修改」。
List<LineDiff> diffLinesByPosition(String left, String right,
    {bool ignoreCase = false,
    bool ignoreWhitespace = false,
    bool ignoreTrailingWhitespace = false,
    bool ignoreBlankLines = false,
    bool ignoreComments = false,
    RegExp? ignoreLinePattern,
    RegExp? ignoreRegionBegin,
    RegExp? ignoreRegionEnd,
    bool ignoreNumbers = false}) {
  final a = _stripTrailingCr(left.split('\n'));
  final b = _stripTrailingCr(right.split('\n'));
  // 忽略区域在「按行号对齐」这条路上以前是**直接丢掉**的（调用方 `alignedDiffRows`
  // 传了 begin/end 却没往下传）：用户开了「忽略区域」再切到按行号对齐，那一段就又
  // 开始报差异了。这里按与 [diffLines] 相同的语义把命中行的比较键归一成空串。
  final hasRegion = ignoreRegionBegin != null && ignoreRegionEnd != null;
  final aIgn = hasRegion ? ignoredRegionLines(left, ignoreRegionBegin, ignoreRegionEnd) : const <int>{};
  final bIgn = hasRegion ? ignoredRegionLines(right, ignoreRegionBegin, ignoreRegionEnd) : const <int>{};
  final out = <LineDiff>[];
  final n = a.length > b.length ? a.length : b.length;
  for (var i = 0; i < n; i++) {
    final hasA = i < a.length;
    final hasB = i < b.length;
    if (hasA && hasB) {
      final ka = aIgn.contains(i)
          ? ''
          : _normKey(a[i], ignoreCase, ignoreWhitespace, ignoreTrailingWhitespace,
              ignoreBlankLines, ignoreComments, ignoreLinePattern, ignoreNumbers);
      final kb = bIgn.contains(i)
          ? ''
          : _normKey(b[i], ignoreCase, ignoreWhitespace, ignoreTrailingWhitespace,
              ignoreBlankLines, ignoreComments, ignoreLinePattern, ignoreNumbers);
      if (ka == kb) {
        out.add(LineDiff(LineDiffType.equal, a[i], leftLine: i + 1, rightLine: i + 1));
      } else {
        out.add(LineDiff(LineDiffType.delete, a[i], leftLine: i + 1));
        out.add(LineDiff(LineDiffType.insert, b[i], rightLine: i + 1));
      }
    } else if (hasA) {
      out.add(LineDiff(LineDiffType.delete, a[i], leftLine: i + 1));
    } else {
      out.add(LineDiff(LineDiffType.insert, b[i], rightLine: i + 1));
    }
  }
  return out;
}

/// 把两段文本转成**逐行对齐**的行列表：equal 同行；一段删除 + 一段新增按**相似度**
/// 配对成 modified，没配上的行分别作为 deleted / added。用来渲染左右行号对齐的
/// 并排视图，解决「各显示自己行号、多段差异看不出对应关系」的问题。
///
/// [alignByLine] 为 true 时改用 [diffLinesByPosition]（按行号硬对齐）。
List<DiffRow> alignedDiffRows(String left, String right,
    {bool ignoreCase = false,
    bool ignoreWhitespace = false,
    bool ignoreTrailingWhitespace = false,
    bool ignoreBlankLines = false,
    bool ignoreComments = false,
    RegExp? ignoreLinePattern,
    RegExp? ignoreRegionBegin,
    RegExp? ignoreRegionEnd,
    int pairSimilarity = _pairSimilarity,
    bool alignByLine = false,
    bool ignoreNumbers = false}) {
  final diffs = alignByLine
      ? diffLinesByPosition(left, right,
          ignoreCase: ignoreCase,
          ignoreWhitespace: ignoreWhitespace,
          ignoreTrailingWhitespace: ignoreTrailingWhitespace,
          ignoreBlankLines: ignoreBlankLines,
          ignoreComments: ignoreComments,
          ignoreLinePattern: ignoreLinePattern,
          ignoreRegionBegin: ignoreRegionBegin,
          ignoreRegionEnd: ignoreRegionEnd,
          ignoreNumbers: ignoreNumbers)
      : diffLines(left, right,
          ignoreCase: ignoreCase,
          ignoreWhitespace: ignoreWhitespace,
          ignoreTrailingWhitespace: ignoreTrailingWhitespace,
          ignoreBlankLines: ignoreBlankLines,
          ignoreComments: ignoreComments,
          ignoreLinePattern: ignoreLinePattern,
          ignoreRegionBegin: ignoreRegionBegin,
          ignoreRegionEnd: ignoreRegionEnd,
          ignoreNumbers: ignoreNumbers);
  return alignedRowsFromDiffs(diffs,
      ignoreCase: ignoreCase,
      ignoreWhitespace: ignoreWhitespace,
      ignoreTrailingWhitespace: ignoreTrailingWhitespace,
      pairSimilarity: pairSimilarity,
      ignoreNumbers: ignoreNumbers);
}

/// 由**已经算好的**行差异拼出对齐行。
///
/// 对比页每轮要拼两次（一次用于装饰、一次用于对齐视图的列表），而 `diffLines`
/// 是 O(n·m) 的 DP —— 拆出来就能复用同一份 diffs，几 MB 的文件省掉一半时间。
List<DiffRow> alignedRowsFromDiffs(List<LineDiff> diffs,
    {bool ignoreCase = false,
    bool ignoreWhitespace = false,
    bool ignoreTrailingWhitespace = false,
    int pairSimilarity = _pairSimilarity,
    bool ignoreNumbers = false}) {
  final rows = <DiffRow>[];
  var i = 0;
  while (i < diffs.length) {
    final d = diffs[i];
    if (d.type == LineDiffType.equal) {
      rows.add(DiffRow(DiffRowType.equal, d.leftLine, d.text, d.rightLine, d.text));
      i++;
      continue;
    }
    final dels = <LineDiff>[];
    final ins = <LineDiff>[];
    while (i < diffs.length && diffs[i].type == LineDiffType.delete) {
      dels.add(diffs[i]);
      i++;
    }
    while (i < diffs.length && diffs[i].type == LineDiffType.insert) {
      ins.add(diffs[i]);
      i++;
    }
    if (dels.isEmpty && ins.isEmpty) {
      i++;
      continue;
    }
    final pairs = _pairLines(
      dels.map((e) => e.text).toList(),
      ins.map((e) => e.text).toList(),
      ignoreCase,
      ignoreWhitespace,
      ignoreTrailingWhitespace,
      false,
      false,
      pairSimilarity,
      ignoreNumbers,
    );
    // 按左行顺序输出：配对的算 modified，没配上的算 deleted；右侧未配对的算 added。
    final leftToRight = <int, int>{for (final p in pairs) p.left: p.right};
    final pairedRight = <int>{for (final p in pairs) p.right};
    for (var k = 0; k < dels.length; k++) {
      final r = leftToRight[k];
      if (r != null) {
        rows.add(DiffRow(DiffRowType.modified, dels[k].leftLine, dels[k].text, ins[r].rightLine, ins[r].text));
      } else {
        rows.add(DiffRow(DiffRowType.deleted, dels[k].leftLine, dels[k].text, null, null));
      }
    }
    for (var k = 0; k < ins.length; k++) {
      if (pairedRight.contains(k)) continue;
      rows.add(DiffRow(DiffRowType.added, null, null, ins[k].rightLine, ins[k].text));
    }
  }
  return rows;
}


/// 把**连续未变**的行折叠成一行摘要（对标 VS Code 的 Fold Unchanged Regions）。
///
/// - 连续等值行超过 [threshold] 才折；
/// - [expanded] 里存的是「被折叠段在未折叠列表里的起始下标」，用户可以逐段展开；
/// - 摘要文案由 [label] 给（引擎不碰 i18n）。
///
/// 返回的新列表里，折叠行是 `DiffRow(equal, null, label, null, label, foldFrom: 起点)`，
/// UI 侧靠 `DiffRow.isFold` / `DiffRow.foldFrom` 判断并可点击展开。
List<DiffRow> foldUnchangedRuns(
  List<DiffRow> rows, {
  int threshold = 6,
  Set<int> expanded = const {},
  required String Function(int count) label,
}) {
  final out = <DiffRow>[];
  var i = 0;
  while (i < rows.length) {
    if (rows[i].type != DiffRowType.equal) {
      out.add(rows[i]);
      i++;
      continue;
    }
    var j = i;
    while (j < rows.length && rows[j].type == DiffRowType.equal) {
      j++;
    }
    final count = j - i;
    if (count > threshold && !expanded.contains(i)) {
      final text = label(count);
      out.add(DiffRow(DiffRowType.equal, null, text, null, text, foldFrom: i));
    } else {
      out.addAll(rows.sublist(i, j));
    }
    i = j;
  }
  return out;
}

// ==================== 三方合并 ====================

/// 三方合并里某个变更区的取值来源。
enum MergeChoice {
  /// 用「我的」这一版。
  mine,

  /// 用「他的」这一版。
  theirs,

  /// 两边都不采纳，保留基线内容。
  base,
}

/// 三方合并（base / mine / theirs）里的一**个变更区**：基线行区间
/// `[baseStart, baseEnd)` 分别被 my / theirs 换成 [mineLines] / [theirsLines]。
///
/// 与 git 的 hunk 同义：只覆盖「至少一侧改过」的行段，未改动的部分不进这个列表。
class MergeRegion {
  /// 基线起始行号（0-based，含）。
  final int baseStart;

  /// 基线结束行号（0-based，不含）。纯插入时 `baseStart == baseEnd`。
  final int baseEnd;

  /// 基线在该区间的原始行。
  final List<String> baseLines;

  /// 「我的」在该区间对应的行（已含我在区间内的插入 / 排除我的删除）。
  final List<String> mineLines;

  /// 「他的」在该区间对应的行。
  final List<String> theirsLines;

  /// 用户当前的选择。冲突区默认取 [MergeChoice.mine]，方便「先全用我的、再逐条改」。
  MergeChoice choice;

  MergeRegion({
    required this.baseStart,
    required this.baseEnd,
    required this.baseLines,
    required this.mineLines,
    required this.theirsLines,
    MergeChoice? choice,
  }) : choice = choice ?? MergeChoice.mine;

  /// 我在这个区间里改过内容。
  bool get mineChanged => !sameLineLists(mineLines, baseLines);

  /// 他在这区间里改过内容。
  bool get theirsChanged => !sameLineLists(theirsLines, baseLines);

  /// 两侧都改、且改成了不同结果 —— 需要人工决策。
  bool get conflict => mineChanged && theirsChanged && !sameLineLists(mineLines, theirsLines);

  /// 不需要人工决策（只一侧改，或两侧改成了同一个结果）。
  bool get autoResolved => !conflict;

  /// 本区最终会输出的行。
  List<String> get chosenLines => switch (choice) {
        MergeChoice.mine => mineLines,
        MergeChoice.theirs => theirsLines,
        MergeChoice.base => baseLines,
      };
}

/// [mergeThreeWay] 的结果。
class MergeResult {
  /// 基线全文按 `\n` 切出的行。
  final List<String> baseLines;
  final List<String> mineLines;
  final List<String> theirsLines;

  /// 全部变更区，按 [MergeRegion.baseStart] 升序、互不重叠。
  final List<MergeRegion> regions;

  const MergeResult({
    required this.baseLines,
    required this.mineLines,
    required this.theirsLines,
    required this.regions,
  });

  /// 需要人工决策的区数。
  int get conflicts => regions.where((r) => r.conflict).length;

  /// 自动解决的区数。
  int get autoCount => regions.length - conflicts;

  bool get hasConflict => conflicts > 0;

  /// 按当前选择拼出合并结果。
  ///
  /// [markers] 为 true 时冲突区输出 git 风格的 `<<<<<<< / ======= / >>>>>>>` 标记，
  /// 方便丢给外部工具或人工二次处理；否则直接输出所选内容。
  String compose({bool markers = false}) {
    final out = <String>[];
    var cursor = 0;
    for (final r in regions) {
      if (r.baseStart > cursor) out.addAll(baseLines.sublist(cursor, r.baseStart));
      if (markers && r.conflict) {
        out.add('<<<<<<< mine');
        out.addAll(r.mineLines);
        out.add('=======');
        out.addAll(r.theirsLines);
        out.add('>>>>>>> theirs');
      } else {
        out.addAll(r.chosenLines);
      }
      cursor = r.baseEnd;
    }
    if (cursor < baseLines.length) out.addAll(baseLines.sublist(cursor));
    return out.join('\n');
  }
}

/// 两个行列表内容完全相同（逐行比较）。
bool sameLineLists(List<String> a, List<String> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// 取「基线区间 `[s, e]` 在这一侧对应的行」。
///
/// 闭区间是刻意的：`e` 端点上的**纯插入**属于本区间（例如「删掉 b、换成 X」这种
/// 改动块，删除是 `[1,2)`、插入点在边界 2，若按半开区间就会把 X 丢掉）。
/// 相邻区间在 [mergeThreeWay] 里已经先合并成一个，所以不会被两个区间重复收集。
List<String> _mapRange(List<LineDiff> diffs, int s, int e,
    {bool includeStartInsert = true}) {
  final out = <String>[];
  var b = 0;
  for (final d in diffs) {
    switch (d.type) {
      case LineDiffType.equal:
        if (b >= s && b < e) out.add(d.text);
        b++;
      case LineDiffType.delete:
        // 该基线行在自己这一侧被删掉，不进结果（但基线游标要前进）。
        b++;
      case LineDiffType.insert:
        // 插入点 b 的语义是「在基线第 b 行之前插入」，归「以 b 为右端点」的区间。
        // 把一个粗区间再切成相邻子区间时，相邻两块会共享边界 b —— 必须让这个插入
        // 只被左边那块收走（includeStartInsert=false 的右块跳过），否则同一行会
        // 输出两遍。粗区间本身不切分，默认收起点插入以保住文件开头的插入。
        if (b <= e && (b > s || (includeStartInsert && b == s))) {
          out.add(d.text);
        }
    }
  }
  return out;
}

/// 三方合并（对标 git merge-file / WinMerge 三栏 / KDiff3 / Meld）。
///
/// 做法：分别求 `base→mine`、`base→theirs` 的变更块，按**基线行区间**把两侧的
/// 变更对齐；区间重叠或首尾相接的合成一个 [MergeRegion]。每区再用内容比较判定
/// 「只一侧改 / 两侧改成同一结果 / 真冲突」。
///
/// 这是 diff3 的常用简化实现：不追求与 git 逐字节一致（git 还做行内合并），
/// 但对「同一处被两边分别改过」的冲突判定是等价的，足够用于人工合并。
MergeResult mergeThreeWay(String base, String mine, String theirs,
    {bool ignoreCase = false, bool ignoreWhitespace = false}) {
  final baseLines = base.split('\n');
  final mineLines = mine.split('\n');
  final theirsLines = theirs.split('\n');

  final diffsM = diffLines(base, mine, ignoreCase: ignoreCase, ignoreWhitespace: ignoreWhitespace);
  final diffsT = diffLines(base, theirs, ignoreCase: ignoreCase, ignoreWhitespace: ignoreWhitespace);

  final blocksM = buildDiffBlocks(diffsM, ignoreCase: ignoreCase, ignoreWhitespace: ignoreWhitespace);
  final blocksT = buildDiffBlocks(diffsT, ignoreCase: ignoreCase, ignoreWhitespace: ignoreWhitespace);
  final spans = <({int start, int end})>[];
  for (final b in blocksM) {
    spans.add((start: b.leftStart, end: b.leftStart + b.leftLines.length));
  }
  for (final b in blocksT) {
    spans.add((start: b.leftStart, end: b.leftStart + b.leftLines.length));
  }
  if (spans.isEmpty) {
    return MergeResult(
        baseLines: baseLines, mineLines: mineLines, theirsLines: theirsLines, regions: const []);
  }

  spans.sort((a, b) => a.start != b.start ? a.start.compareTo(b.start) : a.end.compareTo(b.end));
  final merged = <({int start, int end})>[];
  for (final sp in spans) {
    if (merged.isEmpty) {
      merged.add(sp);
      continue;
    }
    final last = merged.last;
    // 重叠、或首尾相接（含纯插入点落在边界上）都并成一区。
    if (sp.start <= last.end) {
      merged[merged.length - 1] = (start: last.start, end: sp.end > last.end ? sp.end : last.end);
    } else {
      merged.add(sp);
    }
  }

  final regions = <MergeRegion>[];
  for (final m in merged) {
    final s = m.start.clamp(0, baseLines.length);
    final e = m.end.clamp(s, baseLines.length);

    // 行内合并（hunk 级）：两个变更块「首尾相接」时会被上面并成一个粗区间，
    // 于是「我改第 2 行、他改第 3 行」也被判成冲突 —— 明明两边改的是不同的行。
    // 这里按两侧的块边界把粗区间再切开，能自动合并的就自动合并，剩下的才是真冲突。
    final cuts = <int>{s, e};
    void addCuts(List<DiffBlock> blocks) {
      for (final b in blocks) {
        final bs = b.leftStart;
        final be = b.leftStart + b.leftLines.length;
        if (bs > s && bs < e) cuts.add(bs);
        if (be > s && be < e) cuts.add(be);
      }
    }

    addCuts(blocksM);
    addCuts(blocksT);
    final sortedCuts = cuts.toList()..sort();
    final subSpans = <({int start, int end})>[];
    for (var i = 0; i < sortedCuts.length - 1; i++) {
      if (sortedCuts[i] < sortedCuts[i + 1]) {
        subSpans.add((start: sortedCuts[i], end: sortedCuts[i + 1]));
      }
    }
    if (subSpans.isEmpty) subSpans.add((start: s, end: e));

    for (var i = 0; i < subSpans.length; i++) {
      final sub = subSpans[i];
      final region = MergeRegion(
        baseStart: sub.start,
        baseEnd: sub.end,
        baseLines: baseLines.sublist(sub.start, sub.end),
        mineLines: _mapRange(diffsM, sub.start, sub.end,
            includeStartInsert: i == 0),
        theirsLines: _mapRange(diffsT, sub.start, sub.end,
            includeStartInsert: i == 0),
      );
      // 切细之后可能出现「这一段两边都没改」的缝隙：不需要作为变更区呈现，
      // compose 会自动用基线补齐（`r.baseStart > cursor` 分支）。
      if (i > 0 && !region.mineChanged && !region.theirsChanged) continue;
      // 只有「他」改过时默认取「他」——否则自动合并会把他的改动整段丢掉。
      if (!region.mineChanged && region.theirsChanged) region.choice = MergeChoice.theirs;
      regions.add(region);
    }
  }

  return MergeResult(
      baseLines: baseLines, mineLines: mineLines, theirsLines: theirsLines, regions: regions);
}

/// 双向合并（2-way merge with output）：按 [blocks] 逐块决定用左还是用右，
/// 块与块之间的相同行沿用左侧，拼出一份**第三份**文本。
///
/// 这是对比页「合并结果」的核心，单独放引擎层是为了能测：
/// 丢行 / 重复插入是这类算法最容易出的错，肉眼很难在几千行里看出来。
String mergeTwoWay({
  required List<String> leftLines,
  required List<String> rightLines,
  required List<DiffBlock> blocks,
  required bool Function(int blockIndex) useRight,
}) {
  final out = <String>[];
  var li = 0;
  for (var bi = 0; bi < blocks.length; bi++) {
    final b = blocks[bi];
    // 本块之前的相同区段：两边一致，直接沿用左侧
    final stop = b.leftLines.isEmpty ? b.leftStart : b.leftLines.first;
    while (li < stop && li < leftLines.length) {
      out.add(leftLines[li]);
      li++;
    }
    if (useRight(bi)) {
      for (final rl in b.rightLines) {
        if (rl >= 0 && rl < rightLines.length) out.add(rightLines[rl]);
      }
    } else {
      for (final ll in b.leftLines) {
        if (ll >= 0 && ll < leftLines.length) out.add(leftLines[ll]);
      }
    }
    // 吃掉左侧被本块占用的行；纯新增块（leftLines 为空）不动 li
    if (b.leftLines.isNotEmpty) {
      final next = b.leftLines.last + 1;
      if (next > li) li = next;
    }
  }
  while (li < leftLines.length) {
    out.add(leftLines[li]);
    li++;
  }
  return out.join('\n');
}

/// 「忽略行顺序」的比较结果：只在某一侧出现的行（含原行号）。
class MultisetDiff {
  /// 只在左侧出现（左侧出现次数 > 右侧）的行，按原顺序。
  final List<({int line, String text})> onlyLeft;

  /// 只在右侧出现的行。
  final List<({int line, String text})> onlyRight;

  const MultisetDiff({required this.onlyLeft, required this.onlyRight});

  bool get isEmpty => onlyLeft.isEmpty && onlyRight.isEmpty;

  int get count => onlyLeft.length + onlyRight.length;
}

/// 按「行内容的多重集合」比较：只看两侧各自多出哪几行，不关心排列顺序。
///
/// 用途：比两份词表 / 白名单 / 依赖列表 / 忽略域名 —— 内容其实一样、只是有人
/// 重新排了序，常规 diff 会从第一个移动处开始整段标红，看不出「到底多了哪几行」。
/// 反过来，真加了 3 行时这里只会列出那 3 行，一眼就能看完。
///
/// 口径：同一行在两侧各出现 2 次算平；左 3 右 1 则左侧多出 2 行（取靠后的那两处）。
MultisetDiff diffAsMultiset(
  List<String> leftLines,
  List<String> rightLines, {
  bool ignoreCase = false,
  bool ignoreWhitespace = false,
}) {
  String key(String s) {
    var v = s;
    if (ignoreWhitespace) v = v.replaceAll(_whiteSpace, '');
    if (ignoreCase) v = v.toLowerCase();
    return v;
  }

  Map<String, int> countOf(List<String> lines) {
    final m = <String, int>{};
    for (final l in lines) {
      m.update(key(l), (v) => v + 1, ifAbsent: () => 1);
    }
    return m;
  }

  final leftCount = countOf(leftLines);
  final rightCount = countOf(rightLines);

  List<({int line, String text})> diffOf(List<String> lines, Map<String, int> other) {
    final out = <({int line, String text})>[];
    final used = <String, int>{};
    for (var i = 0; i < lines.length; i++) {
      final k = key(lines[i]);
      final avail = (other[k] ?? 0) - (used[k] ?? 0);
      if (avail > 0) {
        used[k] = (used[k] ?? 0) + 1;
      } else {
        out.add((line: i, text: lines[i]));
      }
    }
    return out;
  }

  return MultisetDiff(
    onlyLeft: diffOf(leftLines, rightCount),
    onlyRight: diffOf(rightLines, leftCount),
  );
}

/// 一处「被移动」的代码块：左侧某块整块删除、右侧另一处整块新增，且内容一致。
class MovedBlock {
  /// 删除侧（左侧）块下标。
  final int fromBlock;

  /// 新增侧（右侧）块下标。
  final int toBlock;

  /// 这块内容有多少行。
  final int lines;

  const MovedBlock({required this.fromBlock, required this.toBlock, required this.lines});
}

/// 在差异块里找出「搬了位置」的块（git diff --color-moved / Beyond Compare 的移动识别）。
///
/// 起因：把一段代码从一个文件搬到另一个文件、或者在同一个文件里挪了个位置，
/// 常规 diff 会显示成「这里整段删除 + 那里整段新增」，两个块看起来都是红色的，
/// 人会以为「改了很多」；其实一个字都没改，只是换了地方。
///
/// 判据刻意保守，避免误报：
/// - 只配对「纯删除块」（右侧无行）与「纯新增块」（左侧无行），
///   修改块（两侧都有行）不参与，否则一改名字就会被误判成移动；
/// - 内容按 [ignoreCase]/[ignoreWhitespace] 归一化后必须**完全一致**；
/// - 块至少 [minLines] 行（默认 2）：单行移动（比如挪一个 import）误报率太高，
///   而且那种改动人眼一扫就看过来了，标出来反而添噪。
///
/// 返回值按「删除侧块下标」升序。
/// [leftSource] / [rightSource] 是按行切开的原文 —— [DiffBlock] 里存的是**行号**，
/// 本身不含文本，内容比对必须回原文取。
List<MovedBlock> detectMovedBlocks(
  List<DiffBlock> blocks, {
  required List<String> leftSource,
  required List<String> rightSource,
  bool ignoreCase = false,
  bool ignoreWhitespace = false,
  int minLines = 2,
}) {
  String keyOf(List<String> lines) {
    final parts = <String>[];
    for (final l in lines) {
      var v = l;
      if (ignoreWhitespace) v = v.replaceAll(_whiteSpace, '');
      if (ignoreCase) v = v.toLowerCase();
      parts.add(v);
    }
    return parts.join('\n');
  }

  /// 按行号取文本；有任何一行取不到就返回 null（宁可漏报，不拿空内容乱配对）。
  List<String>? textOf(List<String> source, List<int> lineNos) {
    final out = <String>[];
    for (final n in lineNos) {
      if (n < 0 || n >= source.length) return null;
      out.add(source[n]);
    }
    return out;
  }

  // 新增块按内容归组（同一段内容被复制到多处时，按顺序逐个配对）。
  final added = <String, List<int>>{};
  for (var i = 0; i < blocks.length; i++) {
    final b = blocks[i];
    if (b.leftLines.isNotEmpty || b.rightLines.isEmpty) continue;
    if (b.rightLines.length < minLines) continue;
    final text = textOf(rightSource, b.rightLines);
    if (text == null) continue;
    added.putIfAbsent(keyOf(text), () => <int>[]).add(i);
  }
  if (added.isEmpty) return const [];

  final out = <MovedBlock>[];
  final taken = <int>{};
  for (var i = 0; i < blocks.length; i++) {
    final b = blocks[i];
    if (b.rightLines.isNotEmpty || b.leftLines.isEmpty) continue;
    if (b.leftLines.length < minLines) continue;
    final leftText = textOf(leftSource, b.leftLines);
    if (leftText == null) continue;
    final candidates = added[keyOf(leftText)];
    if (candidates == null) continue;
    int? match;
    for (final c in candidates) {
      if (!taken.contains(c)) {
        match = c;
        break;
      }
    }
    if (match == null) continue;
    taken.add(match);
    out.add(MovedBlock(fromBlock: i, toBlock: match, lines: b.leftLines.length));
  }
  return out;
}
