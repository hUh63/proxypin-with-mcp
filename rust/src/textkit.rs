//! v1.69 文本工具内核（Dart 热路径下沉）：
//! - `pp_csv_records`：CSV/TSV 记录切分（Dart `table_diff.dart::_splitRecords` 的逐位等价实现）
//! - `pp_zh_map`：简繁单字映射（Dart `zh_convert.dart::ZhConvert._map` 的逐位等价实现）
//! - `pp_zh_looks_trad`：是否含繁体字（Dart `ZhConvert.looksTraditional`）
//!
//! 三条内核都是「UTF-16 code unit 进 → UTF-16 code unit 出」：Dart 侧字符串本来就是
//! UTF-16，不经过 UTF-8 编解码，任何输入（含孤立代理项、非 ASCII）都**不会**改变字节。
//!
//! 返回约定（与 `extras.rs` / `lib.rs` 一致）：
//! - 成功：非负（行数 / 写出的 code unit 数 / 1|0）；
//! - `-1`：入参非法（空指针、越界标志位）；
//! - `-2`：输出缓冲区不足，调用方扩容后重试。

use std::sync::OnceLock;

use crate::zh_tables::{SIMP, TRAD};

const QUOTE: u16 = 0x22;
const CR: u16 = 0x0D;
const LF: u16 = 0x0A;

// ---------------------------------------------------------------------------
// CSV 记录切分
// ---------------------------------------------------------------------------

/// `table_diff.dart::_splitRecords` 的等价实现，但结果压平成三张表：
/// - `blob`：所有单元格内容按「行主序」拼在一起的 code unit 流；
/// - `ends`：每个单元格在 `blob` 里的**累计**结束偏移（第 k 个单元格 = `[ends[k-1], ends[k])`，
///   `k == 0` 时起点为 0）；
/// - `row_cells`：每行的单元格个数。
///
/// 语义逐条对齐 Dart：
/// 1. 引号包裹只在「单元格还是空的时候」才算开始（`ch == '"' && cell.isEmpty`），
///    所以 `ab"cd` 里的引号是普通字符；
/// 2. 引号内的 `""` 折叠成一个字面引号，引号内的分隔符 / 换行都不算分隔；
/// 3. 引号外的 `\r` 直接丢弃（CRLF 当 LF 用），但**引号内**的 `\r` 按原样保留；
/// 4. 分隔符判定排在 `\r`/`\n` 判定之前，`"` 判定又排在分隔符之前 —— 顺序与 Dart 一致
///    （万一分隔符本身就是 `"` / `,` 之外的控制字符，行为仍然相同）；
/// 5. 收尾条件 `cell.isNotEmpty || row.isNotEmpty`：末尾没有换行时补一行，
///    但「文本以换行结尾」不会多出一行空行。
fn csv_records_core(text: &[u16], delim: u16) -> (Vec<u16>, Vec<u32>, Vec<u32>) {
    let n = text.len();
    let mut blob: Vec<u16> = Vec::with_capacity(n);
    let mut ends: Vec<u32> = Vec::new();
    let mut row_cells: Vec<u32> = Vec::new();
    let mut row_cell_count: u32 = 0;
    // 当前单元格的起始下标（等价于 Dart 里 `cell.clear()` 之后的 `cell.isEmpty`）。
    let mut cell_start: usize = 0;
    let mut in_quote = false;
    let mut i = 0usize;
    while i < n {
        let ch = text[i];
        if in_quote {
            if ch == QUOTE {
                if i + 1 < n && text[i + 1] == QUOTE {
                    blob.push(QUOTE);
                    i += 2;
                    continue;
                }
                in_quote = false;
                i += 1;
                continue;
            }
            blob.push(ch);
            i += 1;
            continue;
        }
        if ch == QUOTE && blob.len() == cell_start {
            in_quote = true;
            i += 1;
            continue;
        }
        if ch == delim {
            ends.push(blob.len() as u32);
            row_cell_count += 1;
            cell_start = blob.len();
            i += 1;
            continue;
        }
        if ch == CR {
            i += 1;
            continue;
        }
        if ch == LF {
            ends.push(blob.len() as u32);
            row_cell_count += 1;
            row_cells.push(row_cell_count);
            row_cell_count = 0;
            cell_start = blob.len();
            i += 1;
            continue;
        }
        blob.push(ch);
        i += 1;
    }
    if blob.len() > cell_start || row_cell_count > 0 {
        ends.push(blob.len() as u32);
        row_cells.push(row_cell_count + 1);
    }
    (blob, ends, row_cells)
}

/// CSV/TSV 记录切分内核（UTF-16 in / UTF-16 out）。
///
/// 返回：行数（>= 0）；`-1` 入参非法；`-2` 缓冲区不足 —— 此时若 `rows_ptr` 可写且
/// `rows_cap >= 3`，会把所需的 `[行数, 单元格数, 字符数]` 写进 `rows_ptr[0..3]`，
/// 调用方按它扩容重试即可（两趟协议，避免调用方乱猜容量）。
///
/// # Safety
/// 指针必须指向声明长度的有效内存（`text_ptr` 为 `text_len` 个 u16，
/// `blob_ptr` 为 `blob_cap` 个 u16，`rows_ptr` 为 `rows_cap` 个 u32，
/// `ends_ptr` 为 `ends_cap` 个 u32）；`text_ptr` 只在 `text_len > 0` 时解引用。
#[no_mangle]
pub extern "C" fn pp_csv_records(
    text_ptr: *const u16,
    text_len: usize,
    delim: i32,
    rows_ptr: *mut u32,
    rows_cap: usize,
    ends_ptr: *mut u32,
    ends_cap: usize,
    blob_ptr: *mut u16,
    blob_cap: usize,
) -> i32 {
    if delim < 0 || delim > 0xFFFF {
        return -1;
    }
    if text_ptr.is_null() && text_len > 0 {
        return -1;
    }
    if text_len == 0 {
        return 0;
    }
    let text: &[u16] = unsafe { std::slice::from_raw_parts(text_ptr, text_len) };
    let (blob, ends, row_cells) = csv_records_core(text, delim as u16);
    let need_rows = row_cells.len();
    let need_ends = ends.len();
    let need_blob = blob.len();
    if need_rows > rows_cap || need_ends > ends_cap || need_blob > blob_cap {
        if !rows_ptr.is_null() && rows_cap >= 3 {
            unsafe {
                *rows_ptr.add(0) = need_rows as u32;
                *rows_ptr.add(1) = need_ends as u32;
                *rows_ptr.add(2) = need_blob as u32;
            }
        }
        return -2;
    }
    if need_rows > 0 {
        if rows_ptr.is_null() || ends_ptr.is_null() {
            return -1;
        }
        unsafe {
            std::ptr::copy_nonoverlapping(row_cells.as_ptr(), rows_ptr, need_rows);
            std::ptr::copy_nonoverlapping(ends.as_ptr(), ends_ptr, need_ends);
        }
    }
    if need_blob > 0 {
        if blob_ptr.is_null() {
            return -1;
        }
        unsafe {
            std::ptr::copy_nonoverlapping(blob.as_ptr(), blob_ptr, need_blob);
        }
    }
    need_rows as i32
}

// ---------------------------------------------------------------------------
// 简繁单字映射
// ---------------------------------------------------------------------------

/// 单字映射表：`table[from] = to`，0 表示没有映射（原样输出）。
type ZhTable = [u16; 65536];

fn build_zh_table(from: &str, to: &str) -> ZhTable {
    let mut table: ZhTable = [0u16; 65536];
    // Dart 的 `_build` 按 codeUnitAt 对齐、取两张表的较短长度；表里全是 BMP 字符，
    // char / codeUnit 等价。`if (a == b) continue` 与「后面出现的覆盖前面的」两条都保留。
    for (a, b) in from.chars().zip(to.chars()) {
        if a == b {
            continue;
        }
        let (ai, bi) = (a as usize, b as usize);
        if ai > 0xFFFF || bi > 0xFFFF {
            continue;
        }
        table[ai] = bi as u16;
    }
    table
}

fn s2t_table() -> &'static ZhTable {
    static T: OnceLock<ZhTable> = OnceLock::new();
    T.get_or_init(|| build_zh_table(SIMP, TRAD))
}

fn t2s_table() -> &'static ZhTable {
    static T: OnceLock<ZhTable> = OnceLock::new();
    T.get_or_init(|| build_zh_table(TRAD, SIMP))
}

/// 逐 code unit 查表。Dart 侧 `_map` 走 `input.runes`，但表里只有 BMP 字，
/// 代理对（emoji 等）在两侧都是「原样写回」，所以按 code unit 处理结果逐位一致。
fn zh_map_core(input: &[u16], table: &ZhTable) -> Vec<u16> {
    let mut out: Vec<u16> = Vec::with_capacity(input.len());
    for &c in input {
        let to = table[c as usize];
        out.push(if to == 0 { c } else { to });
    }
    out
}

/// 简繁单字映射内核。`to_trad != 0` 走简→繁，`== 0` 走繁→简。
///
/// 输入输出都是 UTF-16 code unit，长度**恒等**（单字一一映射）。
/// 返回写出的 code unit 数；`-1` 入参非法；`-2` 输出容量不足（需要 `in_len` 个 u16）。
///
/// # Safety
/// `input_ptr` 为 `in_len` 个 u16，`out_ptr` 为 `out_cap` 个 u16。
#[no_mangle]
pub extern "C" fn pp_zh_map(
    input_ptr: *const u16,
    in_len: usize,
    to_trad: i32,
    out_ptr: *mut u16,
    out_cap: usize,
) -> i32 {
    if input_ptr.is_null() && in_len > 0 {
        return -1;
    }
    if in_len == 0 {
        return 0;
    }
    if out_ptr.is_null() {
        return -1;
    }
    if out_cap < in_len {
        return -2;
    }
    let input: &[u16] = unsafe { std::slice::from_raw_parts(input_ptr, in_len) };
    let table: &ZhTable = if to_trad != 0 { s2t_table() } else { t2s_table() };
    let out = zh_map_core(input, table);
    unsafe {
        std::ptr::copy_nonoverlapping(out.as_ptr(), out_ptr, out.len());
    }
    out.len() as i32
}

/// 是否「看起来像繁体」：命中任一简→繁映射表里的键即为 1（Dart `looksTraditional`
/// 只判 `hit > 0`，不数比例）。返回 1/0；`-1` 入参非法。
///
/// # Safety
/// `input_ptr` 为 `in_len` 个 u16。
#[no_mangle]
pub extern "C" fn pp_zh_looks_trad(input_ptr: *const u16, in_len: usize) -> i32 {
    if input_ptr.is_null() && in_len > 0 {
        return -1;
    }
    if in_len == 0 {
        return 0;
    }
    let input: &[u16] = unsafe { std::slice::from_raw_parts(input_ptr, in_len) };
    let table = s2t_table();
    for &c in input {
        if table[c as usize] != 0 {
            return 1;
        }
    }
    0
}


// ---------------------------------------------------------------------------
// 表格：按内容贪心配对行
// ---------------------------------------------------------------------------

/// 表格「按内容配对行」第二轮的内核（Dart `table_diff.dart::_alignRowsIgnoreOrder`）。
///
/// 为什么输入是 u32 而不是字符串：单元格的相等判定带 `ignoreCase` / `ignoreWhitespace`，
/// 归一化走的是 Dart 的 `RegExp(r'\s+')` + `trim()` + `toLowerCase()`，Unicode 语义
/// 只有 Dart 说了算。所以归一化与「同内容 → 同编号」都在 Dart 侧做一次，内核只比整数 ——
/// 一遍 O(n·m·列) 的三重循环里原本每个三元组都要归一化两遍，现在一个三元组只比一个 u32，
/// 而且归一化的语义不可能分叉。
///
/// 语义逐条对齐 Dart 内层循环：
/// 1. 左侧候选行按 `leftRest` 的顺序依次处理（`i` 就是 `out` 的第 i 行）；
/// 2. 每个左候选按 j 升序遍历**尚未被占用**的右候选行，统计「相等列数」`same`；
///    `same` 严格大于当前最优才替换 —— 并列时取先出现的那个（与 `if (same > bestSame)` 一致）；
/// 3. `best_same * 2 >= comparable`（`comparable` = `mask` 里 1 的个数）才算配上，
///    并就地占用该右行（写 `matched[best_j] = 1`），否则该行输出 `bestJ = -1`；
/// 4. 变化列按列下标升序写出。
///
/// `out` 每行 `3 + cols` 个 i32：`[bestJ, same, nChanged, c0, c1, ...]`（多余槽位不动）。
/// 返回 `nl`（处理的行数）；`-1` 入参非法；`-2` `out` 容量不足。
///
/// # Safety
/// `left_ids` 为 `nl * cols` 个 u32，`right_ids` 为 `nr * cols` 个 u32，`mask` 为 `cols` 个 u32，
/// `matched` 为 `nr` 个 u32（读写），`out` 为 `out_cap` 个 i32。
#[no_mangle]
pub extern "C" fn pp_table_pair(
    nl: i32,
    nr: i32,
    cols: i32,
    left_ids: *const u32,
    right_ids: *const u32,
    mask: *const u32,
    matched: *mut u32,
    out: *mut i32,
    out_cap: usize,
) -> i32 {
    if nl < 0 || nr < 0 || cols < 0 {
        return -1;
    }
    let nl = nl as usize;
    let nr = nr as usize;
    let cols = cols as usize;
    if nl * cols > 0 && left_ids.is_null() {
        return -1;
    }
    if nr * cols > 0 && right_ids.is_null() {
        return -1;
    }
    if cols > 0 && mask.is_null() {
        return -1;
    }
    if nl > 0 && out.is_null() {
        return -1;
    }
    let stride = 3 + cols;
    let need = match nl.checked_mul(stride) {
        Some(v) => v,
        None => return -1,
    };
    if out_cap < need {
        return -2;
    }
    if nl == 0 {
        return 0;
    }
    // 容量够但没东西可比（零列 / 全是忽略列）：直接全「没配上」。
    let mut comparable: Vec<usize> = Vec::with_capacity(cols);
    if cols > 0 {
        let mask_s: &[u32] = unsafe { std::slice::from_raw_parts(mask, cols) };
        for (c, &m) in mask_s.iter().enumerate() {
            if m != 0 {
                comparable.push(c);
            }
        }
    }
    let left: &[u32] = if nl * cols == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(left_ids, nl * cols) }
    };
    let right: &[u32] = if nr * cols == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(right_ids, nr * cols) }
    };
    let matched_s: &mut [u32] = if nr == 0 {
        &mut []
    } else {
        unsafe { std::slice::from_raw_parts_mut(matched, nr) }
    };
    let out_s: &mut [i32] = unsafe { std::slice::from_raw_parts_mut(out, need) };
    let comparable_len = comparable.len() as i64;

    for i in 0..nl {
        let lrow = &left[i * cols..(i + 1) * cols];
        let mut best_j: i32 = -1;
        let mut best_same: i64 = 0;
        for j in 0..nr {
            if matched_s[j] != 0 {
                continue;
            }
            let rrow = &right[j * cols..(j + 1) * cols];
            let mut same = 0i64;
            for &c in &comparable {
                if lrow[c] == rrow[c] {
                    same += 1;
                }
            }
            if same > best_same {
                best_same = same;
                best_j = j as i32;
            }
        }
        let base = i * stride;
        if best_j >= 0 && best_same * 2 >= comparable_len {
            let j = best_j as usize;
            matched_s[j] = 1;
            let rrow = &right[j * cols..(j + 1) * cols];
            let mut k = 0usize;
            for &c in &comparable {
                if lrow[c] != rrow[c] {
                    out_s[base + 3 + k] = c as i32;
                    k += 1;
                }
            }
            out_s[base] = best_j;
            out_s[base + 1] = best_same as i32;
            out_s[base + 2] = k as i32;
        } else {
            out_s[base] = -1;
            out_s[base + 1] = 0;
            out_s[base + 2] = 0;
        }
    }
    nl as i32
}

// ---------------------------------------------------------------------------
// 单测
// ---------------------------------------------------------------------------

/// Dart `_splitRecords` 的**逐行直译**参考实现（StringBuffer → Vec<u16>）。
/// 用来给压平版做随机对拍：两者的分叉只可能在边界状态机写错时才出现。
#[cfg(test)]
pub(crate) fn csv_records_ref(text: &[u16], delim: u16) -> Vec<Vec<Vec<u16>>> {
    let mut rows: Vec<Vec<Vec<u16>>> = Vec::new();
    let mut row: Vec<Vec<u16>> = Vec::new();
    let mut cell: Vec<u16> = Vec::new();
    let mut in_quote = false;
    let mut i = 0usize;
    let n = text.len();
    while i < n {
        let ch = text[i];
        if in_quote {
            if ch == QUOTE {
                if i + 1 < n && text[i + 1] == QUOTE {
                    cell.push(QUOTE);
                    i += 2;
                    continue;
                }
                in_quote = false;
                i += 1;
                continue;
            }
            cell.push(ch);
            i += 1;
            continue;
        }
        if ch == QUOTE && cell.is_empty() {
            in_quote = true;
            i += 1;
            continue;
        }
        if ch == delim {
            row.push(cell.clone());
            cell.clear();
            i += 1;
            continue;
        }
        if ch == CR {
            i += 1;
            continue;
        }
        if ch == LF {
            row.push(cell.clone());
            cell.clear();
            rows.push(row.clone());
            row.clear();
            i += 1;
            continue;
        }
        cell.push(ch);
        i += 1;
    }
    if !cell.is_empty() || !row.is_empty() {
        row.push(cell.clone());
        rows.push(row);
    }
    rows
}

#[cfg(test)]
mod tests {
    use super::*;

    fn u16s(s: &str) -> Vec<u16> {
        s.encode_utf16().collect()
    }

    fn cells(s: &str, delim: char) -> Vec<Vec<String>> {
        let (blob, ends, row_cells) = csv_records_core(&u16s(s), delim as u16);
        let mut out: Vec<Vec<String>> = Vec::new();
        let mut idx = 0usize;
        for c in row_cells {
            let mut row: Vec<String> = Vec::new();
            for _ in 0..c {
                let end = ends[idx] as usize;
                let start = if idx == 0 { 0 } else { ends[idx - 1] as usize };
                row.push(String::from_utf16(&blob[start..end]).unwrap());
                idx += 1;
            }
            out.push(row);
        }
        assert_eq!(idx, ends.len(), "ends 与 row_cells 必须互相吻合");
        out
    }

    #[test]
    fn csv_basic_and_empty() {
        assert_eq!(cells("", ','), Vec::<Vec<String>>::new());
        assert_eq!(
            cells("name,age\nTom,3\nAmy,4", ','),
            vec![
                vec!["name".to_string(), "age".to_string()],
                vec!["Tom".to_string(), "3".to_string()],
                vec!["Amy".to_string(), "4".to_string()],
            ]
        );
        // 单行无换行
        assert_eq!(cells("a,b", ','), vec![vec!["a".to_string(), "b".to_string()]]);
        // 全空单元格
        assert_eq!(
            cells(",,,", ','),
            vec![vec![
                "".to_string(),
                "".to_string(),
                "".to_string(),
                "".to_string()
            ]]
        );
        // 只有分隔符的行
        assert_eq!(cells(",", ','), vec![vec!["".to_string(), "".to_string()]]);
    }

    #[test]
    fn csv_quotes_and_escapes() {
        assert_eq!(
            cells("a,b\n\"1,2\",3", ','),
            vec![
                vec!["a".to_string(), "b".to_string()],
                vec!["1,2".to_string(), "3".to_string()],
            ]
        );
        assert_eq!(
            cells("a\n\"say \"\"hi\"\"\"", ','),
            vec![vec!["a".to_string()], vec!["say \"hi\"".to_string()]]
        );
        // 引号内的换行不断行
        assert_eq!(
            cells("a,b\n\"line1\nline2\",3", ','),
            vec![
                vec!["a".to_string(), "b".to_string()],
                vec!["line1\nline2".to_string(), "3".to_string()],
            ]
        );
        // 引号不在单元格开头 → 普通字符
        assert_eq!(cells("ab\"cd,e", ','), vec![vec!["ab\"cd".to_string(), "e".to_string()]]);
        // 引号内的 \r 保留（Dart 在 inQuote 分支里把它写进 cell）
        assert_eq!(cells("\"a\r\nb\",c", ','), vec![vec!["a\r\nb".to_string(), "c".to_string()]]);
        // 未闭合引号：吃到结尾，最后一行照落
        assert_eq!(
            cells("a\n\"unclosed", ','),
            vec![vec!["a".to_string()], vec!["unclosed".to_string()]]
        );
        // 引号闭合后还有尾巴 → 尾巴按普通字符继续
        assert_eq!(cells("\"ab\"cd,e", ','), vec![vec!["abcd".to_string(), "e".to_string()]]);
        // 整个单元格只有一对空引号 → 空串
        assert_eq!(cells("\"\",x", ','), vec![vec!["".to_string(), "x".to_string()]]);
    }

    #[test]
    fn csv_crlf_and_trailing_newline() {
        // CRLF：\r 被丢弃，\n 断行
        assert_eq!(
            cells("a,b\r\nc,d\r\n", ','),
            vec![
                vec!["a".to_string(), "b".to_string()],
                vec!["c".to_string(), "d".to_string()],
            ]
        );
        // 尾随换行不产生多出来的空行
        assert_eq!(
            cells("a,b\n", ','),
            vec![vec!["a".to_string(), "b".to_string()]]
        );
        // 但连续两个换行会产生一行「单空单元格」
        assert_eq!(
            cells("a\n\n", ','),
            vec![vec!["a".to_string()], vec!["".to_string()]]
        );
        // 只有换行
        assert_eq!(cells("\n", ','), vec![vec!["".to_string()]]);
        // 只有 \r：全被丢弃，收尾时既无 cell 也无 row → 0 行
        assert_eq!(cells("\r\r", ','), Vec::<Vec<String>>::new());
    }

    #[test]
    fn csv_tab_and_pipe_and_weird_delims() {
        assert_eq!(
            cells("a\tb\tc\n1\t2\t3", '\t'),
            vec![
                vec!["a".to_string(), "b".to_string(), "c".to_string()],
                vec!["1".to_string(), "2".to_string(), "3".to_string()],
            ]
        );
        // 管道分隔（markdown 表）
        assert_eq!(
            cells("| a | b |", '|'),
            vec![vec![
                "".to_string(),
                " a ".to_string(),
                " b ".to_string(),
                "".to_string()
            ]]
        );
        // 分隔符就是引号：引号判定在前，所以 `"` 开引号而不是分列
        assert_eq!(cells("\"a\"", '"'), vec![vec!["a".to_string()]]);
        // 分隔符是 \n：分隔符判定在换行判定之前 → 整段是一行多格
        assert_eq!(
            cells("a\nb", '\n'),
            vec![vec!["a".to_string(), "b".to_string()]]
        );
    }

    #[test]
    fn csv_non_ascii_and_surrogates() {
        assert_eq!(
            cells("姓名,年龄\n张三,30\n😀,1", ','),
            vec![
                vec!["姓名".to_string(), "年龄".to_string()],
                vec!["张三".to_string(), "30".to_string()],
                vec!["😀".to_string(), "1".to_string()],
            ]
        );
        // 孤立代理项原样透传（Dart 的 code unit 视角同样原样写回）
        let lone = [0xD800u16, b'a' as u16];
        let (blob, ends, rows) = csv_records_core(&lone, b',' as u16);
        assert_eq!(rows, vec![1]);
        assert_eq!(ends, vec![2]);
        assert_eq!(blob, lone.to_vec());
    }

    #[test]
    fn csv_matches_reference_on_random_inputs() {
        // 简易 LCG（不引第三方 crate），字母表刻意塞满引号/分隔符/CR/LF/中文
        let mut seed: u64 = 0x2545F4914F6CDD1D;
        let mut next = move || {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (seed >> 33) as u32
        };
        let alphabet: Vec<u16> = vec![
            b'a' as u16, b'b' as u16, b',' as u16, QUOTE, CR, LF, 0x4E2D, 0xD83D, 0xDE00, b' ' as u16,
        ];
        let mut cases = 0;
        for _ in 0..4000 {
            let len = (next() % 40) as usize;
            let text: Vec<u16> = (0..len).map(|_| alphabet[(next() as usize) % alphabet.len()]).collect();
            let delim = alphabet[(next() as usize) % alphabet.len()];
            let (blob, ends, row_cells) = csv_records_core(&text, delim);
            // 压平结果还原成二维
            let mut flat: Vec<Vec<Vec<u16>>> = Vec::new();
            let mut idx = 0usize;
            for c in &row_cells {
                let mut row: Vec<Vec<u16>> = Vec::new();
                for _ in 0..*c {
                    let end = ends[idx] as usize;
                    let start = if idx == 0 { 0 } else { ends[idx - 1] as usize };
                    row.push(blob[start..end].to_vec());
                    idx += 1;
                }
                flat.push(row);
            }
            assert_eq!(flat, csv_records_ref(&text, delim), "输入 {:?} 分隔符 {}", text, delim);
            cases += 1;
        }
        assert_eq!(cases, 4000);
    }

    #[test]
    fn csv_ffi_protocol() {
        let text = u16s("a,bb\nccc,d");
        // 容量不足 → -2 且写回所需尺寸
        let mut probe = [0u32; 8];
        let r = pp_csv_records(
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
        assert_eq!(probe[0], 2, "需要 2 行");
        assert_eq!(probe[1], 4, "需要 4 个单元格尾偏移");
        assert_eq!(probe[2], 7, "需要 7 个 code unit");
        // 按报的尺寸恰好装下
        let mut rows = vec![0u32; probe[0] as usize];
        let mut ends = vec![0u32; probe[1] as usize];
        let mut blob = vec![0u16; probe[2] as usize];
        let r = pp_csv_records(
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
        assert_eq!(r, 2);
        assert_eq!(rows, vec![2u32, 2]);
        assert_eq!(ends, vec![1u32, 3, 6, 7]);
        assert_eq!(String::from_utf16(&blob[0..1]).unwrap(), "a");
        assert_eq!(String::from_utf16(&blob[1..3]).unwrap(), "bb");
        assert_eq!(String::from_utf16(&blob[3..6]).unwrap(), "ccc");
        assert_eq!(String::from_utf16(&blob[6..7]).unwrap(), "d");
        // 非法入参
        assert_eq!(pp_csv_records(std::ptr::null(), 5, b',' as i32, std::ptr::null_mut(), 0, std::ptr::null_mut(), 0, std::ptr::null_mut(), 0), -1);
        assert_eq!(pp_csv_records(text.as_ptr(), text.len(), 0x10000, std::ptr::null_mut(), 0, std::ptr::null_mut(), 0, std::ptr::null_mut(), 0), -1);
        assert_eq!(pp_csv_records(text.as_ptr(), text.len(), -1, std::ptr::null_mut(), 0, std::ptr::null_mut(), 0, std::ptr::null_mut(), 0), -1);
        // 空输入 → 0 行，不解引用指针
        assert_eq!(pp_csv_records(std::ptr::null(), 0, b',' as i32, std::ptr::null_mut(), 0, std::ptr::null_mut(), 0, std::ptr::null_mut(), 0), 0);
    }

    // ---- 简繁 ----

    #[test]
    fn zh_tables_line_up_with_dart() {
        assert_eq!(SIMP.chars().count(), 2553);
        assert_eq!(TRAD.chars().count(), 2553);
        // Dart 侧 _build 跳掉 a == b 的对，且重复键后者覆盖前者：
        // 表里 10 个字在 _simp 中重复出现 → 简→繁表有 2543 个非零项。
        let t = s2t_table();
        let non_zero = t.iter().filter(|v| **v != 0).count();
        assert_eq!(non_zero, 2543, "简→繁：2553 对里 10 个重复键后者覆盖前者");
        let rt = t2s_table();
        let non_zero_rt = rt.iter().filter(|v| **v != 0).count();
        assert_eq!(non_zero_rt, 2542, "繁→简：2553 对里 11 个重复键");
    }

    #[test]
    fn zh_map_known_pairs() {
        assert_eq!(zh_map_core(&u16s("汉字转换后台发"), s2t_table()), u16s("漢字轉換後台發"));
        assert_eq!(zh_map_core(&u16s("漢字轉換後台發"), t2s_table()), u16s("汉字转换后台发"));
        // 已是繁体时简→繁是幂等的（表里没有的字符原样）
        assert_eq!(zh_map_core(&u16s("繁體中文测试"), s2t_table()), u16s("繁體中文測試"));
        assert_eq!(zh_map_core(&u16s("繁體中文測試"), t2s_table()), u16s("繁体中文测试"));
        // 「台」不在表里 → 原样（跟 Dart 一样不做词语级修正）
        assert_eq!(zh_map_core(&u16s("台"), s2t_table()), u16s("台"));
        // 繁体里没有的字原样保留
        assert_eq!(zh_map_core(&u16s("繁"), s2t_table()), u16s("繁"));
    }

    #[test]
    fn zh_map_passthrough_edges() {
        // 空输入
        assert_eq!(zh_map_core(&[], s2t_table()), Vec::<u16>::new());
        // ASCII / emoji（代理对）原样
        assert_eq!(zh_map_core(&u16s("abc123 !"), s2t_table()), u16s("abc123 !"));
        assert_eq!(zh_map_core(&u16s("😀🚀"), s2t_table()), u16s("😀🚀"));
        // 孤立代理项原样
        let lone = [0xD83Du16, 0x4E2D, 0xDE00];
        let mapped = zh_map_core(&lone, s2t_table());
        assert_eq!(mapped, lone.to_vec(), "孤立代理项与「中」都不该被改写");
        // 长度恒等
        let out = zh_map_core(&u16s("中文 abc 😀 漢"), s2t_table());
        assert_eq!(out.len(), u16s("中文 abc 😀 漢").len());
    }

    #[test]
    fn zh_looks_traditional() {
        fn f(s: &str) -> i32 {
            let v = u16s(s);
            pp_zh_looks_trad(v.as_ptr(), v.len())
        }
        assert_eq!(f(""), 0);
        assert_eq!(f("hello 123"), 0);
        // 「汉」是简→繁表的键 → 判为「更像繁体」（Dart 就是这么个粗判：只看有没有命中键）
        assert_eq!(f("汉字"), 1);
        assert_eq!(f("简体"), 1);
        // 纯繁体字符不在简→繁表的键里 → 0
        assert_eq!(f("漢字"), 0);
        assert_eq!(f("繁體"), 0);
        assert_eq!(f("😀漢"), 0);
        assert_eq!(pp_zh_looks_trad(std::ptr::null(), 3), -1);
        assert_eq!(pp_zh_looks_trad(std::ptr::null(), 0), 0);
    }

    #[test]
    fn zh_ffi_protocol() {
        let input = u16s("汉字转繁体");
        let mut out = vec![0u16; input.len()];
        let n = pp_zh_map(input.as_ptr(), input.len(), 1, out.as_mut_ptr(), out.len());
        assert_eq!(n, input.len() as i32);
        assert_eq!(out, u16s("漢字轉繁體"));
        // 反向
        let back = pp_zh_map(out.as_ptr(), out.len(), 0, out.as_mut_ptr(), out.len());
        assert_eq!(back, input.len() as i32);
        assert_eq!(out, input);
        // 容量不足 → -2
        assert_eq!(pp_zh_map(input.as_ptr(), input.len(), 1, out.as_mut_ptr(), input.len() - 1), -2);
        // 空输入 / 非法入参
        assert_eq!(pp_zh_map(input.as_ptr(), 0, 1, out.as_mut_ptr(), 0), 0);
        assert_eq!(pp_zh_map(std::ptr::null(), 3, 1, out.as_mut_ptr(), 8), -1);
        assert_eq!(pp_zh_map(input.as_ptr(), input.len(), 1, std::ptr::null_mut(), 8), -1);
    }

    fn hex_u16(h: &str) -> Vec<u16> {
        (0..h.len() / 4)
            .map(|i| u16::from_str_radix(&h[i * 4..i * 4 + 4], 16).unwrap())
            .collect()
    }

    /// 这些向量是「Dart `_splitRecords` 的**独立 Python 模型**」跑出来的（不是本文件的 Rust 实现）：
    /// 防的是「内核与 Rust 直译参考实现犯同一个读错代码的错」。
    /// 格式：`(分隔符 hex, 输入 hex, "行数#行(单元格以 '-' 分隔)")`，hex 都是大端 code unit。
    #[test]
    fn csv_matches_independent_python_vectors() {
        const VECTORS: &[(&str, &str, &str)] = &[
            ("0009", "0020002c000d00610022002c000a006200204e2d000a000a", "3#0020002c00610022002c;006200204e2d;"),
            ("0022", "0062000d", "1#0062"),
            ("000d", "002c0061002cd83dde00002cd83dde00002c000a000a", "2#002c0061002cd83dde00002cd83dde00002c;"),
            ("003b", "000a0020002c002c000a", "2#;0020002c002c"),
            ("007c", "000a4e2d00620020002000624e2dd83dde000022", "2#;4e2d00620020002000624e2dd83dde000022"),
            ("002c", "002c0022", "1#-"),
            ("0009", "0022002c00610022000a000d", "1#002c0061"),
            ("007c", "4e2d0061000a0062002000620062000d000d0022", "2#4e2d0061;00620020006200620022"),
            ("000a", "0061000dd83dde0000610020d83dde00000d0062002c4e2d000d", "1#0061d83dde0000610020d83dde000062002c4e2d"),
            ("002c", "0020000a0062002c0061000d4e2d", "2#0020;0062-00614e2d"),
            ("000a", "0022002c000d4e2d000a0022000d0062", "1#002c000d4e2d000a0062"),
            ("003b", "00620022d83dde00002c002200620020000d002200624e2d", "1#00620022d83dde00002c002200620020002200624e2d"),
            ("002c", "006200620062000a00620022d83dde000062", "2#006200620062;00620022d83dde000062"),
            ("003b", "4e2d000d002000624e2d002c000a000d", "1#4e2d002000624e2d002c"),
            ("003b", "4e2d4e2d000d", "1#4e2d4e2d"),
            ("002c", "d83dde00002200614e2d", "1#d83dde00002200614e2d"),
            ("0022", "d83dde00002200200020006200200022", "1#d83dde00-0020002000620020-"),
            ("002c", "4e2d000a000d0022006100620022d83dde00002c4e2d", "2#4e2d;00610062d83dde00-4e2d"),
            ("0022", "0020000ad83dde00d83dde00002c4e2d0022000d0020", "2#0020;d83dde00d83dde00002c4e2d-0020"),
            ("0009", "000d0022000d000a0061002c4e2d002000620062", "1#000d000a0061002c4e2d002000620062"),
            ("0022", "4e2d00610062002c0020002c4e2d000d006100200022d83dde00d83dde00", "1#4e2d00610062002c0020002c4e2d00610020-d83dde00d83dde00"),
            ("002c", "0061d83dde000020002000220020d83dde00d83dde000062000d0062", "1#0061d83dde000020002000220020d83dde00d83dde0000620062"),
            ("002c", "002c002cd83dde000022000ad83dde00000a", "2#--d83dde000022;d83dde00"),
            ("003b", "000d000d0061000ad83dde00", "2#0061;d83dde00"),
            ("000d", "0061d83dde0000200022d83dde00", "1#0061d83dde0000200022d83dde00"),
            ("007c", "4e2d00610020000a002c", "2#4e2d00610020;002c"),
        ];
        for (delim_hex, text_hex, exp) in VECTORS {
            let delim = hex_u16(delim_hex)[0];
            let text = hex_u16(text_hex);
            let (blob, ends, row_cells) = csv_records_core(&text, delim);
            let mut flat: Vec<Vec<Vec<u16>>> = Vec::new();
            let mut idx = 0usize;
            for c in &row_cells {
                let mut row: Vec<Vec<u16>> = Vec::new();
                for _ in 0..*c {
                    let end = ends[idx] as usize;
                    let start = if idx == 0 { 0 } else { ends[idx - 1] as usize };
                    row.push(blob[start..end].to_vec());
                    idx += 1;
                }
                flat.push(row);
            }
            let (cnt, payload) = exp.split_once('#').unwrap();
            let cnt: usize = cnt.parse().unwrap();
            let mut want: Vec<Vec<Vec<u16>>> = Vec::new();
            if cnt > 0 {
                for r in payload.split(';') {
                    want.push(r.split('-').map(hex_u16).collect());
                }
            }
            assert_eq!(want.len(), cnt, "向量格式自检");
            assert_eq!(flat, want, "text={:?} delim={}", text, delim);
        }
    }

    /// 同上：简繁映射的期望值由 Dart 表的独立 Python 模型算出。
    /// 格式：`(输入 hex, 简→繁 hex, 繁→简 hex)`，含 emoji 与孤立代理项。
    #[test]
    fn zh_matches_independent_python_vectors() {
        const VECTORS: &[(&str, &str, &str)] = &[
            ("51744f1a4e994eea4f264f594e9a51024e504f634fe05179", "820867034e995100502b99184e9e51026a0250ad4fe08332", "51744f1a4e984eea4f264f594e9a4fac4e504f634fa05179"),
            ("006156b2", "006156b2", "00614eb8"),
            ("4f1a519c50ad755d65bc4f2050be885d50b55170513a517b737850494f1f", "67038fb250ad755d65bc50b350be885d50b5862d513a990a737850495049", "4f1a519c4f634ea94e8e4f20503e51b2503a517050a9517b517d4f1f4f1f"),
            ("51cf512a4eea8208", "6e1b512a51008208", "51cf4f184eea5174"),
            ("4e4c0063991881e8509850064e50842c4fed5188", "70cf0063991881e8509850066a02842c51095ca1", "4e4c006399804e344f1e4fe94e504e074fed5188"),
            ("4fa5", "50e5", "4fa5"),
            ("", "", ""),
            ("4f1b5151ff016e1b70ba4e4951cf500b885d4f19752251cf0033", "50b4514cff016e1b70ba7fa96e1b500b885d592575226e1b0033", "4f1b5151ff0151cf4e3a4e4951cf4e2a51b24f194ea751cf0033"),
            ("513f", "5152", "513f"),
            ("4f2000206dd29918", "50b300206dd29918", "4f20002051c49980"),
            ("50d150be51bb96f26dbc", "50d150be51cd96f26dbc", "4fa8503e51bb4e9151c9"),
            ("00624e1f512a4eea4e24", "00624e1f512a51005169", "00624e224f184eea4e24"),
            ("4e1b4ed18207", "53e24f968207", "4e1b4ed14e0e"),
            ("4e496e4a51a250c54e504ea94fea893b4e0e5174507b4e9a723f", "7fa96e4a585a50c56a02755d5137893b8207820850c24e9e723f", "4e4951d151a24ec54e504ea94fea4eb54e0e5174507b4e9a4e2c"),
            ("d83d4e2dde00", "d83d4e2dde00", "d83d4e2dde00"),
            ("de00", "de00", "de00"),
            ("d83d", "d83d", "d83d"),
        ];
        for (input_hex, trad_hex, simp_hex) in VECTORS {
            let input = hex_u16(input_hex);
            assert_eq!(zh_map_core(&input, s2t_table()), hex_u16(trad_hex), "输入 {:?}", input);
            assert_eq!(zh_map_core(&input, t2s_table()), hex_u16(simp_hex), "输入 {:?}", input);
            // looksTraditional 只判「有没有命中简→繁表的键」
            let hit = input.iter().any(|c| s2t_table()[*c as usize] != 0);
            if !input.is_empty() {
                assert_eq!(pp_zh_looks_trad(input.as_ptr(), input.len()) == 1, hit);
            }
        }
    }


    /// Dart `_alignRowsIgnoreOrder` 第二轮内层循环的**逐行直译**参考实现
    /// （字符串版换成 u32 版：这里比的是编号，Dart 比的是归一化后的字符串，
    ///  两者的等式关系由 Dart 侧「同内容 → 同编号」保证）。
    fn table_pair_ref(
        nl: usize,
        nr: usize,
        cols: usize,
        left: &[u32],
        right: &[u32],
        mask: &[u32],
        matched: &mut [u32],
    ) -> Vec<(i32, i64, Vec<i32>)> {
        let comparable: Vec<usize> = (0..cols).filter(|&c| mask[c] != 0).collect();
        let mut out = Vec::with_capacity(nl);
        for i in 0..nl {
            let mut best_j: i32 = -1;
            let mut best_same: i64 = 0;
            let mut best_changed: Vec<i32> = Vec::new();
            for j in 0..nr {
                if matched[j] != 0 {
                    continue;
                }
                let mut same: i64 = 0;
                let mut changed: Vec<i32> = Vec::new();
                for &c in &comparable {
                    if left[i * cols + c] == right[j * cols + c] {
                        same += 1;
                    } else {
                        changed.push(c as i32);
                    }
                }
                if same > best_same {
                    best_same = same;
                    best_j = j as i32;
                    best_changed = changed;
                }
            }
            if best_j >= 0 && best_same * 2 >= comparable.len() as i64 {
                matched[best_j as usize] = 1;
                out.push((best_j, best_same, best_changed));
            } else {
                out.push((-1, 0, Vec::new()));
            }
        }
        out
    }

    fn run_kernel(
        nl: usize,
        nr: usize,
        cols: usize,
        left: &[u32],
        right: &[u32],
        mask: &[u32],
        matched: &mut [u32],
    ) -> Vec<(i32, i64, Vec<i32>)> {
        let stride = 3 + cols;
        let mut out = vec![i32::MIN; nl * stride];
        let r = pp_table_pair(
            nl as i32,
            nr as i32,
            cols as i32,
            if left.is_empty() { std::ptr::null() } else { left.as_ptr() },
            if right.is_empty() { std::ptr::null() } else { right.as_ptr() },
            mask.as_ptr(),
            if nr == 0 { std::ptr::null_mut() } else { matched.as_mut_ptr() },
            if out.is_empty() { std::ptr::null_mut() } else { out.as_mut_ptr() },
            out.len(),
        );
        assert_eq!(r, nl as i32, "pp_table_pair 返回码");
        let mut res = Vec::with_capacity(nl);
        for i in 0..nl {
            let base = i * stride;
            let bj = out[base];
            let same = out[base + 1] as i64;
            let k = out[base + 2] as usize;
            let changed: Vec<i32> = out[base + 3..base + 3 + k].to_vec();
            res.push((bj, same, changed));
        }
        res
    }

    #[test]
    fn table_pair_matches_reference_on_random_inputs() {
        // 小字母表（1..4）保证大量并列，专测「并列取先出现的」这条语义。
        let mut seed: u64 = 0x9E37_79B9_7F4A_7C15;
        let mut rnd = move || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed
        };
        for _ in 0..2000 {
            let cols = (rnd() % 5 + 1) as usize;
            let nl = (rnd() % 7) as usize;
            let nr = (rnd() % 7) as usize;
            let alpha = rnd() % 4 + 1;
            let left: Vec<u32> = (0..nl * cols).map(|_| (rnd() % (alpha + 1)) as u32).collect();
            let right: Vec<u32> = (0..nr * cols).map(|_| (rnd() % (alpha + 1)) as u32).collect();
            let mut mask: Vec<u32> = (0..cols).map(|_| if rnd() % 5 < 4 { 1 } else { 0 }).collect();
            if mask.iter().all(|&m| m == 0) {
                mask[0] = 1;
            }
            let mut matched: Vec<u32> = (0..nr).map(|_| if rnd() % 5 < 1 { 1 } else { 0 }).collect();
            let mut m1 = matched.clone();
            let a = table_pair_ref(nl, nr, cols, &left, &right, &mask, &mut m1);
            let b = run_kernel(nl, nr, cols, &left, &right, &mask, &mut matched);
            assert_eq!(a, b, "nl={nl} nr={nr} cols={cols}");
            assert_eq!(m1, matched, "matched 标记 {nl}/{nr}/{cols}");
        }
    }

    #[test]
    fn table_pair_edges() {
        // 并列取先出现的：两行完全一样 → 各配各的
        let left = [1u32, 1, 2, 2];
        let right = [1u32, 1, 2, 2];
        let mut m = [0u32, 0];
        let r = run_kernel(2, 2, 2, &left, &right, &[1, 1], &mut m);
        assert_eq!(r, vec![(0, 2, vec![]), (1, 2, vec![])]);
        assert_eq!(m, [1, 1]);

        // 50% 阈值：2 列里同 1 列 → 1*2 >= 2 → 配上，changed = [1]
        let r = run_kernel(1, 1, 2, &[1, 9], &[1, 8], &[1, 1], &mut [0]);
        assert_eq!(r, vec![(0, 1, vec![1])]);
        // 3 列里同 1 列 → 1*2 < 3 → 配不上
        let r = run_kernel(1, 1, 3, &[1, 9, 9], &[1, 8, 8], &[1, 1, 1], &mut [0]);
        assert_eq!(r, vec![(-1, 0, vec![])]);
        // mask=0 的列既不参与计数也不进 changed
        let r = run_kernel(1, 1, 3, &[1, 9, 7], &[1, 8, 6], &[1, 1, 0], &mut [0]);
        assert_eq!(r, vec![(0, 1, vec![1])]);
        // 全是 mask=0 → 一行都配不上
        let r = run_kernel(2, 2, 2, &[1, 2, 3, 4], &[1, 2, 3, 4], &[0, 0], &mut [0, 0]);
        assert_eq!(r, vec![(-1, 0, vec![]), (-1, 0, vec![])]);
        // nl = 0 / nr = 0
        assert_eq!(run_kernel(0, 3, 2, &[], &[1, 2, 3, 4, 5, 6], &[1, 1], &mut [0, 0, 0]), vec![]);
        let r = run_kernel(2, 0, 2, &[1, 2, 3, 4], &[], &[1, 1], &mut []);
        assert_eq!(r, vec![(-1, 0, vec![]), (-1, 0, vec![])]);
        // 已被占用的右行直接跳过
        let r = run_kernel(1, 2, 1, &[1], &[1, 1], &[1], &mut [1, 0]);
        assert_eq!(r, vec![(1, 1, vec![])]);
    }

    #[test]
    fn table_pair_ffi_protocol() {
        let left = [1u32, 2, 3, 4];
        let right = [1u32, 2, 3, 4];
        let mask = [1u32, 1];
        let mut matched = [0u32, 0];
        let mut out = [0i32; 2 * 5];
        // 容量不足 → -2
        let r = pp_table_pair(
            2, 2, 2, left.as_ptr(), right.as_ptr(), mask.as_ptr(), matched.as_mut_ptr(),
            out.as_mut_ptr(), 4,
        );
        assert_eq!(r, -2);
        // 非法入参 → -1
        assert_eq!(
            pp_table_pair(-1, 2, 2, left.as_ptr(), right.as_ptr(), mask.as_ptr(),
                          matched.as_mut_ptr(), out.as_mut_ptr(), out.len()),
            -1
        );
        assert_eq!(
            pp_table_pair(2, 2, 2, std::ptr::null(), right.as_ptr(), mask.as_ptr(),
                          matched.as_mut_ptr(), out.as_mut_ptr(), out.len()),
            -1
        );
        assert_eq!(
            pp_table_pair(2, 2, 2, left.as_ptr(), right.as_ptr(), std::ptr::null(),
                          matched.as_mut_ptr(), out.as_mut_ptr(), out.len()),
            -1
        );
        assert_eq!(
            pp_table_pair(2, 2, 2, left.as_ptr(), right.as_ptr(), mask.as_ptr(),
                          matched.as_mut_ptr(), std::ptr::null_mut(), out.len()),
            -1
        );
        // 正常：两行各自配上，顺序按左侧
        let r = pp_table_pair(
            2, 2, 2, left.as_ptr(), right.as_ptr(), mask.as_ptr(), matched.as_mut_ptr(),
            out.as_mut_ptr(), out.len(),
        );
        assert_eq!(r, 2);
        assert_eq!(&out[..3], &[0, 2, 0]);
        assert_eq!(&out[5..8], &[1, 2, 0]);
    }

    /// 160 条向量由独立 Python 模型（`table_pair_model.py::kernel`）生成。
    /// 字段：`nl, nr, left_ids, right_ids, mask, 右行已有的占用标记, 期望结果`；
    /// 期望结果形如 `"bestJ,same,changed...;bestJ,same,changed..."`（行间用 `;` 分隔）。
    #[test]
    fn table_pair_matches_independent_python_vectors() {
        const V: &[(usize, usize, &[u32], &[u32], &[u32], &[u32], &str)] = &[
        (3, 1, &[0, 0, 0, 0, 1, 2, 1, 2, 2, 2, 2, 0], &[2, 1, 0, 1], &[1, 1, 1, 1], &[0], "-1,0,;-1,0,;-1,0,"),
        (1, 3, &[2, 1], &[0, 2, 2, 2, 0, 1], &[1, 1], &[0, 0, 0], "1,1,1"),
        (0, 3, &[], &[2, 1, 0, 1, 0, 0, 2, 0, 2, 1, 2, 0, 2, 2, 0], &[1, 1, 1, 0, 1], &[0, 1, 0], ""),
        (3, 2, &[2, 1, 0], &[0, 2], &[1], &[0, 0], "1,1,;-1,0,;0,1,"),
        (2, 5, &[0, 1, 4, 1], &[4, 3, 0, 0, 0, 1, 2, 1, 1, 3], &[1, 1], &[0, 0, 0, 0, 1], "2,2,;0,1,1"),
        (1, 5, &[1, 0, 0], &[1, 0, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 1, 1, 1], &[1, 0, 1], &[0, 1, 0, 0, 0], "0,1,2"),
        (3, 2, &[0, 3, 3, 2, 0, 4], &[2, 2, 3, 4], &[1, 0], &[0, 0], "-1,0,;1,1,;-1,0,"),
        (1, 2, &[4, 4, 3, 1, 3], &[2, 1, 2, 0, 2, 2, 1, 1, 2, 3], &[1, 0, 1, 0, 1], &[0, 1], "-1,0,"),
        (1, 0, &[1, 3, 1, 2, 3], &[], &[1, 1, 1, 1, 1], &[], "-1,0,"),
        (1, 5, &[0, 1, 0], &[0, 0, 1, 1, 1, 1, 0, 0, 1, 1, 0, 1, 1, 1, 0], &[1, 0, 0], &[0, 0, 0, 0, 0], "0,1,"),
        (2, 3, &[1, 3, 4, 3], &[1, 0, 4, 1, 3, 4], &[1, 1], &[0, 0, 0], "0,1,1;1,1,1"),
        (5, 4, &[0, 2, 3, 2, 1, 1, 0, 3, 0, 0, 2, 1, 2, 1, 3, 0, 3, 1, 1, 0, 3, 1, 2, 2, 2], &[0, 1, 1, 2, 0, 0, 1, 1, 1, 0, 0, 3, 1, 2, 1, 1, 2, 0, 2, 3], &[1, 1, 1, 1, 0], &[0, 1, 0, 0], "0,2,1,2;-1,0,;-1,0,;2,3,3;-1,0,"),
        (6, 6, &[2, 1, 2, 2, 0, 0], &[0, 1, 1, 1, 1, 2], &[1], &[0, 0, 1, 0, 0, 0], "5,1,;1,1,;-1,0,;-1,0,;0,1,;-1,0,"),
        (2, 0, &[3, 0, 0, 2, 1, 4], &[], &[1, 0, 1], &[], "-1,0,;-1,0,"),
        (3, 6, &[1, 1, 0], &[2, 3, 3, 1, 1, 3], &[1], &[0, 0, 1, 0, 0, 0], "3,1,;4,1,;-1,0,"),
        (6, 1, &[0, 2, 1, 0, 1, 0], &[2], &[1], &[1], "-1,0,;-1,0,;-1,0,;-1,0,;-1,0,;-1,0,"),
        (4, 3, &[0, 1, 4, 1], &[2, 3, 1], &[1], &[0, 0, 1], "-1,0,;-1,0,;-1,0,;-1,0,"),
        (3, 1, &[1, 0, 0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 1, 1], &[0, 0, 1, 1, 1], &[1, 1, 1, 0, 1], &[0], "0,2,0,2;-1,0,;-1,0,"),
        (5, 2, &[1, 2, 1, 0, 2], &[2, 1], &[1], &[0, 1], "-1,0,;0,1,;-1,0,;-1,0,;-1,0,"),
        (1, 5, &[2, 1, 3, 0], &[0, 2, 1, 1, 0, 3, 0, 2, 2, 3, 1, 1, 0, 0, 0, 1, 1, 1, 2, 2], &[1, 1, 1, 1], &[0, 0, 0, 0, 0], "-1,0,"),
        (6, 4, &[2, 2, 0, 2, 1, 0, 0, 1, 2, 2, 0, 2, 2, 1, 1, 3, 3, 0, 2, 0, 3, 0, 0, 2], &[3, 3, 3, 2, 1, 0, 2, 3, 1, 0, 2, 3, 3, 2, 0, 0], &[1, 1, 1, 1], &[0, 0, 0, 1], "-1,0,;1,2,2,3;-1,0,;-1,0,;2,2,0,3;0,2,1,2"),
        (6, 2, &[0, 2, 2, 0, 0, 1], &[1, 0], &[1], &[0, 0], "1,1,;-1,0,;-1,0,;-1,0,;-1,0,;0,1,"),
        (5, 3, &[1, 0, 1, 1, 0, 0, 1, 1, 1, 0], &[1, 0, 0, 0, 1, 1], &[1, 0], &[0, 0, 0], "0,1,;2,1,;1,1,;-1,0,;-1,0,"),
        (2, 6, &[2, 4, 2, 1, 3, 2, 1, 1, 2, 4], &[1, 4, 1, 4, 2, 4, 4, 0, 1, 4, 3, 1, 4, 0, 2, 3, 4, 0, 0, 3, 0, 3, 3, 0, 0, 0, 1, 0, 1, 2], &[1, 1, 1, 1, 0], &[0, 1, 0, 0, 0, 0], "-1,0,;-1,0,"),
        (2, 4, &[1, 1, 1, 1, 0, 1, 0, 0], &[1, 0, 0, 1, 1, 0, 1, 0, 1, 0, 0, 1, 0, 0, 1, 0], &[1, 1, 1, 1], &[0, 0, 0, 0], "0,2,1,2;3,2,1,2"),
        (5, 4, &[0, 2, 3, 1, 1], &[0, 1, 0, 3], &[1], &[0, 0, 0, 0], "0,1,;-1,0,;3,1,;1,1,;-1,0,"),
        (2, 0, &[1, 0, 0, 1, 2, 0, 0, 1], &[], &[1, 1, 1, 1], &[], "-1,0,;-1,0,"),
        (2, 3, &[0, 2, 0, 1, 2, 2], &[0, 2, 2, 2, 1, 0, 0, 1, 2], &[1, 1, 1], &[0, 0, 0], "0,2,2;-1,0,"),
        (1, 3, &[1, 1, 0, 0], &[0, 1, 0, 1, 0, 1, 0, 0, 0, 0, 0, 1], &[1, 1, 1, 1], &[1, 0, 0], "1,3,0"),
        (5, 3, &[0, 2, 1, 1, 2, 0, 2, 0, 1, 0], &[2, 0, 2, 0, 2, 1], &[1, 0], &[0, 1, 0], "-1,0,;-1,0,;0,1,;2,1,;-1,0,"),
        (5, 0, &[2, 1, 3, 2, 1, 2, 3, 0, 3, 3], &[], &[1, 1], &[], "-1,0,;-1,0,;-1,0,;-1,0,;-1,0,"),
        (2, 3, &[0, 0, 1, 0, 0, 0, 0, 0, 1, 1], &[1, 1, 1, 1, 0, 1, 1, 0, 0, 0, 1, 1, 1, 1, 1], &[1, 1, 1, 1, 1], &[0, 0, 1], "-1,0,;-1,0,"),
        (1, 4, &[1, 1, 1, 1], &[1, 0, 0, 0, 0, 0, 1, 0, 0, 1, 0, 1, 0, 0, 0, 0], &[1, 1, 1, 0], &[0, 0, 0, 0], "-1,0,"),
        (4, 6, &[2, 2, 1, 4, 1, 3, 4, 2, 1, 3, 3, 3, 1, 3, 4, 3], &[4, 4, 2, 4, 3, 4, 3, 0, 3, 0, 3, 1, 0, 2, 3, 0, 3, 3, 2, 0, 1, 1, 0, 4], &[1, 1, 1, 0], &[1, 0, 1, 0, 0, 0], "-1,0,;-1,0,;-1,0,;-1,0,"),
        (5, 0, &[0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1], &[], &[1, 1, 1], &[], "-1,0,;-1,0,;-1,0,;-1,0,;-1,0,"),
        (4, 0, &[1, 1, 1, 1, 0, 2, 2, 1], &[], &[1, 1], &[], "-1,0,;-1,0,;-1,0,;-1,0,"),
        (5, 3, &[1, 0, 1, 0, 1, 0, 0, 1, 1, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 0], &[0, 1, 0, 0, 1, 0, 0, 0, 0, 1, 1, 1], &[0, 0, 1, 1], &[0, 0, 1], "0,1,2;1,1,3;-1,0,;-1,0,;-1,0,"),
        (6, 2, &[1, 3, 2, 3, 1, 1], &[0, 0], &[1], &[0, 0], "-1,0,;-1,0,;-1,0,;-1,0,;-1,0,;-1,0,"),
        (0, 1, &[], &[2, 2], &[1, 0], &[1], ""),
        (3, 0, &[0, 0, 0, 1, 1, 1, 1, 0, 0], &[], &[1, 1, 1], &[], "-1,0,;-1,0,;-1,0,"),
        (3, 6, &[1, 0, 1, 2, 0, 2, 0, 1, 1], &[2, 0, 0, 2, 2, 2, 0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0], &[1, 1, 1], &[0, 0, 0, 0, 0, 1], "-1,0,;0,2,2;3,3,"),
        (4, 0, &[1, 3, 1, 4, 3, 2, 0, 2, 1, 2, 2, 4, 0, 1, 1, 0], &[], &[1, 1, 1, 1], &[], "-1,0,;-1,0,;-1,0,;-1,0,"),
        (2, 6, &[1, 0], &[0, 1, 3, 0, 1, 1], &[1], &[0, 0, 0, 0, 0, 0], "1,1,;0,1,"),
        (6, 4, &[1, 1, 1, 1, 1, 0, 1, 1, 1, 0, 0, 0], &[0, 0, 0, 0, 0, 1, 1, 0], &[1, 1], &[0, 0, 1, 0], "3,1,1;-1,0,;0,1,0;-1,0,;1,1,0;-1,0,"),
        (5, 2, &[1, 1, 3, 2, 3, 1, 2, 2, 1, 1, 2, 2, 1, 0, 3, 1, 3, 2, 2, 3, 1, 1, 2, 0, 3], &[2, 0, 2, 0, 3, 1, 2, 0, 1, 3], &[1, 0, 1, 1, 1], &[0, 0], "1,2,2,3;-1,0,;0,3,2;-1,0,;-1,0,"),
        (3, 0, &[2, 4, 3], &[], &[1], &[], "-1,0,;-1,0,;-1,0,"),
        (5, 3, &[0, 1, 1, 0, 1, 1, 0, 0, 0, 0, 0, 1, 0, 0, 1, 0, 1, 0, 1, 1, 1, 0, 0, 0, 0], &[0, 1, 0, 1, 0, 0, 1, 1, 0, 0, 0, 1, 1, 0, 0], &[0, 0, 1, 1, 1], &[1, 0, 0], "1,2,4;2,2,2;-1,0,;-1,0,;-1,0,"),
        (3, 4, &[1, 3, 1, 1, 1, 3, 3, 3, 2, 2, 3, 2, 0, 0, 1], &[3, 0, 3, 3, 0, 1, 0, 3, 3, 3, 0, 1, 1, 0, 1, 3, 1, 1, 1, 2], &[1, 0, 1, 1, 1], &[0, 0, 1, 1], "-1,0,;0,2,3,4;-1,0,"),
        (3, 6, &[0, 1, 2, 1, 0, 1, 1, 0, 0, 1, 1, 1, 1, 2, 1], &[2, 2, 0, 0, 0, 2, 2, 0, 2, 2, 1, 2, 1, 1, 0, 2, 0, 1, 0, 0, 1, 2, 1, 1, 0, 0, 2, 1, 2, 1], &[1, 1, 1, 1, 0], &[0, 1, 1, 0, 0, 0], "-1,0,;0,2,0,1;4,2,1,3"),
        (3, 5, &[0, 2, 0], &[1, 0, 0, 1, 2], &[1], &[1, 0, 0, 0, 0], "1,1,;4,1,;2,1,"),
        (6, 6, &[0, 3, 0, 2, 1, 1, 2, 0, 0, 1, 3, 0, 2, 3, 3, 2, 1, 0, 2, 1, 1, 0, 0, 2, 3, 0, 2, 2, 2, 1], &[0, 1, 0, 2, 0, 0, 3, 0, 2, 0, 3, 1, 1, 1, 2, 0, 2, 2, 3, 0, 1, 3, 1, 2, 2, 3, 0, 0, 1, 0], &[1, 1, 1, 1, 0], &[0, 0, 0, 1, 0, 0], "1,4,;-1,0,;5,2,2,3;0,3,0;4,2,1,2;-1,0,"),
        (6, 0, &[0, 1, 1, 1, 0, 1, 1, 0, 0, 0, 0, 1, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0], &[], &[0, 1, 1, 1], &[], "-1,0,;-1,0,;-1,0,;-1,0,;-1,0,;-1,0,"),
        (6, 3, &[2, 2, 1, 2, 0, 0, 1, 0, 0, 2, 0, 0], &[2, 2, 2, 0, 2, 1], &[1, 1], &[0, 0, 0], "0,2,;-1,0,;1,1,0;-1,0,;-1,0,;-1,0,"),
        (2, 3, &[1, 2, 3, 1], &[3, 2, 3, 3, 2, 2], &[1, 0], &[0, 0, 0], "-1,0,;0,1,"),
        (1, 2, &[2, 2, 2, 1, 2], &[1, 1, 2, 1, 1, 1, 1, 0, 1, 0], &[1, 1, 1, 1, 1], &[0, 0], "-1,0,"),
        (3, 1, &[0, 3, 4], &[3], &[1], &[1], "-1,0,;-1,0,;-1,0,"),
        (4, 4, &[0, 0, 0, 1, 1, 2, 0, 2, 1, 0, 2, 1, 2, 1, 2, 1], &[0, 0, 0, 1, 0, 0, 2, 0, 2, 2, 0, 0, 2, 2, 2, 0], &[1, 1, 1, 0], &[0, 1, 0, 1], "0,3,;2,2,0;-1,0,;-1,0,"),
        (4, 2, &[3, 1, 2, 2, 3, 2, 0, 3], &[0, 2, 0, 3], &[1, 0], &[0, 1], "-1,0,;-1,0,;-1,0,;0,1,"),
        (3, 2, &[1, 0, 1, 1, 1, 1, 1, 1, 0, 1, 1, 0], &[0, 0, 1, 1, 0, 1, 1, 0], &[1, 0, 1, 0], &[0, 1], "0,1,0;-1,0,;-1,0,"),
        (6, 2, &[3, 0, 1, 3, 0, 3, 3, 1, 1, 0, 3, 0, 2, 0, 0, 0, 3, 1, 0, 3, 0, 2, 1, 1], &[2, 2, 0, 2, 0, 0, 2, 1], &[1, 1, 0, 1], &[0, 0], "-1,0,;1,2,1;-1,0,;-1,0,;-1,0,;-1,0,"),
        (0, 0, &[], &[], &[1, 0, 1, 0], &[], ""),
        (3, 1, &[2, 0, 1, 2, 1, 3, 0, 0, 0, 2, 0, 0], &[1, 2, 2, 2], &[1, 1, 1, 1], &[0], "-1,0,;-1,0,;-1,0,"),
        (1, 5, &[1, 1, 2], &[2, 2, 0, 0, 2, 0, 1, 1, 2, 1, 0, 1, 2, 2, 0], &[1, 1, 1], &[1, 0, 0, 0, 1], "2,3,"),
        (3, 6, &[0, 1, 0, 0, 1, 1, 1, 0, 1], &[0, 0, 0, 0, 0, 1, 0, 1, 0, 1, 1, 0, 1, 0, 0, 0, 1, 0], &[0, 1, 1], &[0, 0, 0, 0, 0, 0], "2,2,;1,1,1;0,1,2"),
        (6, 0, &[3, 2, 0, 1, 2, 0, 1, 3, 1, 0, 3, 1], &[], &[1, 1], &[], "-1,0,;-1,0,;-1,0,;-1,0,;-1,0,;-1,0,"),
        (5, 5, &[0, 3, 1, 4, 2, 2, 3, 0, 0, 1], &[2, 2, 0, 3, 3, 2, 1, 3, 1, 3], &[1, 1], &[0, 1, 1, 0, 0], "3,1,0;4,1,1;0,2,;-1,0,;-1,0,"),
        (5, 2, &[0, 2, 0, 1, 1, 1, 0, 0, 2, 3, 3, 1, 3, 3, 1], &[2, 2, 0, 0, 0, 1], &[1, 0, 0], &[0, 0], "1,1,;-1,0,;-1,0,;-1,0,;-1,0,"),
        (5, 2, &[1, 1, 0, 1, 1, 0, 1, 1, 0, 1, 1, 1, 0, 0, 1, 1, 1, 1, 0, 0, 1, 1, 0, 1, 1], &[1, 0, 1, 1, 1, 0, 0, 0, 0, 1], &[0, 0, 1, 1, 1], &[0, 1], "0,2,2;-1,0,;-1,0,;-1,0,;-1,0,"),
        (1, 6, &[2, 3, 0], &[3, 2, 1, 3, 0, 1, 0, 2, 3, 1, 0, 1, 0, 3, 0, 1, 2, 0], &[1, 0, 1], &[0, 1, 0, 0, 0, 0], "4,1,0"),
        (0, 2, &[], &[4, 0, 1, 4, 0, 4, 1, 0, 2, 0], &[1, 1, 1, 1, 1], &[1, 1], ""),
        (6, 0, &[0, 3, 1, 1, 2, 1], &[], &[1], &[], "-1,0,;-1,0,;-1,0,;-1,0,;-1,0,;-1,0,"),
        (2, 4, &[0, 2], &[2, 1, 2, 1], &[1], &[0, 0, 0, 0], "-1,0,;0,1,"),
        (4, 1, &[1, 1, 1, 2, 2, 0, 0, 0, 2, 1, 0, 1], &[0, 2, 2], &[1, 1, 1], &[0], "-1,0,;-1,0,;0,2,1;-1,0,"),
        (5, 0, &[0, 0, 2, 0, 2, 2, 2, 1, 0, 2, 2, 2, 2, 0, 2, 0, 1, 1, 1, 2, 1, 1, 1, 1, 1], &[], &[0, 1, 1, 1, 1], &[], "-1,0,;-1,0,;-1,0,;-1,0,;-1,0,"),
        (2, 6, &[0, 3, 2, 3], &[3, 0, 1, 3, 1, 3, 4, 1, 3, 4, 2, 2], &[1, 0], &[0, 0, 0, 0, 0, 1], "-1,0,;-1,0,"),
        (6, 6, &[4, 3, 4, 4, 1, 3, 0, 1, 4, 3, 2, 0], &[4, 0, 3, 4, 3, 4, 3, 4, 4, 3, 0, 4], &[1, 1], &[0, 1, 0, 0, 0, 0], "4,2,;0,1,1;-1,0,;5,1,1;-1,0,;-1,0,"),
        (5, 1, &[1, 4, 2, 2, 3, 4, 4, 1, 4, 0], &[0, 3], &[1, 0], &[0], "-1,0,;-1,0,;-1,0,;-1,0,;-1,0,"),
        (0, 3, &[], &[1, 0, 2, 2, 1, 0], &[1, 1], &[0, 1, 1], ""),
        (4, 1, &[1, 1, 0, 0, 0, 1, 0, 0], &[1, 1], &[1, 0], &[0], "0,1,;-1,0,;-1,0,;-1,0,"),
        (4, 6, &[3, 2, 3, 1, 0, 1, 3, 4, 4, 0, 1, 4, 4, 1, 2, 2, 3, 1, 2, 1], &[4, 3, 3, 2, 0, 2, 1, 0, 3, 0, 1, 3, 0, 1, 3, 3, 4, 2, 0, 4, 1, 3, 0, 1, 1, 0, 4, 4, 1, 1], &[1, 1, 1, 1, 1], &[0, 0, 1, 0, 0, 0], "-1,0,;-1,0,;5,3,0,4;-1,0,"),
        (4, 3, &[1, 0, 0, 0, 1, 1, 1, 0, 1, 0, 1, 0], &[0, 0, 0, 0, 0, 0, 1, 0, 1], &[0, 1, 0], &[1, 1, 0], "2,1,;-1,0,;-1,0,;-1,0,"),
        (4, 2, &[3, 2, 2, 3, 2, 3, 3, 2, 0, 0, 0, 2, 3, 0, 3, 1, 1, 0, 0, 1], &[3, 0, 2, 2, 2, 3, 0, 1, 0, 1], &[0, 0, 1, 1, 1], &[0, 0], "0,2,3;-1,0,;-1,0,;1,2,2"),
        (6, 2, &[1, 3, 0, 3, 2, 1, 0, 1, 1, 0, 3, 0, 0, 2, 3, 3, 0, 1, 0, 0, 3, 2, 1, 2, 1, 0, 2, 2, 2, 1], &[3, 1, 1, 3, 0, 1, 3, 0, 0, 2], &[1, 0, 0, 1, 1], &[0, 1], "-1,0,;-1,0,;-1,0,;0,2,3;-1,0,;-1,0,"),
        (0, 0, &[], &[], &[1, 1], &[], ""),
        (0, 0, &[], &[], &[0, 1, 1, 0], &[], ""),
        (4, 5, &[1, 2, 1, 0], &[0, 0, 2, 4, 1], &[1], &[0, 0, 0, 0, 0], "4,1,;2,1,;-1,0,;0,1,"),
        (6, 5, &[1, 0, 3, 0, 0, 2, 1, 4, 2, 4, 1, 0], &[2, 4, 3, 4, 1, 2, 4, 1, 2, 0], &[1, 1], &[0, 0, 0, 0, 1], "2,1,1;1,1,1;-1,0,;0,1,0;-1,0,;-1,0,"),
        (0, 5, &[], &[1, 2, 1, 2, 0], &[1], &[0, 1, 0, 0, 0], ""),
        (1, 6, &[1, 3, 1, 2, 0], &[4, 2, 1, 0, 2, 3, 4, 2, 1, 3, 0, 3, 1, 3, 4, 1, 0, 2, 3, 3, 3, 1, 0, 3, 1, 1, 1, 2, 4, 4], &[1, 1, 1, 1, 0], &[0, 1, 0, 1, 0, 1], "2,2,0,3"),
        (4, 3, &[0, 1, 0, 0, 1, 1, 0, 1, 0, 1, 1, 1, 1, 1, 0, 1], &[0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 1, 0], &[0, 1, 1, 0], &[0, 0, 0], "0,1,1;1,1,1;2,1,1;-1,0,"),
        (0, 3, &[], &[1, 1, 0], &[1], &[0, 0, 1], ""),
        (5, 6, &[1, 1, 2, 3, 1, 3, 1, 1, 2, 3, 3, 2, 0, 3, 1, 3, 3, 0, 0, 0, 0, 3, 1, 3, 2], &[0, 0, 2, 1, 1, 1, 2, 1, 2, 3, 3, 2, 2, 2, 1, 3, 2, 2, 0, 3, 3, 3, 3, 2, 1, 0, 3, 2, 2, 0], &[1, 1, 1, 1, 1], &[0, 0, 0, 0, 1, 0], "-1,0,;1,3,0,1;2,3,2,3;-1,0,;-1,0,"),
        (6, 0, &[3, 3, 3, 3, 3, 2, 2, 1, 4, 3, 3, 1], &[], &[1, 0], &[], "-1,0,;-1,0,;-1,0,;-1,0,;-1,0,;-1,0,"),
        (4, 6, &[1, 1, 4, 4], &[0, 4, 1, 4, 4, 4], &[1], &[0, 0, 1, 1, 1, 0], "-1,0,;-1,0,;1,1,;5,1,"),
        (1, 6, &[3, 1, 4, 1, 2], &[3, 2, 0, 4, 0, 0, 3, 1, 4, 3, 2, 2, 0, 0, 2, 4, 0, 1, 2, 1, 3, 3, 4, 3, 4, 1, 4, 3, 4, 0], &[1, 0, 1, 1, 1], &[0, 0, 1, 0, 0, 0], "4,2,3,4"),
        (5, 0, &[4, 1, 3, 4, 1, 4, 2, 3, 4, 4, 2, 1, 1, 0, 1], &[], &[1, 1, 1], &[], "-1,0,;-1,0,;-1,0,;-1,0,;-1,0,"),
        (3, 4, &[1, 2, 0, 0, 2, 2, 0, 2, 1, 1, 2, 0, 0, 2, 1], &[2, 2, 1, 1, 0, 1, 2, 1, 0, 2, 2, 0, 1, 2, 1, 0, 1, 0, 2, 1], &[0, 0, 1, 0, 1], &[0, 0, 1, 0], "1,1,2;3,1,2;-1,0,"),
        (6, 5, &[0, 1, 1, 0, 0, 1], &[1, 0, 1, 0, 0], &[1], &[0, 0, 0, 1, 1], "1,1,;0,1,;2,1,;-1,0,;-1,0,;-1,0,"),
        (4, 3, &[2, 0, 4, 4, 1, 4, 2, 4, 1, 4, 3, 3, 4, 2, 2, 3, 4, 1, 0, 4], &[2, 2, 4, 0, 0, 0, 3, 4, 1, 4, 0, 2, 1, 0, 2], &[1, 1, 0, 0, 1], &[0, 0, 0], "-1,0,;-1,0,;-1,0,;-1,0,"),
        (4, 2, &[3, 1, 3, 0, 0, 0, 0, 3, 3, 1, 2, 2, 0, 0, 1, 1], &[1, 0, 2, 3, 2, 3, 1, 2], &[0, 1, 1, 1], &[0, 0], "-1,0,;0,2,2;-1,0,;-1,0,"),
        (1, 4, &[0, 1, 3, 3], &[2, 0, 2, 1, 2, 3, 1, 4, 3, 0, 1, 3, 0, 0, 0, 1], &[1, 1, 1, 1], &[0, 0, 0, 0], "-1,0,"),
        (3, 0, &[0, 3, 3, 0, 1, 4, 2, 4, 0], &[], &[1, 1, 0], &[], "-1,0,;-1,0,;-1,0,"),
        (1, 3, &[1], &[1, 4, 2], &[1], &[1, 0, 0], "-1,0,"),
        (0, 1, &[], &[2], &[1], &[0], ""),
        (2, 5, &[1, 0], &[0, 0, 0, 0, 1], &[1], &[1, 1, 1, 0, 0], "4,1,;3,1,"),
        (0, 4, &[], &[1, 0, 1, 1], &[1], &[0, 0, 0, 0], ""),
        (2, 2, &[0, 2], &[0, 3], &[1], &[0, 0], "0,1,;-1,0,"),
        (6, 2, &[0, 1, 1, 1, 1, 1, 0, 0, 1, 0, 0, 1, 0, 1, 0, 0, 0, 0, 1, 1, 1, 1, 1, 0, 1, 0, 1, 0, 1, 0], &[0, 0, 1, 0, 1, 0, 1, 1, 0, 0], &[1, 1, 1, 1, 1], &[0, 0], "0,3,1,3;-1,0,;1,3,2,3;-1,0,;-1,0,;-1,0,"),
        (1, 6, &[0, 0, 2, 1], &[0, 1, 2, 1, 1, 0, 2, 1, 2, 1, 1, 1, 2, 2, 0, 1, 1, 1, 0, 2, 0, 0, 0, 2], &[1, 1, 1, 1], &[0, 0, 0, 1, 1, 1], "0,3,1"),
        (2, 2, &[3, 1, 2, 2], &[2, 2, 2, 3], &[1, 1], &[0, 0], "-1,0,;0,2,"),
        (2, 0, &[3, 1, 3, 0, 3, 2], &[], &[1, 1, 1], &[], "-1,0,;-1,0,"),
        (3, 0, &[0, 1, 0, 2, 1, 1], &[], &[0, 1], &[], "-1,0,;-1,0,;-1,0,"),
        (1, 2, &[1, 1, 0, 0, 1], &[0, 0, 0, 1, 0, 0, 0, 1, 1, 1], &[1, 1, 1, 1, 0], &[0, 0], "-1,0,"),
        (5, 0, &[1, 1, 1, 1, 0, 1, 0, 1, 1, 0, 0, 0, 1, 1, 0, 0, 1, 0, 0, 1], &[], &[1, 1, 0, 0], &[], "-1,0,;-1,0,;-1,0,;-1,0,;-1,0,"),
        (1, 6, &[2, 1], &[2, 1, 2, 1, 0, 1, 2, 3, 2, 2, 0, 0], &[1, 1], &[0, 0, 1, 0, 0, 0], "0,2,"),
        (1, 4, &[0, 1, 1, 0, 2], &[1, 1, 1, 1, 0, 1, 2, 1, 0, 1, 0, 0, 0, 2, 1, 2, 1, 0, 2, 1], &[0, 1, 1, 0, 1], &[0, 0, 0, 0], "0,2,4"),
        (6, 5, &[1, 1, 1, 1, 0, 2], &[1, 2, 2, 2, 0], &[1], &[0, 1, 0, 0, 0], "0,1,;-1,0,;-1,0,;-1,0,;4,1,;2,1,"),
        (3, 2, &[1, 0, 3, 3, 3, 1, 2, 0, 1, 3, 3, 1, 1, 1, 2], &[2, 2, 1, 0, 1, 3, 2, 2, 2, 1], &[0, 0, 1, 1, 1], &[1, 0], "-1,0,;-1,0,;-1,0,"),
        (0, 2, &[], &[2, 1, 0, 0, 2, 2], &[1, 1, 1], &[1, 0], ""),
        (2, 3, &[0, 1, 0, 2, 3, 4], &[0, 0, 4, 0, 2, 3, 0, 1, 1], &[1, 0, 1], &[0, 1, 0], "0,1,2;-1,0,"),
        (1, 3, &[2], &[0, 2, 1], &[1], &[0, 0, 0], "1,1,"),
        (6, 3, &[0, 0, 0, 0, 0, 1, 1, 1, 0, 1, 1, 0, 1, 0, 1, 1, 0, 0, 1, 1, 0, 1, 0, 1], &[1, 1, 0, 0, 1, 1, 1, 0, 0, 0, 1, 1], &[1, 0, 0, 1], &[0, 1, 0], "0,1,0;2,2,;-1,0,;-1,0,;-1,0,;-1,0,"),
        (5, 4, &[0, 0, 1, 1, 3, 3, 1, 0, 0, 2], &[2, 0, 0, 1, 1, 2, 3, 2], &[1, 0], &[0, 0, 1, 0], "1,1,;-1,0,;3,1,;-1,0,;-1,0,"),
        (4, 0, &[2, 0, 3, 4, 2, 1, 3, 1], &[], &[1, 1], &[], "-1,0,;-1,0,;-1,0,;-1,0,"),
        (0, 1, &[], &[1], &[1], &[0], ""),
        (0, 1, &[], &[2, 0, 0, 0], &[1, 1, 0, 1], &[1], ""),
        (5, 1, &[0, 4, 4, 4, 2, 2, 4, 1, 1, 2, 2, 1, 0, 1, 4, 2, 2, 2, 3, 3, 1, 3, 2, 3, 3], &[1, 4, 3, 1, 0], &[1, 1, 1, 1, 1], &[0], "-1,0,;-1,0,;-1,0,;-1,0,;-1,0,"),
        (2, 6, &[0, 3], &[1, 3, 3, 3, 1, 0], &[1], &[0, 0, 0, 0, 0, 0], "5,1,;1,1,"),
        (4, 5, &[2, 2, 2, 3, 1, 2, 3, 1, 2, 2, 0, 0, 2, 3, 3, 3], &[0, 3, 1, 0, 1, 1, 0, 3, 2, 3, 1, 1, 1, 0, 2, 0, 1, 3, 2, 0], &[1, 1, 1, 1], &[0, 0, 0, 0, 0], "-1,0,;-1,0,;-1,0,;2,2,2,3"),
        (0, 5, &[], &[2, 3, 3, 1, 3, 1, 0, 3, 3, 2, 2, 3, 2, 3, 2, 3, 2, 2, 1, 1], &[0, 1, 0, 1], &[0, 0, 0, 0, 0], ""),
        (1, 0, &[1, 0, 1], &[], &[1, 1, 1], &[], "-1,0,"),
        (4, 1, &[0, 0, 0, 0], &[1], &[1], &[0], "-1,0,;-1,0,;-1,0,;-1,0,"),
        (2, 6, &[4, 2], &[0, 1, 1, 3, 2, 0], &[1], &[0, 0, 0, 0, 0, 0], "-1,0,;4,1,"),
        (4, 1, &[3, 1, 2, 1, 2, 4, 2, 2, 2, 1, 4, 4, 3, 3, 1, 0], &[2, 4, 0, 2], &[1, 1, 1, 1], &[0], "-1,0,;0,3,2;-1,0,;-1,0,"),
        (1, 2, &[2, 2], &[0, 1, 1, 2], &[1, 1], &[1, 0], "1,1,0"),
        (5, 5, &[1, 1, 2, 1, 2, 1, 2, 2, 1, 2], &[2, 3, 3, 3, 0, 2, 0, 3, 3, 1], &[1, 0], &[0, 0, 0, 1, 0], "-1,0,;0,1,;-1,0,;-1,0,;-1,0,"),
        (5, 5, &[1, 0, 0, 1, 1, 1, 0, 1, 0, 1, 1, 0, 1, 0, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0, 1], &[0, 1, 1, 1, 0, 1, 1, 1, 0, 1, 1, 0, 1, 0, 0, 0, 0, 1, 1, 0, 1, 0, 0, 1, 0], &[1, 1, 1, 0, 1], &[0, 0, 0, 0, 0], "4,3,4;1,3,1;2,4,;3,3,0;-1,0,"),
        (2, 6, &[0, 0, 0, 2, 2, 1], &[0, 1, 0, 1, 1, 1, 0, 1, 1, 1, 0, 0, 0, 2, 2, 1, 1, 0], &[1, 1, 1], &[1, 1, 0, 0, 0, 0], "3,2,0;-1,0,"),
        (4, 5, &[0, 1, 3, 2, 1, 3, 1, 2], &[2, 2, 2, 3, 0, 3, 2, 3, 3, 0], &[1, 1], &[0, 0, 0, 0, 0], "2,1,1;0,1,0;1,1,0;-1,0,"),
        (2, 2, &[1, 4, 2, 4], &[1, 1, 0, 2], &[1, 1], &[0, 1], "0,1,1;-1,0,"),
        (3, 5, &[1, 4, 4, 1, 1, 4, 2, 2, 4, 1, 0, 1], &[2, 4, 4, 3, 4, 2, 2, 0, 3, 3, 0, 4, 4, 2, 4, 1, 0, 3, 3, 4], &[1, 1, 0, 1], &[0, 0, 0, 0, 1], "-1,0,;-1,0,;3,2,1"),
        (0, 1, &[], &[2, 0], &[1, 1], &[1], ""),
        (3, 0, &[4, 1, 0, 0, 3, 1], &[], &[1, 1], &[], "-1,0,;-1,0,;-1,0,"),
        (5, 6, &[0, 2, 1, 2, 1, 2, 1, 1, 2, 2, 1, 1, 0, 1, 0, 1, 2, 1, 2, 1, 2, 0, 1, 2, 0], &[1, 1, 0, 1, 2, 1, 0, 1, 1, 2, 1, 0, 2, 2, 0, 0, 1, 2, 1, 1, 2, 0, 2, 0, 1, 1, 1, 1, 1, 2], &[0, 1, 1, 1, 1], &[0, 0, 0, 1, 1, 0], "-1,0,;5,3,3;0,3,4;-1,0,;2,3,2"),
        (3, 1, &[0, 3, 2, 4, 3, 4, 0, 1, 2, 1, 2, 2], &[4, 4, 3, 4], &[1, 1, 1, 1], &[0], "-1,0,;-1,0,;-1,0,"),
        (6, 1, &[0, 1, 0, 0, 0, 2, 3, 2, 2, 1, 3, 1, 3, 0, 2, 1, 0, 0, 2, 2, 3, 2, 1, 1, 0, 1, 0, 2, 1, 3], &[3, 2, 2, 1, 1], &[0, 1, 1, 0, 1], &[0], "-1,0,;0,2,1;-1,0,;-1,0,;-1,0,;-1,0,"),
        (5, 6, &[0, 2, 1, 0, 1, 3, 3, 1, 0, 0, 2, 1, 1, 2, 1, 2, 1, 1, 3, 2], &[0, 0, 3, 3, 1, 2, 1, 1, 0, 0, 0, 2, 3, 2, 0, 0, 3, 3, 3, 0, 1, 2, 0, 0], &[1, 1, 1, 1], &[1, 0, 0, 0, 0, 0], "1,2,0,3;4,2,0,3;2,2,2,3;5,2,2,3;-1,0,"),
        (1, 2, &[1, 0, 0], &[0, 2, 1, 0, 1, 2], &[1, 1, 1], &[0, 0], "-1,0,"),
        (6, 3, &[1, 1, 0, 1, 0, 0, 0, 0, 0, 2, 0, 2, 1, 2, 0, 2, 0, 1], &[0, 2, 2, 1, 0, 2, 2, 2, 0], &[1, 0, 1], &[0, 1, 1], "-1,0,;-1,0,;0,1,2;-1,0,;-1,0,;-1,0,"),
        (4, 4, &[1, 1, 1, 1, 1, 0, 1, 1, 0, 1, 1, 1, 0, 0, 1, 0, 0, 0, 0, 1], &[1, 0, 0, 1, 0, 0, 0, 1, 1, 0, 0, 1, 1, 1, 0, 1, 1, 1, 1, 0], &[1, 1, 1, 1, 1], &[0, 0, 1, 1], "-1,0,;-1,0,;-1,0,;-1,0,"),
        (1, 2, &[2, 3, 1, 0], &[2, 0, 0, 1, 1, 1, 3, 0], &[1, 1, 1, 1], &[0, 0], "-1,0,"),
        (4, 2, &[0, 0, 2, 0], &[2, 3], &[1], &[0, 1], "-1,0,;-1,0,;0,1,;-1,0,"),
        (4, 0, &[2, 2, 1, 1, 1, 1, 1, 1, 0, 2, 2, 2], &[], &[1, 0, 1], &[], "-1,0,;-1,0,;-1,0,;-1,0,"),
        (3, 2, &[1, 0, 2], &[1, 0], &[1], &[0, 0], "0,1,;1,1,;-1,0,"),
        (5, 6, &[1, 0, 2, 1, 0, 1, 1, 1, 1, 0, 1, 1, 1, 1, 0], &[2, 2, 0, 1, 1, 2, 2, 1, 0, 1, 0, 0, 0, 2, 1, 2, 1, 2], &[1, 1, 0], &[0, 0, 0, 0, 0, 0], "3,2,;1,1,1;2,1,0;4,1,1;5,1,0"),
        (3, 6, &[0, 1, 1, 1, 0, 1, 1, 0, 1, 1, 0, 1, 1, 1, 1], &[0, 0, 0, 0, 1, 1, 0, 0, 1, 1, 0, 0, 0, 1, 1, 0, 1, 0, 0, 1, 1, 0, 1, 1, 1, 0, 1, 1, 0, 0], &[1, 0, 1, 1, 1], &[0, 1, 1, 0, 1, 0], "5,3,3;0,2,0,3;3,2,2,3"),
        (3, 3, &[2, 2, 2, 1, 3, 2, 4, 4, 3], &[0, 3, 4, 2, 2, 0, 0, 0, 4], &[1, 1, 1], &[0, 0, 0], "1,2,2;-1,0,;-1,0,"),
        (6, 5, &[1, 1, 1, 1, 1, 1], &[2, 1, 2, 1, 1], &[1], &[0, 0, 0, 0, 0], "1,1,;3,1,;4,1,;-1,0,;-1,0,;-1,0,"),
        (0, 5, &[], &[1, 1, 2, 1, 2, 0, 2, 0, 2, 1, 2, 0, 0, 0, 2, 2, 1, 1, 1, 2, 1, 1, 0, 1, 0], &[0, 1, 1, 1, 1], &[0, 0, 0, 0, 0], ""),
        (2, 6, &[1, 0, 1, 0], &[0, 1, 1, 0, 1, 1, 1, 0, 0, 1, 1, 0], &[1, 1], &[0, 0, 0, 1, 0, 0], "1,2,;5,2,"),
        ];
        for (nl, nr, left, right, mask, init, exp) in V {
            let cols = mask.len();
            assert_eq!(left.len(), nl * cols);
            assert_eq!(right.len(), nr * cols);
            assert_eq!(init.len(), *nr);
            let mut matched = init.to_vec();
            let got = run_kernel(*nl, *nr, cols, left, right, mask, &mut matched);
            let got_s: Vec<String> = got
                .iter()
                .map(|(bj, same, ch)| {
                    format!(
                        "{},{},{}",
                        bj,
                        same,
                        ch.iter().map(|c| c.to_string()).collect::<Vec<_>>().join(",")
                    )
                })
                .collect();
            let got_s = got_s.join(";");
            assert_eq!(got_s, *exp, "nl={nl} nr={nr} cols={cols}");
        }
    }
}
