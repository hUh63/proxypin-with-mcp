//! v1.70：`pp_table_compare` —— Dart `lib/utils/table_diff.dart` 里
//! `_alignRowsByPosition` / `_alignRowsByKey` 的「逐行对 × 逐格」比较下沉。
//!
//! 为什么值得下沉：一张 500×50 的表有 25000 格，Dart 的 `_cellEq` 每格都要
//! （勾了「忽略空白」时）`replaceAll(RegExp(r'\s+'), ' ')` 两次 + `trim()` +
//! （勾了「忽略大小写」时）`toLowerCase()` 两次 —— 5 万次字符串分配；即便两个
//! 选项都没勾，也是 25000 次「取单元格 + 判等 + 建 `changed` 列表」的紧凑循环。
//!
//! 分工（**语义分叉为零**）：
//! - 「忽略大小写」的 `toLowerCase` 留在 Dart 侧（Unicode 大小写映射表不在这个
//!   零依赖 crate 里；`toLowerCase` 与空白折叠可交换，Dart 在**编码时**先小写，
//!   内核只比字节，结果与 `_cellEq` 逐格一致）；
//! - 空白折叠（`\s+` → `' '`）+ 两端 `trim` + 判等 + 「哪些列变了」全部在中核；
//! - 文本含非 ASCII 空白时返回 `-3`，调用方回退 Dart（空白集的差异区间整个交给
//!   Dart，内核只保证 ASCII 部分逐位等价，见 [`has_exotic_ws`]）。
//!
//! 输入编码：每张表的单元格按「对齐后的列顺序」逐行铺平，每格是
//! `[u16 低][u16 高]`（u32 小端长度，单位 code unit）+ 若干 code unit。
//! 这个块由 Dart 侧一次填好（顺便完成 toLowerCase），内核只读不改。

const SPACE: u16 = 32;

/// 「忽略空白」（`\s+` → 单空格 + 两端 trim）。
pub const TBL_F_IGNORE_WS: i32 = 1;
/// 「忽略大小写」：内核只折叠 **ASCII** A-Z（Dart 的 `toLowerCase` 在 ASCII 上与
/// 它逐字符一致）。文本里一旦出现「可能有大小写映射的非 ASCII 字符」，内核直接返回
/// `-3` 让 Dart 回退（见 [`has_cased_non_ascii`]）—— 宁可少加速一次，也不能比错。
pub const TBL_F_IGNORE_CASE: i32 = 2;

/// 单元格里的非 ASCII 空白（与 `linelint.rs` 同一套判定）。
fn is_exotic_ws(c: u16) -> bool {
    matches!(c,
        0x85 | 0xA0 | 0x1680 | 0x2000..=0x200A | 0x2028 | 0x2029 | 0x202F | 0x205F | 0x3000 | 0xFEFF)
}

/// 数据块里是否含非 ASCII 空白（含则返回 `-3` 让 Dart 回退）。
/// （生产路径走合并过的 `block_bail`，这个单独判定留给测试用。）
#[allow(dead_code)]
pub fn has_exotic_ws(units: &[u16]) -> bool {
    units.iter().any(|&c| is_exotic_ws(c))
}

/// 一趟扫完「非 ASCII 空白」与「可能有大小写映射的非 ASCII」（两个判定合起来，
/// ASCII 走一个 `c < 0x80` 短路就过去了 —— 大表 37 万个 code unit 里绝大多数是 ASCII）。
#[inline]
fn needs_bail(c: u16, want_case: bool) -> bool {
    if c < 0x80 {
        return false;
    }
    is_exotic_ws(c) || (want_case && is_cased_non_ascii(c))
}

fn block_bail(units: &[u16], want_case: bool) -> bool {
    units.iter().any(|&c| needs_bail(c, want_case))
}

/// 是否含「可能有大小写映射的非 ASCII 字符」。
///
/// 只用来决定要不要放弃「忽略大小写」的内核加速：列出的都是 Unicode 里确实存在
/// 大小写映射的区段（拉丁扩展 / 希腊 / 西里尔 / 亚美尼亚 / 格鲁吉亚 / 全角拉丁…），
/// 外加代理对（0xD800..0xDFFF，变音字母等星平面字符一律放弃）。汉字、假名、韩文
/// 这些没有大小写映射的区段不在表里，所以中文表格照样走内核。
fn is_cased_non_ascii(c: u16) -> bool {
    matches!(c,
        0x00C0..=0x00DE | 0x00E0..=0x00FE
        | 0x0100..=0x02AF
        | 0x0370..=0x03FF
        | 0x0400..=0x052F
        | 0x0530..=0x058F
        | 0x10A0..=0x10FF
        | 0x13A0..=0x13FF
        | 0x1C80..=0x1CBF
        | 0x1D00..=0x1DFF
        | 0x1E00..=0x1FFF
        | 0x2C00..=0x2CFF
        | 0xA640..=0xA69F
        | 0xA720..=0xA7FF
        | 0xAB30..=0xABBF
        | 0xD800..=0xDFFF
        | 0xFF21..=0xFF3A
        | 0xFF41..=0xFF5A)
}

/// 数据块里是否含可能有大小写映射的非 ASCII 字符（生产路径走 `block_bail`）。
#[allow(dead_code)]
pub fn has_cased_non_ascii(units: &[u16]) -> bool {
    units.iter().any(|&c| is_cased_non_ascii(c))
}

#[inline]
fn is_ws(c: u16) -> bool {
    c == SPACE || (c >= 0x09 && c <= 0x0D)
}

/// 一次把整块表的单元格区间解析出来：`out[2*k] = start, out[2*k+1] = len`。
/// 返回 `Err(())` = 块长度不够（Dart 侧编码 bug 或入参非法）。
fn parse_cells(block: &[u16], cells: usize, out: &mut Vec<i32>) -> Result<(), ()> {
    out.clear();
    out.reserve(cells * 2);
    let mut p = 0usize;
    for _ in 0..cells {
        if p + 2 > block.len() {
            return Err(());
        }
        let len = block[p] as usize | ((block[p + 1] as usize) << 16);
        p += 2;
        if p + len > block.len() {
            return Err(());
        }
        out.push(p as i32);
        out.push(len as i32);
        p += len;
    }
    Ok(())
}

/// 归一化后的「下一个字符」：`\s+` 折叠成一个空格，ASCII 字母按需折叠成小写。
fn next_norm(s: &[u16], i: &mut usize, end: usize, ignore_ws: bool, ignore_case: bool) -> Option<u16> {
    if *i >= end {
        return None;
    }
    let c = s[*i];
    if ignore_ws && is_ws(c) {
        while *i < end && is_ws(s[*i]) {
            *i += 1;
        }
        return Some(SPACE);
    }
    *i += 1;
    if ignore_case && c >= 0x41 && c <= 0x5A {
        return Some(c + 32);
    }
    Some(c)
}

/// 归一化（`\s+` → 单空格、两端 trim、可选 ASCII 小写折叠）后的判等。
fn cell_eq(a: &[u16], b: &[u16], ignore_ws: bool, ignore_case: bool) -> bool {
    // 最快路径：两格完全相同。归一化/折叠都是确定性映射，所以「原型相等」必然
    // 「归一化后也相等」；大表里绝大多数格子不动，这一条能省掉全部后续工作。
    if a == b {
        return true;
    }
    if !ignore_ws && !ignore_case {
        return false;
    }
    if !ignore_ws && ignore_case {
        // 只折叠 ASCII 大小写的紧循环（长度不同必然不等）
        if a.len() != b.len() {
            return false;
        }
        for k in 0..a.len() {
            let (x, y) = (a[k], b[k]);
            let fx = if x >= 0x41 && x <= 0x5A { x + 32 } else { x };
            let fy = if y >= 0x41 && y <= 0x5A { y + 32 } else { y };
            if fx != fy {
                return false;
            }
        }
        return true;
    }
    // 两端裁剪（空白折叠后 trim 掉两端的那一个空格，与 Dart 的 trim 等价）
    let mut a0 = 0usize;
    let mut a1 = a.len();
    if ignore_ws {
        while a0 < a1 && is_ws(a[a0]) {
            a0 += 1;
        }
        while a1 > a0 && is_ws(a[a1 - 1]) {
            a1 -= 1;
        }
    }
    let mut b0 = 0usize;
    let mut b1 = b.len();
    if ignore_ws {
        while b0 < b1 && is_ws(b[b0]) {
            b0 += 1;
        }
        while b1 > b0 && is_ws(b[b1 - 1]) {
            b1 -= 1;
        }
    }
    loop {
        let ac = next_norm(a, &mut a0, a1, ignore_ws, ignore_case);
        let bc = next_norm(b, &mut b0, b1, ignore_ws, ignore_case);
        if ac != bc {
            return false;
        }
        if ac.is_none() {
            return true;
        }
    }
}

/// 核心：对每一对 (leftRow, rightRow) 算出「哪些列变了」。
///
/// - `left_cells` / `right_cells`：单元格区间表（`parse_cells` 的输出）；
/// - `pairs`：`[leftRow, rightRow]` × n_pairs，任一侧 -1 = 该行只在另一侧存在（不比较）；
/// - `col_mask`：长度 `ncols`，1 = 参与比较（两侧都有这一列且用户没忽略）；
/// - 输出：`out` 里按行对顺序拼接变化列号，`counts[p]` 是第 p 对的变化列数。
fn compare_core(
    left_block: &[u16],
    right_block: &[u16],
    lcells: usize,
    rcells: usize,
    pairs: &[i32],
    n_pairs: usize,
    ncols: usize,
    col_mask: &[u8],
    flags: i32,
    out: &mut Vec<i32>,
    counts: &mut Vec<i32>,
) -> Result<(), ()> {
    let mut lr: Vec<i32> = Vec::new();
    let mut rr: Vec<i32> = Vec::new();
    parse_cells(left_block, lcells, &mut lr)?;
    parse_cells(right_block, rcells, &mut rr)?;
    let ignore_ws = flags & TBL_F_IGNORE_WS != 0;
    let ignore_case = flags & TBL_F_IGNORE_CASE != 0;
    out.clear();
    counts.clear();
    for p in 0..n_pairs {
        let li = pairs[p * 2];
        let ri = pairs[p * 2 + 1];
        let mut n = 0i32;
        if li >= 0 && ri >= 0 {
            for c in 0..ncols {
                if col_mask[c] == 0 {
                    continue;
                }
                let lc = (li as usize) * ncols + c;
                let rc = (ri as usize) * ncols + c;
                if lc >= lcells || rc >= rcells {
                    return Err(());
                }
                let ls = lr[lc * 2] as usize;
                let ll = lr[lc * 2 + 1] as usize;
                let rs = rr[rc * 2] as usize;
                let rl = rr[rc * 2 + 1] as usize;
                if !cell_eq(
                    &left_block[ls..ls + ll],
                    &right_block[rs..rs + rl],
                    ignore_ws,
                    ignore_case,
                ) {
                    out.push(c as i32);
                    n += 1;
                }
            }
        }
        counts.push(n);
    }
    Ok(())
}

/// `pp_table_compare`：逐格比较内核。
///
/// 返回：`0` 成功；`-1` 入参非法；`-2` `out` 缓冲区不够（此时 `out_counts` 已写好
/// 每对的变化列数，调用方累加即可知道要多大）；`-3` 数据块里含非 ASCII 空白。
#[no_mangle]
#[allow(clippy::too_many_arguments)]
pub extern "C" fn pp_table_compare(
    left_ptr: *const u16,
    left_len: usize,
    right_ptr: *const u16,
    right_len: usize,
    left_cells: i32,
    right_cells: i32,
    ncols: i32,
    pairs_ptr: *const i32,
    n_pairs: usize,
    col_mask_ptr: *const u8,
    flags: i32,
    out_ptr: *mut i32,
    out_cap: usize,
    out_counts: *mut i32,
) -> i32 {
    if out_counts.is_null() {
        return -1;
    }
    if ncols < 0 || left_cells < 0 || right_cells < 0 || n_pairs == 0 {
        return -1;
    }
    if (left_ptr.is_null() && left_len > 0) || (right_ptr.is_null() && right_len > 0) {
        return -1;
    }
    if pairs_ptr.is_null() || col_mask_ptr.is_null() {
        return -1;
    }
    if flags & !(TBL_F_IGNORE_WS | TBL_F_IGNORE_CASE) != 0 {
        return -1;
    }
    let left_block: &[u16] = if left_len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(left_ptr, left_len) }
    };
    let right_block: &[u16] = if right_len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(right_ptr, right_len) }
    };
    let pairs = unsafe { std::slice::from_raw_parts(pairs_ptr, n_pairs * 2) };
    let col_mask = unsafe { std::slice::from_raw_parts(col_mask_ptr, ncols as usize) };
    let want_case = flags & TBL_F_IGNORE_CASE != 0;
    if block_bail(left_block, want_case) || block_bail(right_block, want_case) {
        return -3;
    }
    let mut out: Vec<i32> = Vec::new();
    let mut counts: Vec<i32> = Vec::new();
    let lcells = left_cells as usize * ncols as usize;
    let rcells = right_cells as usize * ncols as usize;
    if compare_core(
        left_block,
        right_block,
        lcells,
        rcells,
        pairs,
        n_pairs,
        ncols as usize,
        col_mask,
        flags,
        &mut out,
        &mut counts,
    )
    .is_err()
    {
        return -1;
    }
    unsafe {
        std::slice::from_raw_parts_mut(out_counts, n_pairs).copy_from_slice(&counts);
    }
    if out.len() > out_cap {
        return -2;
    }
    if !out.is_empty() {
        if out_ptr.is_null() {
            return -1;
        }
        unsafe {
            std::slice::from_raw_parts_mut(out_ptr, out.len()).copy_from_slice(&out);
        }
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Dart 侧编码器的镜像：`rows` 是「已按对齐列顺序取好」的单元格字符串数组。
    fn encode(rows: &[Vec<&str>], ncols: usize) -> Vec<u16> {
        let mut out: Vec<u16> = Vec::new();
        for r in rows {
            for c in 0..ncols {
                let s = if c < r.len() { r[c] } else { "" };
                let u: Vec<u16> = s.encode_utf16().collect();
                out.push((u.len() & 0xffff) as u16);
                out.push((u.len() >> 16) as u16);
                out.extend_from_slice(&u);
            }
        }
        out
    }

    fn run(
        left: &[Vec<&str>],
        right: &[Vec<&str>],
        pairs: &[i32],
        ncols: usize,
        mask: &[u8],
        flags: i32,
    ) -> (Vec<i32>, Vec<i32>) {
        let lb = encode(left, ncols);
        let rb = encode(right, ncols);
        let n_pairs = pairs.len() / 2;
        let mut out = vec![0i32; n_pairs * ncols];
        let mut counts = vec![0i32; n_pairs];
        let r = pp_table_compare(
            lb.as_ptr(),
            lb.len(),
            rb.as_ptr(),
            rb.len(),
            left.len() as i32,
            right.len() as i32,
            ncols as i32,
            pairs.as_ptr(),
            n_pairs,
            mask.as_ptr(),
            flags,
            out.as_mut_ptr(),
            out.len(),
            counts.as_mut_ptr(),
        );
        assert_eq!(r, 0, "内核必须成功");
        let total: i32 = counts.iter().sum();
        out.truncate(total as usize);
        (out, counts)
    }

    #[test]
    fn compare_basic_and_flags() {
        let left = vec![vec!["a", "1", "x"], vec!["b", "2", "y"]];
        let right = vec![vec!["a", "1", "z"], vec!["B", "2", "y"]];
        let mask = [1u8, 1, 1];
        // 不改任何选项：第 0 对第 2 列变；第 1 对第 0 列变
        let (out, counts) = run(&left, &right, &[0, 0, 1, 1], 3, &mask, 0);
        assert_eq!(counts, vec![1, 1]);
        assert_eq!(out, vec![2, 0]);
        // 忽略大小写：内核折叠 ASCII（'B' vs 'b' 不再算变化）
        let (out, counts) = run(&left, &right, &[0, 0, 1, 1], 3, &mask, TBL_F_IGNORE_CASE);
        assert_eq!(counts, vec![1, 0]);
        assert_eq!(out, vec![2]);
    }

    #[test]
    fn compare_ignore_whitespace() {
        let left = vec![vec!["  a  b ", "x"]];
        let right = vec![vec!["a b", " x "]];
        let mask = [1u8, 1];
        let (_, counts) = run(&left, &right, &[0, 0], 2, &mask, TBL_F_IGNORE_WS);
        assert_eq!(counts, vec![0], "空白折叠后相等");
        let (_, counts) = run(&left, &right, &[0, 0], 2, &mask, 0);
        assert_eq!(counts, vec![2], "不忽略空白时两格都变");
        // 全空白 ↔ 空串
        let left = vec![vec![" \t\n ", "a"]];
        let right = vec![vec!["", " a "]];
        let (_, counts) = run(&left, &right, &[0, 0], 2, &mask, TBL_F_IGNORE_WS);
        assert_eq!(counts, vec![0]);
    }

    #[test]
    fn compare_skips_masked_columns_and_missing_rows() {
        let left = vec![vec!["a", "ignored"]];
        let right = vec![vec!["a", "whatever"]];
        // 第 1 列被用户忽略 → 不比较
        let (out, counts) = run(&left, &right, &[0, 0], 2, &[1u8, 0], 0);
        assert_eq!(counts, vec![0]);
        assert!(out.is_empty());
        // 缺失一侧的行（-1）不算变化
        let left = vec![vec!["a", "b"]];
        let right = vec![vec!["z", "z"]];
        let (_, counts) = run(&left, &right, &[-1, 0, 0, -1], 2, &[1u8, 1], 0);
        assert_eq!(counts, vec![0, 0]);
    }

    #[test]
    fn compare_long_block_is_equivalence_checked_against_naive() {
        // 与「逐格 Dart 语义」直译模型对拍
        let mut seed: u64 = 0x9e3779b9;
        let mut next = || {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (seed >> 33) as u32
        };
        let pool = ["", "a", "A", " a ", "a  b", "a\tb", "  ", "x", "xx", "a b ", " a\tb"];
        let ncols = 3usize;
        for _ in 0..200 {
            let rows = 2 + (next() % 3) as usize;
            let mut left: Vec<Vec<&str>> = Vec::new();
            let mut right: Vec<Vec<&str>> = Vec::new();
            for _ in 0..rows {
                let mut l: Vec<&str> = Vec::new();
                let mut r: Vec<&str> = Vec::new();
                for _ in 0..ncols {
                    l.push(pool[(next() as usize) % pool.len()]);
                    r.push(pool[(next() as usize) % pool.len()]);
                }
                left.push(l);
                right.push(r);
            }
            let pairs: Vec<i32> = (0..rows as i32).flat_map(|i| vec![i, i]).collect();
            let mask = [1u8, 1, 1];
            for flags in [0, TBL_F_IGNORE_WS, TBL_F_IGNORE_CASE, TBL_F_IGNORE_WS | TBL_F_IGNORE_CASE] {
                let (out, counts) = run(&left, &right, &pairs, ncols, &mask, flags);
                let mut want_counts = Vec::new();
                let mut want_out = Vec::new();
                for i in 0..rows {
                    let mut n = 0;
                    for c in 0..ncols {
                        let a = left[i][c];
                        let b = right[i][c];
                        let fold = |s: &str| -> String {
                            if flags & TBL_F_IGNORE_CASE != 0 {
                                s.to_ascii_lowercase()
                            } else {
                                s.to_string()
                            }
                        };
                        let eq = if flags & TBL_F_IGNORE_WS != 0 {
                            collapse_trim(&fold(a)) == collapse_trim(&fold(b))
                        } else {
                            fold(a) == fold(b)
                        };
                        if !eq {
                            want_out.push(c as i32);
                            n += 1;
                        }
                    }
                    want_counts.push(n);
                }
                assert_eq!(counts, want_counts, "left={:?} right={:?} flags={}", left, right, flags);
                assert_eq!(out, want_out, "left={:?} right={:?} flags={}", left, right, flags);
            }
        }
    }

    /// Dart `replaceAll(RegExp(r'\s+'), ' ').trim()` 的直译（测试用）。
    fn collapse_trim(s: &str) -> String {
        let mut out = String::new();
        let mut in_ws = false;
        for ch in s.chars() {
            if ch.is_ascii_whitespace() {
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

    fn hex_u16(s: &str) -> Vec<u16> {
        let b = s.as_bytes();
        let mut out = Vec::with_capacity(b.len() / 4);
        let mut i = 0;
        while i + 4 <= b.len() {
            let d = |k: usize| (b[k] as char).to_digit(16).unwrap() as u16;
            out.push((d(i) << 12) | (d(i + 1) << 8) | (d(i + 2) << 4) | d(i + 3));
            i += 4;
        }
        out
    }

    /// 向量文件：`flags|ncols|left_rows|right_rows|left_hex|right_hex|pairs|mask|counts|out`
    /// （`pairs` 是 `l:r;...`，`mask` 是 `0,1,1`，`counts` 是 `1;0`，`out` 是 `0;2` 或 `-`）
    #[test]
    fn table_compare_matches_python_vectors() {
        const RAW: &str = include_str!("tablecmp_vectors.txt");
        let mut checked = 0usize;
        let mut changed_total = 0usize;
        for (ln, line) in RAW.lines().enumerate() {
            if line.trim().is_empty() {
                continue;
            }
            let f: Vec<&str> = line.split('|').collect();
            assert_eq!(f.len(), 10, "第 {} 行字段数不对: {}", ln + 1, line);
            let flags = i32::from_str_radix(f[0], 16).unwrap();
            let ncols: usize = f[1].parse().unwrap();
            let lrows: usize = f[2].parse().unwrap();
            let rrows: usize = f[3].parse().unwrap();
            let lb = hex_u16(f[4]);
            let rb = hex_u16(f[5]);
            let pairs: Vec<i32> = f[6]
                .split(';')
                .flat_map(|p| p.split(':').map(|x| x.parse::<i32>().unwrap()))
                .collect();
            let mask: Vec<u8> = f[7].split(',').map(|x| x.parse::<u8>().unwrap()).collect();
            let want_counts: Vec<i32> = f[8].split(';').map(|x| x.parse::<i32>().unwrap()).collect();
            let want_out: Vec<i32> = if f[9] == "-" {
                Vec::new()
            } else {
                f[9].split(';').map(|x| x.parse::<i32>().unwrap()).collect()
            };
            let n_pairs = pairs.len() / 2;
            let mut out = vec![0i32; n_pairs * ncols];
            let mut counts = vec![0i32; n_pairs];
            let r = pp_table_compare(
                lb.as_ptr(),
                lb.len(),
                rb.as_ptr(),
                rb.len(),
                lrows as i32,
                rrows as i32,
                ncols as i32,
                pairs.as_ptr(),
                n_pairs,
                mask.as_ptr(),
                flags,
                out.as_mut_ptr(),
                out.len(),
                counts.as_mut_ptr(),
            );
            assert_eq!(r, 0, "第 {} 行内核返回 {}", ln + 1, r);
            assert_eq!(counts, want_counts, "第 {} 行 counts", ln + 1);
            out.truncate(want_out.len());
            assert_eq!(out, want_out, "第 {} 行 out（{}）", ln + 1, line);
            changed_total += want_counts.iter().sum::<i32>() as usize;
            checked += 1;
        }
        assert!(checked >= 200, "向量数 {} 少于 200", checked);
        assert!(changed_total > 100, "变化格数太少：{}", changed_total);
        eprintln!("table_compare 向量：{} 条 / {} 个变化格全部一致", checked, changed_total);
    }

    #[test]
    fn ffi_protocol_and_errors() {        let lb = encode(&[vec!["a", "b"]], 2);
        let rb = encode(&[vec!["a", "c"]], 2);
        let pairs = [0i32, 0];
        let mask = [1u8, 1];
        let mut counts = [0i32; 1];

        // 缓冲区不够 → -2，且 counts 已经写好
        let mut out = [0i32; 1];
        let r = pp_table_compare(
            lb.as_ptr(),
            lb.len(),
            rb.as_ptr(),
            rb.len(),
            1,
            1,
            2,
            pairs.as_ptr(),
            1,
            mask.as_ptr(),
            0,
            out.as_mut_ptr(),
            0,
            counts.as_mut_ptr(),
        );
        assert_eq!(r, -2);
        assert_eq!(counts[0], 1);

        // 含非 ASCII 空白 → -3（全角空格）
        let lb2 = encode(&[vec!["a\u{3000}", "b"]], 2);
        let r2 = pp_table_compare(
            lb2.as_ptr(),
            lb2.len(),
            rb.as_ptr(),
            rb.len(),
            1,
            1,
            2,
            pairs.as_ptr(),
            1,
            mask.as_ptr(),
            TBL_F_IGNORE_WS,
            out.as_mut_ptr(),
            out.len(),
            counts.as_mut_ptr(),
        );
        assert_eq!(r2, -3);

        // 「忽略大小写」+ 含带大小写映射的非 ASCII → -3（回退 Dart）
        let lb3 = encode(&[vec!["É", "b"]], 2);
        let mut c4 = [0i32; 1];
        assert_eq!(
            pp_table_compare(
                lb3.as_ptr(),
                lb3.len(),
                rb.as_ptr(),
                rb.len(),
                1,
                1,
                2,
                pairs.as_ptr(),
                1,
                mask.as_ptr(),
                TBL_F_IGNORE_CASE,
                out.as_mut_ptr(),
                out.len(),
                c4.as_mut_ptr()
            ),
            -3
        );

        // 未知标志位 / 空 pairs → -1
        let mut c = [0i32; 1];
        assert_eq!(
            pp_table_compare(
                lb.as_ptr(),
                lb.len(),
                rb.as_ptr(),
                rb.len(),
                1,
                1,
                2,
                pairs.as_ptr(),
                1,
                mask.as_ptr(),
                0x10,
                out.as_mut_ptr(),
                out.len(),
                c.as_mut_ptr()
            ),
            -1
        );
        assert_eq!(
            pp_table_compare(
                lb.as_ptr(),
                lb.len(),
                rb.as_ptr(),
                rb.len(),
                1,
                1,
                2,
                pairs.as_ptr(),
                0,
                mask.as_ptr(),
                0,
                out.as_mut_ptr(),
                out.len(),
                c.as_mut_ptr()
            ),
            -1
        );
        // 数据块被截断 → -1
        assert_eq!(
            pp_table_compare(
                lb.as_ptr(),
                lb.len() - 1,
                rb.as_ptr(),
                rb.len(),
                1,
                1,
                2,
                pairs.as_ptr(),
                1,
                mask.as_ptr(),
                0,
                out.as_mut_ptr(),
                out.len(),
                c.as_mut_ptr()
            ),
            -1
        );
    }

    #[test]
    fn cell_eq_edges() {
        let u = |s: &str| -> Vec<u16> { s.encode_utf16().collect() };
        assert!(cell_eq(&u("a b"), &u("a\n b "), true, false));
        assert!(!cell_eq(&u("ab"), &u("a b"), true, false));
        assert!(cell_eq(&u(""), &u("   "), true, false));
        assert!(cell_eq(&u(""), &u(""), false, false));
        assert!(!cell_eq(&u("a"), &u("A"), false, false));
        // 忽略大小写：只折叠 ASCII
        assert!(cell_eq(&u("AbC"), &u("aBc"), false, true));
        assert!(cell_eq(&u(" A b "), &u("a\tB"), true, true));
        assert!(!cell_eq(&u("中"), &u("中 "), false, true));
        // 有大小写映射的非 ASCII 会让内核放弃（-3），不会错比
        assert!(has_cased_non_ascii(&u("É")));
        assert!(has_cased_non_ascii(&u("\u{10400}")));
        assert!(!has_cased_non_ascii(&u("中文表格")));
        assert!(!has_cased_non_ascii(&u("ascii only 123")));
        assert!(has_exotic_ws(&u("a\u{3000}b")));
    }
}
