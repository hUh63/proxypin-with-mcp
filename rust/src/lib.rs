//! proxypin_core —— Proxypin 的高密度纯计算内核。
//!
//! v1：文本对比的「相似度加权行配对」(`pp_pair_lines`)。
//!
//! Dart 侧 `text_diff.dart` 的 `_pairLines` 在 20000 格（`_pairMaxCells`）以内，
//! 每一格（删除行 × 新增行）都要算一次字符级 LCS 相似度（O(len²)），再做一次
//! (m+1)×(n+1) 的 DP 与回溯。这是整个 diff 最耗 CPU 的一段：在 Dart 里几十毫秒
//! 到几百毫秒（大块、长行时更慢），Rust release 下通常只需几毫秒。
//!
//! 输入/输出全部走 C ABI，不依赖任何第三方 crate（离线也能构建）：
//! - 行列表的编码：每行 `[u32 LE 长度][UTF-8 字节]` 依次拼接；
//! - 输出：`[left0, right0, left1, right1, ...]`，返回值是配对数，
//!   -1 = 输入非法，-2 = 输出缓冲区不够大。

use std::slice;

/// 与 Dart 侧 `_pairMaxCells` 保持一致：超过它退化为按位置配对。
const PAIR_MAX_CELLS: usize = 20000;
/// 与 Dart 侧 `_similarityScore` 保持一致：超长行不做字符级 LCS，用共同前缀比例。
const LONG_LINE: usize = 2000;

/// 两行的相似度（千分比，0..1000）：字符级 LCS 长度占较长行长度的比例。
/// 与 Dart `_similarityScore` 逐行等价（输入都是 UTF-16 code units）。
fn similarity_score(a: &[u16], b: &[u16], prev: &mut Vec<i32>, cur: &mut Vec<i32>) -> i32 {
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
        prev[..need].fill(0);
        for i in 1..=am {
            let ai = a[prefix + i - 1];
            cur[0] = 0;
            for j in 1..=bn {
                cur[j] = if ai == b[prefix + j - 1] {
                    prev[j - 1] + 1
                } else {
                    let up = prev[j];
                    let left = cur[j - 1];
                    if left > up {
                        left
                    } else {
                        up
                    }
                };
            }
            std::mem::swap(prev, cur);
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
        let l16: Vec<Vec<u16>> = lefts.iter().map(|s| s.encode_utf16().collect()).collect();
        let r16: Vec<Vec<u16>> = rights.iter().map(|s| s.encode_utf16().collect()).collect();
        let mut sim = vec![0i32; m * n];
        let mut max_sim = 0i32;
        let mut sprev: Vec<i32> = Vec::new();
        let mut scur: Vec<i32> = Vec::new();
        for i in 0..m {
            let li = l16[i].len();
            let row_base = i * n;
            for j in 0..n {
                let v = if l16[i] == r16[j] {
                    1000
                } else {
                    let lj = r16[j].len();
                    let shorter = li.min(lj);
                    let longer = li.max(lj);
                    // 长度比都够不到阈值时，这一对不可能配对 —— 跳过字符级 LCS（与 Dart 同）。
                    if longer == 0 || (shorter * 1000 / longer) < similarity as usize {
                        0
                    } else {
                        similarity_score(&l16[i], &r16[j], &mut sprev, &mut scur)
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
}
