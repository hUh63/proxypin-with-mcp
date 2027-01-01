//! 计时基准（`cargo test --release --offline -- --nocapture bench_`）。
//!
//! 只做「同一份输入、同一台机器、min-of-N」的对比，输出微秒/毫秒级结果，
//! 用来给 Rust 内核的优化留改前/改后的数字。不进 release 产物（`#[cfg(test)]`）。

use std::time::Instant;

use crate::{pp_diff_chars, pp_diff_lines, pp_pair_lines_v2};

fn encode_lines(lines: &[&str]) -> Vec<u8> {
    let mut buf = Vec::new();
    for l in lines {
        buf.extend_from_slice(&(l.len() as u32).to_le_bytes());
        buf.extend_from_slice(l.as_bytes());
    }
    buf
}

/// N 次取最小值（抖动大的机器上比平均值可靠）。
fn min_of<F: FnMut()>(n: usize, mut f: F) -> std::time::Duration {
    // 预热一次：首调用包含一次性的静态初始化。
    f();
    let mut best = std::time::Duration::from_secs(u64::MAX);
    for _ in 0..n {
        let t = Instant::now();
        f();
        let d = t.elapsed();
        if d < best {
            best = d;
        }
    }
    best
}

/// 20k 行「源码」：每 50 行改一处（行内小改），再搬走一段。
fn source_lines(n: usize) -> (Vec<String>, Vec<String>) {
    let mut a: Vec<String> = Vec::with_capacity(n);
    for i in 0..n {
        a.push(match i % 5 {
            0 => format!("  final value_{} = compute({}, \"item-{}\");", i, i * 7, i),
            1 => format!("  if (value_{} != null && value_{} > {}) {{", i, i, i * 3),
            2 => format!("    log.debug(\"step {} done in {}ms\");", i, i % 97),
            3 => format!("  // {} 行注释：这里说明一下为什么这么写", i),
            _ => format!("  return result_{}.toString();", i),
        });
    }
    let mut b = a.clone();
    for i in (30..n).step_by(50) {
        b[i] = format!("  final value_{} = compute({}, \"item-{}!\");", i, i * 7 + 1, i);
    }
    // 搬走一段（整段删 + 整段增）：/ 行级 diff 的锚点据此切分
    let moved: Vec<String> = b.drain(6000..6060).collect();
    b.splice(12000..12000, moved);
    (a, b)
}

fn diff_lines_call(a: &[u8], b: &[u8], flags: i32, out: &mut Vec<i32>) -> usize {
    let n = pp_diff_lines(
        a.as_ptr(),
        a.len(),
        b.as_ptr(),
        b.len(),
        flags,
        std::ptr::null(),
        0,
        std::ptr::null(),
        0,
        out.as_mut_ptr(),
        out.len(),
    );
    assert!(n >= 0);
    n as usize
}

#[test]
fn bench_diff_lines_20k() {
    let (a, b) = source_lines(20000);
    let av: Vec<&str> = a.iter().map(|s| s.as_str()).collect();
    let bv: Vec<&str> = b.iter().map(|s| s.as_str()).collect();
    let ab = encode_lines(&av);
    let bb = encode_lines(&bv);
    let mut out = vec![0i32; (av.len() + bv.len()) * 3];
    let mut triples = 0usize;
    let d = min_of(10, || {
        triples = diff_lines_call(&ab, &bb, 0, &mut out);
    });
    eprintln!("bench_diff_lines_20k: {:?} (triples={})", d, triples);
}

/// 与上面同一份输入，但每 10 行有 1 行「被忽略」（掩码），且两侧被忽略行的内容不同
/// —— 这就是 Dart 侧 `ignoreLinePattern` / 忽略区域现在的走法。
#[test]
fn bench_diff_lines_20k_masked() {
    let (a, mut b) = source_lines(20000);
    let mut mask_a = vec![0u8; a.len()];
    let mut mask_b = vec![0u8; b.len()];
    for i in (0..a.len()).step_by(10) {
        mask_a[i] = 1;
        mask_b[i] = 1;
        b[i] = format!("  // ts={} 被忽略的一行", i * 13);
    }
    let av: Vec<&str> = a.iter().map(|s| s.as_str()).collect();
    let bv: Vec<&str> = b.iter().map(|s| s.as_str()).collect();
    let ab = encode_lines(&av);
    let bb = encode_lines(&bv);
    let mut out = vec![0i32; (av.len() + bv.len()) * 3];
    let mut triples = 0usize;
    let d = min_of(10, || {
        let n = pp_diff_lines(
            ab.as_ptr(),
            ab.len(),
            bb.as_ptr(),
            bb.len(),
            0,
            mask_a.as_ptr(),
            mask_a.len(),
            mask_b.as_ptr(),
            mask_b.len(),
            out.as_mut_ptr(),
            out.len(),
        );
        assert!(n >= 0);
        triples = n as usize;
    });
    eprintln!("bench_diff_lines_20k_masked: {:?} (triples={})", d, triples);
}

/// 稠密相似块：`m×n ≤ PAIR_MAX_CELLS`（走 pair_block_dp），每一格都要算一次字符级 LCS。
fn dense_block(m: usize, n: usize) -> (Vec<String>, Vec<String>) {
    // 换掉标识符 + 打乱尾部实参顺序：公共前后缀很短，字符级 LCS 是真的要算满的
    // （真实 diff 里最常见的就是「同一行改了几个名字」）。
    let a: Vec<String> = (0..m)
        .map(|i| format!("  final item_{} = handler.process(request_{}, options, ctx);", i, i))
        .collect();
    let b: Vec<String> = (0..n)
        .map(|i| format!("  final task_{} = worker.handle_(payload_{}, settings, env);", i, i))
        .collect();
    (a, b)
}

#[test]
fn bench_pair_v2_dense_block() {
    let (a, b) = dense_block(120, 120);
    let av: Vec<&str> = a.iter().map(|s| s.as_str()).collect();
    let bv: Vec<&str> = b.iter().map(|s| s.as_str()).collect();
    let ab = encode_lines(&av);
    let bb = encode_lines(&bv);
    let mut out = vec![0i32; 120 * 2];
    let mut pairs = 0i32;
    let d = min_of(10, || {
        pairs = pp_pair_lines_v2(
            ab.as_ptr(),
            ab.len(),
            bb.as_ptr(),
            bb.len(),
            0,
            500,
            out.as_mut_ptr(),
            out.len(),
        );
    });
    eprintln!("bench_pair_v2_dense_block(120x120): {:?} (pairs={})", d, pairs);
}

#[test]
fn bench_pair_v2_banded_block() {
    let (a, b) = dense_block(300, 300);
    let av: Vec<&str> = a.iter().map(|s| s.as_str()).collect();
    let bv: Vec<&str> = b.iter().map(|s| s.as_str()).collect();
    let ab = encode_lines(&av);
    let bb = encode_lines(&bv);
    let mut out = vec![0i32; 300 * 2];
    let mut pairs = 0i32;
    let d = min_of(5, || {
        pairs = pp_pair_lines_v2(
            ab.as_ptr(),
            ab.len(),
            bb.as_ptr(),
            bb.len(),
            0,
            500,
            out.as_mut_ptr(),
            out.len(),
        );
    });
    eprintln!("bench_pair_v2_banded_block(300x300): {:?} (pairs={})", d, pairs);
}

#[test]
fn bench_diff_chars_long_line() {
    let left: String = (0..400).map(|i| format!("token{} ", i % 10)).collect();
    let right: String = (0..400).map(|i| format!("token{} ", (i + 5) % 10)).collect();
    let au: Vec<u16> = left.encode_utf16().collect();
    let bu: Vec<u16> = right.encode_utf16().collect();
    let mut out = vec![0i32; (au.len() + bu.len()) * 2];
    let mut written = 0i32;
    let d = min_of(20, || {
        written = pp_diff_chars(
            au.as_ptr(),
            au.len(),
            bu.as_ptr(),
            bu.len(),
            out.as_mut_ptr(),
            out.len(),
        );
    });
    eprintln!("bench_diff_chars_400x400: {:?} (written={})", d, written);
}

/// 微基准：同一批行对，位并行 LCS（现在的实现）vs 经典字符 DP（改前的实现）。
/// 同一个进程里跑，排除机器差异 —— 「改前/改后」的差值就是这一项。
#[test]
fn bench_similarity_bitlcs_vs_classic() {
    let (a, b) = dense_block(60, 60);
    let av: Vec<Vec<u16>> = a.iter().map(|s| s.encode_utf16().collect()).collect();
    let bv: Vec<Vec<u16>> = b.iter().map(|s| s.encode_utf16().collect()).collect();

    let mut prev: Vec<u16> = Vec::new();
    let mut cur: Vec<u16> = Vec::new();
    let mut acc = 0i64;
    let classic = min_of(10, || {
        acc = 0;
        for l in &av {
            for r in &bv {
                acc += crate::similarity_score(l, r, &mut prev, &mut cur) as i64;
            }
        }
    });

    let mut acc2 = 0i64;
    let bit = min_of(10, || {
        acc2 = 0;
        for l in &av {
            let t = crate::BitLcs::build(l);
            for r in &bv {
                acc2 += match &t {
                    Some(t) => t.score(l.len(), r) as i64,
                    None => crate::similarity_score(l, r, &mut prev, &mut cur) as i64,
                };
            }
        }
    });
    assert_eq!(acc, acc2, "两条路径的相似度累加必须相同");
    eprintln!(
        "bench_similarity_bitlcs_vs_classic(3600 pairs): classic={:?} bit={:?} speedup={:.1}x",
        classic,
        bit,
        classic.as_secs_f64() / bit.as_secs_f64()
    );
}
