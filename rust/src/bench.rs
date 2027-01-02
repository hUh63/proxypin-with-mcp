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

// ---------------------------------------------------------------------------
// v1.69 文本工具内核：CSV 记录切分 / 简繁单字映射
// ---------------------------------------------------------------------------

/// 造一份「真 CSV」：每行 10 列，混着中文、引号转义、引号内逗号与引号内换行。
fn sample_csv(rows: usize) -> String {
    let mut s = String::with_capacity(rows * 160);
    s.push_str("id,name,email,city,note,amount,status,created_at,remark,tag\n");
    for i in 0..rows {
        s.push_str(&format!(
            "{},张三{},\"user{}@example.com\",\"北京市, 朝阳区\",\"说 \"\"你好\"\" 的第 {} 行\",{}.50,active,2026-01-{:02} 12:00:00,,\"a,b\"\n",
            i, i, i, i, i, (i % 28) + 1
        ));
    }
    s
}

/// Rust 侧实测：`pp_csv_records` 切分 4 万行 CSV 的耗时与吞吐，
/// 并与「逐格一个 Vec<u16>」的 Dart 直译结构（`csv_records_ref`）对照。
#[test]
fn bench_csv_records_40k_rows() {
    let csv = sample_csv(40_000);
    let bytes = csv.len();
    let text: Vec<u16> = csv.encode_utf16().collect();
    // 先探一次尺寸（-2 协议），再按实际需求分配输出缓冲
    let mut probe = [0u32; 8];
    let r = crate::textkit::pp_csv_records(
        text.as_ptr(),
        text.len(),
        b',' as i32,
        probe.as_mut_ptr(),
        8,
        std::ptr::null_mut(),
        0,
        std::ptr::null_mut(),
        0,
    );
    assert_eq!(r, -2);
    let mut rows = vec![0u32; probe[0] as usize];
    let mut ends = vec![0u32; probe[1] as usize];
    let mut blob = vec![0u16; probe[2] as usize];
    let mut got = 0i32;
    let flat = min_of(20, || {
        got = crate::textkit::pp_csv_records(
            text.as_ptr(),
            text.len(),
            b',' as i32,
            rows.as_mut_ptr(),
            rows.len(),
            ends.as_mut_ptr(),
            ends.len(),
            blob.as_mut_ptr(),
            blob.len(),
        );
    });
    assert_eq!(got, probe[0] as i32);
    // 对照：Dart 的「每格一个 StringBuffer」结构直译（每格一次小分配 + 两次拷贝）
    let naive = min_of(20, || {
        let v = crate::textkit::csv_records_ref(&text, b',' as u16);
        std::hint::black_box(v.len());
    });
    eprintln!(
        "bench_csv_records_40k_rows: 输入 {:.2} MB({} code units) → {} 行 / {} 格；flat(Rust 内核)={:?} ({:.1} MB/s) | naive(Dart 结构直译)={:?} ({:.1} MB/s) | 提速 {:.1}x",
        bytes as f64 / 1048576.0,
        text.len(),
        probe[0],
        probe[1],
        flat,
        bytes as f64 / 1048576.0 / flat.as_secs_f64(),
        naive,
        bytes as f64 / 1048576.0 / naive.as_secs_f64(),
        naive.as_secs_f64() / flat.as_secs_f64(),
    );
}

/// 造一份中文长文本（约 1 MB）：混合简繁与标点。
fn sample_zh(target_chars: usize) -> String {
    let unit = "本工具用于对接口请求与响应做对比分析，包含简繁转换、编码识别、差异高亮等功能。";
    let mut s = String::with_capacity(target_chars * 3);
    while s.chars().count() < target_chars {
        s.push_str(unit);
    }
    s
}

/// Rust 侧实测：`pp_zh_map` 转换 1 MB 中文（约 34 万汉字）的耗时与吞吐。
/// 对照实现 `naive_zh_map` 直译 Dart 的 `input.runes` + `Map<int,int>` 查表。
#[test]
fn bench_zh_map_1mb() {
    fn naive_zh_map(input: &[u16], map: &std::collections::HashMap<u16, u16>) -> Vec<u16> {
        let mut out: Vec<u16> = Vec::with_capacity(input.len());
        for c in input {
            match map.get(c) {
                Some(v) => out.push(*v),
                None => out.push(*c),
            }
        }
        out
    }
    let text = sample_zh(350_000);
    let bytes = text.len();
    let chars = text.chars().count();
    let input: Vec<u16> = text.encode_utf16().collect();
    // 用与内核同一套表构建 HashMap（只为了给对照实现一个等价输入）
    let mut map: std::collections::HashMap<u16, u16> = std::collections::HashMap::new();
    for (a, b) in crate::zh_tables::SIMP.chars().zip(crate::zh_tables::TRAD.chars()) {
        if a != b {
            map.insert(a as u16, b as u16);
        }
    }
    let mut out = vec![0u16; input.len()];
    let mut n = 0i32;
    let fast = min_of(20, || {
        n = crate::textkit::pp_zh_map(input.as_ptr(), input.len(), 1, out.as_mut_ptr(), out.len());
    });
    assert_eq!(n, input.len() as i32);
    let mut naive_len = 0usize;
    let naive = min_of(20, || {
        let v = naive_zh_map(&input, &map);
        naive_len = v.len();
        std::hint::black_box(&v);
    });
    assert_eq!(naive_len, input.len());
    eprintln!(
        "bench_zh_map_1mb: 输入 {:.2} MB({} 汉字) → {} code units；pp_zh_map={:?} ({:.1} MB/s) | naive(runes+HashMap 直译)={:?} ({:.1} MB/s) | 提速 {:.1}x",
        bytes as f64 / 1048576.0,
        chars,
        input.len(),
        fast,
        bytes as f64 / 1048576.0 / fast.as_secs_f64(),
        naive,
        bytes as f64 / 1048576.0 / naive.as_secs_f64(),
        naive.as_secs_f64() / fast.as_secs_f64(),
    );
}

// ---------------------------------------------------------------------------
// v1.69 / v1.70：表格按内容配对行 + 文本统计
// ---------------------------------------------------------------------------

/// Dart `_cellEq` 归一化的直译（trim + `\s+` 折叠成单空格 + toLowerCase）。
/// 数据是 ASCII，所以 `make_ascii_lowercase` 与 Dart 的 `toLowerCase` 等价。
fn norm_cell(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut pending_space = false;
    for ch in s.chars() {
        if ch.is_whitespace() {
            pending_space = true;
        } else {
            if pending_space && !out.is_empty() {
                out.push(' ');
            }
            pending_space = false;
            out.push(ch);
        }
    }
    out.make_ascii_lowercase();
    out
}

/// 造一张 rows × cols 的表：单元格里带多余空白与大小写差异，逼归一化真干活。
fn sample_table(rows: usize, cols: usize, offset: usize) -> Vec<Vec<String>> {
    let mut t = Vec::with_capacity(rows);
    for i in 0..rows {
        let mut row = Vec::with_capacity(cols);
        for c in 0..cols {
            row.push(match c % 4 {
                0 => format!("  User_{}_{}  ", i + offset, c),
                1 => format!("订单  {} 号", i * 7 + offset),
                2 => format!("2026-01-{:02} 12:00:0{}", (i % 28) + 1, c),
                _ => format!("  ACTIVE-{} ", (i + offset) % 5),
            });
        }
        t.push(row);
    }
    t
}

/// Rust 侧实测：400×400 行 × 8 列的表格「按内容配贪婪配对」（`_alignRowsIgnoreOrder` 第二轮）。
///
/// 对照 A（naive）= Dart 旧结构直译：O(行²·列) 次「归一化两个单元格 + 比较字符串」；
/// 本轮 B    = 每格归一化一次 → 编号成 u32 → `pp_table_pair` 只比整数。
#[test]
fn bench_table_pair_400x400() {
    let nl = 400usize;
    let nr = 400usize;
    let cols = 8usize;
    let left = sample_table(nl, cols, 0);
    // 右侧：同样的行但顺序不同 + 改了一格，逼第二轮真配对（第一轮签名全不中）
    let mut right = sample_table(nr, cols, 0);
    right.reverse();
    for (k, row) in right.iter_mut().enumerate() {
        if k % 3 == 0 {
            row[1] = format!("{} 改", row[1]);
        }
    }
    let mask = vec![1u32; cols];

    // ---- A：Dart 旧结构直译 ----
    let naive_fn = || -> Vec<(i32, i64)> {
        let mut matched = vec![0u32; nr];
        let mut out: Vec<(i32, i64)> = Vec::with_capacity(nl);
        for i in 0..nl {
            let mut best_j: i32 = -1;
            let mut best_same: i64 = 0;
            for j in 0..nr {
                if matched[j] != 0 {
                    continue;
                }
                let mut same = 0i64;
                let mut changed: Vec<usize> = Vec::new();
                for c in 0..cols {
                    if mask[c] == 0 {
                        continue;
                    }
                    if norm_cell(&left[i][c]) == norm_cell(&right[j][c]) {
                        same += 1;
                    } else {
                        changed.push(c);
                    }
                }
                if same > best_same {
                    best_same = same;
                    best_j = j as i32;
                }
            }
            if best_j >= 0 && best_same * 2 >= cols as i64 {
                matched[best_j as usize] = 1;
                out.push((best_j, best_same));
            } else {
                out.push((-1, 0));
            }
        }
        out
    };

    // ---- B：本轮（归一化一次 + u32 编号 + 内核）----
    let fast_fn = || -> Vec<(i32, i64)> {
        use std::collections::HashMap;
        let mut ids: HashMap<String, u32> = HashMap::new();
        let mut next = 1u32;
        let mut id_of = |s: &str| -> u32 {
            match ids.get(s) {
                Some(v) => *v,
                None => {
                    let v = next;
                    next += 1;
                    ids.insert(s.to_string(), v);
                    v
                }
            }
        };
        let mut lf: Vec<u32> = Vec::with_capacity(nl * cols);
        for r in &left {
            for s in r {
                lf.push(id_of(s));
            }
        }
        let mut rf: Vec<u32> = Vec::with_capacity(nr * cols);
        for r in &right {
            for s in r {
                rf.push(id_of(s));
            }
        }
        let mut matched = vec![0u32; nr];
        let stride = 3 + cols;
        let mut out = vec![0i32; nl * stride];
        let r = crate::textkit::pp_table_pair(
            nl as i32,
            nr as i32,
            cols as i32,
            lf.as_ptr(),
            rf.as_ptr(),
            mask.as_ptr(),
            matched.as_mut_ptr(),
            out.as_mut_ptr(),
            out.len(),
        );
        assert_eq!(r, nl as i32);
        (0..nl).map(|i| (out[i * stride], out[i * stride + 1] as i64)).collect()
    };

    let a = naive_fn();
    let b = fast_fn();
    assert_eq!(a, b, "两条路径必须给出同一份配对结果");
    let naive = min_of(5, || {
        std::hint::black_box(naive_fn());
    });
    let fast = min_of(5, || {
        std::hint::black_box(fast_fn());
    });
    // 内核单独跑（不含归一化）：剩下的只有整数比较
    let mut matched = vec![0u32; nr];
    let mut out = vec![0i32; nl * (3 + cols)];
    let lf: Vec<u32> = left.iter().flatten().map(|s| (s.len() % 97) as u32).collect();
    let rf: Vec<u32> = right.iter().flatten().map(|s| (s.len() % 97) as u32).collect();
    let kernel_only = min_of(5, || {
        let r = crate::textkit::pp_table_pair(
            nl as i32,
            nr as i32,
            cols as i32,
            lf.as_ptr(),
            rf.as_ptr(),
            mask.as_ptr(),
            matched.as_mut_ptr(),
            out.as_mut_ptr(),
            out.len(),
        );
        std::hint::black_box(r);
    });
    let pairs = a.iter().filter(|(j, _)| *j >= 0).count();
    eprintln!(
        "bench_table_pair_400x400: {}×{} 行 × {} 列（{} 对候选、{} 次单元格比较）→ 配上 {} 行；naive(Dart 结构：逐次归一化)={:?} | 本轮(归一化一次+u32 编号+内核)={:?} | 提速 {:.1}x | 内核单独={:?}",
        nl, nr, cols, nl * nr, nl * nr * cols, pairs,
        naive, fast, naive.as_secs_f64() / fast.as_secs_f64(), kernel_only,
    );
}

/// 造一份约 `target` 字节的混合文本（ASCII + 中文 + emoji + 换行）。
fn sample_mixed(target: usize) -> String {
    let unit = "  final value = compute(i, \"item\"); // 注释：说明一下\n\tlogger.info(\"步骤 {} 完成\", i);\n😀 表情与中文混排，检查代理对计数。\r\n";
    let mut s = String::with_capacity(target + unit.len());
    while s.len() < target {
        s.push_str(unit);
    }
    s
}

/// Rust 侧实测：`pp_utf8_len` / `pp_text_stats` / `pp_text_structure` 在 2 MB 混合文本上的吞吐。
///
/// 对照 `naive_utf8` 直译 Dart 的 `codeUnitAt` 循环（每步带一次边界检查），
/// 以及 `naive_stats` 直译 `TextStats.of`。
#[test]
fn bench_text_stats_2mb() {
    let text = sample_mixed(2 * 1024 * 1024);
    let mb = text.len() as f64 / 1048576.0;
    let units: Vec<u16> = text.encode_utf16().collect();

    let naive_utf8 = || -> i64 {
        let mut bytes = 0i64;
        let n = units.len();
        let mut i = 0usize;
        while i < n {
            let c = units[i] as u32;
            if c < 0x80 {
                bytes += 1;
            } else if c < 0x800 {
                bytes += 2;
            } else if (0xD800..=0xDBFF).contains(&c) {
                if i + 1 < n {
                    let d = units[i + 1] as u32;
                    if (0xDC00..=0xDFFF).contains(&d) {
                        bytes += 4;
                        i += 1;
                    } else {
                        bytes += 3;
                    }
                } else {
                    bytes += 3;
                }
            } else {
                bytes += 3;
            }
            i += 1;
        }
        bytes
    };
    let fast_res = crate::textstats::pp_utf8_len(units.as_ptr(), units.len(), 0, units.len());
    assert_eq!(naive_utf8(), fast_res, "字节数必须一致");
    let a = min_of(10, || {
        std::hint::black_box(naive_utf8());
    });
    let b = min_of(10, || {
        std::hint::black_box(crate::textstats::pp_utf8_len(units.as_ptr(), units.len(), 0, units.len()));
    });

    let mut out = [0i64; 8];
    let r = crate::textstats::pp_text_stats(units.as_ptr(), units.len(), 0, units.len(), out.as_mut_ptr());
    assert_eq!(r, 0);
    let stats_t = min_of(10, || {
        let mut o = [0i64; 8];
        std::hint::black_box(crate::textstats::pp_text_stats(
            units.as_ptr(), units.len(), 0, units.len(), o.as_mut_ptr(),
        ));
    });
    let struct_t = min_of(10, || {
        let mut o = [0i64; 9];
        std::hint::black_box(crate::textstats::pp_text_structure(
            units.as_ptr(), units.len(), o.as_mut_ptr(),
        ));
    });
    eprintln!(
        "bench_text_stats_2mb: 输入 {:.2} MB({} code units)；pp_utf8_len={:?} ({:.0} MB/s) | naive(codeUnitAt 直译)={:?} ({:.0} MB/s) | pp_text_stats={:?} ({:.0} MB/s) | pp_text_structure={:?} ({:.0} MB/s) | 行={} 词={} 段落={}",
        mb, units.len(), b, mb / b.as_secs_f64(), a, mb / a.as_secs_f64(),
        stats_t, mb / stats_t.as_secs_f64(), struct_t, mb / struct_t.as_secs_f64(),
        out[0], out[1], out[7],
    );
}

/// 造一份约 `target` 字节的「真实感」源码（Dart/JS 风格：字符串、行注释、块注释、
/// 括号嵌套、少量全角标点与中文标识符）。
fn sample_code(target: usize) -> String {
    let unit = concat!(
        "  final value = compute(i, \"item-\", 1.5e3); // 注释：说明这一行为什么这么写\n",
        "  if (value != null && value > 10) {\n",
        "    /* 块注释块注释 */ log.debug(\"step done in ms\");\n",
        "  }\n",
        "  var re = /https?:\\/\\//; /* x */ return result.toString();\n",
        "  final 变量 = （1，2）；\n",
    );
    let mut s = String::with_capacity(target + unit.len());
    while s.len() < target {
        s.push_str(unit);
    }
    s
}

/// Dart `_scanAndCheck` 的直译（同结构复刻）：`codeUnits.toList()` 生成一份
/// growable `List<int>`（Dart 里每个元素 8 字节），循环里逐索引读源串、写列表，
/// 末尾 `String.fromCharCodes` 重建整份文本。
///
/// 产出的四张表（events / idents / lines / stack）**与内核完全同形同量**，
/// 这样两者的差值就只来自「数据结构与索引方式」，而不是「谁少干了活」。
/// 真实 Dart 侧还要为每条诊断建 `LintDiagnostic` 对象 + 拼双语消息，那部分这里
/// 没算，所以这个耗时仍然是 Dart 的下界。
fn dart_like_scan(src: &[u16], flags: i32) -> usize {
    const SPACE: i64 = 32;
    let n = src.len();
    // Dart: src.codeUnits.toList()
    let mut units: Vec<i64> = src.iter().map(|&c| c as i64).collect();
    let mut events: Vec<i32> = Vec::new();
    let mut idents: Vec<i32> = Vec::new();
    let mut lines: Vec<i32> = Vec::new();
    let mut stack: Vec<i32> = Vec::new();
    let (p_slash, p_js, p_sql, p_hash, p_block, p_verb, p_apos, p_triple) = (
        flags & 1 != 0,
        flags & 2 != 0,
        flags & 4 != 0,
        flags & 8 != 0,
        flags & 16 != 0,
        flags & 32 != 0,
        flags & 64 != 0,
        flags & 128 != 0,
    );
    let mut line_start_depth = 0usize;
    let mut line_top: i32 = 0;
    let mut i = 0usize;
    let mut in_line_comment = false;
    let mut block_end: Option<&[u16]> = None;
    let open: &[u16] = &[0x2f, 0x2a];
    let close: &[u16] = &[0x2a, 0x2f];
    while i < n {
        let c = src[i];
        if c == 10 {
            lines.push(line_top);
            lines.push(stack.len() as i32 / 2 - line_start_depth as i32);
            line_start_depth = stack.len() / 2;
            line_top = if stack.is_empty() { 0 } else { stack[stack.len() - 2] };
        }
        if in_line_comment {
            if c != 10 {
                units[i] = SPACE;
            } else {
                in_line_comment = false;
            }
            i += 1;
            continue;
        }
        if let Some(be) = block_end {
            if i + be.len() <= n && &src[i..i + be.len()] == be {
                for k in 0..be.len() {
                    if i + k < n {
                        units[i + k] = SPACE;
                    }
                }
                i += be.len();
                block_end = None;
                continue;
            }
            if c != 10 {
                units[i] = SPACE;
            }
            i += 1;
            continue;
        }
        if p_slash && c == 0x2f && i + 1 < n {
            let c2 = src[i + 1];
            if c2 == 0x2f {
                in_line_comment = true;
                units[i] = SPACE;
                units[i + 1] = SPACE;
                i += 2;
                continue;
            }
            if c2 == 0x2a && p_block {
                block_end = Some(close);
                units[i] = SPACE;
                units[i + 1] = SPACE;
                i += 2;
                continue;
            }
            if p_js && crate::codelint::looks_like_regex_start(src, i) {
                let end = crate::codelint::skip_regex_literal(src, i);
                if end > i as isize {
                    i = end as usize;
                    continue;
                }
            }
        }
        if p_sql && c == 0x2d && i + 1 < n && src[i + 1] == 0x2d {
            in_line_comment = true;
            units[i] = SPACE;
            units[i + 1] = SPACE;
            i += 2;
            continue;
        }
        if p_hash && c == 0x23 {
            in_line_comment = true;
            units[i] = SPACE;
            i += 1;
            continue;
        }
        if p_block && i + open.len() <= n && &src[i..i + open.len()] == open {
            block_end = Some(close);
            for k in 0..open.len() {
                units[i + k] = SPACE;
            }
            i += open.len();
            continue;
        }
        if p_verb && c == 0x40 && i + 1 < n && src[i + 1] == 0x22 {
            let start = i;
            i += 2;
            let mut closed = false;
            while i < n {
                if src[i] == 0x22 {
                    if i + 1 < n && src[i + 1] == 0x22 {
                        i += 2;
                        continue;
                    }
                    i += 1;
                    closed = true;
                    break;
                }
                i += 1;
            }
            if !closed {
                events.extend_from_slice(&[start as i32, 2, 0, 0, 0, 0]);
            }
            continue;
        }
        if c == 0x22 || c == 0x27 {
            if p_apos && c == 0x27 && i + 1 < n && crate::codelint::is_id_start(src[i + 1]) {
                let next = if i + 2 < n { src[i + 2] } else { 32 };
                if next != 0x27 {
                    i += 1;
                    continue;
                }
            }
            if p_triple && i + 2 < n && src[i + 1] == c && src[i + 2] == c {
                let start = i;
                i += 3;
                let mut closed = false;
                while i < n {
                    let ch = src[i];
                    if ch == 0x5c {
                        i += 2;
                        continue;
                    }
                    if ch == c && i + 2 < n && src[i + 1] == c && src[i + 2] == c {
                        i += 3;
                        closed = true;
                        break;
                    }
                    i += 1;
                }
                if !closed {
                    events.extend_from_slice(&[start as i32, 3, 1, 0, 0, 0]);
                }
                continue;
            }
            let start = i;
            i += 1;
            let mut closed = false;
            while i < n {
                let ch = src[i];
                if ch == 0x5c {
                    i += 2;
                    continue;
                }
                if ch == c {
                    if p_sql && i + 1 < n && src[i + 1] == c {
                        i += 2;
                        continue;
                    }
                    i += 1;
                    closed = true;
                    break;
                }
                if ch == 10 {
                    break;
                }
                i += 1;
            }
            if !closed {
                events.extend_from_slice(&[start as i32, 1, 2, 0, 0, 0]);
            }
            continue;
        }
        if crate::codelint::is_full_width(c) {
            events.extend_from_slice(&[i as i32, 1, 3, c as i32, 0, 0]);
        }
        if crate::codelint::is_id_start(c) {
            let start = i;
            i += 1;
            while i < n && crate::codelint::is_id_part(src[i]) {
                i += 1;
            }
            idents.push(start as i32);
            idents.push(i as i32);
            continue;
        }
        if (0x30..=0x39).contains(&c) {
            i += 1;
            while i < n {
                let ch = src[i];
                let ascii = (0x30..=0x39).contains(&ch)
                    || (0x61..=0x7a).contains(&ch)
                    || (0x41..=0x5a).contains(&ch)
                    || ch == 0x5f;
                if ascii || ch == 0x2e {
                    i += 1;
                } else {
                    break;
                }
            }
            continue;
        }
        if c == 0x7b || c == 0x28 || c == 0x5b {
            stack.push(c as i32);
            stack.push(i as i32);
            i += 1;
            continue;
        }
        if c == 0x7d || c == 0x29 || c == 0x5d {
            if stack.is_empty() {
                events.extend_from_slice(&[i as i32, 1, 4, c as i32, 0, 0]);
            } else {
                let at = stack.pop().unwrap();
                let open_ch = stack.pop().unwrap();
                let want = if open_ch == 0x7b {
                    0x7d
                } else if open_ch == 0x28 {
                    0x29
                } else {
                    0x5d
                };
                if c as i32 != want {
                    events.extend_from_slice(&[i as i32, 1, 5, want, open_ch, 1]);
                }
                let _ = at;
            }
            i += 1;
            continue;
        }
        i += 1;
    }
    // Dart: String.fromCharCodes(units) —— 再整份走一遍
    let rebuilt: Vec<u16> = units.iter().map(|&v| v as u16).collect();
    let s = String::from_utf16(&rebuilt).unwrap();
    s.len() + events.len() + idents.len() + lines.len() + stack.len()
}

/// 一次真实的 `pp_code_scan` 调用路径：把文本拷进复用缓冲（Dart 侧每次都要做的
/// `codeUnits` 拷贝）+ 一次 FFI 调用。
#[allow(clippy::too_many_arguments)]
fn scan_call(
    units: &[u16],
    flags: i32,
    buf: &mut Vec<u16>,
    events: &mut Vec<i32>,
    idents: &mut Vec<i32>,
    lines: &mut Vec<i32>,
    stack: &mut Vec<i32>,
    counts: &mut [i32; 4],
) -> i32 {
    buf.clone_from_slice(units);
    crate::codelint::pp_code_scan(
        buf.as_mut_ptr(),
        buf.len(),
        flags,
        0x2a2f,
        2,
        0x2f2a,
        2,
        events.as_mut_ptr(),
        events.len(),
        idents.as_mut_ptr(),
        idents.len(),
        lines.as_mut_ptr(),
        lines.len(),
        stack.as_mut_ptr(),
        stack.len(),
        counts.as_mut_ptr(),
    )
}

/// Rust 侧实测：`pp_code_scan`（Dart `code_lint.dart::_scanAndCheck` 词法/掩码段）
/// 在 512 KB 真实感源码上的耗时，对照 `dart_like_scan`（同结构直译 Dart）。
#[test]
fn bench_code_scan_512kb() {
    use crate::codelint::{
        code_scan_core, F_BLOCK_COMMENT, F_JS_REGEX, F_SLASH_COMMENT, F_TRIPLE_QUOTE,
    };
    let text = sample_code(512 * 1024);
    let mb = text.len() as f64 / 1048576.0;
    let units: Vec<u16> = text.encode_utf16().collect();
    let flags = F_SLASH_COMMENT | F_JS_REGEX | F_BLOCK_COMMENT | F_TRIPLE_QUOTE;

    let naive_t = min_of(10, || {
        std::hint::black_box(dart_like_scan(&units, flags));
    });

    let mut buf: Vec<u16> = units.clone();
    let mut events: Vec<i32> = vec![0; 1024];
    let mut idents: Vec<i32> = vec![0; 1024];
    let mut lines: Vec<i32> = vec![0; 1024];
    let mut stack: Vec<i32> = vec![0; 1024];
    let mut counts = [0i32; 4];
    // 首次调用走真实协议：-2 → 按 out_counts 扩容 → 重试
    let mut r = scan_call(
        &units, flags, &mut buf, &mut events, &mut idents, &mut lines, &mut stack, &mut counts,
    );
    if r == -2 {
        events.resize(counts[0] as usize, 0);
        idents.resize(counts[1] as usize, 0);
        lines.resize(counts[2] as usize, 0);
        stack.resize(counts[3] as usize, 0);
        r = scan_call(
            &units, flags, &mut buf, &mut events, &mut idents, &mut lines, &mut stack, &mut counts,
        );
    }
    assert_eq!(r, 0, "扩容后必须成功");
    let n_events = counts[0];

    let kernel_t = min_of(10, || {
        std::hint::black_box(scan_call(
            &units, flags, &mut buf, &mut events, &mut idents, &mut lines, &mut stack,
            &mut counts,
        ));
    });
    let core_t = min_of(10, || {
        std::hint::black_box(code_scan_core(&units, flags, &[0x2f, 0x2a], &[0x2a, 0x2f]).unwrap());
    });

    eprintln!(
        "bench_code_scan_512kb: 输入 {:.2} MB（{} code units，{} 行）→ 诊断事件 {} 条 / 标识符 {} 个 / 行表 {} 项\n  \
dart_like_scan(同结构直译：toList + 逐索引 + fromCharCodes) = {:?} ({:.0} MB/s)\n  \
pp_code_scan 内核+入参拷贝(真实调用路径)                 = {:?} ({:.0} MB/s)\n  \
pp_code_scan 内核纯算                                    = {:?} ({:.0} MB/s)\n  \
提速 = {:.1}x（对同结构直译）；内核纯算提速 = {:.1}x",
        mb,
        units.len(),
        units.iter().filter(|&&c| c == 10).count(),
        counts[0],
        counts[1] / 2,
        counts[2] / 2,
        naive_t,
        mb / naive_t.as_secs_f64(),
        kernel_t,
        mb / kernel_t.as_secs_f64(),
        core_t,
        mb / core_t.as_secs_f64(),
        naive_t.as_secs_f64() / kernel_t.as_secs_f64(),
        naive_t.as_secs_f64() / core_t.as_secs_f64(),
    );
}

// ---------------------------------------------------------------------------
// v1.70：行级检查（分号 / case / 缩进）与控制关键字检查
// ---------------------------------------------------------------------------

fn tdart_trim_right(s: &str) -> &str {
    s.trim_end_matches(|c| c == ' ' || c == '\t' || c == '\r')
}

/// Dart `_checkSemicolons` + `_checkCaseLabels` + `_checkIndent` 的直译：
/// 三段各自 `src.split('\n')` / `masked.split('\n')` 建两份 `List<String>`
/// （Dart 里每个子串都是一次分配），逐行 `_trimRight` / `trimLeft` / `trim`
/// 又各建一个子串。返回事件条数（与内核同形，保证比的是同一件事）。
fn dart_like_line_lint(src: &str, masked: &str, tops: &[i32], deltas: &[i32], flags: i32) -> usize {
    let mut ev = 0usize;
    let skip_heads = [
        "case ", "default", "else", "do", "try", "finally", "catch", "template", "@", "#",
        "public:", "private:", "protected:", "internal:", "//", "/*", "*", "}", "where ", ":",
    ];
    if flags & 1 != 0 {
        let raw_lines: Vec<String> = src.split('\n').map(|s| s.to_string()).collect();
        let mask_lines: Vec<String> = masked.split('\n').map(|s| s.to_string()).collect();
        let mut offset = 0usize;
        for line in 0..mask_lines.len().min(raw_lines.len()) {
            let mask = mask_lines[line].clone();
            let _line_start = offset;
            offset += raw_lines[line].len() + 1;
            let trimmed_right = tdart_trim_right(&mask).to_string();
            if trimmed_right.is_empty() {
                continue;
            }
            if mask.trim().to_string().is_empty() {
                continue;
            }
            if line < deltas.len() {
                if deltas[line] > 0 {
                    continue;
                }
                let top = tops[line];
                if top == 0x28 || top == 0x5b {
                    continue;
                }
            }
            let head = mask.trim_start().to_string();
            if skip_heads.iter().any(|h| head.starts_with(h)) {
                continue;
            }
            if head.ends_with(':') && head.chars().count() <= 24 && !head.contains(' ') {
                continue; // label:
            }
            if !head.contains(' ') && !head.contains('(') && !head.contains('.') {
                continue; // 裸名字链（近似）
            }
            let last = trimmed_right.chars().last().unwrap();
            if ";{},:".contains(last) || "+-*/%&|^<>=,:?([.~!".contains(last) {
                continue;
            }
            let mut next_head = String::new();
            for k in (line + 1)..mask_lines.len() {
                let t = mask_lines[k].trim().to_string();
                if t.is_empty() {
                    continue;
                }
                next_head = t;
                break;
            }
            if next_head.starts_with('{') || next_head.starts_with(':') || next_head.starts_with("=>") {
                continue;
            }
            if line > 0 {
                let prev = tdart_trim_right(&mask_lines[line - 1]).to_string();
                if let Some(pc) = prev.chars().last() {
                    if "+-*/%&|^<>=,:?([".contains(pc) {
                        continue;
                    }
                }
            }
            if head.starts_with('.') || head.starts_with('?') || head.starts_with(')') || head.starts_with(']')
            {
                continue;
            }
            ev += 1;
        }
    }
    if flags & 2 != 0 {
        let raw_lines: Vec<String> = src.split('\n').map(|s| s.to_string()).collect();
        let mask_lines: Vec<String> = masked.split('\n').map(|s| s.to_string()).collect();
        for i in 0..mask_lines.len().min(raw_lines.len()) {
            let mask = tdart_trim_right(&mask_lines[i]).to_string();
            if mask.is_empty() {
                continue;
            }
            let t = mask.trim_start().to_string();
            if t != "case" && !t.starts_with("case ") {
                continue;
            }
            if t.ends_with(':') || t.ends_with('{') || t.ends_with(',') {
                continue;
            }
            ev += 1;
        }
    }
    if flags & 4 != 0 {
        let lines: Vec<String> = src.split('\n').map(|s| s.to_string()).collect();
        let mut prev_indent = 0i32;
        let mut prev_trimmed = String::new();
        for raw in lines.iter() {
            let trimmed = raw.trim_start().to_string();
            if trimmed.is_empty() {
                continue;
            }
            let indent = (raw.len() - trimmed.len()) as i32;
            let lead = &raw[..indent as usize];
            if lead.contains(' ') && lead.contains('\t') {
                ev += 1;
            }
            if flags & 8 != 0 && prev_trimmed.ends_with(':') && !prev_trimmed.starts_with('#') {
                if indent <= prev_indent {
                    ev += 1;
                }
            }
            prev_indent = indent;
            prev_trimmed = tdart_trim_right(raw).to_string();
        }
    }
    ev
}

#[test]
fn bench_line_lint_512kb() {
    use crate::codelint::{
        code_scan_core, F_BLOCK_COMMENT, F_JS_REGEX, F_SLASH_COMMENT, F_TRIPLE_QUOTE,
    };
    use crate::linelint::{line_lint_core, F_BLOCK_INDENT, F_CASE, F_INDENT, F_SEMICOLON};

    let text = sample_code(512 * 1024);
    let mb = text.len() as f64 / 1048576.0;
    let units: Vec<u16> = text.encode_utf16().collect();
    let flags = F_SLASH_COMMENT | F_JS_REGEX | F_BLOCK_COMMENT | F_TRIPLE_QUOTE;
    let scan = code_scan_core(&units, flags, &[0x2f, 0x2a], &[0x2a, 0x2f]).unwrap();
    let masked_units = scan.masked;
    let masked: String = String::from_utf16(&masked_units).unwrap();
    let tops: Vec<i32> = scan.lines.iter().step_by(2).copied().collect();
    let deltas: Vec<i32> = scan.lines.iter().skip(1).step_by(2).copied().collect();
    let lflags = F_SEMICOLON | F_CASE | F_INDENT | F_BLOCK_INDENT;

    let n_ev = line_lint_core(&units, &masked_units, &tops, &deltas, lflags).len() / 4;
    let naive_ev = dart_like_line_lint(&text, &masked, &tops, &deltas, lflags);
    assert!(n_ev > 100, "内核要真出事件: {}", n_ev);

    let naive_t = min_of(10, || {
        std::hint::black_box(dart_like_line_lint(&text, &masked, &tops, &deltas, lflags));
    });
    let core_t = min_of(10, || {
        std::hint::black_box(line_lint_core(&units, &masked_units, &tops, &deltas, lflags));
    });
    // 真实调用路径就是一次把五个检查全打开（flags = 63），行表只建一份
    let all_t = min_of(10, || {
        std::hint::black_box(line_lint_core(&units, &masked_units, &tops, &deltas, 63));
    });
    // 真实调用路径：入参要拷两份 utf16（Dart 侧把 String 写进 Uint16List）
    let arg_t = min_of(10, || {
        let s: Vec<u16> = text.encode_utf16().collect();
        let m: Vec<u16> = masked.encode_utf16().collect();
        std::hint::black_box(line_lint_core(&s, &m, &tops, &deltas, lflags));
    });

    eprintln!(
        "bench_line_lint_512kb: 输入 {:.2} MB（{} 行）→ 事件 {} 条（直译模型 {} 条，近似口径）\n  \
dart_like_line_lint（3× split + 逐行 trim 子串）      = {:?} ({:.0} MB/s)\n  \
pp_line_lint_scan 内核纯算                           = {:?} ({:.0} MB/s)\n  \
pp_line_lint_scan 含入参 utf16 拷贝                   = {:?} ({:.0} MB/s)\n  \
提速 = {:.1}x（纯算）/ {:.1}x（含拷贝）",
        mb,
        units.iter().filter(|&&c| c == 10).count(),
        n_ev,
        naive_ev,
        naive_t,
        mb / naive_t.as_secs_f64(),
        core_t,
        mb / core_t.as_secs_f64(),
        arg_t,
        mb / arg_t.as_secs_f64(),
        naive_t.as_secs_f64() / core_t.as_secs_f64(),
        naive_t.as_secs_f64() / arg_t.as_secs_f64(),
    );
    eprintln!(
        "  附带：\n  同一个输入开满五个检查（flags=63：分号+case+缩进+样式+预处理）  = {:?}（行表/入参拷贝只付一次）",
        all_t
    );
}

#[test]
fn bench_control_paren_512kb() {
    use crate::codelint::{
        code_scan_core, F_BLOCK_COMMENT, F_JS_REGEX, F_SLASH_COMMENT, F_TRIPLE_QUOTE,
    };
    use crate::linelint::control_paren_core;

    // 样本特意塞满控制关键字（`sample_code` 里一个都没有，跑不出工作量）
    let unit = "  if (value != null && value > 3) { log(\"step\"); }\n  while x\n  for (int i = 0; i < n; i++) {}\n  lock o\n";
    let mut text = String::with_capacity(512 * 1024 + unit.len());
    while text.len() < 512 * 1024 {
        text.push_str(unit);
    }
    let mb = text.len() as f64 / 1048576.0;
    let units: Vec<u16> = text.encode_utf16().collect();
    let flags = F_SLASH_COMMENT | F_JS_REGEX | F_BLOCK_COMMENT | F_TRIPLE_QUOTE;
    let scan = code_scan_core(&units, flags, &[0x2f, 0x2a], &[0x2a, 0x2f]).unwrap();
    let masked_units = scan.masked;
    let masked: String = String::from_utf16(&masked_units).unwrap();

    // Dart 直译：每个关键字命中都 `masked.substring(0, m.start).trimRight()`（O(n·k)）
    fn dart_like_ctrl(masked: &str) -> usize {
        let words = ["if", "while", "for", "foreach", "switch", "lock", "fixed"];
        let bytes = masked.as_bytes();
        let mut hits = 0usize;
        let mut i = 0usize;
        while i < bytes.len() {
            let mut matched = 0usize;
            for w in words.iter() {
                if bytes[i..].starts_with(w.as_bytes()) {
                    let end = i + w.len();
                    let next_word = end < bytes.len()
                        && (bytes[end].is_ascii_alphanumeric() || bytes[end] == b'_');
                    if !next_word {
                        matched = w.len();
                        break;
                    }
                }
            }
            if matched == 0 {
                i += 1;
                continue;
            }
            // substring(0, i) + trimRight：命中一次就拷一份前缀
            let mut e = i;
            while e > 0 && (bytes[e - 1] == b' ' || bytes[e - 1] == b'\t') {
                e -= 1;
            }
            let before: Vec<u8> = bytes[..e].to_vec();
            let prev_word_ok = before.ends_with(b"else") || before.ends_with(b"do") || before.ends_with(b"in");
            let prev_char_ok = match before.last() {
                None => true,
                Some(&c) => ";{}):".contains(c as char),
            };
            if prev_word_ok || prev_char_ok {
                let mut j = i + matched;
                while j < bytes.len() && (bytes[j] == b' ' || bytes[j] == b'\t') {
                    j += 1;
                }
                if j < bytes.len() && bytes[j] != b'(' && bytes[j] != b'\n' && bytes[j] != b'\r' {
                    hits += 1;
                }
            }
            i += matched;
        }
        hits
    }

    let hits = control_paren_core(&masked_units).len() / 2;
    assert!(hits > 100, "样本要真出命中: {}", hits);
    let naive_t = min_of(10, || {
        std::hint::black_box(dart_like_ctrl(&masked));
    });
    let core_t = min_of(10, || {
        std::hint::black_box(control_paren_core(&masked_units));
    });
    let arg_t = min_of(10, || {
        let m: Vec<u16> = masked.encode_utf16().collect();
        std::hint::black_box(control_paren_core(&m));
    });
    eprintln!(
        "bench_control_paren_512kb: 输入 {:.2} MB → 命中 {} 处\n  \
dart_like（每命中 substring 前缀 + trimRight）      = {:?} ({:.0} MB/s)\n  \
pp_control_paren_scan 内核纯算                      = {:?} ({:.0} MB/s)\n  \
pp_control_paren_scan 含入参 utf16 拷贝              = {:?} ({:.0} MB/s)\n  \
提速 = {:.1}x（纯算）/ {:.1}x（含拷贝）",
        mb,
        hits,
        naive_t,
        mb / naive_t.as_secs_f64(),
        core_t,
        mb / core_t.as_secs_f64(),
        arg_t,
        mb / arg_t.as_secs_f64(),
        naive_t.as_secs_f64() / core_t.as_secs_f64(),
        naive_t.as_secs_f64() / arg_t.as_secs_f64(),
    );
}

// ---------------------------------------------------------------------------
// v1.70：表格逐格比较（500×50）
// ---------------------------------------------------------------------------

/// Dart 侧编码器：每格 `[u32 len][utf16]`。与 Dart 的真实写法一致 —— 单元格本身
/// 不拷贝（直接按索引读 code unit，ASCII 快路径），只有 `lower` 时
/// `toLowerCase()` 会分配一份。
fn encode_cells(rows: &[Vec<String>], ncols: usize, lower: bool, out: &mut Vec<u16>) {
    out.clear();
    for r in rows {
        for c in 0..ncols {
            let s: &str = if c < r.len() { &r[c] } else { "" };
            if s.is_ascii() {
                let n = s.len();
                out.push((n & 0xffff) as u16);
                out.push((n >> 16) as u16);
                if lower {
                    for &b in s.as_bytes() {
                        out.push(b.to_ascii_lowercase() as u16);
                    }
                } else {
                    for &b in s.as_bytes() {
                        out.push(b as u16);
                    }
                }
            } else {
                let low;
                let t: &str = if lower {
                    low = s.to_lowercase();
                    &low
                } else {
                    s
                };
                let n = t.chars().map(|ch| ch.len_utf16()).sum::<usize>();
                out.push((n & 0xffff) as u16);
                out.push((n >> 16) as u16);
                for ch in t.chars() {
                    let mut buf = [0u16; 2];
                    for u in ch.encode_utf16(&mut buf) {
                        out.push(*u);
                    }
                }
            }
        }
    }
}

/// `_cellEq` 的直译（Dart 版）：`replaceAll(\s+,' ')` + `trim` + `toLowerCase`。
fn dart_like_cell_eq(a: &str, b: &str, ignore_case: bool, ignore_ws: bool) -> bool {
    fn collapse(s: &str) -> String {
        let mut out = String::new();
        let mut in_ws = false;
        for ch in s.chars() {
            if ch.is_whitespace() {
                if !in_ws {
                    out.push(' ');
                }
                in_ws = true;
            } else {
                out.push(ch);
                in_ws = false;
            }
        }
        out.trim().to_string()
    }
    let (mut x, mut y) = (a.to_string(), b.to_string());
    if ignore_ws {
        x = collapse(&x);
        y = collapse(&y);
    }
    if ignore_case {
        x = x.to_lowercase();
        y = y.to_lowercase();
    }
    x == y
}

fn dart_like_table_compare(
    left: &[Vec<String>],
    right: &[Vec<String>],
    ncols: usize,
    ignore_case: bool,
    ignore_ws: bool,
) -> usize {
    let n = left.len().min(right.len());
    let mut changed = 0usize;
    for i in 0..n {
        for c in 0..ncols {
            let lv = left[i].get(c).map(|s| s.as_str()).unwrap_or("");
            let rv = right[i].get(c).map(|s| s.as_str()).unwrap_or("");
            if !dart_like_cell_eq(lv, rv, ignore_case, ignore_ws) {
                changed += 1;
            }
        }
    }
    changed
}

#[test]
fn bench_table_compare_500x50() {
    use crate::tablecmp::{pp_table_compare, TBL_F_IGNORE_CASE, TBL_F_IGNORE_WS};

    let rows = 500usize;
    let cols = 50usize;
    let left = sample_table(rows, cols, 0);
    // 右侧：90% 的格子和左侧一样，10% 改了一处
    let mut right = left.clone();
    for i in 0..rows {
        for c in 0..cols {
            if (i * 7 + c * 13) % 10 == 0 {
                right[i][c] = format!("  changed-{}-{}  ", i, c);
            }
        }
    }
    let pairs: Vec<i32> = (0..rows as i32).flat_map(|i| vec![i, i]).collect();
    let mask: Vec<u8> = vec![1u8; cols];

    for (label, ignore_case, ignore_ws) in [
        ("无选项", false, false),
        ("忽略大小写", true, false),
        ("忽略空白", false, true),
        ("忽略大小写+空白", true, true),
    ] {
        let flags = (if ignore_ws { TBL_F_IGNORE_WS } else { 0 })
            | (if ignore_case { TBL_F_IGNORE_CASE } else { 0 });
        let naive_out = dart_like_table_compare(&left, &right, cols, ignore_case, ignore_ws);

        // 内核路径（含 Dart 侧编码：编块时顺便 toLowerCase）
        let mut out = vec![0i32; rows * cols];
        let mut counts = vec![0i32; rows];
        let mut kernel_out = 0usize;
        let mut encode_t = std::time::Duration::from_secs(0);
        let mut lb: Vec<u16> = Vec::with_capacity(rows * cols * 16);
        let mut rb: Vec<u16> = Vec::with_capacity(rows * cols * 16);
        let kernel_t = min_of(10, || {
            let t0 = Instant::now();
            encode_cells(&left, cols, false, &mut lb);
            encode_cells(&right, cols, false, &mut rb);
            encode_t = t0.elapsed();
            let r = pp_table_compare(
                lb.as_ptr(),
                lb.len(),
                rb.as_ptr(),
                rb.len(),
                rows as i32,
                rows as i32,
                cols as i32,
                pairs.as_ptr(),
                rows,
                mask.as_ptr(),
                flags,
                out.as_mut_ptr(),
                out.len(),
                counts.as_mut_ptr(),
            );
            assert_eq!(r, 0, "内核必须成功");
            kernel_out = counts.iter().sum::<i32>() as usize;
            std::hint::black_box(kernel_out);
        });
        assert_eq!(naive_out, kernel_out, "{}：逐格结果必须一致", label);
        let naive_t = min_of(10, || {
            std::hint::black_box(dart_like_table_compare(&left, &right, cols, ignore_case, ignore_ws));
        });
        // 内核纯算（缓冲区已在外面编好）
        let kernel_only_t = min_of(10, || {
            std::hint::black_box(pp_table_compare(
                lb.as_ptr(),
                lb.len(),
                rb.as_ptr(),
                rb.len(),
                rows as i32,
                rows as i32,
                cols as i32,
                pairs.as_ptr(),
                rows,
                mask.as_ptr(),
                flags,
                out.as_mut_ptr(),
                out.len(),
                counts.as_mut_ptr(),
            ));
        });
        eprintln!(
            "bench_table_compare_500x50 [{}]: {} 格，变化 {} 格\n  \
dart 逐格 _cellEq 直译（含 normalize 分配）        = {:?}\n  \
内核路径合计（编码 + pp_table_compare）            = {:?}（编码 {:?} + 内核 {:?}）\n  \
提速 = {:.1}x（内核纯算 {:.1}x）",
            label,
            rows * cols,
            naive_out,
            naive_t,
            kernel_t,
            encode_t,
            kernel_only_t,
            naive_t.as_secs_f64() / kernel_t.as_secs_f64(),
            naive_t.as_secs_f64() / kernel_only_t.as_secs_f64(),
        );
    }
}

// ---------------------------------------------------------------------------
// v1.72：样式检查（_checkStyle）与预处理指令配对（_checkPreprocessor）
// ---------------------------------------------------------------------------

/// Dart `_checkStyle` 的直译：`src.split('\n')` 建一份 `List<String>`（每行一个
/// 子串），逐行 `endsWith('\r')` 摘回车、`_trimRight` / `trim()` 判行尾空白，
/// 空行连计到第 3 个报一条。
fn dart_like_style(src: &str) -> usize {
    let lines: Vec<String> = src.split('\n').map(|s| s.to_string()).collect();
    let mut offset = 0usize;
    let mut blank_run = 0usize;
    let mut ev = 0usize;
    for raw in lines.iter() {
        let line_start = offset;
        offset += raw.len() + 1;
        // CRLF：Dart 这里 `raw.substring(0, raw.length - 1)` 会再分配一次
        let body: &str = if raw.ends_with('\r') {
            &raw[..raw.len() - 1]
        } else {
            raw.as_str()
        };
        let trimmed = tdart_trim_right(body);
        let blank = body.trim().is_empty();
        if !blank && trimmed.len() != body.len() {
            // Dart 里 `trimmed` 是 substring（分配）+ 一条 LintDiagnostic
            let _owned = trimmed.to_string();
            ev += 1;
        }
        if blank {
            blank_run += 1;
            if blank_run == 3 {
                ev += 1;
            }
        } else {
            blank_run = 0;
        }
    }
    ev
}

#[test]
fn bench_style_512kb() {
    use crate::codelint::{
        code_scan_core, F_BLOCK_COMMENT, F_JS_REGEX, F_SLASH_COMMENT, F_TRIPLE_QUOTE,
    };
    use crate::linelint::{line_lint_core, F_STYLE};

    // 样本：普通代码 + 混入行尾空白与连续空行（否则测不出工作量）
    let mut text = sample_code(512 * 1024);
    text.push_str("int trail = 1;   \nint tab = 2;\t\n\n\n\n\n");
    let mb = text.len() as f64 / 1048576.0;
    let units: Vec<u16> = text.encode_utf16().collect();
    let flags = F_SLASH_COMMENT | F_JS_REGEX | F_BLOCK_COMMENT | F_TRIPLE_QUOTE;
    let scan = code_scan_core(&units, flags, &[0x2f, 0x2a], &[0x2a, 0x2f]).unwrap();
    let masked_units = scan.masked;

    let n_ev = line_lint_core(&units, &masked_units, &[], &[], F_STYLE).len() / 4;
    let naive_ev = dart_like_style(&text);
    assert_eq!(n_ev, naive_ev, "内核与直译模型的事件条数必须一致");

    let naive_t = min_of(10, || {
        std::hint::black_box(dart_like_style(&text));
    });
    let core_t = min_of(10, || {
        std::hint::black_box(line_lint_core(&units, &masked_units, &[], &[], F_STYLE));
    });
    let arg_t = min_of(10, || {
        let s: Vec<u16> = text.encode_utf16().collect();
        std::hint::black_box(line_lint_core(&s, &s, &[], &[], F_STYLE));
    });

    eprintln!(
        "bench_style_512kb: 输入 {:.2} MB（{} 行）→ 事件 {} 条（直译模型 {} 条）\n  \
dart_like_checkStyle（split + 逐行 trim/substring）   = {:?} ({:.0} MB/s)\n  \
pp_line_lint_scan(F_STYLE) 内核纯算                  = {:?} ({:.0} MB/s)\n  \
pp_line_lint_scan(F_STYLE) 含入参 utf16 拷贝          = {:?} ({:.0} MB/s)\n  \
提速 = {:.1}x（纯算）/ {:.1}x（含拷贝）",
        mb,
        units.iter().filter(|&&c| c == 10).count(),
        n_ev,
        naive_ev,
        naive_t,
        mb / naive_t.as_secs_f64(),
        core_t,
        mb / core_t.as_secs_f64(),
        arg_t,
        mb / arg_t.as_secs_f64(),
        naive_t.as_secs_f64() / core_t.as_secs_f64(),
        naive_t.as_secs_f64() / arg_t.as_secs_f64(),
    );
}

/// Dart `_checkPreprocessor`（`_preprocRe` + `multiLine`）的直译模型：
/// 正则引擎要**逐位置**尝试匹配（`multiLine` 下 `^` 的判定要读前一个字符），
/// 每个命中还要造一个 `RegExpMatch`。这里按同样的工作量直译：
/// 扫过整篇文本的每一个 code unit，行首处才做关键字判断，命中即分配一个匹配对象。
fn dart_like_preproc(masked: &str) -> usize {
    let bytes = masked.as_bytes();
    let mut hits = 0usize;
    let mut i = 0usize;
    while i < bytes.len() {
        // 正则引擎在 multiLine 下的锚点判定：前一个字符是 '\n'（或文本开头）
        let line_start = i == 0 || bytes[i - 1] == b'\n';
        if !line_start {
            i += 1;
            continue;
        }
        let mut k = i;
        while k < bytes.len() && (bytes[k] == b' ' || bytes[k] == b'\t') {
            k += 1;
        }
        if k < bytes.len() && bytes[k] == b'#' {
            k += 1;
            for kw in [
                "if", "ifdef", "ifndef", "elif", "else", "endif", "region", "endregion",
            ] {
                if bytes[k..].starts_with(kw.as_bytes()) {
                    let end = k + kw.len();
                    let boundary = end >= bytes.len()
                        || !(bytes[end].is_ascii_alphanumeric() || bytes[end] == b'_');
                    if boundary {
                        // RegExpMatch 对象（start/end/group 字符串）
                        let m = (i, end, kw.to_string());
                        std::hint::black_box(m.0 + m.1 + m.2.len());
                        hits += 1;
                        break;
                    }
                }
            }
        }
        i += 1;
    }
    hits
}

#[test]
fn bench_preproc_512kb() {
    use crate::codelint::{
        code_scan_core, F_BLOCK_COMMENT, F_JS_REGEX, F_SLASH_COMMENT, F_TRIPLE_QUOTE,
    };
    use crate::linelint::{line_lint_core, F_PREPROC};

    // 样本：C 风格代码，每 20 行一个 #if/#endif 或 #region/#endregion
    let unit = "#if defined(FOO)\nint a = 1;\n#endif\n#region block\nint b = 2;\n#endregion\n";
    let mut text = String::with_capacity(512 * 1024 + unit.len());
    while text.len() < 512 * 1024 {
        text.push_str(unit);
    }
    let mb = text.len() as f64 / 1048576.0;
    let units: Vec<u16> = text.encode_utf16().collect();
    // C 画像：跑 `_checkPreprocessor` 的语言（C/C++/C#/ObjC）都没有 `#` 行注释
    let flags = F_SLASH_COMMENT | F_JS_REGEX | F_BLOCK_COMMENT | F_TRIPLE_QUOTE;
    let scan = code_scan_core(&units, flags, &[0x2f, 0x2a], &[0x2a, 0x2f]).unwrap();
    let masked_units = scan.masked;
    let masked: String = String::from_utf16(&masked_units).unwrap();

    let n_ev = line_lint_core(&units, &masked_units, &[], &[], F_PREPROC).len() / 4;
    let n_hits = dart_like_preproc(&masked);
    assert!(n_hits > 100, "样本要真出命中: {}", n_hits);

    let naive_t = min_of(10, || {
        std::hint::black_box(dart_like_preproc(&masked));
    });
    let core_t = min_of(10, || {
        std::hint::black_box(line_lint_core(&units, &masked_units, &[], &[], F_PREPROC));
    });
    // 固定开销（只建行起点表，不跑任何 pass）：真实调用里这笔成本由五六个检查摊，
    // 所以「内核增量」才是 preproc 自己真正加的开销。
    let fixed_t = min_of(10, || {
        std::hint::black_box(line_lint_core(&units, &masked_units, &[], &[], 0));
    });
    let arg_t = min_of(10, || {
        let s: Vec<u16> = text.encode_utf16().collect();
        let m: Vec<u16> = masked.encode_utf16().collect();
        std::hint::black_box(line_lint_core(&s, &m, &[], &[], F_PREPROC));
    });
    let incr = core_t.saturating_sub(fixed_t);
    eprintln!(
        "bench_preproc_512kb: 输入 {:.2} MB（{} 行）→ 命中 {} 处（内核事件 {} 条）\n  \
模型 A：同结构直译（逐位置尝试 + 每命中一个 match 对象，**Dart 正则引擎的下限**） = {:?} ({:.0} MB/s)\n  \
模型 B：Dart `split('\\n')` + 逐行判前缀（另一种写法，无正则）              = {:?}\n  \
pp_line_lint_scan(F_PREPROC) 内核纯算（含共享行表 {:?}）                 = {:?} ({:.0} MB/s)\n  \
  其中 preproc 自己那一趟（内核纯算 − 行表）                                = {:?}\n  \
pp_line_lint_scan(F_PREPROC) 含入参 utf16 拷贝                             = {:?} ({:.0} MB/s)\n  \
比值：模型 A / 内核纯算 = {:.1}x；模型 A / 内核增量 = {:.1}x",
        mb,
        units.iter().filter(|&&c| c == 10).count(),
        n_hits,
        n_ev,
        naive_t,
        mb / naive_t.as_secs_f64(),
        dart_like_preproc_split(&masked),
        fixed_t,
        core_t,
        mb / core_t.as_secs_f64(),
        incr,
        arg_t,
        mb / arg_t.as_secs_f64(),
        naive_t.as_secs_f64() / core_t.as_secs_f64(),
        naive_t.as_secs_f64() / incr.as_secs_f64(),
    );
}

/// 模型 B：Dart 侧另一种写法（`split('\n')` + 逐行判前缀），用来给「Dart 侧
/// 换个写法能到多快」一个零头参考 —— 它不是现在 Dart 代码的写法（现在是整篇
/// `multiLine` 正则），所以只作对照，不进提速比分。
fn dart_like_preproc_split(masked: &str) -> usize {
    let lines: Vec<String> = masked.split('\n').map(|s| s.to_string()).collect();
    let mut hits = 0usize;
    for line in lines.iter() {
        let b = line.as_bytes();
        let mut k = 0usize;
        while k < b.len() && (b[k] == b' ' || b[k] == b'\t') {
            k += 1;
        }
        if k >= b.len() || b[k] != b'#' {
            continue;
        }
        k += 1;
        for kw in [
            "if", "ifdef", "ifndef", "elif", "else", "endif", "region", "endregion",
        ] {
            if b[k..].starts_with(kw.as_bytes()) {
                let end = k + kw.len();
                if end >= b.len() || !(b[end].is_ascii_alphanumeric() || b[end] == b'_') {
                    hits += 1;
                    break;
                }
            }
        }
    }
    hits
}
/// 探针：`line_lint_core` 的**固定开销**（只建行起点表、不跑任何 pass，flags = 0）
/// 与两个 pass 的增量成本。用来验证「行表只存起点 + 只在换行位置一致时建一张表」
/// 这次优化的收益（1.22 ms → 0.31 ms @ 512 KB / 44k 行）。
#[test]
fn bench_probe_line_table_cost() {
    use crate::codelint::{code_scan_core, F_BLOCK_COMMENT, F_JS_REGEX, F_SLASH_COMMENT, F_TRIPLE_QUOTE};
    use crate::linelint::line_lint_core;
    let unit = "#if defined(FOO)\nint a = 1;\n#endif\n#region block\nint b = 2;\n#endregion\n";
    let mut text = String::with_capacity(512 * 1024 + unit.len());
    while text.len() < 512 * 1024 { text.push_str(unit); }
    let units: Vec<u16> = text.encode_utf16().collect();
    let flags = F_SLASH_COMMENT | F_JS_REGEX | F_BLOCK_COMMENT | F_TRIPLE_QUOTE;
    let scan = code_scan_core(&units, flags, &[0x2f, 0x2a], &[0x2a, 0x2f]).unwrap();
    let m = scan.masked;
    let zero = min_of(10, || { std::hint::black_box(line_lint_core(&units, &m, &[], &[], 0)); });
    let p = min_of(10, || { std::hint::black_box(line_lint_core(&units, &m, &[], &[], 32)); });
    let s = min_of(10, || { std::hint::black_box(line_lint_core(&units, &m, &[], &[], 16)); });
    eprintln!(
        "bench_probe_line_table_cost: 固定开销（只建行起点表，flags=0）={:?} | +F_PREPROC 增量={:?} | +F_STYLE 增量={:?}",
        zero,
        p.saturating_sub(zero),
        s.saturating_sub(zero)
    );
}
