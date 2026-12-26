//! proxypin_core —— Proxypin 的高密度纯计算内核。
//!
//! v1：文本对比的「相似度加权行配对」(`pp_pair_lines`)。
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

use std::slice;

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

/// 相似度加权的行配对（保序、不交叉，只把相似度 ≥ `similarity` 的行配成「修改」）。
///
/// 与 Dart `_pairLines` 的相似度矩阵 + DP + 回溯完全等价：
/// ```
/// pp_pair_lines(left_ptr, left_len, right_ptr, right_len, similarity, out_ptr, out_capacity)
/// ```
/// 返回写入的配对数量（≥0）；-1 = 输入非法；-2 = 输出缓冲区不足。
#[no_mangle]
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
}
