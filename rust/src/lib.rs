//! proxypin_core —— Proxypin 的高密度纯计算内核。
//!
//! v1：文本对比的「相似度加权行配对」（v1 内核 `pp_pair_lines` 已退役为测试参考实现）。
//! v1.2：`pp_diff_chars`；v1.3：`pp_diff_lines`；v1.4：HPACK Huffman 解码；v1.5：WebSocket 解掩码。
//! v1.8：`pp_diff_lines` 支持「忽略行掩码」（Dart 的 ignoreLinePattern / 忽略区域下沉）；
//! 行配对相似度改用位并行 LCS（`BitLcs`，O(m·n) → O(n)）。
//!
//! Dart 侧 `text_diff.dart` 的 `_pairLines` 在 20000 格（`_pairMaxCells`）以内，
//! 每一格（删除行 × 新增行）都要算一次字符级 LCS 相似度（O(len²)），再做一次
//! (m+1)×(n+1) 的 DP 与回溯。这是整个 diff 最耗 CPU 的一段。
//!
//! 输入/输出全部走 C ABI，不依赖任何第三方 crate（离线也能构建）：
//! - 行列表的编码：每行 `[u32 LE 长度][UTF-8 字节]` 依次拼接；
//! - 输出：`[left0, right0, left1, right1, ...]`，返回值是配对数，
//!   -1 = 输入非法，-2 = 输出缓冲区不够大。
//!
//! v1.1 性能优化（语义与 Dart 版逐条等价，Dart 单测对拍）：
//! - 所有行压平到单个 UTF-16 缓冲 + 偏移表（原来每行一个 `Vec<u16>`，上万次小分配）；
//! - 相似度 DP 用 `u16`（LCS ≤ 2000）并去掉内层循环的边界检查；
//! - 复用跨行的 scratch（两次 `resize` 只在变长时发生）。

mod extras;

#[cfg(test)]
mod bench;

use std::collections::hash_map::Entry;
use std::collections::HashMap;
use std::slice;
use std::sync::OnceLock;

/// 与 Dart 侧 `_pairMaxCells` 保持一致：超过它退化为按位置配对。
const PAIR_MAX_CELLS: usize = 20000;
/// 与 Dart 侧 `_similarityScore` 保持一致：超长行不做字符级 LCS，用共同前缀比例。
const LONG_LINE: usize = 2000;
/// 与 Dart 侧 `_diffCharsMaxCells` 保持一致：中段 m×n 超过它退化成「整段替换」。
const DIFF_CHARS_MAX_CELLS: usize = 4_000_000;

/// 把行列表压平成 `(utf16 缓冲, 偏移表)`（len = 行数 + 1），一次分配搞定。
fn flatten_utf16(lines: &[&str]) -> (Vec<u16>, Vec<u32>) {
    let mut buf: Vec<u16> = Vec::with_capacity(lines.iter().map(|s| s.len()).sum());
    let mut off: Vec<u32> = Vec::with_capacity(lines.len() + 1);
    for s in lines {
        off.push(buf.len() as u32);
        buf.extend(s.encode_utf16());
    }
    off.push(buf.len() as u32);
    (buf, off)
}

#[inline]
fn line_at<'a>(buf: &'a [u16], off: &[u32], i: usize) -> &'a [u16] {
    let s = off[i] as usize;
    let e = off[i + 1] as usize;
    &buf[s..e]
}

/// 两行的相似度（千分比，0..1000）：字符级 LCS 长度占较长行长度的比例。
/// 与 Dart `_similarityScore` 逐行等价（输入都是 UTF-16 code units）。
///
/// `prev` / `cur` 是跨调用复用的 DP 行缓冲（u16 足够：LCS ≤ min(len) ≤ 2000）。
fn similarity_score(a: &[u16], b: &[u16], prev: &mut Vec<u16>, cur: &mut Vec<u16>) -> i32 {
    if a == b {
        return 1000;
    }
    let m = a.len();
    let n = b.len();
    if m == 0 || n == 0 {
        return 0;
    }
    if m > LONG_LINE || n > LONG_LINE {
        let lim = m.min(n);
        let mut same = 0usize;
        while same < lim && a[same] == b[same] {
            same += 1;
        }
        return (same * 1000 / lim) as i32;
    }
    // 先剥公共前缀 / 公共后缀，LCS 长度不变，只缩小 DP 规模。
    let lim = m.min(n);
    let mut prefix = 0usize;
    while prefix < lim && a[prefix] == b[prefix] {
        prefix += 1;
    }
    let mut suffix = 0usize;
    while suffix < lim - prefix && a[m - 1 - suffix] == b[n - 1 - suffix] {
        suffix += 1;
    }
    let am = m - prefix - suffix;
    let bn = n - prefix - suffix;
    let mut lcs = prefix + suffix;
    if am > 0 && bn > 0 {
        let need = bn + 1;
        if prev.len() < need {
            prev.resize(need, 0);
            cur.resize(need, 0);
        }
        // 复用的 buffer 里留着上一次调用最后一轮的值：DP 第一行必须全 0。
        for v in prev[..need].iter_mut() {
            *v = 0;
        }
        let bpart = &b[prefix..prefix + bn];
        for i in 1..=am {
            let ai = a[prefix + i - 1];
            cur[0] = 0;
            // 下标都在 [0, bn] 内（need = bn + 1，已 resize / 已校验 len ≥ need）。
            unsafe {
                let pp = prev.as_ptr();
                let cc = cur.as_mut_ptr();
                let mut left: u16 = 0;
                for j in 1..=bn {
                    let up = *pp.add(j);
                    let v = if ai == *bpart.get_unchecked(j - 1) {
                        *pp.add(j - 1) + 1
                    } else if left > up {
                        left
                    } else {
                        up
                    };
                    *cc.add(j) = v;
                    left = v;
                }
            }
            std::mem::swap(&mut *prev, &mut *cur);
        }
        lcs += prev[bn] as usize;
    }
    let denom = m.max(n);
    ((lcs as i64 * 1000) / denom as i64) as i32
}

/// 位并行 LCS（Hyyrö 2004 / Allison–Dix）：把「整行 DP」压进一个 u64，逐字符只做几次
/// 位运算，复杂度从 O(m·n) 降到 O(n)。这是行配对热路径（块内 m×n 格，每格一次字符级
/// LCS）的主要成本。
///
/// 约束：模式（当表用的那一行）必须是纯 ASCII 且长度 1..=64 —— 恰好覆盖绝大多数代码行；
/// 超长行 / 非 ASCII（中文注释等）返回 `None`，调用方走原来的 DP 实现（结果逐位相同）。
///
/// 位 j 表示「模式前 j+1 列的行增量」：跑完 [text] 后 `popcount(V)` 就是经典 DP 的
/// `L[m][n]`，即 LCS 长度。表只跟模式有关，所以块内每一行建一次表、整行 n 次复用。
struct BitLcs {
    masks: [u64; 128],
    bits: u64,
}

impl BitLcs {
    fn build(pat: &[u16]) -> Option<BitLcs> {
        let n = pat.len();
        if n == 0 || n > 64 {
            return None;
        }
        let mut masks = [0u64; 128];
        for (j, &c) in pat.iter().enumerate() {
            if c >= 128 {
                return None;
            }
            masks[c as usize] |= 1u64 << j;
        }
        Some(BitLcs {
            masks,
            bits: if n == 64 { u64::MAX } else { (1u64 << n) - 1 },
        })
    }

    /// 与经典 DP 的 `L[m][n]` 相同：模式与 [text] 的 LCS 长度。
    #[inline]
    fn lcs(&self, text: &[u16]) -> usize {
        let mut v: u64 = 0;
        for &c in text {
            let mat = if (c as usize) < 128 { self.masks[c as usize] } else { 0 };
            let x = mat | v;
            let y = (v << 1) | 1;
            v = (x & !x.wrapping_sub(y)) & self.bits;
        }
        v.count_ones() as usize
    }

    /// 千分比相似度：与 [similarity_score] 同一个公式（LCS × 1000 / 较长行长度）。
    #[inline]
    fn score(&self, pat_len: usize, text: &[u16]) -> i32 {
        let denom = pat_len.max(text.len());
        if denom == 0 {
            return 0;
        }
        ((self.lcs(text) as i64 * 1000) / denom as i64) as i32
    }
}

/// 解析 `[u32 LE 长度][UTF-8 字节]...` 的行列表。
fn parse_lines<'a>(buf: &'a [u8]) -> Option<Vec<&'a str>> {
    let mut out = Vec::new();
    let mut pos = 0usize;
    while pos < buf.len() {
        if pos + 4 > buf.len() {
            return None;
        }
        let len = u32::from_le_bytes(buf[pos..pos + 4].try_into().ok()?) as usize;
        pos += 4;
        if len > buf.len() - pos {
            return None;
        }
        let s = std::str::from_utf8(&buf[pos..pos + len]).ok()?;
        out.push(s);
        pos += len;
    }
    Some(out)
}

/// v1 相似度加权行配对（保序、不交叉，只把相似度 ≥ `similarity` 的行配成「修改」）。
///
/// **只作测试参考实现，不再导出**：大块「按位置硬配」的旧语义已被 `pp_pair_lines_v2`
/// 取代（Dart 侧调用点与 FFI 绑定已删除），这里留着是为了给 v2 的对拍测试当基准。
/// `#[cfg(test)]` 让它不出现在打包进 App 的 cdylib 里。
///
/// 与 Dart `_pairLines` 的相似度矩阵 + DP + 回溯完全等价：
/// ```
/// pp_pair_lines(left_ptr, left_len, right_ptr, right_len, similarity, out_ptr, out_capacity)
/// ```
/// 返回写入的配对数量（≥0）；-1 = 输入非法；-2 = 输出缓冲区不足。
#[cfg(test)]
pub extern "C" fn pp_pair_lines(
    left_ptr: *const u8,
    left_len: usize,
    right_ptr: *const u8,
    right_len: usize,
    similarity: i32,
    out_ptr: *mut i32,
    out_capacity: usize,
) -> i32 {
    if (left_ptr.is_null() && left_len > 0) || (right_ptr.is_null() && right_len > 0) {
        return -1;
    }
    if similarity <= 0 {
        return -1;
    }
    let left_buf: &[u8] = if left_len == 0 {
        &[]
    } else {
        unsafe { slice::from_raw_parts(left_ptr, left_len) }
    };
    let right_buf: &[u8] = if right_len == 0 {
        &[]
    } else {
        unsafe { slice::from_raw_parts(right_ptr, right_len) }
    };
    let lefts = match parse_lines(left_buf) {
        Some(v) => v,
        None => return -1,
    };
    let rights = match parse_lines(right_buf) {
        Some(v) => v,
        None => return -1,
    };
    let m = lefts.len();
    let n = rights.len();
    if m == 0 || n == 0 {
        return 0;
    }

    let mut pairs: Vec<(i32, i32)> = Vec::new();
    if m * n > PAIR_MAX_CELLS {
        // 大块退化为按位置配对（与 Dart 侧一致）。
        let cnt = m.min(n);
        pairs.reserve(cnt);
        for k in 0..cnt {
            pairs.push((k as i32, k as i32));
        }
    } else {
        // Dart 用 String.codeUnits（UTF-16），这里同样转 UTF-16 以保证逐字符等价。
        let (lbuf, loff) = flatten_utf16(&lefts);
        let (rbuf, roff) = flatten_utf16(&rights);
        let mut sim = vec![0i32; m * n];
        let mut max_sim = 0i32;
        let mut sprev: Vec<u16> = Vec::new();
        let mut scur: Vec<u16> = Vec::new();
        for i in 0..m {
            let li = line_at(&lbuf, &loff, i);
            let llen = li.len();
            let row_base = i * n;
            for j in 0..n {
                let rj = line_at(&rbuf, &roff, j);
                let v = if li == rj {
                    1000
                } else {
                    let rlen = rj.len();
                    let shorter = llen.min(rlen);
                    let longer = llen.max(rlen);
                    // 长度比都够不到阈值时，这一对不可能配对 —— 跳过字符级 LCS（与 Dart 同）。
                    if longer == 0 || (shorter * 1000 / longer) < similarity as usize {
                        0
                    } else {
                        similarity_score(li, rj, &mut sprev, &mut scur)
                    }
                };
                sim[row_base + j] = v;
                if v > max_sim {
                    max_sim = v;
                }
            }
        }
        if max_sim >= similarity {
            // dp[i*(n+1)+j] = 前 i 个删除行 / 前 j 个新增行的最大相似度总和
            let stride = n + 1;
            let mut dp = vec![0i32; (m + 1) * stride];
            for i in 1..=m {
                let row_base = i * stride;
                let prev_base = (i - 1) * stride;
                let sim_base = (i - 1) * n;
                for j in 1..=n {
                    let up = dp[prev_base + j];
                    let left = dp[row_base + j - 1];
                    let mut best = if up > left { up } else { left };
                    let s = sim[sim_base + j - 1];
                    if s >= similarity {
                        let diag = dp[prev_base + j - 1] + s;
                        if diag > best {
                            best = diag;
                        }
                    }
                    dp[row_base + j] = best;
                }
            }
            // 回溯（与 Dart 的 if/else 顺序逐条对应，结果顺序一致）
            let mut i = m;
            let mut j = n;
            while i > 0 && j > 0 {
                let row_base = i * stride;
                let prev_base = (i - 1) * stride;
                let s = sim[(i - 1) * n + j - 1];
                if s >= similarity && dp[row_base + j] == dp[prev_base + j - 1] + s {
                    pairs.push(((i - 1) as i32, (j - 1) as i32));
                    i -= 1;
                    j -= 1;
                } else if dp[prev_base + j] >= dp[row_base + j - 1] {
                    i -= 1;
                } else {
                    j -= 1;
                }
            }
            pairs.reverse();
        }
    }

    if out_capacity < pairs.len() * 2 {
        return -2;
    }
    if !pairs.is_empty() {
        if out_ptr.is_null() {
            return -2;
        }
        let out = unsafe { slice::from_raw_parts_mut(out_ptr, pairs.len() * 2) };
        for (idx, (l, r)) in pairs.iter().enumerate() {
            out[idx * 2] = *l;
            out[idx * 2 + 1] = *r;
        }
    }
    pairs.len() as i32
}


/// 块配对 DP 的复用缓冲。
///
/// 一个「两边都上万行、没有锚点」的大区间会被 [pair_block_banded] 切成几十个块对，
/// 每次 `vec![0i32; m*n]` 都是一次几十 KB 的大块分配（还可能触发 mmap/munmap）。
/// 把 `sim` / `dp` 两块缓冲挂在一次 `pp_pair_lines_v2` 调用之上复用，只做「够不够长」的扩容。
#[derive(Default)]
struct PairScratch {
    sim: Vec<i32>,
    dp: Vec<i32>,
}

/// 在两个索引区间内做完整的相似度加权保序配对（局部矩阵 + DP 回溯）。
/// 只有当 `s >= similarity` 时才允许对角转移，绝不做「按位置硬配」。
#[allow(clippy::too_many_arguments)]
fn pair_block_dp(
    lbuf: &[u16],
    loff: &[u32],
    rbuf: &[u16],
    roff: &[u32],
    alo: usize,
    ahi: usize,
    blo: usize,
    bhi: usize,
    similarity: i32,
    pairs: &mut Vec<(i32, i32)>,
    sc: &mut PairScratch,
) {
    let m = ahi - alo;
    let n = bhi - blo;
    if m == 0 || n == 0 {
        return;
    }
    let need_sim = m * n;
    if sc.sim.len() < need_sim {
        sc.sim.resize(need_sim, 0);
    }
    let sim: &mut [i32] = &mut sc.sim[..need_sim];
    let mut max_sim = 0i32;
    let mut sprev: Vec<u16> = Vec::new();
    let mut scur: Vec<u16> = Vec::new();
    for i in 0..m {
        let li = line_at(lbuf, loff, alo + i);
        let llen = li.len();
        let row_base = i * n;
        // 位并行表只跟「左边这一行」有关：一行建一次，整行 n 格复用。
        let bit = BitLcs::build(li);
        for j in 0..n {
            let rj = line_at(rbuf, roff, blo + j);
            let v = if li == rj {
                1000
            } else {
                let rlen = rj.len();
                let shorter = llen.min(rlen);
                let longer = llen.max(rlen);
                if longer == 0 || (shorter * 1000 / longer) < similarity as usize {
                    0
                } else {
                    match bit {
                        // 右行超长时必须走「共同前缀比例」的粗分路径（与 Dart 语义一致），
                        // 不能用精确 LCS。
                        Some(ref b) if rlen <= LONG_LINE => b.score(llen, rj),
                        _ => similarity_score(li, rj, &mut sprev, &mut scur),
                    }
                }
            };
            sim[row_base + j] = v;
            if v > max_sim {
                max_sim = v;
            }
        }
    }
    if max_sim < similarity {
        return;
    }
    let stride = n + 1;
    let need_dp = (m + 1) * stride;
    if sc.dp.len() < need_dp {
        sc.dp.resize(need_dp, 0);
    }
    let dp: &mut [i32] = &mut sc.dp[..need_dp];
    // 只有第 0 行与每行首列需要显式清零，其余单元格都会被下面两层循环写满
    // （复用缓冲里留的是上一块的旧值）。
    dp[..stride].fill(0);
    for i in 1..=m {
        let row_base = i * stride;
        let prev_base = (i - 1) * stride;
        let sim_base = (i - 1) * n;
        dp[row_base] = 0;
        for j in 1..=n {
            let up = dp[prev_base + j];
            let left = dp[row_base + j - 1];
            let mut best = if up > left { up } else { left };
            let s = sim[sim_base + j - 1];
            if s >= similarity {
                let diag = dp[prev_base + j - 1] + s;
                if diag > best {
                    best = diag;
                }
            }
            dp[row_base + j] = best;
        }
    }
    let mut found: Vec<(i32, i32)> = Vec::new();
    let mut i = m;
    let mut j = n;
    while i > 0 && j > 0 {
        let row_base = i * stride;
        let prev_base = (i - 1) * stride;
        let s = sim[(i - 1) * n + j - 1];
        if s >= similarity && dp[row_base + j] == dp[prev_base + j - 1] + s {
            found.push(((alo + i - 1) as i32, (blo + j - 1) as i32));
            i -= 1;
            j -= 1;
        } else if dp[prev_base + j] >= dp[row_base + j - 1] {
            i -= 1;
        } else {
            j -= 1;
        }
    }
    found.reverse();
    pairs.extend(found);
}

/// 大区间配对：先按唯一锚点切分，再把剩余间隙沿对角线切成块，
/// 只计算相对位置接近的 `|row_seg - col_seg| <= 1` 块对（带状 DP）。
/// 每个块对规模约 `PAIR_MAX_CELLS`，总格数 O(sqrt(m*n*PAIR_MAX_CELLS))，
/// 既不会 O(m²n²) 卡顿，也不会把不相干的行误标为「修改」。
fn pair_block_banded(
    lbuf: &[u16],
    loff: &[u32],
    rbuf: &[u16],
    roff: &[u32],
    alo: usize,
    ahi: usize,
    blo: usize,
    bhi: usize,
    similarity: i32,
    pairs: &mut Vec<(i32, i32)>,
    sc: &mut PairScratch,
) {
    let m = ahi - alo;
    let n = bhi - blo;
    if m == 0 || n == 0 {
        return;
    }
    if m.saturating_mul(n) <= PAIR_MAX_CELLS {
        pair_block_dp(lbuf, loff, rbuf, roff, alo, ahi, blo, bhi, similarity, pairs, sc);
        return;
    }
    let cells = (m as u128) * (n as u128);
    let steps = (((cells + PAIR_MAX_CELLS as u128 - 1) / PAIR_MAX_CELLS as u128) as f64)
        .sqrt()
        .ceil() as usize;
    let steps = steps.max(2);
    for rs in 0..steps {
        let ra = alo + (rs * m) / steps;
        let rb = alo + ((rs + 1) * m) / steps;
        let cs_lo = rs.saturating_sub(1);
        let cs_hi = (rs + 1).min(steps - 1);
        for cs in cs_lo..=cs_hi {
            let ca = blo + (cs * n) / steps;
            let cb = blo + ((cs + 1) * n) / steps;
            pair_block_dp(lbuf, loff, rbuf, roff, ra, rb, ca, cb, similarity, pairs, sc);
        }
    }
    pairs.sort_unstable();
}

/// 递归区间配对：公共前后缀 + 唯一锚点 LIS 切分 + 带状相似度 DP。
#[allow(clippy::too_many_arguments)]
fn pair_range_v2(
    lbuf: &[u16],
    loff: &[u32],
    rbuf: &[u16],
    roff: &[u32],
    ak: &Keys,
    bk: &Keys,
    ah: &[u64],
    bh: &[u64],
    mut alo: usize,
    ahi: usize,
    mut blo: usize,
    bhi: usize,
    similarity: i32,
    pairs: &mut Vec<(i32, i32)>,
    sc: &mut PairScratch,
) {
    // 1. 归一化键相同的公共前缀
    while alo < ahi && blo < bhi && ak.eq(alo, bk, blo) {
        pairs.push((alo as i32, blo as i32));
        alo += 1;
        blo += 1;
    }
    // 2. 公共后缀（延后到 recursion 末尾输出以保持顺序）
    let mut suffix = 0usize;
    while alo < ahi - suffix
        && blo < bhi - suffix
        && ak.eq(ahi - 1 - suffix, bk, bhi - 1 - suffix)
    {
        suffix += 1;
    }
    let aend = ahi - suffix;
    let bend = bhi - suffix;

    if alo < aend || blo < bend {
        let anchors = find_anchors(ak, ah, alo, aend, bk, bh, blo, bend);
        let mut pa = alo;
        let mut pb = blo;
        for &(ai, bi) in anchors.iter() {
            if pa < ai || pb < bi {
                pair_block_banded(lbuf, loff, rbuf, roff, pa, ai, pb, bi, similarity, pairs, sc);
            }
            pairs.push((ai as i32, bi as i32));
            pa = ai + 1;
            pb = bi + 1;
        }
        if pa < aend || pb < bend {
            pair_block_banded(lbuf, loff, rbuf, roff, pa, aend, pb, bend, similarity, pairs, sc);
        }
    }
    for k in (0..suffix).rev() {
        pairs.push(((aend + k) as i32, (bend + k) as i32));
    }
}

/// 保证配对一对一且严格递增（保序不交叉）。
fn enforce_one_to_one(pairs: &mut Vec<(i32, i32)>) {
    pairs.sort_unstable();
    let mut last_l = -1i32;
    let mut last_r = -1i32;
    pairs.retain(|&(l, r)| {
        if l > last_l && r > last_r {
            last_l = l;
            last_r = r;
            true
        } else {
            false
        }
    });
}

/// 相似度加权行配对的 v2 内核：`pp_pair_lines` 的语义等价升级版。
///
/// 与 v1 的区别：
/// - 归一化在 Rust 侧一次完成（flags 与 `pp_diff_lines` 一致），消除调用方重复 `_normKey`；
/// - 大块不再按位置无条件硬配，而是「唯一锚点切分 + 对角带 DP」，严格保留相似度阈值；
/// - 严格保序、不交叉。
///
/// 输入行编码同 `pp_pair_lines`；输出 `[left0, right0, ...]`，返回值 = 配对数，
/// -1 = 输入非法，-2 = 输出缓冲区不足。
#[no_mangle]
pub extern "C" fn pp_pair_lines_v2(
    left_ptr: *const u8,
    left_len: usize,
    right_ptr: *const u8,
    right_len: usize,
    flags: i32,
    similarity: i32,
    out_ptr: *mut i32,
    out_capacity: usize,
) -> i32 {
    if (left_ptr.is_null() && left_len > 0) || (right_ptr.is_null() && right_len > 0) {
        return -1;
    }
    if similarity <= 0 {
        return -1;
    }
    let left_buf: &[u8] = if left_len == 0 {
        &[]
    } else {
        unsafe { slice::from_raw_parts(left_ptr, left_len) }
    };
    let right_buf: &[u8] = if right_len == 0 {
        &[]
    } else {
        unsafe { slice::from_raw_parts(right_ptr, right_len) }
    };
    let lefts = match parse_lines(left_buf) {
        Some(v) => v,
        None => return -1,
    };
    let rights = match parse_lines(right_buf) {
        Some(v) => v,
        None => return -1,
    };
    let m = lefts.len();
    let n = rights.len();
    if m == 0 || n == 0 {
        return 0;
    }
    let ak = Keys::build(&lefts, flags);
    let bk = Keys::build(&rights, flags);
    let ah: Vec<u64> = (0..m).map(|i| fnv1a(ak.get(i))).collect();
    let bh: Vec<u64> = (0..n).map(|i| fnv1a(bk.get(i))).collect();
    let (lbuf, loff) = flatten_utf16(&lefts);
    let (rbuf, roff) = flatten_utf16(&rights);
    let mut pairs: Vec<(i32, i32)> = Vec::new();
    let mut sc = PairScratch::default();
    pair_range_v2(
        &lbuf, &loff, &rbuf, &roff, &ak, &bk, &ah, &bh, 0, m, 0, n, similarity, &mut pairs, &mut sc,
    );
    // 相邻对角带可能对同一行给出不同候选：按 (left, right) 字典序贪心，
    // 只保留严格递增的配对，保证「一对一 + 保序不交叉」。
    pairs.sort_unstable();
    enforce_one_to_one(&mut pairs);
    let triples = pairs.len() * 2;
    if triples > out_capacity || out_ptr.is_null() {
        return -2;
    }
    unsafe {
        let dst = slice::from_raw_parts_mut(out_ptr, triples);
        for (idx, (l, r)) in pairs.iter().enumerate() {
            dst[idx * 2] = *l;
            dst[idx * 2 + 1] = *r;
        }
    }
    pairs.len() as i32
}

/// 字符级 LCS 回溯（与 Dart `text_diff.dart` 的 `diffChars` 逐条等价）。
///
/// 输入是 UTF-16 code units（Dart `String.codeUnits`），与 Dart 的 substring 下标一致。
/// 输出布局（i32 数组）：
///   `out[0]` = 左侧区间个数 L；`out[1..1+2L]` = `(start, end)` 半开区间；
///   紧接 `out[1+2L]` = 右侧区间个数 R；其后 `2R` 个 i32 为右侧区间。
/// 返回写入的 i32 总数（≥2）；-1 = 输入非法；-2 = 输出容量不足。
#[no_mangle]
pub extern "C" fn pp_diff_chars(
    a_ptr: *const u16,
    a_len: usize,
    b_ptr: *const u16,
    b_len: usize,
    out_ptr: *mut i32,
    out_capacity: usize,
) -> i32 {
    if (a_ptr.is_null() && a_len > 0) || (b_ptr.is_null() && b_len > 0) {
        return -1;
    }
    let a: &[u16] = if a_len == 0 {
        &[]
    } else {
        unsafe { slice::from_raw_parts(a_ptr, a_len) }
    };
    let b: &[u16] = if b_len == 0 {
        &[]
    } else {
        unsafe { slice::from_raw_parts(b_ptr, b_len) }
    };
    let m = a.len();
    let n = b.len();

    let (left, right): (Vec<(i32, i32)>, Vec<(i32, i32)>) = if a == b {
        (Vec::new(), Vec::new())
    } else {
        // 1) 剥公共前缀 / 后缀：改一个字符的行能砍掉九成以上 DP 单元格。
        let max_affix = m.min(n);
        let mut pre = 0usize;
        while pre < max_affix && a[pre] == b[pre] {
            pre += 1;
        }
        let mut suf = 0usize;
        while suf < max_affix - pre && a[m - 1 - suf] == b[n - 1 - suf] {
            suf += 1;
        }
        let am = m - pre - suf;
        let bn = n - pre - suf;
        if am == 0 || bn == 0 || am * bn > DIFF_CHARS_MAX_CELLS {
            // 一侧中段为空（纯增/纯删）或中段太大：整段替换。
            (
                if am > 0 { vec![(pre as i32, (pre + am) as i32)] } else { Vec::new() },
                if bn > 0 { vec![(pre as i32, (pre + bn) as i32)] } else { Vec::new() },
            )
        } else {
            // 2) 扁平 DP（u16：LCS ≤ min(am, bn) ≤ 4000）+ 去边界检查的内层循环（行缓冲法）。
            //    每行只保留上一个值 left_v，省掉一次随机读（与 `similarity_score` 同款写法）。
            let stride = bn + 1;
            let mut dp: Vec<u16> = vec![0u16; (am + 1) * stride];
            let bpart = &b[pre..pre + bn];
            unsafe {
                let dp_ptr = dp.as_mut_ptr();
                for i in 0..am {
                    let ai = *a.get_unchecked(pre + i);
                    let row = dp_ptr.add((i + 1) * stride);
                    let prev = dp_ptr.add(i * stride);
                    *row = 0;
                    let mut left_v: u16 = 0;
                    for j in 0..bn {
                        let v = if ai == *bpart.get_unchecked(j) {
                            *prev.add(j) + 1
                        } else {
                            let up = *prev.add(j + 1);
                            if up >= left_v { up } else { left_v }
                        };
                        *row.add(j + 1) = v;
                        left_v = v;
                    }
                }
            }
            // 3) 回溯（与 Dart 的分支顺序一致，结果逐条相同）。
            let mut left_pos: Vec<i32> = Vec::new();
            let mut right_pos: Vec<i32> = Vec::new();
            let mut i = am;
            let mut j = bn;
            while i > 0 && j > 0 {
                if a[pre + i - 1] == b[pre + j - 1] {
                    i -= 1;
                    j -= 1;
                } else if dp[(i - 1) * stride + j] >= dp[i * stride + j - 1] {
                    left_pos.push((pre + i - 1) as i32);
                    i -= 1;
                } else {
                    right_pos.push((pre + j - 1) as i32);
                    j -= 1;
                }
            }
            while i > 0 {
                left_pos.push((pre + i - 1) as i32);
                i -= 1;
            }
            while j > 0 {
                right_pos.push((pre + j - 1) as i32);
                j -= 1;
            }
            (merge_ranges(left_pos), merge_ranges(right_pos))
        }
    };

    let need = 2 + 2 * left.len() + 2 * right.len();
    if out_capacity < need || out_ptr.is_null() {
        return -2;
    }
    let out = unsafe { slice::from_raw_parts_mut(out_ptr, need) };
    let mut p = 0usize;
    out[p] = left.len() as i32;
    p += 1;
    for (s, e) in &left {
        out[p] = *s;
        out[p + 1] = *e;
        p += 2;
    }
    out[p] = right.len() as i32;
    p += 1;
    for (s, e) in &right {
        out[p] = *s;
        out[p + 1] = *e;
        p += 2;
    }
    need as i32
}

/// 把位置列表合并成连续半开区间 `(start, end)`（与 Dart `_mergeAdjacent` 一致）。
fn merge_ranges(mut positions: Vec<i32>) -> Vec<(i32, i32)> {
    positions.sort_unstable();
    let mut ranges: Vec<(i32, i32)> = Vec::new();
    if let Some(&first) = positions.first() {
        let mut start = first;
        let mut prev = first;
        for &p in &positions[1..] {
            if p == prev + 1 {
                prev = p;
            } else {
                ranges.push((start, prev + 1));
                start = p;
                prev = p;
            }
        }
        ranges.push((start, prev + 1));
    }
    ranges
}


// ---------- 行级 Patience Diff（与 Dart `diffLines` 的算法主体逐条等价）----------

/// `pp_diff_lines` 的 flags 位（与 Dart 侧 `_diffFlags` 对应）。
const DIFF_FLAG_IGNORE_CASE: i32 = 1;
const DIFF_FLAG_IGNORE_WS: i32 = 2;
const DIFF_FLAG_IGNORE_TRAILING_WS: i32 = 4;
const DIFF_FLAG_IGNORE_BLANK: i32 = 8;
const DIFF_FLAG_IGNORE_COMMENTS: i32 = 16;
const DIFF_FLAG_IGNORE_NUMBERS: i32 = 32;
/// 非 Dart 位：强制走「全 BOM 剥除」的慢路径（Dart 侧只要带了 ignore 开关就走慢路径，
/// 只有「全部开关都关着」才走只剥行首 BOM 的快路径）。带掩码调用时置上这一位，
/// 保证 `ignoreLinePattern` / 忽略区域 的 BOM 语义与它原来那套 Dart 实现逐条一致。
const DIFF_FLAG_ALL_BOM: i32 = 64;
/// 影响「键内容」的全部标志位（快路径的判定依据）。
const DIFF_FLAG_FAST_MASK: i32 = 0x3F | DIFF_FLAG_ALL_BOM;
/// 与 Dart 侧 `_lookahead` 一致。
const LOOKAHEAD: usize = 4;

/// Dart `String.trim()` / RegExp `\s` 认的空白（ECMAScript WhiteSpace + LineTerminator + BOM）。
#[inline]
fn is_dart_ws(c: char) -> bool {
    c.is_whitespace() || c == '\u{FEFF}'
}

/// 与 Dart `_stripCommentForCompare` 一致（粗略剥注释）。
fn strip_comment_for_compare(s: &str) -> &str {
    let t = s.trim_start_matches(is_dart_ws);
    if t.starts_with("//") || t.starts_with('*') || t.starts_with('#') {
        return "";
    }
    match s.find(" //") {
        Some(i) => &s[..i],
        None => s,
    }
}

/// 归一化比较键（与 Dart `_normKey` 逐条对应），把结果字节追加到 `buf`。
fn push_key(raw: &str, flags: i32, buf: &mut Vec<u8>) {
    // 快速路径：所有忽略开关都关着。Dart 这里只去尾 \r 与行首 BOM。
    if flags & DIFF_FLAG_FAST_MASK == 0 {
        let mut k = raw;
        if k.ends_with('\r') {
            k = &k[..k.len() - 1];
        }
        if let Some(rest) = k.strip_prefix('\u{FEFF}') {
            k = rest;
        }
        buf.extend_from_slice(k.as_bytes());
        return;
    }

    let mut k = raw;
    if k.ends_with('\r') {
        k = &k[..k.len() - 1];
    }

    // 所有 BOM 都去掉（Dart 慢路径里的 replaceAll('\uFEFF', '')）。
    let cleaned;
    if k.contains('\u{FEFF}') {
        cleaned = k.replace('\u{FEFF}', "");
        k = &cleaned;
    }

    // 忽略注释（整行注释当空行；行尾 ` //` 之后丢掉）。
    if flags & DIFF_FLAG_IGNORE_COMMENTS != 0 {
        k = strip_comment_for_compare(k);
        if k.trim_matches(is_dart_ws).is_empty() {
            return;
        }
    }

    // 忽略空白行。
    if flags & DIFF_FLAG_IGNORE_BLANK != 0 && k.trim_matches(is_dart_ws).is_empty() {
        return;
    }

    // 忽略数字：连续数字归一成单个 `#`。
    let numbered;
    if flags & DIFF_FLAG_IGNORE_NUMBERS != 0 {
        let mut out = String::with_capacity(k.len());
        let mut in_digits = false;
        for c in k.chars() {
            if c.is_ascii_digit() {
                if !in_digits {
                    out.push('#');
                    in_digits = true;
                }
            } else {
                in_digits = false;
                out.push(c);
            }
        }
        numbered = out;
        k = &numbered;
    }

    // 忽略空白 / 行尾空白。
    let ws_stripped;
    if flags & DIFF_FLAG_IGNORE_WS != 0 {
        let mut out = String::with_capacity(k.len());
        for c in k.chars() {
            if !is_dart_ws(c) {
                out.push(c);
            }
        }
        ws_stripped = out;
        k = &ws_stripped;
    } else if flags & DIFF_FLAG_IGNORE_TRAILING_WS != 0 {
        ws_stripped = k.trim_end_matches(is_dart_ws).to_string();
        k = &ws_stripped;
    }

    // 忽略大小写。
    if flags & DIFF_FLAG_IGNORE_CASE != 0 {
        for c in k.chars() {
            for lc in c.to_lowercase() {
                let mut tmp = [0u8; 4];
                buf.extend_from_slice(lc.encode_utf8(&mut tmp).as_bytes());
            }
        }
    } else {
        buf.extend_from_slice(k.as_bytes());
    }
}

/// 归一化后的行键集合（扁平字节缓冲 + 偏移表）。
struct Keys {
    buf: Vec<u8>,
    off: Vec<u32>,
}

impl Keys {
    fn build(lines: &[&str], flags: i32) -> Keys {
        Keys::build_masked(lines, flags, None)
    }

    /// [mask] 每行一个字节，非 0 表示「这一行被忽略」（比较键按空串处理）。
    ///
    /// 覆盖 Dart 侧 `_normKey` 的 `ignoreLinePattern` 与「忽略区域」（begin/end）
    /// 两条分支：两者都只做一件事 —— 命中行的键归一成空串，于是两侧同一段模板天然
    /// 配成 equal、只有一侧有时才报增/删。正则匹配只能在 Dart 侧做（Rust 无正则依赖），
    /// 但「之后的行级 Patience Diff + 锚点 + 相似度配对」全部留在内核里跑。
    fn build_masked(lines: &[&str], flags: i32, mask: Option<&[u8]>) -> Keys {
        // 归一化后每行长度与原文同量级（忽略空白 / 注释只会更短），按原文总字节数一次
        // 预留够容量：几万行文件少掉十几次「扩容 + memcpy」。
        let mut buf: Vec<u8> = Vec::with_capacity(lines.iter().map(|s| s.len()).sum());
        let mut off: Vec<u32> = Vec::with_capacity(lines.len() + 1);
        let m = mask.filter(|m| m.len() == lines.len());
        // 有掩码 = 「忽略行正则 / 忽略区域」在用：Dart 那边这些分支一律走 `_normKey` 的
        // 慢路径（行内所有 BOM 都剥掉）。带上这一位，内核的键就与它逐条一致。
        let flags = if m.is_some() { flags | DIFF_FLAG_ALL_BOM } else { flags };
        for (i, s) in lines.iter().enumerate() {
            off.push(buf.len() as u32);
            if let Some(m) = m {
                if m[i] != 0 {
                    continue;
                }
            }
            push_key(s, flags, &mut buf);
        }
        off.push(buf.len() as u32);
        Keys { buf, off }
    }

    #[inline]
    fn get(&self, i: usize) -> &[u8] {
        let s = self.off[i] as usize;
        let e = self.off[i + 1] as usize;
        &self.buf[s..e]
    }

    #[inline]
    fn eq(&self, i: usize, other: &Keys, j: usize) -> bool {
        self.get(i) == other.get(j)
    }
}

#[inline]
fn fnv1a(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in bytes {
        h ^= b as u64;
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h
}

fn longest_increasing_subsequence(cand: Vec<(usize, usize)>) -> Vec<(usize, usize)> {
    let n = cand.len();
    if n == 0 {
        return cand;
    }
    let mut tail: Vec<usize> = Vec::new();
    let mut prev: Vec<i32> = vec![-1; n];
    for i in 0..n {
        let bv = cand[i].1;
        let mut lo = 0usize;
        let mut hi = tail.len();
        while lo < hi {
            let mid = (lo + hi) >> 1;
            if cand[tail[mid]].1 < bv {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if lo > 0 {
            prev[i] = tail[lo - 1] as i32;
        }
        if lo == tail.len() {
            tail.push(i);
        } else {
            tail[lo] = i;
        }
    }
    let mut res: Vec<(usize, usize)> = Vec::with_capacity(tail.len());
    let mut k = *tail.last().unwrap() as i32;
    while k >= 0 {
        res.push(cand[k as usize]);
        k = prev[k as usize];
    }
    res.reverse();
    res
}

/// 锚点表里「这个行键在区间内出现了 ≥2 次」的占位值（合法行号不可能取到 u32::MAX）。
const ANCHOR_MULTI: u32 = u32::MAX;
/// 区间格数不超过它时改用直接扫描（[find_anchors_small]），省掉建哈希表的固定开销。
const ANCHOR_SMALL_CELLS: usize = 64;

/// 在区间内统计「两边各自只出现一次的行键」，返回 `(哈希 → 行号)` 表 + 唯一项个数。
///
/// 一个哈希在区间里出现 ≥2 次时把值写成 [`ANCHOR_MULTI`]（占位），于是「唯一 / 重复」
/// 两种状态共用一个 HashMap：原来 `HashMap + HashSet` 两个容器、每行两次哈希查找，
/// 现在每行只有一次 `entry` 查找，锚点密集的大文件（几十万行）能省下近一半哈希开销。
#[inline(always)]
fn collect_unique(hashes: &[u64], lo: usize, hi: usize) -> (HashMap<u64, u32>, usize) {
    let mut map: HashMap<u64, u32> = HashMap::with_capacity(hi - lo);
    let mut singles = 0usize;
    for i in lo..hi {
        match map.entry(hashes[i]) {
            Entry::Vacant(e) => {
                e.insert(i as u32);
                singles += 1;
            }
            Entry::Occupied(mut e) => {
                let v = e.get_mut();
                if *v != ANCHOR_MULTI {
                    *v = ANCHOR_MULTI;
                    singles -= 1;
                }
            }
        }
    }
    (map, singles)
}

/// 小得离谱的区间（`1×1`、`1×2`…）在行级 diff 里最常见：每个改动块两侧通常只剩一两行，
/// 于是 `find_anchors` 会被上千次地调用在只有一两个格子的区间上。这时「建两张 HashMap
/// + 跑一趟 LIS」的固定开销（每次 5~6 次小分配）比直接扫还贵——两万行、每 10 行改 1 行
/// 的文件，一次 diff 就有 2000 次这种调用。
///
/// 判定条件与哈希版逐条等价：**本侧区间内哈希唯一** + 对侧哈希相同且（用 `Keys::eq`
/// 再确认一次的）内容相同，只在对侧也唯一时才成对。候选天然按 a 升序，只有 0/1 个
/// 候选时连 LIS 都不用跑。
fn find_anchors_small(
    ak: &Keys,
    ah: &[u64],
    alo: usize,
    ahi: usize,
    bk: &Keys,
    bh: &[u64],
    blo: usize,
    bhi: usize,
) -> Vec<(usize, usize)> {
    let mut cand: Vec<(usize, usize)> = Vec::new();
    for i in alo..ahi {
        let hi = ah[i];
        let mut dup_in_a = false;
        for i2 in alo..ahi {
            if i2 != i && ah[i2] == hi {
                dup_in_a = true;
                break;
            }
        }
        if dup_in_a {
            continue;
        }
        let mut hit: usize = 0;
        let mut cnt = 0usize;
        for j in blo..bhi {
            if bh[j] == hi && ak.eq(i, bk, j) {
                cnt += 1;
                hit = j;
                if cnt > 1 {
                    break; // 对侧出现两次：不能当锚点
                }
            }
        }
        if cnt == 1 {
            cand.push((i, hit));
        }
    }
    if cand.len() <= 1 {
        return cand;
    }
    cand.sort_unstable_by_key(|c| c.0);
    longest_increasing_subsequence(cand)
}

/// 在 [alo,ahi) × [blo,bhi) 里找「两边各自唯一且都出现」的锚点，按 aIdx 升序返回（bIdx 由 LIS 保证单调递增）。
fn find_anchors(
    ak: &Keys,
    ah: &[u64],
    alo: usize,
    ahi: usize,
    bk: &Keys,
    bh: &[u64],
    blo: usize,
    bhi: usize,
) -> Vec<(usize, usize)> {
    if alo >= ahi || blo >= bhi {
        return Vec::new();
    }
    if (ahi - alo).saturating_mul(bhi - blo) <= ANCHOR_SMALL_CELLS {
        return find_anchors_small(ak, ah, alo, ahi, bk, bh, blo, bhi);
    }
    find_anchors_hash(ak, ah, alo, ahi, bk, bh, blo, bhi)
}

/// [find_anchors] 的哈希表实现（区间较大时用）：建两张「唯一行键」表再求 LIS。
fn find_anchors_hash(
    ak: &Keys,
    ah: &[u64],
    alo: usize,
    ahi: usize,
    bk: &Keys,
    bh: &[u64],
    blo: usize,
    bhi: usize,
) -> Vec<(usize, usize)> {
    let (a_single, a_cnt) = collect_unique(ah, alo, ahi);
    let (b_single, b_cnt) = collect_unique(bh, blo, bhi);
    let from_a = a_cnt <= b_cnt;
    let (small, large) = if from_a { (&a_single, &b_single) } else { (&b_single, &a_single) };
    let mut cand: Vec<(usize, usize)> = Vec::with_capacity(small.len().min(64));
    for (&h, &idx) in small.iter() {
        if idx == ANCHOR_MULTI {
            continue;
        }
        let Some(&lidx) = large.get(&h) else { continue };
        if lidx == ANCHOR_MULTI {
            continue;
        }
        let (ai, bi) = if from_a {
            (idx as usize, lidx as usize)
        } else {
            (lidx as usize, idx as usize)
        };
        if !ak.eq(ai, bk, bi) {
            continue;
        }
        cand.push((ai, bi));
    }
    if cand.is_empty() {
        return cand;
    }
    cand.sort_unstable_by_key(|c| c.0);
    longest_increasing_subsequence(cand)
}

fn emit_equal(out: &mut Vec<i32>, ai: usize, bi: usize) {
    out.push(0);
    out.push(ai as i32);
    out.push(bi as i32);
}

fn lookahead_diff(
    ak: &Keys,
    bk: &Keys,
    mut i: usize,
    ahi: usize,
    mut j: usize,
    bhi: usize,
    out: &mut Vec<i32>,
) {
    const INF: i32 = 1 << 30;
    while i < ahi && j < bhi {
        if ak.eq(i, bk, j) {
            emit_equal(out, i, j);
            i += 1;
            j += 1;
            continue;
        }
        let mut best_di: i32 = -1;
        let mut best_dj: i32 = -1;
        let mut best_sum: i32 = INF;
        let mut sum = 1usize;
        while sum <= LOOKAHEAD * 2 && (sum as i32) < best_sum {
            let mut di = 0usize;
            while di <= sum {
                let dj = sum - di;
                if di <= LOOKAHEAD && dj <= LOOKAHEAD {
                    let ii = i + di;
                    let jj = j + dj;
                    if ii < ahi && jj < bhi && ak.eq(ii, bk, jj) {
                        best_di = di as i32;
                        best_dj = dj as i32;
                        best_sum = sum as i32;
                        break;
                    }
                }
                di += 1;
            }
            sum += 1;
        }
        if best_di >= 0 {
            for _ in 0..best_di {
                out.extend_from_slice(&[2, i as i32, -1]);
                i += 1;
            }
            for _ in 0..best_dj {
                out.extend_from_slice(&[1, -1, j as i32]);
                j += 1;
            }
        } else {
            out.extend_from_slice(&[2, i as i32, -1]);
            out.extend_from_slice(&[1, -1, j as i32]);
            i += 1;
            j += 1;
        }
    }
    while i < ahi {
        out.extend_from_slice(&[2, i as i32, -1]);
        i += 1;
    }
    while j < bhi {
        out.extend_from_slice(&[1, -1, j as i32]);
        j += 1;
    }
}

enum Task {
    Range(usize, usize, usize, usize),
    Equal(usize, usize),
}

fn diff_range_range(ak: &Keys, ah: &[u64], bk: &Keys, bh: &[u64], out: &mut Vec<i32>) {
    let mut stack: Vec<Task> = vec![Task::Range(0, ak.off.len() - 1, 0, bk.off.len() - 1)];
    while let Some(task) = stack.pop() {
        match task {
            Task::Equal(ai, bi) => emit_equal(out, ai, bi),
            Task::Range(mut alo, ahi, mut blo, bhi) => {
                // 1. 公共前缀
                while alo < ahi && blo < bhi && ak.eq(alo, bk, blo) {
                    emit_equal(out, alo, blo);
                    alo += 1;
                    blo += 1;
                }
                // 2. 公共后缀（先记长度，最后 emit）
                let mut suffix = 0usize;
                while alo < ahi - suffix && blo < bhi - suffix && ak.eq(ahi - 1 - suffix, bk, bhi - 1 - suffix) {
                    suffix += 1;
                }
                let aend = ahi - suffix;
                let bend = bhi - suffix;

                // 后缀要在中间段之后 emit：先压栈（LIFO 最后处理）
                for k in (0..suffix).rev() {
                    stack.push(Task::Equal(aend + k, bend + k));
                }

                // 3. 中间段：找锚点切分
                if alo < aend || blo < bend {
                    let anchors = find_anchors(ak, ah, alo, aend, bk, bh, blo, bend);
                    if anchors.is_empty() {
                        lookahead_diff(ak, bk, alo, aend, blo, bend, out);
                    } else {
                        let mut tasks: Vec<Task> = Vec::with_capacity(anchors.len() * 2 + 1);
                        let mut pa = alo;
                        let mut pb = blo;
                        for &(ai, bi) in anchors.iter() {
                            if pa < ai || pb < bi {
                                tasks.push(Task::Range(pa, ai, pb, bi));
                            }
                            tasks.push(Task::Equal(ai, bi));
                            pa = ai + 1;
                            pb = bi + 1;
                        }
                        if pa < aend || pb < bend {
                            tasks.push(Task::Range(pa, aend, pb, bend));
                        }
                        for t in tasks.into_iter().rev() {
                            stack.push(t);
                        }
                    }
                }
            }
        }
    }
}

/// 行级 diff（Patience Diff + lookahead 兜底，与 Dart `diffLines` 的算法主体等价）。
///
/// ```
/// pp_diff_lines(left, left_len, right, right_len, flags,
///               mask_left, mask_left_len, mask_right, mask_right_len,
///               out, out_capacity)
/// ```
///
/// 输出为三元组 `[type, aIdx, bIdx]`：type 0 = equal、1 = insert、2 = delete；
/// 缺失的一侧为 -1。返回写入的三元组个数；-1 = 输入非法；-2 = 输出容量不足。
/// `flags` 见 `DIFF_FLAG_*`。
///
/// `mask_*`（可空，长度 0 = 无掩码）每行一个字节，非 0 = 「忽略这一行」：比较键当空串。
/// 这是 Dart `ignoreLinePattern` / 忽略区域（begin/end）两条分支的内核侧入口 —— 正则匹配
/// 留在 Dart（Rust 无正则依赖），行键归一化之后的 Patience Diff / 锚点 / LIS / 相似度配对
/// 全在内核里跑，不再整段回退 Dart。掩码长度与行数不符时按「无掩码」处理（不报错，
/// 免得 Dart 侧因为一次参数笔误把内核永久标记为失败）。
#[no_mangle]
pub extern "C" fn pp_diff_lines(
    left_ptr: *const u8,
    left_len: usize,
    right_ptr: *const u8,
    right_len: usize,
    flags: i32,
    mask_left_ptr: *const u8,
    mask_left_len: usize,
    mask_right_ptr: *const u8,
    mask_right_len: usize,
    out_ptr: *mut i32,
    out_capacity: usize,
) -> i32 {
    if (left_ptr.is_null() && left_len > 0) || (right_ptr.is_null() && right_len > 0) {
        return -1;
    }
    let left_buf: &[u8] = if left_len == 0 {
        &[]
    } else {
        unsafe { slice::from_raw_parts(left_ptr, left_len) }
    };
    let right_buf: &[u8] = if right_len == 0 {
        &[]
    } else {
        unsafe { slice::from_raw_parts(right_ptr, right_len) }
    };
    let mask_a: Option<&[u8]> = if mask_left_len == 0 {
        None
    } else if mask_left_ptr.is_null() {
        return -1;
    } else {
        Some(unsafe { slice::from_raw_parts(mask_left_ptr, mask_left_len) })
    };
    let mask_b: Option<&[u8]> = if mask_right_len == 0 {
        None
    } else if mask_right_ptr.is_null() {
        return -1;
    } else {
        Some(unsafe { slice::from_raw_parts(mask_right_ptr, mask_right_len) })
    };
    let a = match parse_lines(left_buf) {
        Some(v) => v,
        None => return -1,
    };
    let b = match parse_lines(right_buf) {
        Some(v) => v,
        None => return -1,
    };

    let ak = Keys::build_masked(&a, flags, mask_a);
    let bk = Keys::build_masked(&b, flags, mask_b);
    let ah: Vec<u64> = (0..a.len()).map(|i| fnv1a(ak.get(i))).collect();
    let bh: Vec<u64> = (0..b.len()).map(|i| fnv1a(bk.get(i))).collect();

    let mut out: Vec<i32> = Vec::with_capacity((a.len() + b.len()) * 3);
    diff_range_range(&ak, &ah, &bk, &bh, &mut out);

    let triples = out.len() / 3;
    if triples > out_capacity || out_ptr.is_null() {
        return -2;
    }
    unsafe {
        let dst = slice::from_raw_parts_mut(out_ptr, out.len());
        dst.copy_from_slice(&out);
    }
    triples as i32
}


// ---------------------------------------------------------------------------
// v1.4：HPACK 静态 Huffman 解码（RFC 7541 附录 B）
// ---------------------------------------------------------------------------

/// HPACK 静态 Huffman 表（RFC 7541 附录 B）：下标 = 符号（0..256，256 = EOS），
/// 值为 `(码字, 位数)`。与 Dart `huffman_table.dart` 的 `_codeWords` 逐条一致。
const HPACK_HUFFMAN: [(u32, u8); 257] = [
    (0x1ff8, 13), (0x7fffd8, 23), (0xfffffe2, 28), (0xfffffe3, 28),
    (0xfffffe4, 28), (0xfffffe5, 28), (0xfffffe6, 28), (0xfffffe7, 28),
    (0xfffffe8, 28), (0xffffea, 24), (0x3ffffffc, 30), (0xfffffe9, 28),
    (0xfffffea, 28), (0x3ffffffd, 30), (0xfffffeb, 28), (0xfffffec, 28),
    (0xfffffed, 28), (0xfffffee, 28), (0xfffffef, 28), (0xffffff0, 28),
    (0xffffff1, 28), (0xffffff2, 28), (0x3ffffffe, 30), (0xffffff3, 28),
    (0xffffff4, 28), (0xffffff5, 28), (0xffffff6, 28), (0xffffff7, 28),
    (0xffffff8, 28), (0xffffff9, 28), (0xffffffa, 28), (0xffffffb, 28),
    (0x14, 6), (0x3f8, 10), (0x3f9, 10), (0xffa, 12),
    (0x1ff9, 13), (0x15, 6), (0xf8, 8), (0x7fa, 11),
    (0x3fa, 10), (0x3fb, 10), (0xf9, 8), (0x7fb, 11),
    (0xfa, 8), (0x16, 6), (0x17, 6), (0x18, 6),
    (0x0, 5), (0x1, 5), (0x2, 5), (0x19, 6),
    (0x1a, 6), (0x1b, 6), (0x1c, 6), (0x1d, 6),
    (0x1e, 6), (0x1f, 6), (0x5c, 7), (0xfb, 8),
    (0x7ffc, 15), (0x20, 6), (0xffb, 12), (0x3fc, 10),
    (0x1ffa, 13), (0x21, 6), (0x5d, 7), (0x5e, 7),
    (0x5f, 7), (0x60, 7), (0x61, 7), (0x62, 7),
    (0x63, 7), (0x64, 7), (0x65, 7), (0x66, 7),
    (0x67, 7), (0x68, 7), (0x69, 7), (0x6a, 7),
    (0x6b, 7), (0x6c, 7), (0x6d, 7), (0x6e, 7),
    (0x6f, 7), (0x70, 7), (0x71, 7), (0x72, 7),
    (0xfc, 8), (0x73, 7), (0xfd, 8), (0x1ffb, 13),
    (0x7fff0, 19), (0x1ffc, 13), (0x3ffc, 14), (0x22, 6),
    (0x7ffd, 15), (0x3, 5), (0x23, 6), (0x4, 5),
    (0x24, 6), (0x5, 5), (0x25, 6), (0x26, 6),
    (0x27, 6), (0x6, 5), (0x74, 7), (0x75, 7),
    (0x28, 6), (0x29, 6), (0x2a, 6), (0x7, 5),
    (0x2b, 6), (0x76, 7), (0x2c, 6), (0x8, 5),
    (0x9, 5), (0x2d, 6), (0x77, 7), (0x78, 7),
    (0x79, 7), (0x7a, 7), (0x7b, 7), (0x7ffe, 15),
    (0x7fc, 11), (0x3ffd, 14), (0x1ffd, 13), (0xffffffc, 28),
    (0xfffe6, 20), (0x3fffd2, 22), (0xfffe7, 20), (0xfffe8, 20),
    (0x3fffd3, 22), (0x3fffd4, 22), (0x3fffd5, 22), (0x7fffd9, 23),
    (0x3fffd6, 22), (0x7fffda, 23), (0x7fffdb, 23), (0x7fffdc, 23),
    (0x7fffdd, 23), (0x7fffde, 23), (0xffffeb, 24), (0x7fffdf, 23),
    (0xffffec, 24), (0xffffed, 24), (0x3fffd7, 22), (0x7fffe0, 23),
    (0xffffee, 24), (0x7fffe1, 23), (0x7fffe2, 23), (0x7fffe3, 23),
    (0x7fffe4, 23), (0x1fffdc, 21), (0x3fffd8, 22), (0x7fffe5, 23),
    (0x3fffd9, 22), (0x7fffe6, 23), (0x7fffe7, 23), (0xffffef, 24),
    (0x3fffda, 22), (0x1fffdd, 21), (0xfffe9, 20), (0x3fffdb, 22),
    (0x3fffdc, 22), (0x7fffe8, 23), (0x7fffe9, 23), (0x1fffde, 21),
    (0x7fffea, 23), (0x3fffdd, 22), (0x3fffde, 22), (0xfffff0, 24),
    (0x1fffdf, 21), (0x3fffdf, 22), (0x7fffeb, 23), (0x7fffec, 23),
    (0x1fffe0, 21), (0x1fffe1, 21), (0x3fffe0, 22), (0x1fffe2, 21),
    (0x7fffed, 23), (0x3fffe1, 22), (0x7fffee, 23), (0x7fffef, 23),
    (0xfffea, 20), (0x3fffe2, 22), (0x3fffe3, 22), (0x3fffe4, 22),
    (0x7ffff0, 23), (0x3fffe5, 22), (0x3fffe6, 22), (0x7ffff1, 23),
    (0x3ffffe0, 26), (0x3ffffe1, 26), (0xfffeb, 20), (0x7fff1, 19),
    (0x3fffe7, 22), (0x7ffff2, 23), (0x3fffe8, 22), (0x1ffffec, 25),
    (0x3ffffe2, 26), (0x3ffffe3, 26), (0x3ffffe4, 26), (0x7ffffde, 27),
    (0x7ffffdf, 27), (0x3ffffe5, 26), (0xfffff1, 24), (0x1ffffed, 25),
    (0x7fff2, 19), (0x1fffe3, 21), (0x3ffffe6, 26), (0x7ffffe0, 27),
    (0x7ffffe1, 27), (0x3ffffe7, 26), (0x7ffffe2, 27), (0xfffff2, 24),
    (0x1fffe4, 21), (0x1fffe5, 21), (0x3ffffe8, 26), (0x3ffffe9, 26),
    (0xffffffd, 28), (0x7ffffe3, 27), (0x7ffffe4, 27), (0x7ffffe5, 27),
    (0xfffec, 20), (0xfffff3, 24), (0xfffed, 20), (0x1fffe6, 21),
    (0x3fffe9, 22), (0x1fffe7, 21), (0x1fffe8, 21), (0x7ffff3, 23),
    (0x3fffea, 22), (0x3fffeb, 22), (0x1ffffee, 25), (0x1ffffef, 25),
    (0xfffff4, 24), (0xfffff5, 24), (0x3ffffea, 26), (0x7ffff4, 23),
    (0x3ffffeb, 26), (0x7ffffe6, 27), (0x3ffffec, 26), (0x3ffffed, 26),
    (0x7ffffe7, 27), (0x7ffffe8, 27), (0x7ffffe9, 27), (0x7ffffea, 27),
    (0x7ffffeb, 27), (0xffffffe, 28), (0x7ffffec, 27), (0x7ffffed, 27),
    (0x7ffffee, 27), (0x7ffffef, 27), (0x7fffff0, 27), (0x3ffffee, 26),
    (0x3fffffff, 30),
];

#[derive(Clone, Copy)]
struct HuffNode {
    left: i16,
    right: i16,
    value: i16,
}

/// 解码树（惰性构建一次，之后只读）。节点数 ≤ 513。
fn huffman_tree() -> &'static Vec<HuffNode> {
    static TREE: OnceLock<Vec<HuffNode>> = OnceLock::new();
    TREE.get_or_init(|| {
        let mut nodes = vec![HuffNode { left: -1, right: -1, value: -1 }];
        for (sym, &(code, bits)) in HPACK_HUFFMAN.iter().enumerate() {
            let mut cur = 0usize;
            let mut b = bits as i32 - 1;
            while b >= 0 {
                let bit = (code >> b) & 1;
                let next = if bit == 1 { nodes[cur].right } else { nodes[cur].left };
                cur = if next < 0 {
                    nodes.push(HuffNode { left: -1, right: -1, value: -1 });
                    let idx = (nodes.len() - 1) as i16;
                    if bit == 1 {
                        nodes[cur].right = idx;
                    } else {
                        nodes[cur].left = idx;
                    }
                    idx as usize
                } else {
                    next as usize
                };
                b -= 1;
            }
            nodes[cur].value = sym as i16;
        }
        nodes
    })
}

/// 解码 HPACK Huffman 编码的字节串（与 Dart `HuffmanDecoder.decode` 逐条等价）。
///
/// 返回写入 `out` 的字节数；-1 = 出现整个 EOS 编码；-2 = 输出缓冲区不足（调用方应加大缓冲区重试）；
/// -3 = 尾部残留编码超过 7 位；-4 = 尾部填充不是全 1；-5 = 参数非法。
#[no_mangle]
pub extern "C" fn pp_hpack_huffman_decode(
    input_ptr: *const u8,
    in_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
) -> i32 {
    if (input_ptr.is_null() && in_len > 0) || (out_ptr.is_null() && out_cap > 0) {
        return -5;
    }
    let data: &[u8] = if in_len == 0 {
        &[]
    } else {
        unsafe { slice::from_raw_parts(input_ptr, in_len) }
    };
    let nodes = huffman_tree();
    let mut cur = 0usize;
    let mut depth: u32 = 0;
    let mut w = 0usize;
    for &byte in data {
        let mut shift = 7i32;
        while shift >= 0 {
            let bit = (byte >> shift) & 1;
            let next = if bit == 1 { nodes[cur].right } else { nodes[cur].left };
            if next < 0 {
                return -4;
            }
            cur = next as usize;
            depth += 1;
            let v = nodes[cur].value;
            if v >= 0 {
                if v == 256 {
                    return -1;
                }
                if w >= out_cap {
                    return -2;
                }
                unsafe { *out_ptr.add(w) = v as u8 };
                w += 1;
                cur = 0;
                depth = 0;
            }
            shift -= 1;
        }
    }
    if cur != 0 {
        if depth > 7 {
            return -3;
        }
        let mut n = cur;
        while nodes[n].right >= 0 {
            n = nodes[n].right as usize;
        }
        if nodes[n].value != 256 {
            return -4;
        }
    }
    w as i32
}


// ---------------------------------------------------------------------------
// v1.5：WebSocket 客户端帧解掩码（RFC 6455 §5.3）
// ---------------------------------------------------------------------------

/// 对 WebSocket 载荷做掩码 XOR：`out[i] = input[i] ^ key_bytes[i & 3]`。
///
/// `masking_key` 按网络字节序（大端）拆成 4 个密钥字节——与 Dart 侧
/// `(maskingKey >> ((3 - i % 4) * 8)) & 0xff` 一致。`out` 不能与 `input` 重叠。
/// 返回 0 表示成功；-1 = 参数非法。
#[no_mangle]
pub extern "C" fn pp_ws_unmask(input_ptr: *const u8, len: usize, masking_key: u32, out_ptr: *mut u8) -> i32 {
    if (input_ptr.is_null() && len > 0) || (out_ptr.is_null() && len > 0) {
        return -1;
    }
    if len == 0 {
        return 0;
    }
    let input = unsafe { slice::from_raw_parts(input_ptr, len) };
    let out = unsafe { slice::from_raw_parts_mut(out_ptr, len) };
    let k = [
        (masking_key >> 24) as u8,
        (masking_key >> 16) as u8,
        (masking_key >> 8) as u8,
        masking_key as u8,
    ];
    let mut i = 0usize;
    let n4 = len - (len & 3);
    while i < n4 {
        out[i] = input[i] ^ k[0];
        out[i + 1] = input[i + 1] ^ k[1];
        out[i + 2] = input[i + 2] ^ k[2];
        out[i + 3] = input[i + 3] ^ k[3];
        i += 4;
    }
    while i < len {
        out[i] = input[i] ^ k[i & 3];
        i += 1;
    }
    0
}



// ---- v1.6：纯 Rust 哈希（MD5/SHA-1/SHA-256/SHA-512）与 CRC32 ----
// 不引入任何第三方 crate（保持离线可构建），常量由高精度生成后写死，Dart 单测用 crypto 包对拍。

const MD5_K: [u32; 64] = [
    0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee,
    0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
    0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be,
    0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
    0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa,
    0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
    0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed,
    0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
    0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c,
    0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
    0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05,
    0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
    0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039,
    0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
    0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1,
    0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
];
const MD5_S: [u32; 64] = [
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
    5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
    4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
    6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
];

fn md5_digest(data: &[u8]) -> [u8; 16] {
    let mut h: [u32; 4] = [0x6745_2301, 0xefcd_ab89, 0x98ba_dcfe, 0x1032_5476];
    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut msg = Vec::with_capacity(data.len() + 72);
    msg.extend_from_slice(data);
    msg.push(0x80);
    while msg.len() % 64 != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_le_bytes());
    for chunk in msg.chunks_exact(64) {
        let mut m = [0u32; 16];
        for i in 0..16 {
            m[i] = u32::from_le_bytes([chunk[i * 4], chunk[i * 4 + 1], chunk[i * 4 + 2], chunk[i * 4 + 3]]);
        }
        let (mut a, mut b, mut c, mut d) = (h[0], h[1], h[2], h[3]);
        for i in 0..64 {
            let (f, g) = match i {
                0..=15 => ((b & c) | (!b & d), i),
                16..=31 => ((d & b) | (!d & c), (5 * i + 1) % 16),
                32..=47 => (b ^ c ^ d, (3 * i + 5) % 16),
                _ => (c ^ (b | !d), (7 * i) % 16),
            };
            let t = f.wrapping_add(a).wrapping_add(MD5_K[i]).wrapping_add(m[g]);
            a = d;
            d = c;
            c = b;
            b = b.wrapping_add(t.rotate_left(MD5_S[i]));
        }
        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
    }
    let mut out = [0u8; 16];
    for i in 0..4 {
        out[i * 4..i * 4 + 4].copy_from_slice(&h[i].to_le_bytes());
    }
    out
}

fn sha1_digest(data: &[u8]) -> [u8; 20] {
    let mut h: [u32; 5] = [0x6745_2301, 0xefcd_ab89, 0x98ba_dcfe, 0x1032_5476, 0xc3d2_e1f0];
    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut msg = Vec::with_capacity(data.len() + 72);
    msg.extend_from_slice(data);
    msg.push(0x80);
    while msg.len() % 64 != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());
    for chunk in msg.chunks_exact(64) {
        let mut w = [0u32; 80];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([chunk[i * 4], chunk[i * 4 + 1], chunk[i * 4 + 2], chunk[i * 4 + 3]]);
        }
        for i in 16..80 {
            w[i] = (w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]).rotate_left(1);
        }
        let (mut a, mut b, mut c, mut d, mut e) = (h[0], h[1], h[2], h[3], h[4]);
        for i in 0..80 {
            let (f, k) = match i {
                0..=19 => ((b & c) | (!b & d), 0x5a82_7999u32),
                20..=39 => (b ^ c ^ d, 0x6ed9_eba1u32),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8f1b_bcdcu32),
                _ => (b ^ c ^ d, 0xca62_c1d6u32),
            };
            let temp = a.rotate_left(5).wrapping_add(f).wrapping_add(e).wrapping_add(k).wrapping_add(w[i]);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = temp;
        }
        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
    }
    let mut out = [0u8; 20];
    for i in 0..5 {
        out[i * 4..i * 4 + 4].copy_from_slice(&h[i].to_be_bytes());
    }
    out
}

const SHA256_K: [u32; 64] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5,
    0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
    0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc,
    0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
    0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3,
    0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5,
    0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
    0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

fn sha256_digest(data: &[u8]) -> [u8; 32] {
    let mut h: [u32; 8] = [
        0x6a09_e667, 0xbb67_ae85, 0x3c6e_f372, 0xa54f_f53a,
        0x510e_527f, 0x9b05_688c, 0x1f83_d9ab, 0x5be0_cd19,
    ];
    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut msg = Vec::with_capacity(data.len() + 72);
    msg.extend_from_slice(data);
    msg.push(0x80);
    while msg.len() % 64 != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());
    for chunk in msg.chunks_exact(64) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([chunk[i * 4], chunk[i * 4 + 1], chunk[i * 4 + 2], chunk[i * 4 + 3]]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16].wrapping_add(s0).wrapping_add(w[i - 7]).wrapping_add(s1);
        }
        let (mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh) =
            (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7]);
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ (!e & g);
            let temp1 = hh.wrapping_add(s1).wrapping_add(ch).wrapping_add(SHA256_K[i]).wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);
            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }
        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }
    let mut out = [0u8; 32];
    for i in 0..8 {
        out[i * 4..i * 4 + 4].copy_from_slice(&h[i].to_be_bytes());
    }
    out
}

const SHA512_K: [u64; 80] = [
    0x00428a2f98d728ae22, 0x007137449123ef65cd,
    0x00b5c0fbcfec4d3b2f, 0x00e9b5dba58189dbbc,
    0x003956c25bf348b538, 0x0059f111f1b605d019,
    0x00923f82a4af194f9b, 0x00ab1c5ed5da6d8118,
    0x00d807aa98a3030242, 0x0012835b0145706fbe,
    0x00243185be4ee4b28c, 0x00550c7dc3d5ffb4e2,
    0x0072be5d74f27b896f, 0x0080deb1fe3b1696b1,
    0x009bdc06a725c71235, 0x00c19bf174cf692694,
    0x00e49b69c19ef14ad2, 0x00efbe4786384f25e3,
    0x000fc19dc68b8cd5b5, 0x00240ca1cc77ac9c65,
    0x002de92c6f592b0275, 0x004a7484aa6ea6e483,
    0x005cb0a9dcbd41fbd4, 0x0076f988da831153b5,
    0x00983e5152ee66dfab, 0x00a831c66d2db43210,
    0x00b00327c898fb213f, 0x00bf597fc7beef0ee4,
    0x00c6e00bf33da88fc2, 0x00d5a79147930aa725,
    0x0006ca6351e003826f, 0x00142929670a0e6e70,
    0x0027b70a8546d22ffc, 0x002e1b21385c26c926,
    0x004d2c6dfc5ac42aed, 0x0053380d139d95b3df,
    0x00650a73548baf63de, 0x00766a0abb3c77b2a8,
    0x0081c2c92e47edaee6, 0x0092722c851482353b,
    0x00a2bfe8a14cf10364, 0x00a81a664bbc423001,
    0x00c24b8b70d0f89791, 0x00c76c51a30654be30,
    0x00d192e819d6ef5218, 0x00d69906245565a910,
    0x00f40e35855771202a, 0x00106aa07032bbd1b8,
    0x0019a4c116b8d2d0c8, 0x001e376c085141ab53,
    0x002748774cdf8eeb99, 0x0034b0bcb5e19b48a8,
    0x00391c0cb3c5c95a63, 0x004ed8aa4ae3418acb,
    0x005b9cca4f7763e373, 0x00682e6ff3d6b2b8a3,
    0x00748f82ee5defb2fc, 0x0078a5636f43172f60,
    0x0084c87814a1f0ab72, 0x008cc702081a6439ec,
    0x0090befffa23631e28, 0x00a4506cebde82bde9,
    0x00bef9a3f7b2c67915, 0x00c67178f2e372532b,
    0x00ca273eceea26619c, 0x00d186b8c721c0c207,
    0x00eada7dd6cde0eb1e, 0x00f57d4f7fee6ed178,
    0x0006f067aa72176fba, 0x000a637dc5a2c898a6,
    0x00113f9804bef90dae, 0x001b710b35131c471b,
    0x0028db77f523047d84, 0x0032caab7b40c72493,
    0x003c9ebe0a15c9bebc, 0x00431d67c49c100d4c,
    0x004cc5d4becb3e42b6, 0x00597f299cfc657e2a,
    0x005fcb6fab3ad6faec, 0x006c44198c4a475817,
];

fn sha512_digest(data: &[u8]) -> [u8; 64] {
    let mut h: [u64; 8] = [
        0x6a09_e667_f3bc_c908, 0xbb67_ae85_84ca_a73b, 0x3c6e_f372_fe94_f82b, 0xa54f_f53a_5f1d_36f1,
        0x510e_527f_ade6_82d1, 0x9b05_688c_2b3e_6c1f, 0x1f83_d9ab_fb41_bd6b, 0x5be0_cd19_137e_2179,
    ];
    let bit_len = (data.len() as u128).wrapping_mul(8);
    let mut msg = Vec::with_capacity(data.len() + 144);
    msg.extend_from_slice(data);
    msg.push(0x80);
    while msg.len() % 128 != 112 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());
    for chunk in msg.chunks_exact(128) {
        let mut w = [0u64; 80];
        for i in 0..16 {
            w[i] = u64::from_be_bytes([
                chunk[i * 8], chunk[i * 8 + 1], chunk[i * 8 + 2], chunk[i * 8 + 3],
                chunk[i * 8 + 4], chunk[i * 8 + 5], chunk[i * 8 + 6], chunk[i * 8 + 7],
            ]);
        }
        for i in 16..80 {
            let s0 = w[i - 15].rotate_right(1) ^ w[i - 15].rotate_right(8) ^ (w[i - 15] >> 7);
            let s1 = w[i - 2].rotate_right(19) ^ w[i - 2].rotate_right(61) ^ (w[i - 2] >> 6);
            w[i] = w[i - 16].wrapping_add(s0).wrapping_add(w[i - 7]).wrapping_add(s1);
        }
        let (mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh) =
            (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7]);
        for i in 0..80 {
            let s1 = e.rotate_right(14) ^ e.rotate_right(18) ^ e.rotate_right(41);
            let ch = (e & f) ^ (!e & g);
            let temp1 = hh.wrapping_add(s1).wrapping_add(ch).wrapping_add(SHA512_K[i]).wrapping_add(w[i]);
            let s0 = a.rotate_right(28) ^ a.rotate_right(34) ^ a.rotate_right(39);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);
            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }
        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }
    let mut out = [0u8; 64];
    for i in 0..8 {
        out[i * 8..i * 8 + 8].copy_from_slice(&h[i].to_be_bytes());
    }
    out
}

fn write_hex(bytes: &[u8], out_ptr: *mut u8) {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let out = unsafe { slice::from_raw_parts_mut(out_ptr, bytes.len() * 2) };
    for (i, &b) in bytes.iter().enumerate() {
        out[i * 2] = HEX[(b >> 4) as usize];
        out[i * 2 + 1] = HEX[(b & 0x0f) as usize];
    }
}

/// 哈希并输出小写十六进制。alg: 1=MD5 2=SHA-1 3=SHA-2564=SHA-512。
/// 返回写入的 hex 字符数（32/40/64/128）；-1 参数非法，-2 未知算法。
#[no_mangle]
pub extern "C" fn pp_hash_hex(alg: i32, input_ptr: *const u8, len: usize, out_ptr: *mut u8) -> i32 {
    if out_ptr.is_null() || (len > 0 && input_ptr.is_null()) {
        return -1;
    }
    let data: &[u8] = if len == 0 { &[] } else { unsafe { slice::from_raw_parts(input_ptr, len) } };
    match alg {
        1 => {
            write_hex(&md5_digest(data), out_ptr);
            32
        }
        2 => {
            write_hex(&sha1_digest(data), out_ptr);
            40
        }
        3 => {
            write_hex(&sha256_digest(data), out_ptr);
            64
        }
        4 => {
            write_hex(&sha512_digest(data), out_ptr);
            128
        }
        _ => -2,
    }
}

/// 原始摘要字节（非 hex），写入 out_ptr。alg 同上；返回摘要字节数，错误同上。
#[no_mangle]
pub extern "C" fn pp_hash_raw(alg: i32, input_ptr: *const u8, len: usize, out_ptr: *mut u8) -> i32 {
    if out_ptr.is_null() || (len > 0 && input_ptr.is_null()) {
        return -1;
    }
    let data: &[u8] = if len == 0 { &[] } else { unsafe { slice::from_raw_parts(input_ptr, len) } };
    let digest: Vec<u8> = match alg {
        1 => md5_digest(data).to_vec(),
        2 => sha1_digest(data).to_vec(),
        3 => sha256_digest(data).to_vec(),
        4 => sha512_digest(data).to_vec(),
        _ => return -2,
    };
    unsafe {
        std::ptr::copy_nonoverlapping(digest.as_ptr(), out_ptr, digest.len());
    }
    digest.len() as i32
}

const CRC32_TABLE: [u32; 256] = make_crc32_table();

const fn make_crc32_table() -> [u32; 256] {
    let mut table = [0u32; 256];
    let mut i = 0usize;
    while i < 256 {
        let mut c = i as u32;
        let mut k = 0;
        while k < 8 {
            c = if c & 1 != 0 { 0xedb8_8320 ^ (c >> 1) } else { c >> 1 };
            k += 1;
        }
        table[i] = c;
        i += 1;
    }
    table
}

/// 标准 CRC-32（IEEE 802.3，多项式 0xEDB88320，初值/异或 0xFFFFFFFF）。
/// 写入 out_ptr（u32），返回 0；-1 参数非法。
#[no_mangle]
pub extern "C" fn pp_crc32(input_ptr: *const u8, len: usize, out_ptr: *mut u32) -> i32 {
    if out_ptr.is_null() || (len > 0 && input_ptr.is_null()) {
        return -1;
    }
    let data: &[u8] = if len == 0 { &[] } else { unsafe { slice::from_raw_parts(input_ptr, len) } };
    let mut crc: u32 = 0xffff_ffff;
    for &b in data {
        crc = CRC32_TABLE[((crc ^ b as u32) & 0xff) as usize] ^ (crc >> 8);
    }
    unsafe {
        *out_ptr = crc ^ 0xffff_ffff;
    }
    0
}


// ===================== v1.7：HPACK / QPACK 静态 Huffman 编码 =====================

/// RFC 7541 附录 B 的 257 项 Huffman 码表：(码字, 位长)。与 Dart 侧
/// `huffman_table.dart` 的 `_codeWords` 逐项一致（QPACK 复用同一套码表）。
#[rustfmt::skip]
static HUFFMAN_CODES: [(u32, u8); 257] = [
    (0x00001ff8, 13),
    (0x007fffd8, 23),
    (0x0fffffe2, 28),
    (0x0fffffe3, 28),
    (0x0fffffe4, 28),
    (0x0fffffe5, 28),
    (0x0fffffe6, 28),
    (0x0fffffe7, 28),
    (0x0fffffe8, 28),
    (0x00ffffea, 24),
    (0x3ffffffc, 30),
    (0x0fffffe9, 28),
    (0x0fffffea, 28),
    (0x3ffffffd, 30),
    (0x0fffffeb, 28),
    (0x0fffffec, 28),
    (0x0fffffed, 28),
    (0x0fffffee, 28),
    (0x0fffffef, 28),
    (0x0ffffff0, 28),
    (0x0ffffff1, 28),
    (0x0ffffff2, 28),
    (0x3ffffffe, 30),
    (0x0ffffff3, 28),
    (0x0ffffff4, 28),
    (0x0ffffff5, 28),
    (0x0ffffff6, 28),
    (0x0ffffff7, 28),
    (0x0ffffff8, 28),
    (0x0ffffff9, 28),
    (0x0ffffffa, 28),
    (0x0ffffffb, 28),
    (0x00000014, 6),
    (0x000003f8, 10),
    (0x000003f9, 10),
    (0x00000ffa, 12),
    (0x00001ff9, 13),
    (0x00000015, 6),
    (0x000000f8, 8),
    (0x000007fa, 11),
    (0x000003fa, 10),
    (0x000003fb, 10),
    (0x000000f9, 8),
    (0x000007fb, 11),
    (0x000000fa, 8),
    (0x00000016, 6),
    (0x00000017, 6),
    (0x00000018, 6),
    (0x00000000, 5),
    (0x00000001, 5),
    (0x00000002, 5),
    (0x00000019, 6),
    (0x0000001a, 6),
    (0x0000001b, 6),
    (0x0000001c, 6),
    (0x0000001d, 6),
    (0x0000001e, 6),
    (0x0000001f, 6),
    (0x0000005c, 7),
    (0x000000fb, 8),
    (0x00007ffc, 15),
    (0x00000020, 6),
    (0x00000ffb, 12),
    (0x000003fc, 10),
    (0x00001ffa, 13),
    (0x00000021, 6),
    (0x0000005d, 7),
    (0x0000005e, 7),
    (0x0000005f, 7),
    (0x00000060, 7),
    (0x00000061, 7),
    (0x00000062, 7),
    (0x00000063, 7),
    (0x00000064, 7),
    (0x00000065, 7),
    (0x00000066, 7),
    (0x00000067, 7),
    (0x00000068, 7),
    (0x00000069, 7),
    (0x0000006a, 7),
    (0x0000006b, 7),
    (0x0000006c, 7),
    (0x0000006d, 7),
    (0x0000006e, 7),
    (0x0000006f, 7),
    (0x00000070, 7),
    (0x00000071, 7),
    (0x00000072, 7),
    (0x000000fc, 8),
    (0x00000073, 7),
    (0x000000fd, 8),
    (0x00001ffb, 13),
    (0x0007fff0, 19),
    (0x00001ffc, 13),
    (0x00003ffc, 14),
    (0x00000022, 6),
    (0x00007ffd, 15),
    (0x00000003, 5),
    (0x00000023, 6),
    (0x00000004, 5),
    (0x00000024, 6),
    (0x00000005, 5),
    (0x00000025, 6),
    (0x00000026, 6),
    (0x00000027, 6),
    (0x00000006, 5),
    (0x00000074, 7),
    (0x00000075, 7),
    (0x00000028, 6),
    (0x00000029, 6),
    (0x0000002a, 6),
    (0x00000007, 5),
    (0x0000002b, 6),
    (0x00000076, 7),
    (0x0000002c, 6),
    (0x00000008, 5),
    (0x00000009, 5),
    (0x0000002d, 6),
    (0x00000077, 7),
    (0x00000078, 7),
    (0x00000079, 7),
    (0x0000007a, 7),
    (0x0000007b, 7),
    (0x00007ffe, 15),
    (0x000007fc, 11),
    (0x00003ffd, 14),
    (0x00001ffd, 13),
    (0x0ffffffc, 28),
    (0x000fffe6, 20),
    (0x003fffd2, 22),
    (0x000fffe7, 20),
    (0x000fffe8, 20),
    (0x003fffd3, 22),
    (0x003fffd4, 22),
    (0x003fffd5, 22),
    (0x007fffd9, 23),
    (0x003fffd6, 22),
    (0x007fffda, 23),
    (0x007fffdb, 23),
    (0x007fffdc, 23),
    (0x007fffdd, 23),
    (0x007fffde, 23),
    (0x00ffffeb, 24),
    (0x007fffdf, 23),
    (0x00ffffec, 24),
    (0x00ffffed, 24),
    (0x003fffd7, 22),
    (0x007fffe0, 23),
    (0x00ffffee, 24),
    (0x007fffe1, 23),
    (0x007fffe2, 23),
    (0x007fffe3, 23),
    (0x007fffe4, 23),
    (0x001fffdc, 21),
    (0x003fffd8, 22),
    (0x007fffe5, 23),
    (0x003fffd9, 22),
    (0x007fffe6, 23),
    (0x007fffe7, 23),
    (0x00ffffef, 24),
    (0x003fffda, 22),
    (0x001fffdd, 21),
    (0x000fffe9, 20),
    (0x003fffdb, 22),
    (0x003fffdc, 22),
    (0x007fffe8, 23),
    (0x007fffe9, 23),
    (0x001fffde, 21),
    (0x007fffea, 23),
    (0x003fffdd, 22),
    (0x003fffde, 22),
    (0x00fffff0, 24),
    (0x001fffdf, 21),
    (0x003fffdf, 22),
    (0x007fffeb, 23),
    (0x007fffec, 23),
    (0x001fffe0, 21),
    (0x001fffe1, 21),
    (0x003fffe0, 22),
    (0x001fffe2, 21),
    (0x007fffed, 23),
    (0x003fffe1, 22),
    (0x007fffee, 23),
    (0x007fffef, 23),
    (0x000fffea, 20),
    (0x003fffe2, 22),
    (0x003fffe3, 22),
    (0x003fffe4, 22),
    (0x007ffff0, 23),
    (0x003fffe5, 22),
    (0x003fffe6, 22),
    (0x007ffff1, 23),
    (0x03ffffe0, 26),
    (0x03ffffe1, 26),
    (0x000fffeb, 20),
    (0x0007fff1, 19),
    (0x003fffe7, 22),
    (0x007ffff2, 23),
    (0x003fffe8, 22),
    (0x01ffffec, 25),
    (0x03ffffe2, 26),
    (0x03ffffe3, 26),
    (0x03ffffe4, 26),
    (0x07ffffde, 27),
    (0x07ffffdf, 27),
    (0x03ffffe5, 26),
    (0x00fffff1, 24),
    (0x01ffffed, 25),
    (0x0007fff2, 19),
    (0x001fffe3, 21),
    (0x03ffffe6, 26),
    (0x07ffffe0, 27),
    (0x07ffffe1, 27),
    (0x03ffffe7, 26),
    (0x07ffffe2, 27),
    (0x00fffff2, 24),
    (0x001fffe4, 21),
    (0x001fffe5, 21),
    (0x03ffffe8, 26),
    (0x03ffffe9, 26),
    (0x0ffffffd, 28),
    (0x07ffffe3, 27),
    (0x07ffffe4, 27),
    (0x07ffffe5, 27),
    (0x000fffec, 20),
    (0x00fffff3, 24),
    (0x000fffed, 20),
    (0x001fffe6, 21),
    (0x003fffe9, 22),
    (0x001fffe7, 21),
    (0x001fffe8, 21),
    (0x007ffff3, 23),
    (0x003fffea, 22),
    (0x003fffeb, 22),
    (0x01ffffee, 25),
    (0x01ffffef, 25),
    (0x00fffff4, 24),
    (0x00fffff5, 24),
    (0x03ffffea, 26),
    (0x007ffff4, 23),
    (0x03ffffeb, 26),
    (0x07ffffe6, 27),
    (0x03ffffec, 26),
    (0x03ffffed, 26),
    (0x07ffffe7, 27),
    (0x07ffffe8, 27),
    (0x07ffffe9, 27),
    (0x07ffffea, 27),
    (0x07ffffeb, 27),
    (0x0ffffffe, 28),
    (0x07ffffec, 27),
    (0x07ffffed, 27),
    (0x07ffffee, 27),
    (0x07ffffef, 27),
    (0x07fffff0, 27),
    (0x03ffffee, 26),
    (0x3fffffff, 30),
];

/// HPACK / QPACK 静态 Huffman 编码（与 Dart `HuffmanEncoder.encode` 逐字节等价）。
///
/// `pp_hpack_huffman_encode(input_ptr, len, out_ptr, out_capacity)`
/// 返回写入的字节数（≥0）；-1 = 参数非法（空指针 / 输出缓冲为空）；-2 = 输出缓冲区不足。
/// 末尾不足 8 位的用 EOS 前缀（全 1）补齐，与 RFC 7541 §5.2 一致。
#[no_mangle]
pub extern "C" fn pp_hpack_huffman_encode(
    input_ptr: *const u8,
    len: usize,
    out_ptr: *mut u8,
    out_capacity: usize,
) -> i32 {
    if out_ptr.is_null() || out_capacity == 0 || (input_ptr.is_null() && len > 0) {
        return -1;
    }
    if len == 0 {
        return 0;
    }
    let input = unsafe { slice::from_raw_parts(input_ptr, len) };
    let out = unsafe { slice::from_raw_parts_mut(out_ptr, out_capacity) };
    let mut acc: u64 = 0;
    let mut bits: u32 = 0;
    let mut w: usize = 0;
    for &b in input {
        let (code, n) = HUFFMAN_CODES[b as usize];
        acc = (acc << n) | code as u64;
        bits += n as u32;
        while bits >= 8 {
            bits -= 8;
            if w >= out_capacity {
                return -2;
            }
            out[w] = (acc >> bits) as u8;
            w += 1;
        }
        // 只保留尚未写出的低位，避免 acc 溢出（最多残留 7 位）
        acc &= (1u64 << bits) - 1;
    }
    if bits > 0 {
        if w >= out_capacity {
            return -2;
        }
        let pad = 8 - bits;
        let byte = ((acc << pad) | ((1u64 << pad) - 1)) as u8;
        out[w] = byte;
        w += 1;
    }
    w as i32
}

/// 带分隔符的十六进制编码：每个字节输出 `hh<sep>` 共 3 字节（hex dump 每行直接按 3×下标切片）。
///
/// `pp_hex_encode_sep(input_ptr, len, sep, out_ptr, out_capacity)`
/// 返回写入的字节数（= 3 * len）；-1 = 参数非法；-2 = 输出缓冲区不足。
#[no_mangle]
pub extern "C" fn pp_hex_encode_sep(
    input_ptr: *const u8,
    len: usize,
    sep: u8,
    out_ptr: *mut u8,
    out_capacity: usize,
) -> i32 {
    if out_ptr.is_null() || (input_ptr.is_null() && len > 0) {
        return -1;
    }
    let need = match len.checked_mul(3) {
        Some(v) => v,
        None => return -1,
    };
    if out_capacity < need {
        return -2;
    }
    if len == 0 {
        return 0;
    }
    let input = unsafe { slice::from_raw_parts(input_ptr, len) };
    let out = unsafe { slice::from_raw_parts_mut(out_ptr, need) };
    let mut w = 0usize;
    for &b in input {
        out[w] = HEX_DIGITS[(b >> 4) as usize];
        out[w + 1] = HEX_DIGITS[(b & 0x0f) as usize];
        out[w + 2] = sep;
        w += 3;
    }
    w as i32
}

/// 编码所需的最大输出字节数（每个输入字节最多 30 位 + 1 字节填充）。
pub fn huffman_encode_capacity(len: usize) -> usize {
    (len * 30 + 7) / 8 + 1
}


// ===================== v1.8：十六进制编码（hex dump 热路径） =====================

static HEX_DIGITS: &[u8; 16] = b"0123456789abcdef";

/// 字节 → 小写十六进制 ASCII（每字节 2 个字符，无分隔）。
///
/// `pp_hex_encode(input_ptr, len, out_ptr, out_capacity)`
/// 返回写入的字节数（= 2 * len）；-1 = 参数非法；-2 = 输出缓冲区不足。
/// Dart 侧 `byte.toRadixString(16).padLeft(2, '0')` 逐字节走一遍字符串拼接，
/// 64KB 的 WebSocket 二进制帧做 hex dump 要十几毫秒，这里一次表查寻写完。
#[no_mangle]
pub extern "C" fn pp_hex_encode(
    input_ptr: *const u8,
    len: usize,
    out_ptr: *mut u8,
    out_capacity: usize,
) -> i32 {
    if out_ptr.is_null() || (input_ptr.is_null() && len > 0) {
        return -1;
    }
    let need = match len.checked_mul(2) {
        Some(v) => v,
        None => return -1,
    };
    if out_capacity < need {
        return -2;
    }
    if len == 0 {
        return 0;
    }
    let input = unsafe { slice::from_raw_parts(input_ptr, len) };
    let out = unsafe { slice::from_raw_parts_mut(out_ptr, need) };
    let mut w = 0usize;
    for &b in input {
        out[w] = HEX_DIGITS[(b >> 4) as usize];
        out[w + 1] = HEX_DIGITS[(b & 0x0f) as usize];
        w += 2;
    }
    w as i32
}

#[inline]
fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// 十六进制字符串 → 字节（与 Dart `HexUtils.decode` 语义一致：忽略 ASCII 空格、
/// 大小写不敏感、奇数长度视为高位补 0）。
///
/// `pp_hex_decode(input_ptr, len, out_ptr, out_capacity)`
/// 返回写入的字节数；-1 = 参数非法或出现非十六进制字符；-2 = 输出缓冲区不足。
#[no_mangle]
pub extern "C" fn pp_hex_decode(
    input_ptr: *const u8,
    len: usize,
    out_ptr: *mut u8,
    out_capacity: usize,
) -> i32 {
    if out_ptr.is_null() || (input_ptr.is_null() && len > 0) {
        return -1;
    }
    if len == 0 {
        return 0;
    }
    let input = unsafe { slice::from_raw_parts(input_ptr, len) };
    let digits = input.iter().filter(|&&b| b != b' ').count();
    let need = (digits + 1) / 2;
    if need > out_capacity {
        return -2;
    }
    let out = unsafe { slice::from_raw_parts_mut(out_ptr, need) };
    let mut w = 0usize;
    // Dart 对奇数长度是 `"0" + str`（前补 0），即第一个十六进制数字是**低位**，
    // 所以预置 hi=0 让首个字符与之组合成单字节。
    let mut hi: Option<u8> = if digits % 2 == 1 { Some(0) } else { None };
    for &b in input {
        if b == b' ' {
            continue;
        }
        let v = match hex_nibble(b) {
            Some(v) => v,
            None => return -1,
        };
        match hi.take() {
            None => hi = Some(v),
            Some(h) => {
                out[w] = (h << 4) | v;
                w += 1;
            }
        }
    }
    if let Some(h) = hi {
        out[w] = h << 4;
        w += 1;
    }
    w as i32
}

#[cfg(test)]
mod tests_hex_decode {
    use super::*;

    fn decode(s: &str, cap: usize) -> (i32, Vec<u8>) {
        let mut out = vec![0u8; cap];
        let n = pp_hex_decode(s.as_ptr(), s.len(), out.as_mut_ptr(), out.len());
        (n, out)
    }

    fn dart_reference(s: &str) -> Vec<u8> {
        let mut clean: String = s.replace(' ', "").to_lowercase();
        if clean.len() % 2 != 0 {
            clean.insert(0, '0');
        }
        clean
            .as_bytes()
            .chunks(2)
            .map(|c| {
                let h = hex_nibble(c[0]).unwrap();
                let l = hex_nibble(c[1]).unwrap();
                (h << 4) | l
            })
            .collect()
    }

    #[test]
    fn roundtrip_all_byte_values() {
        let bytes: Vec<u8> = (0..=255u8).collect();
        let mut hex_str = String::new();
        for &b in &bytes {
            hex_str.push_str(&format!("{:02x}", b));
        }
        let (n, out) = decode(&hex_str, bytes.len());
        assert_eq!(n, 256);
        assert_eq!(&out[..n as usize], &bytes[..]);
    }

    #[test]
    fn matches_dart_reference_on_varied_inputs() {
        let cases = [
            "", "0", "f", "A", "0a", "FF", "06 0A 2A 86", "a b c", "  0 1  2 3  ",
            "123456789abcdef", "DE AD BE EF", "00 00 00 80",
        ];
        for c in cases {
            let expected = dart_reference(c);
            let (n, out) = decode(c, expected.len() + 2);
            assert_eq!(n as usize, expected.len(), "case: {:?}", c);
            assert_eq!(&out[..n as usize], &expected[..], "case: {:?}", c);
        }
    }

    #[test]
    fn rejects_invalid_chars_and_bad_args() {
        let mut out = [0u8; 8];
        assert_eq!(pp_hex_decode(b"0g".as_ptr(), 2, out.as_mut_ptr(), 8), -1);
        assert_eq!(pp_hex_decode(b"zz".as_ptr(), 2, out.as_mut_ptr(), 8), -1);
        assert_eq!(pp_hex_decode(std::ptr::null(), 2, out.as_mut_ptr(), 8), -1);
        assert_eq!(pp_hex_decode(b"00".as_ptr(), 2, std::ptr::null_mut(), 8), -1);
        assert_eq!(pp_hex_decode(b"aabbcc".as_ptr(), 6, out.as_mut_ptr(), 2), -2);
    }

    #[test]
    fn random_parity_with_dart_reference() {
        let mut state = 0x1234_5678_9abc_def0u64;
        for _ in 0..500 {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            let len = (state as usize) % 97;
            let mut s = String::new();
            for i in 0..len {
                let b = ((state >> (i % 56)) & 0xff) as u8;
                s.push_str(&format!("{:02x}", b));
                if i % 7 == 0 {
                    s.push(' ');
                }
            }
            if len % 3 == 0 && !s.is_empty() {
                s.remove(s.len() - 1); // 制造奇数个十六进制数字
            }
            let expected = dart_reference(&s);
            let (n, out) = decode(&s, expected.len());
            assert_eq!(n as usize, expected.len());
            assert_eq!(&out[..n as usize], &expected[..]);
        }
    }
}

#[cfg(test)]
mod tests_v16 {
    use super::*;

    fn hex(bytes: &[u8]) -> String {
        let mut s = String::new();
        for b in bytes {
            s.push_str(&format!("{:02x}", b));
        }
        s
    }

    #[test]
    fn hash_vectors() {
        assert_eq!(hex(&md5_digest(b"")), "d41d8cd98f00b204e9800998ecf8427e");
        assert_eq!(hex(&md5_digest(b"abc")), "900150983cd24fb0d6963f7d28e17f72");
        assert_eq!(hex(&sha1_digest(b"abc")), "a9993e364706816aba3e25717850c26c9cd0d89d");
        assert_eq!(hex(&sha256_digest(b"abc")), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
        assert_eq!(
            hex(&sha512_digest(b"abc")),
            "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"
        );
    }

    #[test]
    fn hash_ffi_and_crc() {
        let data = b"123456789";
        let mut out = [0u8; 128];
        assert_eq!(pp_hash_hex(1, data.as_ptr(), data.len(), out.as_mut_ptr()), 32);
        assert_eq!(&out[..32], b"25f9e794323b453885f5181f1b624d0b");
        let mut crc = 0u32;
        assert_eq!(pp_crc32(data.as_ptr(), data.len(), &mut crc), 0);
        assert_eq!(crc, 0xcbf43926);
        assert_eq!(pp_crc32(std::ptr::null(), 0, &mut crc), 0);
        assert_eq!(crc, 0);
    }
}


// ---- v1.7：NTLM（MD4 over UTF-16LE）----
fn md4_digest(data: &[u8]) -> [u8; 16] {
    let mut h: [u32; 4] = [0x6745_2301, 0xefcd_ab89, 0x98ba_dcfe, 0x1032_5476];
    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut msg = Vec::with_capacity(data.len() + 72);
    msg.extend_from_slice(data);
    msg.push(0x80);
    while msg.len() % 64 != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_le_bytes());
    const S1: [u32; 4] = [3, 7, 11, 19];
    const S2: [u32; 4] = [3, 5, 9, 13];
    const S3: [u32; 4] = [3, 9, 11, 15];
    const K2: [usize; 16] = [0, 4, 8, 12, 1, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15];
    const K3: [usize; 16] = [0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15];
    for chunk in msg.chunks_exact(64) {
        let mut x = [0u32; 16];
        for i in 0..16 {
            x[i] = u32::from_le_bytes([chunk[i * 4], chunk[i * 4 + 1], chunk[i * 4 + 2], chunk[i * 4 + 3]]);
        }
        let (mut a, mut b, mut c, mut d) = (h[0], h[1], h[2], h[3]);
        for i in 0..16 {
            let f = (b & c) | (!b & d);
            a = a.wrapping_add(f).wrapping_add(x[i]).rotate_left(S1[i % 4]);
            let t = a;
            a = d;
            d = c;
            c = b;
            b = t;
        }
        for i in 0..16 {
            let g = (b & c) | (b & d) | (c & d);
            a = a.wrapping_add(g).wrapping_add(x[K2[i]]).wrapping_add(0x5a82_7999).rotate_left(S2[i % 4]);
            let t = a;
            a = d;
            d = c;
            c = b;
            b = t;
        }
        for i in 0..16 {
            let hh = b ^ c ^ d;
            a = a.wrapping_add(hh).wrapping_add(x[K3[i]]).wrapping_add(0x6ed9_eba1).rotate_left(S3[i % 4]);
            let t = a;
            a = d;
            d = c;
            c = b;
            b = t;
        }
        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
    }
    let mut out = [0u8; 16];
    for i in 0..4 {
        out[i * 4..i * 4 + 4].copy_from_slice(&h[i].to_le_bytes());
    }
    out
}

/// NTLM 摘要：MD4(UTF-16LE 字节) 的小写 hex（32 字符）。
/// 输入为 UTF-16LE 编码后的字节（Dart 侧构造，长度必须是偶数）。返回 32；-1 参数非法。
#[no_mangle]
pub extern "C" fn pp_ntlm_hex(input_ptr: *const u8, len: usize, out_ptr: *mut u8) -> i32 {
    if out_ptr.is_null() || (len > 0 && input_ptr.is_null()) || len % 2 != 0 {
        return -1;
    }
    let data: &[u8] = if len == 0 { &[] } else { unsafe { slice::from_raw_parts(input_ptr, len) } };
    write_hex(&md4_digest(data), out_ptr);
    32
}


// ---- v1.8：JSON 美化 / 压缩（保留原始 number/string token 文本）----
struct JsonFmt<'a> {
    inb: &'a [u8],
    i: usize,
    out: Vec<u8>,
    pretty: bool,
    depth: usize,
}

fn format_json(data: &[u8], pretty: bool) -> Option<Vec<u8>> {
    if std::str::from_utf8(data).is_err() {
        return None;
    }
    if data.is_empty() {
        return None;
    }
    let mut p = JsonFmt {
        inb: data,
        i: 0,
        out: Vec::with_capacity(data.len() + data.len() / 2 + 64),
        pretty,
        depth: 0,
    };
    p.skip_ws();
    p.value()?;
    p.skip_ws();
    if p.i != data.len() {
        return None;
    }
    Some(p.out)
}

impl<'a> JsonFmt<'a> {
    fn skip_ws(&mut self) {
        while self.i < self.inb.len() {
            match self.inb[self.i] {
                b' ' | b'\n' | b'\t' | b'\r' => self.i += 1,
                _ => break,
            }
        }
    }

    fn newline_indent(&mut self) {
        self.out.push(b'\n');
        for _ in 0..self.depth {
            self.out.extend_from_slice(b"  ");
        }
    }

    fn value(&mut self) -> Option<()> {
        if self.i >= self.inb.len() {
            return None;
        }
        match self.inb[self.i] {
            b'{' => self.object(),
            b'[' => self.array(),
            b'"' => self.string(),
            b't' => self.literal(b"true"),
            b'f' => self.literal(b"false"),
            b'n' => self.literal(b"null"),
            b'-' | b'0'..=b'9' => self.number(),
            _ => None,
        }
    }

    fn literal(&mut self, s: &[u8]) -> Option<()> {
        if self.inb[self.i..].starts_with(s) {
            self.out.extend_from_slice(s);
            self.i += s.len();
            Some(())
        } else {
            None
        }
    }

    fn string(&mut self) -> Option<()> {
        let start = self.i;
        self.i += 1;
        while self.i < self.inb.len() {
            let b = self.inb[self.i];
            match b {
                b'"' => {
                    self.i += 1;
                    let tok = &self.inb[start..self.i];
                    self.out.extend_from_slice(tok);
                    return Some(());
                }
                b'\\' => {
                    self.i += 1;
                    if self.i >= self.inb.len() {
                        return None;
                    }
                    match self.inb[self.i] {
                        b'"' | b'\\' | b'/' | b'b' | b'f' | b'n' | b'r' | b't' => self.i += 1,
                        b'u' => {
                            self.i += 1;
                            for _ in 0..4 {
                                if self.i >= self.inb.len() || !self.inb[self.i].is_ascii_hexdigit() {
                                    return None;
                                }
                                self.i += 1;
                            }
                        }
                        _ => return None,
                    }
                }
                c if c < 0x20 => return None,
                _ => self.i += 1,
            }
        }
        None
    }

    fn number(&mut self) -> Option<()> {
        let start = self.i;
        if self.i < self.inb.len() && self.inb[self.i] == b'-' {
            self.i += 1;
        }
        if self.i >= self.inb.len() {
            return None;
        }
        match self.inb[self.i] {
            b'0' => self.i += 1,
            b'1'..=b'9' => {
                self.i += 1;
                while self.i < self.inb.len() && self.inb[self.i].is_ascii_digit() {
                    self.i += 1;
                }
            }
            _ => return None,
        }
        if self.i < self.inb.len() && self.inb[self.i] == b'.' {
            self.i += 1;
            if self.i >= self.inb.len() || !self.inb[self.i].is_ascii_digit() {
                return None;
            }
            while self.i < self.inb.len() && self.inb[self.i].is_ascii_digit() {
                self.i += 1;
            }
        }
        if self.i < self.inb.len() && (self.inb[self.i] == b'e' || self.inb[self.i] == b'E') {
            self.i += 1;
            if self.i < self.inb.len() && (self.inb[self.i] == b'+' || self.inb[self.i] == b'-') {
                self.i += 1;
            }
            if self.i >= self.inb.len() || !self.inb[self.i].is_ascii_digit() {
                return None;
            }
            while self.i < self.inb.len() && self.inb[self.i].is_ascii_digit() {
                self.i += 1;
            }
        }
        let tok = &self.inb[start..self.i];
        self.out.extend_from_slice(tok);
        Some(())
    }

    fn object(&mut self) -> Option<()> {
        if self.depth > 512 {
            return None;
        }
        self.i += 1;
        self.out.push(b'{');
        self.depth += 1;
        self.skip_ws();
        if self.i < self.inb.len() && self.inb[self.i] == b'}' {
            self.i += 1;
            self.depth -= 1;
            self.out.push(b'}');
            return Some(());
        }
        loop {
            self.skip_ws();
            if self.i >= self.inb.len() || self.inb[self.i] != b'"' {
                return None;
            }
            if self.pretty {
                self.newline_indent();
            }
            self.string()?;
            self.skip_ws();
            if self.i >= self.inb.len() || self.inb[self.i] != b':' {
                return None;
            }
            self.i += 1;
            self.out.push(b':');
            if self.pretty {
                self.out.push(b' ');
            }
            self.skip_ws();
            self.value()?;
            self.skip_ws();
            if self.i >= self.inb.len() {
                return None;
            }
            match self.inb[self.i] {
                b',' => {
                    self.i += 1;
                    self.out.push(b',');
                }
                b'}' => {
                    self.i += 1;
                    self.depth -= 1;
                    if self.pretty {
                        self.newline_indent();
                    }
                    self.out.push(b'}');
                    return Some(());
                }
                _ => return None,
            }
        }
    }

    fn array(&mut self) -> Option<()> {
        if self.depth > 512 {
            return None;
        }
        self.i += 1;
        self.out.push(b'[');
        self.depth += 1;
        self.skip_ws();
        if self.i < self.inb.len() && self.inb[self.i] == b']' {
            self.i += 1;
            self.depth -= 1;
            self.out.push(b']');
            return Some(());
        }
        loop {
            self.skip_ws();
            if self.pretty {
                self.newline_indent();
            }
            self.value()?;
            self.skip_ws();
            if self.i >= self.inb.len() {
                return None;
            }
            match self.inb[self.i] {
                b',' => {
                    self.i += 1;
                    self.out.push(b',');
                }
                b']' => {
                    self.i += 1;
                    self.depth -= 1;
                    if self.pretty {
                        self.newline_indent();
                    }
                    self.out.push(b']');
                    return Some(());
                }
                _ => return None,
            }
        }
    }
}

/// 美化/压缩 JSON。pretty != 0 时按 2 空格缩进美化。
/// 返回写入字节数；-1 = 非法 JSON；-2 = out_cap 不够（调用方翻倍重试）。
#[no_mangle]
pub extern "C" fn pp_json_format(
    input_ptr: *const u8,
    len: usize,
    pretty: i32,
    out_ptr: *mut u8,
    out_cap: usize,
) -> i32 {
    if (len > 0 && input_ptr.is_null()) || out_ptr.is_null() {
        return -1;
    }
    let data: &[u8] = if len == 0 { &[] } else { unsafe { slice::from_raw_parts(input_ptr, len) } };
    let res = match format_json(data, pretty != 0) {
        Some(v) => v,
        None => return -1,
    };
    if res.len() > out_cap {
        return -2;
    }
    if !res.is_empty() {
        unsafe {
            std::ptr::copy_nonoverlapping(res.as_ptr(), out_ptr, res.len());
        }
    }
    res.len() as i32
}

#[cfg(test)]
mod tests {
    use super::*;

    fn encode_lines(lines: &[&str]) -> Vec<u8> {
        let mut out = Vec::new();
        for l in lines {
            out.extend_from_slice(&(l.len() as u32).to_le_bytes());
            out.extend_from_slice(l.as_bytes());
        }
        out
    }

    fn pair(left: &[&str], right: &[&str], similarity: i32) -> Vec<(i32, i32)> {
        let lb = encode_lines(left);
        let rb = encode_lines(right);
        let cap = left.len().min(right.len()) * 2 + 2;
        let mut out = vec![0i32; cap];
        let n = pp_pair_lines(
            lb.as_ptr(),
            lb.len(),
            rb.as_ptr(),
            rb.len(),
            similarity,
            out.as_mut_ptr(),
            cap,
        );
        assert!(n >= 0);
        (0..n as usize).map(|i| (out[i * 2], out[i * 2 + 1])).collect()
    }

    #[test]
    fn pairs_similar_lines_and_keeps_order() {
        let pairs = pair(
            &["let a = 1;", "let b = 2;", ""],
            &["let a = 2;", "let b = 3;"],
            500,
        );
        assert_eq!(pairs, vec![(0, 0), (1, 1)]);
    }

    #[test]
    fn skips_unrelated_lines() {
        let pairs = pair(&["aaaa", "bbbb"], &["xxxx", "yyyy"], 500);
        assert!(pairs.is_empty());
    }

    #[test]
    fn large_block_falls_back_to_position() {
        let left: Vec<String> = (0..200).map(|i| format!("l{i}")).collect();
        let right: Vec<String> = (0..200).map(|i| format!("r{i}")).collect();
        let lref: Vec<&str> = left.iter().map(|s| s.as_str()).collect();
        let rref: Vec<&str> = right.iter().map(|s| s.as_str()).collect();
        let pairs = pair(&lref, &rref, 500);
        assert_eq!(pairs.len(), 200);
        assert_eq!(pairs[0], (0, 0));
    }

    #[test]
    fn ascii_similarity_boundary_matches_dart() {
        // "abc" vs "abd": 共同前缀 "ab" → lcs=2 → 2*1000/3 = 666
        assert_eq!(similarity_score(&[97, 98, 99], &[97, 98, 100], &mut vec![], &mut vec![]), 666);
        assert_eq!(similarity_score(&[97], &[98], &mut vec![], &mut vec![]), 0);
    }

    /// 参考实现：朴素 O(m·n) LCS（两行 DP，不做任何优化）。
    fn classic_lcs_len(a: &[u16], b: &[u16]) -> usize {
        let mut prev = vec![0usize; b.len() + 1];
        let mut cur = vec![0usize; b.len() + 1];
        for i in 1..=a.len() {
            for j in 1..=b.len() {
                cur[j] = if a[i - 1] == b[j - 1] {
                    prev[j - 1] + 1
                } else {
                    prev[j].max(cur[j - 1])
                };
            }
            std::mem::swap(&mut prev, &mut cur);
            for v in cur.iter_mut() {
                *v = 0;
            }
        }
        prev[b.len()]
    }

    #[test]
    fn optimized_similarity_matches_classic_dp_on_random_inputs() {
        let mut seed: u64 = 0x9E3779B97F4A7C15;
        let mut next = move || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed
        };
        let mut prev: Vec<u16> = Vec::new();
        let mut cur: Vec<u16> = Vec::new();
        for _ in 0..2000 {
            let la = (next() % 60) as usize;
            let lb = (next() % 60) as usize;
            let alpha = 3 + (next() % 6) as u16;
            let a: Vec<u16> = (0..la).map(|_| 97 + (next() % alpha as u64) as u16).collect();
            let b: Vec<u16> = (0..lb).map(|_| 97 + (next() % alpha as u64) as u16).collect();
            let expect = if a == b {
                1000
            } else if a.is_empty() || b.is_empty() {
                0
            } else {
                let lcs = classic_lcs_len(&a, &b);
                ((lcs as i64 * 1000) / a.len().max(b.len()) as i64) as i32
            };
            assert_eq!(similarity_score(&a, &b, &mut prev, &mut cur), expect, "a={a:?} b={b:?}");
        }
    }
    // ---- pp_diff_chars（字符级 LCS）---

    fn diff_chars(a: &[u16], b: &[u16]) -> (Vec<(i32, i32)>, Vec<(i32, i32)>) {
        let cap = 2 + 2 * (a.len() + b.len());
        let mut out = vec![0i32; cap];
        let n = pp_diff_chars(a.as_ptr(), a.len(), b.as_ptr(), b.len(), out.as_mut_ptr(), cap);
        assert!(n >= 2);
        let total = n as usize;
        let lc = out[0] as usize;
        let left: Vec<(i32, i32)> = (0..lc).map(|i| (out[1 + 2 * i], out[1 + 2 * i + 1])).collect();
        let base = 1 + 2 * lc;
        let rc = out[base] as usize;
        let right: Vec<(i32, i32)> = (0..rc)
            .map(|i| (out[base + 1 + 2 * i], out[base + 1 + 2 * i + 1]))
            .collect();
        assert_eq!(base + 1 + 2 * rc, total);
        (left, right)
    }

    fn u16s(s: &str) -> Vec<u16> {
        s.encode_utf16().collect()
    }

    #[test]
    fn diff_chars_basic_cases() {
        assert_eq!(diff_chars(&u16s("abc"), &u16s("abc")), (vec![], vec![]));
        assert_eq!(diff_chars(&u16s("abc"), &u16s("axc")), (vec![(1, 2)], vec![(1, 2)]));
        assert_eq!(diff_chars(&u16s("abc"), &u16s("ab")), (vec![(2, 3)], vec![]));
        assert_eq!(diff_chars(&u16s("ab"), &u16s("abc")), (vec![], vec![(2, 3)]));
        assert_eq!(
            diff_chars(&u16s("var count = 1;"), &u16s("var count = 2;")),
            (vec![(12, 13)], vec![(12, 13)])
        );
        assert_eq!(diff_chars(&[], &u16s("xy")), (vec![], vec![(0, 2)]));
    }

    fn kept(s: &[u16], ranges: &[(i32, i32)]) -> Vec<u16> {
        let mut out = Vec::new();
        let mut ri = 0usize;
        for (idx, &c) in s.iter().enumerate() {
            let idx = idx as i32;
            while ri < ranges.len() && ranges[ri].1 <= idx {
                ri += 1;
            }
            let in_range = ri < ranges.len() && ranges[ri].0 <= idx && idx < ranges[ri].1;
            if !in_range {
                out.push(c);
            }
        }
        out
    }

    #[test]
    fn diff_chars_random_invariants() {
        let mut seed: u64 = 0x9E37_79B9_7F4A_7C15;
        let mut next = || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed
        };
        for _ in 0..2000 {
            let la = (next() % 60) as usize;
            let lb = (next() % 60) as usize;
            let alpha = 2 + (next() % 6) as u16;
            let a: Vec<u16> = (0..la).map(|_| 97 + (next() % alpha as u64) as u16).collect();
            let b: Vec<u16> = (0..lb).map(|_| 97 + (next() % alpha as u64) as u16).collect();
            let (left, right) = diff_chars(&a, &b);
            for w in [&left, &right] {
                for (k, &(s, e)) in w.iter().enumerate() {
                    assert!(0 <= s && s < e);
                    if k > 0 {
                        assert!(w[k - 1].1 < s);
                    }
                }
            }
            assert_eq!(kept(&a, &left), kept(&b, &right), "a={a:?} b={b:?}");
        }
    }
    // ---- pp_diff_lines（行级 Patience Diff）----

    fn diff_lines(a: &[&str], b: &[&str], flags: i32) -> Vec<(i32, i32, i32)> {
        let lb = encode_lines(a);
        let rb = encode_lines(b);
        let cap = a.len() + b.len() + 2;
        let mut out = vec![0i32; cap * 3];
        let n = pp_diff_lines(
            lb.as_ptr(),
            lb.len(),
            rb.as_ptr(),
            rb.len(),
            flags,
            std::ptr::null(),
            0,
            std::ptr::null(),
            0,
            out.as_mut_ptr(),
            cap,
        );
        assert!(n >= 0, "pp_diff_lines failed {n}");
        (0..n as usize).map(|i| (out[i * 3], out[i * 3 + 1], out[i * 3 + 2])).collect()
    }

    #[test]
    fn diff_lines_identical_and_basic_edits() {
        let same = diff_lines(&["a", "b", "c"], &["a", "b", "c"], 0);
        assert_eq!(same, vec![(0, 0, 0), (0, 1, 1), (0, 2, 2)]);

        // 中间改一行：前缀 + 后缀剥离后中段只剩 1×1，无锚点 → lookahead 一删一增
        let mid = diff_lines(&["a", "b", "c"], &["a", "x", "c"], 0);
        assert_eq!(mid, vec![(0, 0, 0), (2, 1, -1), (1, -1, 1), (0, 2, 2)]);

        // 末尾追加 / 开头删除
        assert_eq!(diff_lines(&["a"], &["a", "b"], 0), vec![(0, 0, 0), (1, -1, 1)]);
        assert_eq!(diff_lines(&["a", "b"], &["b"], 0), vec![(2, 0, -1), (0, 1, 0)]);

        // 空输入
        assert_eq!(diff_lines(&[], &[], 0), vec![]);
        assert_eq!(diff_lines(&[], &["x"], 0), vec![(1, -1, 0)]);
        assert_eq!(diff_lines(&["x"], &[], 0), vec![(2, 0, -1)]);
    }

    #[test]
    fn diff_lines_flags_normalize_keys() {
        // 忽略大小写 / 空白 / 行尾空白 / 数字 / 注释 / 空行
        assert_eq!(diff_lines(&["Hello"], &["hello"], DIFF_FLAG_IGNORE_CASE), vec![(0, 0, 0)]);
        assert_eq!(diff_lines(&["a b"], &["ab"], DIFF_FLAG_IGNORE_WS), vec![(0, 0, 0)]);
        assert_eq!(diff_lines(&["a  "], &["a"], DIFF_FLAG_IGNORE_TRAILING_WS), vec![(0, 0, 0)]);
        assert_eq!(diff_lines(&["id=123"], &["id=456"], DIFF_FLAG_IGNORE_NUMBERS), vec![(0, 0, 0)]);
        assert_eq!(diff_lines(&["x // c1"], &["x // c2"], DIFF_FLAG_IGNORE_COMMENTS), vec![(0, 0, 0)]);
        // 都是空行 → 归一化成同一个 key，配成 equal（与 Dart 的 equal 保留语义一致）
        assert_eq!(diff_lines(&[""], &["  "], DIFF_FLAG_IGNORE_BLANK), vec![(0, 0, 0)]);
        // 有内容的行仍不相等（空行归一化不影响它）
        assert_eq!(diff_lines(&["a"], &["b"], DIFF_FLAG_IGNORE_BLANK), vec![(2, 0, -1), (1, -1, 0)]);
        // 连续数字折叠成单个 #
        assert_eq!(diff_lines(&["a12b34"], &["a#b#"], DIFF_FLAG_IGNORE_NUMBERS), vec![(0, 0, 0)]);
    }

    #[test]
    fn diff_lines_random_invariants() {
        let mut seed: u64 = 0xD1B5_4A32_D192_ED03;
        let mut next = || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed
        };
        // 小字母表造出重复行，触发「锚点 / LIS / lookahead」多条分支
        for _ in 0..500 {
            let na = (next() % 30) as usize;
            let nb = (next() % 30) as usize;
            let alpha = 3 + (next() % 6) as usize;
            let mk = |n: usize, next: &mut dyn FnMut() -> u64| -> Vec<String> {
                (0..n)
                    .map(|_| {
                        let len = 1 + (next() % 4) as usize;
                        (0..len).map(|_| (b'a' + (next() % alpha as u64) as u8) as char).collect()
                    })
                    .collect()
            };
            let a = mk(na, &mut next);
            let b = mk(nb, &mut next);
            let aref: Vec<&str> = a.iter().map(|s| s.as_str()).collect();
            let bref: Vec<&str> = b.iter().map(|s| s.as_str()).collect();
            let flags = if next() % 4 == 0 { DIFF_FLAG_IGNORE_CASE } else { 0 };
            let t = diff_lines(&aref, &bref, flags);
            // 1) 每个 a/b 行恰好按顺序出现一次（equal 或 delete / insert）
            let mut ai = 0i32;
            let mut bi = 0i32;
            for &(ty, x, y) in &t {
                match ty {
                    0 => {
                        assert_eq!(x, ai);
                        assert_eq!(y, bi);
                        ai += 1;
                        bi += 1;
                    }
                    2 => {
                        assert_eq!(x, ai);
                        assert_eq!(y, -1);
                        ai += 1;
                    }
                    1 => {
                        assert_eq!(x, -1);
                        assert_eq!(y, bi);
                        bi += 1;
                    }
                    _ => panic!("bad type {ty}"),
                }
            }
            assert_eq!(ai as usize, a.len(), "a={a:?} b={b:?} t={t:?}");
            assert_eq!(bi as usize, b.len(), "a={a:?} b={b:?} t={t:?}");
            // 2) equal 对的行归一化后确实相同
            for &(ty, x, y) in &t {
                if ty == 0 {
                    let match_case = flags & DIFF_FLAG_IGNORE_CASE != 0 || a[x as usize] == b[y as usize];
                    assert!(match_case, "a={:?} b={:?}", a[x as usize], b[y as usize]);
                }
            }
        }
    }

    // ---- pp_hpack_huffman_decode（HPACK 静态 Huffman 解码）----

    fn huff_decode(input: &[u8], cap: usize) -> (i32, Vec<u8>) {
        let mut out = vec![0u8; cap.max(1)];
        let n = pp_hpack_huffman_decode(input.as_ptr(), input.len(), out.as_mut_ptr(), cap);
        if n > 0 {
            out.truncate(n as usize);
        } else {
            out.clear();
        }
        (n, out)
    }

    #[test]
    fn huffman_decode_rfc7541_samples() {
        // RFC 7541 C.4.1：www.example.com
        let (n, out) = huff_decode(&[0xf1, 0xe3, 0xc2, 0xe5, 0xf2, 0x3a, 0x6b, 0xa0, 0xab, 0x90, 0xf4, 0xff], 64);
        assert_eq!(n, 15);
        assert_eq!(&out, b"www.example.com");
        // RFC 7541 C.4.2：no-cache
        let (n, out) = huff_decode(&[0xa8, 0xeb, 0x10, 0x64, 0x9c, 0xbf], 16);
        assert_eq!(n, 8);
        assert_eq!(&out, b"no-cache");
        // 空输入
        let (n, out) = huff_decode(&[], 4);
        assert_eq!(n, 0);
        assert!(out.is_empty());
    }

    #[test]
    fn huffman_decode_rejects_invalid_and_small_buffer() {
        // 整个 EOS 编码（30 个 1）
        let (n, _) = huff_decode(&[0xff, 0xff, 0xff, 0xff], 16);
        assert_eq!(n, -1);
        // 容量不足
        let (n, _) = huff_decode(&[0xf1, 0xe3, 0xc2, 0xe5, 0xf2, 0x3a, 0x6b, 0xa0, 0xab, 0x90, 0xf4, 0xff], 5);
        assert_eq!(n, -2);
    }

    // ---- pp_ws_unmask（WebSocket 解掩码）----

    #[test]
    fn ws_unmask_matches_reference() {
        let key: u32 = 0x37fa213d;
        let kb = [0x37u8, 0xfa, 0x21, 0x3d];
        let input: Vec<u8> = (0..=255u8).cycle().take(1000).collect();
        let mut out = vec![0u8; input.len()];
        let rc = pp_ws_unmask(input.as_ptr(), input.len(), key, out.as_mut_ptr());
        assert_eq!(rc, 0);
        for i in 0..input.len() {
            assert_eq!(out[i], input[i] ^ kb[i % 4], "i={i}");
        }
        // 非 4 倍数长度
        for len in [0usize, 1, 2, 3, 5, 7] {
            let mut o = vec![0u8; len];
            assert_eq!(pp_ws_unmask(input.as_ptr(), len, key, o.as_mut_ptr()), 0);
            for i in 0..len {
                assert_eq!(o[i], input[i] ^ kb[i % 4]);
            }
        }
        // 两次解掩码还原原文
        let mut back = vec![0u8; input.len()];
        assert_eq!(pp_ws_unmask(out.as_ptr(), out.len(), key, back.as_mut_ptr()), 0);
        assert_eq!(back, input);
        // 非法参数
        assert_eq!(pp_ws_unmask(std::ptr::null(), 1, key, out.as_mut_ptr()), -1);
    }


    #[test]
    fn ntlm_vectors() {
        let mut out = [0u8; 32];
        assert_eq!(pp_ntlm_hex(std::ptr::null(), 0, out.as_mut_ptr()), 32);
        assert_eq!(&out[..32], b"31d6cfe0d16ae931b73c59d7e0c089c0");
        let pw: Vec<u8> = "password".bytes().flat_map(|b| [b, 0u8]).collect();
        assert_eq!(pp_ntlm_hex(pw.as_ptr(), pw.len(), out.as_mut_ptr()), 32);
        assert_eq!(&out[..32], b"8846f7eaee8fb117ad06bdd830b7586c");
        // 奇数长度输入非法
        assert_eq!(pp_ntlm_hex(pw.as_ptr(), 3, out.as_mut_ptr()), -1);
    }

    #[test]
    fn json_format_vectors() {
        fn fmt(src: &str, pretty: bool) -> Option<String> {
            let mut out = vec![0u8; 4096];
            let rc = pp_json_format(src.as_ptr(), src.len(), if pretty { 1 } else { 0 }, out.as_mut_ptr(), out.len());
            if rc < 0 { return None; }
            Some(String::from_utf8(out[..rc as usize].to_vec()).unwrap())
        }
        assert_eq!(fmt(" { \"a\" : 1 , \"b\" : [ true , null , \"x\\u0041\\n\" ] , \"c\": {} } ", false).as_deref(),
            Some("{\"a\":1,\"b\":[true,null,\"x\\u0041\\n\"],\"c\":{}}"));
        assert_eq!(fmt("{\"a\":[1,2]}", true).as_deref(),
            Some("{\n  \"a\": [\n    1,\n    2\n  ]\n}"));
        assert_eq!(fmt("[]", true).as_deref(), Some("[]"));
        assert_eq!(fmt("{}", true).as_deref(), Some("{}"));
        assert_eq!(fmt("1e3", false).as_deref(), Some("1e3"));
        assert_eq!(fmt("-0.5E-2", false).as_deref(), Some("-0.5E-2"));
        assert!(fmt("", false).is_none());
        assert!(fmt("{", false).is_none());
        assert!(fmt("{\"a\":1} x", false).is_none());
        assert!(fmt("[1,]", false).is_none());
        assert!(fmt("\"\\q\"", false).is_none());
    }
}

#[cfg(test)]
mod tests_huffman_encode {
    use super::*;

    fn enc(data: &[u8]) -> Vec<u8> {
        let mut out = vec![0u8; huffman_encode_capacity(data.len()) + 8];
        let rc = pp_hpack_huffman_encode(data.as_ptr(), data.len(), out.as_mut_ptr(), out.len());
        assert!(rc >= 0, "encode failed rc={rc}");
        out.truncate(rc as usize);
        out
    }

    /// 参考实现：逐位写入（与 Dart 原实现同构），用于对拍。
    fn enc_reference(data: &[u8]) -> Vec<u8> {
        let mut out: Vec<u8> = Vec::new();
        let mut current_byte: u8 = 0;
        let mut bit_offset: i32 = 7;
        fn write(out: &mut Vec<u8>, current_byte: &mut u8, bit_offset: &mut i32, value: u32, num_bits: u32) {
            let mut i = num_bits as i32 - 1;
            while i >= 0 {
                if *bit_offset == 7 && i >= 7 {
                    let b = ((value >> (i - 7)) & 0xff) as u8;
                    out.push(b);
                    *bit_offset = 7;
                    *current_byte = 0;
                    i -= 8;
                } else {
                    *current_byte |= (((value >> i) & 1) as u8) << *bit_offset;
                    *bit_offset -= 1;
                    if *bit_offset == -1 {
                        out.push(*current_byte);
                        *bit_offset = 7;
                        *current_byte = 0;
                    }
                    i -= 1;
                }
            }
        }
        for &b in data {
            let (code, n) = HUFFMAN_CODES[b as usize];
            write(&mut out, &mut current_byte, &mut bit_offset, code, n as u32);
        }
        if bit_offset < 7 {
            let n = (1 + bit_offset) as u32;
            write(&mut out, &mut current_byte, &mut bit_offset, 0xff, n);
        }
        out
    }

    #[test]
    fn rfc7541_examples() {
        // RFC 7541 附录 C.4.1：www.example.com 的 Huffman 编码
        let got = enc(b"www.example.com");
        assert_eq!(
            got,
            vec![0xf1, 0xe3, 0xc2, 0xe5, 0xf2, 0x3a, 0x6b, 0xa0, 0xab, 0x90, 0xf4, 0xff]
        );
        // C.4.2: no-cache
        assert_eq!(enc(b"no-cache"), vec![0xa8, 0xeb, 0x10, 0x64, 0x9c, 0xbf]);
        // C.4.3: custom-key / custom-value
        assert_eq!(enc(b"custom-key"), vec![0x25, 0xa8, 0x49, 0xe9, 0x5b, 0xa9, 0x7d, 0x7f]);
        assert_eq!(
            enc(b"custom-value"),
            vec![0x25, 0xa8, 0x49, 0xe9, 0x5b, 0xb8, 0xe8, 0xb4, 0xbf]
        );
        // 空输入
        assert_eq!(enc(b""), Vec::<u8>::new());
    }

    #[test]
    fn matches_reference_on_random_inputs() {
        let mut state: u64 = 0x9e3779b97f4a7c15;
        let mut next = move || {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            state
        };
        for _ in 0..300 {
            let len = (next() % 200) as usize;
            let data: Vec<u8> = (0..len).map(|_| (next() & 0xff) as u8).collect();
            assert_eq!(enc(&data), enc_reference(&data));
        }
    }

    #[test]
    fn rejects_bad_args() {
        let mut out = [0u8; 8];
        assert_eq!(pp_hpack_huffman_encode(b"a".as_ptr(), 1, std::ptr::null_mut(), 8), -1);
        assert_eq!(pp_hpack_huffman_encode(b"a".as_ptr(), 1, out.as_mut_ptr(), 0), -1);
        assert_eq!(pp_hpack_huffman_encode(std::ptr::null(), 3, out.as_mut_ptr(), 8), -1);
        // 输出缓冲不够 -> -2
        assert_eq!(pp_hpack_huffman_encode(b"www.example.com".as_ptr(), 15, out.as_mut_ptr(), 4), -2);
    }
}

#[cfg(test)]
mod tests_hex_encode {
    use super::*;

    fn enc(data: &[u8]) -> Vec<u8> {
        let mut out = vec![0u8; data.len() * 2 + 2];
        let rc = pp_hex_encode(data.as_ptr(), data.len(), out.as_mut_ptr(), out.len());
        assert_eq!(rc as usize, data.len() * 2);
        out.truncate(rc as usize);
        out
    }

    fn reference(data: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(data.len() * 2);
        for &b in data {
            out.push(HEX_DIGITS[(b >> 4) as usize]);
            out.push(HEX_DIGITS[(b & 0x0f) as usize]);
        }
        out
    }

    #[test]
    fn encodes_all_byte_values() {
        let all: Vec<u8> = (0..=255u8).collect();
        let got = enc(&all);
        assert_eq!(got, reference(&all));
        assert_eq!(&got[..8], b"00010203");
        assert_eq!(&got[got.len() - 6..], b"fdfeff");
        assert_eq!(enc(b""), Vec::<u8>::new());
    }

    #[test]
    fn matches_reference_on_random_inputs() {
        let mut state: u64 = 0x2545f4914f6cdd1d;
        let mut next = move || {
            state ^= state >> 12;
            state ^= state << 25;
            state ^= state >> 27;
            state
        };
        for _ in 0..200 {
            let len = (next() % 300) as usize;
            let data: Vec<u8> = (0..len).map(|_| (next() & 0xff) as u8).collect();
            assert_eq!(enc(&data), reference(&data));
        }
    }


    #[test]
    fn spaced_encoding_matches_plain() {
        let data: Vec<u8> = (0..=255u8).collect();
        let mut out = vec![0u8; data.len() * 3 + 3];
        let rc = pp_hex_encode_sep(data.as_ptr(), data.len(), b' ', out.as_mut_ptr(), out.len());
        assert_eq!(rc as usize, data.len() * 3);
        out.truncate(rc as usize);
        let plain = reference(&data);
        let mut expected = Vec::with_capacity(data.len() * 3);
        for i in 0..data.len() {
            expected.push(plain[i * 2]);
            expected.push(plain[i * 2 + 1]);
            expected.push(b' ');
        }
        assert_eq!(out, expected);
        // 自定义分隔符 / 缓冲区不足 / 参数非法
        let mut small = [0u8; 1];
        assert_eq!(pp_hex_encode_sep(b"a".as_ptr(), 1, b'-', out.as_mut_ptr(), 3), 3);
        assert_eq!(&out[..3], b"61-");
        assert_eq!(pp_hex_encode_sep(b"a".as_ptr(), 1, b'-', small.as_mut_ptr(), 1), -2);
        assert_eq!(pp_hex_encode_sep(std::ptr::null(), 1, b' ', out.as_mut_ptr(), 8), -1);
        assert_eq!(pp_hex_encode_sep(b"".as_ptr(), 0, b' ', small.as_mut_ptr(), 0), 0);
    }

    #[test]
    fn rejects_bad_args() {
        let mut out = [0u8; 8];
        assert_eq!(pp_hex_encode(b"ab".as_ptr(), 2, std::ptr::null_mut(), 8), -1);
        assert_eq!(pp_hex_encode(std::ptr::null(), 2, out.as_mut_ptr(), 8), -1);
        // 输出空间不足：2 字节要 4 字节
        assert_eq!(pp_hex_encode(b"ab".as_ptr(), 2, out.as_mut_ptr(), 3), -2);
        // 空输入即使 out 也为空指针也可以（只要 out_ptr 非空）
        assert_eq!(pp_hex_encode(std::ptr::null(), 0, out.as_mut_ptr(), 0), 0);
        // 乘法溢出保护
        assert_eq!(pp_hex_encode(b"a".as_ptr(), usize::MAX / 2 + 1, out.as_mut_ptr(), 8), -1);
    }
}

#[cfg(test)]
mod tests_pair_v2 {
    use super::*;
    use std::time::Instant;

    fn encode_lines(lines: &[&str]) -> Vec<u8> {
        let mut buf = Vec::new();
        for l in lines {
            buf.extend_from_slice(&(l.len() as u32).to_le_bytes());
            buf.extend_from_slice(l.as_bytes());
        }
        buf
    }

    fn call_v1(lines: &[&str]) -> Vec<(i32, i32)> {
        let a = encode_lines(lines);
        let b = encode_lines(lines);
        let mut out = vec![0i32; lines.len() * 2];
        let n = pp_pair_lines(
            a.as_ptr(), a.len(), b.as_ptr(), b.len(), 600, out.as_mut_ptr(), out.len(),
        );
        assert!(n >= 0);
        (0..n as usize).map(|i| (out[i * 2], out[i * 2 + 1])).collect()
    }

    fn call_v2(left: &[&str], right: &[&str], flags: i32, similarity: i32) -> Vec<(i32, i32)> {
        let a = encode_lines(left);
        let b = encode_lines(right);
        let mut out = vec![0i32; left.len().min(right.len()) * 2];
        let n = pp_pair_lines_v2(
            a.as_ptr(), a.len(), b.as_ptr(), b.len(), flags, similarity, out.as_mut_ptr(), out.len(),
        );
        assert!(n >= 0, "v2 returned {}", n);
        (0..n as usize).map(|i| (out[i * 2], out[i * 2 + 1])).collect()
    }

    #[test]
    fn v2_matches_v1_on_small_blocks() {
        let mut seed = 0x1234_5678u64;
        let mut next = || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed
        };
        let alphabet = b"abcd";
        for _ in 0..80 {
            let m = 1 + (next() % 8) as usize;
            let n = 1 + (next() % 8) as usize;
            let mut a: Vec<String> = Vec::with_capacity(m);
            let mut b: Vec<String> = Vec::with_capacity(n);
            for _ in 0..m {
                let len = 1 + (next() % 12) as usize;
                let s: String = (0..len).map(|_| alphabet[(next() % 4) as usize] as char).collect();
                a.push(s);
            }
            for _ in 0..n {
                let len = 1 + (next() % 12) as usize;
                let s: String = (0..len).map(|_| alphabet[(next() % 4) as usize] as char).collect();
                b.push(s);
            }
            let av: Vec<&str> = a.iter().map(|s| s.as_str()).collect();
            let bv: Vec<&str> = b.iter().map(|s| s.as_str()).collect();
            let mut expect = vec![0i32; m.min(n) * 2];
            let ea = encode_lines(&av);
            let eb = encode_lines(&bv);
            let en = pp_pair_lines(ea.as_ptr(), ea.len(), eb.as_ptr(), eb.len(), 600, expect.as_mut_ptr(), expect.len());
            assert!(en >= 0);
            let expected: Vec<(i32, i32)> = (0..en as usize).map(|i| (expect[i * 2], expect[i * 2 + 1])).collect();
            assert_eq!(call_v2(&av, &bv, 0, 600), expected);
        }
        // flags 归一化：忽略大小写时小写/大写应配成一对
        assert_eq!(call_v2(&["FooBar"], &["foobar"], DIFF_FLAG_IGNORE_CASE, 600), vec![(0, 0)]);
        assert!(call_v2(&["FooBar"], &["xyzzy"], 0, 600).is_empty());
    }

    #[test]
    fn v2_large_unrelated_block_no_false_pairs() {
        let a: Vec<String> = (0..200).map(|i| format!("alpha_left_function_{:04}(x) {{ return {}; }}", i, i)).collect();
        let b: Vec<String> = (0..200).map(|i| format!("omega_right_handler_{:04}(y) {{ yield {}; }}", i, i)).collect();
        let av: Vec<&str> = a.iter().map(|s| s.as_str()).collect();
        let bv: Vec<&str> = b.iter().map(|s| s.as_str()).collect();
        // v1 的大块位置硬配会误报 200 对「修改」
        assert_eq!(call_v1(&av).len(), 200);
        // v2 严格按相似度阈值，完全不相干的两段报告 0 对
        assert!(call_v2(&av, &bv, 0, 600).is_empty(), "unrelated block must not be paired");
    }

    #[test]
    fn v2_large_block_pairs_modified_lines_in_order() {
        let a: Vec<String> = (0..200).map(|i| format!("const int value_{:04} = {};", i, i * 3)).collect();
        let b: Vec<String> = (0..200)
            .map(|i| {
                if i % 5 == 0 {
                    format!("const int value_{:04} = {};", i, i * 3 + 1)
                } else {
                    format!("const int value_{:04} = {};", i, i * 3)
                }
            })
            .collect();
        let av: Vec<&str> = a.iter().map(|s| s.as_str()).collect();
        let bv: Vec<&str> = b.iter().map(|s| s.as_str()).collect();
        let pairs = call_v2(&av, &bv, 0, 600);
        assert_eq!(pairs.len(), 200);
        assert!(pairs.iter().enumerate().all(|(k, &(l, r))| l == k as i32 && r == k as i32));
    }

    #[test]
    fn v2_large_block_keeps_one_to_one_order() {
        // 200x200 全部为同位置微调：旧版位置硬配返回 200 对，
        // 对角带若不加一对一约束会返回 400 对（同一行配两次）。
        let a: Vec<String> = (0..200).map(|i| format!("row {} same", i)).collect();
        let b: Vec<String> = (0..200).map(|i| format!("row {} same!", i)).collect();
        let av: Vec<&str> = a.iter().map(|s| s.as_str()).collect();
        let bv: Vec<&str> = b.iter().map(|s| s.as_str()).collect();
        let pairs = call_v2(&av, &bv, 0, 600);
        assert_eq!(pairs.len(), 200);
        assert!(pairs.iter().enumerate().all(|(k, &(l, r))| l == k as i32 && r == k as i32));
    }

    #[test]
    fn v2_benchmark_large_blocks() {
        let a: Vec<String> = (0..400).map(|i| format!("  std::vector<int> item_{:04}.push_back({}); // note", i, i)).collect();
        let b: Vec<String> = (0..400)
            .map(|i| {
                if i % 7 == 0 {
                    format!("  std::vector<int> item_{:04}.push_back({}); // changed", i, i + 1)
                } else {
                    a[i].clone()
                }
            })
            .collect();
        let av: Vec<&str> = a.iter().map(|s| s.as_str()).collect();
        let bv: Vec<&str> = b.iter().map(|s| s.as_str()).collect();
        let t = Instant::now();
        let pairs = call_v2(&av, &bv, 0, 600);
        let elapsed = t.elapsed();
        // 锚点切分后几乎没有相似度计算，应远低于 50ms
        assert!(pairs.len() >= 390, "pairs={}", pairs.len());
        eprintln!("pp_pair_lines_v2 400x400: {} pairs in {:?}", pairs.len(), elapsed);
        assert!(elapsed.as_millis() < 200, "too slow: {:?}", elapsed);
    }
}



/// v1.7：锚点查找的「小区间直扫」快路径 + 单表去重 + 键缓冲预分配的回归/性能测试。
#[cfg(test)]
mod tests_anchor_fast_path {
    use super::*;
    use std::time::Instant;

    struct Rng(u64);

    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            self.0
        }
    }

    fn keys_of(lines: &[String], flags: i32) -> (Keys, Vec<u64>) {
        let refs: Vec<&str> = lines.iter().map(|s| s.as_str()).collect();
        let k = Keys::build(&refs, flags);
        let h: Vec<u64> = (0..refs.len()).map(|i| fnv1a(k.get(i))).collect();
        (k, h)
    }

    /// 快路径（直接扫描）必须与哈希表版逐条给出同样的锚点，且都是严格递增的一对一。
    #[test]
    fn small_path_matches_hash_path_on_random_ranges() {
        let mut rng = Rng(0x2545_F491_4F6C_DD1D);
        let alphabet = ["alpha", "beta", "gamma", "delta", "eps", "zeta"];
        for _ in 0..300 {
            let m = 1 + (rng.next() % 12) as usize;
            let n = 1 + (rng.next() % 12) as usize;
            // 行内容从很小的词表里取：既有大量重复行，也有跨侧命中，覆盖「唯一/重复」两种分支。
            let a: Vec<String> = (0..m).map(|_| alphabet[(rng.next() % 6) as usize].to_string()).collect();
            let b: Vec<String> = (0..n).map(|_| alphabet[(rng.next() % 6) as usize].to_string()).collect();
            let (ak, ah) = keys_of(&a, 0);
            let (bk, bh) = keys_of(&b, 0);
            let small = find_anchors_small(&ak, &ah, 0, m, &bk, &bh, 0, n);
            let hash = find_anchors_hash(&ak, &ah, 0, m, &bk, &bh, 0, n);
            assert_eq!(small, hash, "m={} n={} a={:?} b={:?}", m, n, a, b);
            // 保序：aIdx 与 bIdx 都严格递增（一对一、不交叉）
            for w in small.windows(2) {
                assert!(w[0].0 < w[1].0 && w[0].1 < w[1].1, "not increasing: {:?}", small);
            }
        }
    }

    /// 重复行不能当锚点：`dup` 两侧各出现两次，只有 `only` 是唯一的。
    #[test]
    fn duplicate_lines_are_not_anchors() {
        let a: Vec<String> = ["dup", "only", "dup"].iter().map(|s| s.to_string()).collect();
        let b: Vec<String> = ["dup", "only", "dup"].iter().map(|s| s.to_string()).collect();
        let (ak, ah) = keys_of(&a, 0);
        let (bk, bh) = keys_of(&b, 0);
        assert_eq!(find_anchors(&ak, &ah, 0, 3, &bk, &bh, 0, 3), vec![(1, 1)]);
        // 大区间（走哈希表版）结论相同
        assert_eq!(find_anchors_hash(&ak, &ah, 0, 3, &bk, &bh, 0, 3), vec![(1, 1)]);
    }

    /// 归一化（忽略大小写）后的键参与锚点判定：大小写不同的同名行仍算「同一行」。
    #[test]
    fn anchors_respect_normalized_keys() {
        let a: Vec<String> = vec!["Alpha".to_string(), "x = 1".to_string()];
        let b: Vec<String> = vec!["alpha".to_string(), "x = 1".to_string()];
        let (ak, ah) = keys_of(&a, DIFF_FLAG_IGNORE_CASE);
        let (bk, bh) = keys_of(&b, DIFF_FLAG_IGNORE_CASE);
        assert_eq!(find_anchors(&ak, &ah, 0, 2, &bk, &bh, 0, 2), vec![(0, 0), (1, 1)]);
        // 不开忽略大小写时只剩第二行是锚点
        let (ak2, ah2) = keys_of(&a, 0);
        let (bk2, bh2) = keys_of(&b, 0);
        assert_eq!(find_anchors(&ak2, &ah2, 0, 2, &bk2, &bh2, 0, 2), vec![(1, 1)]);
    }

    fn encode_lines(lines: &[&str]) -> Vec<u8> {
        let mut buf = Vec::new();
        for l in lines {
            buf.extend_from_slice(&(l.len() as u32).to_le_bytes());
            buf.extend_from_slice(l.as_bytes());
        }
        buf
    }

    /// 两万行、每 10 行改 1 行的行级 diff：改动块两侧几乎全是 1×1 的小间隙，
    /// 正是「小区间直扫」要覆盖的形态。断言结果形状正确 + 耗时在宽松阈值内。
    #[test]
    fn diff_lines_many_tiny_gaps_is_fast() {
        let la: Vec<String> = (0..20000).map(|i| format!("line {} content payload {}", i, i % 97)).collect();
        let lb: Vec<String> = la
            .iter()
            .enumerate()
            .map(|(i, s)| if i % 10 == 0 { format!("{}X", s) } else { s.clone() })
            .collect();
        let lav: Vec<&str> = la.iter().map(|s| s.as_str()).collect();
        let lbv: Vec<&str> = lb.iter().map(|s| s.as_str()).collect();
        let ea = encode_lines(&lav);
        let eb = encode_lines(&lbv);
        let mut out = vec![0i32; (la.len() + lb.len()) * 3];
        let t = Instant::now();
        let n = pp_diff_lines(
            ea.as_ptr(),
            ea.len(),
            eb.as_ptr(),
            eb.len(),
            0,
            std::ptr::null(),
            0,
            std::ptr::null(),
            0,
            out.as_mut_ptr(),
            out.len() / 3,
        );
        let elapsed = t.elapsed();
        assert!(n > 0, "pp_diff_lines returned {}", n);
        // 2000 处改动：每处 = 1 删 + 1 增，其余 18000 行是 equal。
        let mut deletes = 0;
        let mut inserts = 0;
        let mut equals = 0;
        for k in 0..n as usize {
            match out[k * 3] {
                0 => equals += 1,
                1 => inserts += 1,
                2 => deletes += 1,
                other => panic!("bad type {}", other),
            }
        }
        assert_eq!(deletes, 2000, "deletes");
        assert_eq!(inserts, 2000, "inserts");
        assert_eq!(equals, 18000, "equals");
        eprintln!("pp_diff_lines 20k lines / 2000 gaps: {:?}", elapsed);
        assert!(elapsed.as_millis() < 500, "too slow: {:?}", elapsed);
    }

    /// `Keys::build` 预分配容量后仍要产出逐行正确的归一化键（含尾部 `\r` / BOM 剥除）。
    #[test]
    fn keys_build_with_reserved_capacity_stays_correct() {
        let lines: Vec<String> = vec![
            "alpha\r".to_string(),
            "\u{FEFF}beta".to_string(),
            "".to_string(),
            "gamma  ".to_string(),
        ];
        let refs: Vec<&str> = lines.iter().map(|s| s.as_str()).collect();
        let k = Keys::build(&refs, DIFF_FLAG_IGNORE_TRAILING_WS);
        assert_eq!(k.get(0), b"alpha");
        assert_eq!(k.get(1), b"beta");
        assert_eq!(k.get(2), b"");
        assert_eq!(k.get(3), b"gamma");
        assert_eq!(k.off.len(), lines.len() + 1);
    }
}

/// v1.8：位并行 LCS（`BitLcs`）与行掩码（`Keys::build_masked` / `pp_diff_lines` 掩码入参）。
#[cfg(test)]
mod tests_bitlcs_and_mask {
    use super::*;

    fn encode_lines(lines: &[&str]) -> Vec<u8> {
        let mut buf = Vec::new();
        for l in lines {
            buf.extend_from_slice(&(l.len() as u32).to_le_bytes());
            buf.extend_from_slice(l.as_bytes());
        }
        buf
    }

    fn u16s(s: &str) -> Vec<u16> {
        s.encode_utf16().collect()
    }

    /// 经典 DP（`similarity_score` 的内部实现）算出来的 LCS 长度。
    fn classic_lcs(a: &[u16], b: &[u16]) -> usize {
        let (m, n) = (a.len(), b.len());
        let mut prev = vec![0u16; n + 1];
        let mut cur = vec![0u16; n + 1];
        for i in 1..=m {
            for j in 1..=n {
                cur[j] = if a[i - 1] == b[j - 1] {
                    prev[j - 1] + 1
                } else {
                    prev[j].max(cur[j - 1])
                };
            }
            std::mem::swap(&mut prev, &mut cur);
        }
        prev[n] as usize
    }

    /// 穷举 `{a,b}` 上长度 0..=5 的全部组合：位并行必须与经典 DP 逐条相同。
    #[test]
    fn bit_lcs_matches_classic_dp_exhaustively() {
        fn gen(len: usize) -> Vec<String> {
            if len == 0 {
                return vec![String::new()];
            }
            let mut out = Vec::new();
            for s in gen(len - 1) {
                out.push(format!("{}a", s));
                out.push(format!("{}b", s));
            }
            out
        }
        let mut all: Vec<String> = Vec::new();
        for len in 0..=5 {
            all.extend(gen(len));
        }
        let mut checked = 0;
        for a in &all {
            for b in &all {
                let av = u16s(a);
                let bv = u16s(b);
                let expect = classic_lcs(&av, &bv);
                match BitLcs::build(&av) {
                    Some(bit) => {
                        assert_eq!(bit.lcs(&bv), expect, "a={a:?} b={b:?}");
                        checked += 1;
                    }
                    None => assert!(av.is_empty(), "非空 ASCII 模式不该被拒"),
                }
            }
        }
        assert!(checked > 1000, "checked={checked}");
    }

    /// 随机串（含非 ASCII / 长 64 边界）：位并行结果必须与经典 DP 一致。
    #[test]
    fn bit_lcs_matches_classic_dp_on_random_inputs() {
        let mut seed = 0x9E37_79B9_7F4A_7C15u64;
        let mut next = || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed
        };
        let alphabets: [&[char]; 3] = [&['a', 'b', 'c'], &['a', '中', 'x', ' '], &['\u{1F600}', 'a', '=', ';']];
        let mut checked = 0;
        for round in 0..400 {
            let alpha = alphabets[round % alphabets.len()];
            let alen = 1 + (next() % 64) as usize; // 64 = 模式长度上限边界
            let blen = (next() % 90) as usize;
            let mut a: Vec<u16> = Vec::new();
            for _ in 0..alen {
                let c = alpha[(next() % alpha.len() as u64) as usize];
                a.extend(c.to_string().encode_utf16());
            }
            let mut b: Vec<u16> = Vec::new();
            for _ in 0..blen {
                let c = alpha[(next() % alpha.len() as u64) as usize];
                b.extend(c.to_string().encode_utf16());
            }
            let expect = classic_lcs(&a, &b);
            match BitLcs::build(&a) {
                Some(bit) => {
                    // lcs 的入参是 code unit 序列，与 similarity_score 完全同源
                    if b.iter().all(|&c| c < 128) || a.iter().all(|&c| c < 128) {
                        assert_eq!(bit.lcs(&b), expect, "round={round} a={a:?} b={b:?}");
                        checked += 1;
                    }
                }
                None => {
                    // 非 ASCII 或超过 64：必须确实是因为这两个原因
                    let n = a.len();
                    assert!(
                        n == 0 || n > 64 || a.iter().any(|&c| c >= 128),
                        "不该被拒：a={a:?}"
                    );
                }
            }
        }
        assert!(checked > 100, "checked={checked}");
    }

    /// 位并行算出来的千分比与 `similarity_score` 逐条相同（这是「语义不变」的核心断言）。
    #[test]
    fn bit_score_matches_similarity_score() {
        let mut seed = 0x1234_5678_9ABC_DEF1u64;
        let mut next = || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed
        };
        let words = ["final x_1 = compute(a, b);", "  return value.toString();", "if (a && b) {", "// 中文注释行", ""];
        let mut scored = 0;
        for _ in 0..300 {
            let pick = |k: usize, next: &mut dyn FnMut() -> u64| -> Vec<u16> {
                let mut s = String::new();
                for _ in 0..k {
                    s.push_str(words[(next() % words.len() as u64) as usize]);
                    s.push(' ');
                }
                if next() % 3 == 0 {
                    s = s.replace("final", "var").replace("compute", "calculate");
                }
                u16s(&s)
            };
            let a = pick(1 + (next() % 3) as usize, &mut next);
            let b = pick(1 + (next() % 3) as usize, &mut next);
            let mut prev = Vec::new();
            let mut cur = Vec::new();
            let expect = similarity_score(&a, &b, &mut prev, &mut cur);
            if let Some(bit) = BitLcs::build(&a) {
                if b.len() <= LONG_LINE {
                    // 调用方在 li == rj 时会直接给 1000，这里避开那条短路
                    if a != b {
                        assert_eq!(bit.score(a.len(), &b), expect, "a={a:?} b={b:?}");
                        scored += 1;
                    }
                }
            }
        }
        assert!(scored > 50, "scored={scored}");
    }

    /// 带掩码时走「全 BOM 剥除」的慢路径：与 Dart `_normKey` 在这条分支上的行为一致
    /// （Dart 只要带了 ignore 开关/行正则就不走那个「只剥行首 BOM」的快路径）。
    #[test]
    fn mask_uses_slow_bom_path_like_dart() {
        let lines = ["a\u{FEFF}b", "plain"];
        let mask = [0u8, 0];
        let k = Keys::build_masked(&lines, 0, Some(&mask));
        assert_eq!(k.get(0), b"ab");
        // 没有掩码、也没有任何 ignore 开关：保持快路径（只剥行首 BOM），别为了这个拖慢常规 diff。
        let k2 = Keys::build_masked(&lines, 0, None);
        assert_eq!(k2.get(0), "a\u{FEFF}b".as_bytes());
        let k3 = Keys::build(&lines, DIFF_FLAG_IGNORE_CASE);
        assert_eq!(k3.get(0), b"ab");
    }

    /// 掩码语义：掩码非 0 的行，键当空串 —— 与 Dart `_normKey` 返回 `''` 等价。
    #[test]
    fn mask_forces_empty_key() {
        let lines = ["alpha", "ts=2026-01-01", "beta"];
        let mask = [0u8, 1, 0];
        let k = Keys::build_masked(&lines, 0, Some(&mask));
        assert_eq!(k.get(0), b"alpha");
        assert_eq!(k.get(1), b"");
        assert_eq!(k.get(2), b"beta");
        // 掩码长度不符时按「无掩码」处理（不 panic、不报错）
        let k2 = Keys::build_masked(&lines, 0, Some(&mask[..2]));
        assert_eq!(k2.get(1), b"ts=2026-01-01");
    }

    /// 掩码走内核：被忽略的行两侧配对成 equal（与 Dart 侧把键归一成 `''` 的结果一致）。
    #[test]
    fn diff_lines_with_mask_ignores_masked_lines() {
        let a = ["alpha", "ts=111", "beta", "gamma"];
        let b = ["alpha", "ts=222", "beta", "gamma", "delta"];
        let ea = encode_lines(&a);
        let eb = encode_lines(&b);
        let ma = [0u8, 1, 0, 0];
        let mb = [0u8, 1, 0, 0, 0];
        let cap = a.len() + b.len() + 2;
        let mut out = vec![0i32; cap * 3];
        let n = pp_diff_lines(
            ea.as_ptr(),
            ea.len(),
            eb.as_ptr(),
            eb.len(),
            0,
            ma.as_ptr(),
            ma.len(),
            mb.as_ptr(),
            mb.len(),
            out.as_mut_ptr(),
            cap,
        );
        assert!(n >= 0, "pp_diff_lines={n}");
        let triples: Vec<(i32, i32, i32)> = (0..n as usize)
            .map(|i| (out[i * 3], out[i * 3 + 1], out[i * 3 + 2]))
            .collect();
        // 4 行相等（含被掩码的 ts 行）+ 1 行新增
        assert_eq!(
            triples,
            vec![
                (0, 0, 0),
                (0, 1, 1),
                (0, 2, 2),
                (0, 3, 3),
                (1, -1, 4),
            ],
            "masked diff"
        );
    }
}
