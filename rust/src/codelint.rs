//! v1.69.204：`pp_code_scan` —— Dart `lib/utils/code_lint.dart::_scanAndCheck`
//! 前半段（注释/字符串词法扫描 + 注释掩码 + 括号配对 + 标识符收集 + 行首深度表）
//! 的逐位等价实现。
//!
//! 为什么值得下沉：编辑器每 650ms（一次编辑）就对整篇文本跑一次 `CodeLint.check`，
//! 2 MB 以内是**同步**跑在 UI 线程上的。原来 Dart 侧那段 `while (i < n)` 里
//! 每步都要 `codeUnitAt(i)`（带边界检查）+ `startsWith` + `units[i] = 32`，
//! 还要先 `src.codeUnits.toList()`（几十万次装箱/拆箱），最后再
//! `String.fromCharCodes(units)` 重建整份掩码文本。
//!
//! 内核做的事：一次把「掩码后的 code unit 流 + 诊断事件 + 标识符区间 + 行表 +
//! 未闭合括号栈」全算出来，Dart 侧只做「事件 → 本地化消息」的映射。
//!
//! 语义逐条对齐 Dart（**不要**"优化"下面任何一处判断顺序）：
//! 1. 换行先记账（`lineTops/lineDeltas` 用的是**这一行开始前**的栈深度），
//!    再进掩码分支；
//! 2. 行注释：`\n` 本身不掩码（保留换行，后面的检查按行切分才能对上）；
//! 3. 块注释结束串按 `startsWith` 匹配，匹配成功时**结束串自身**也被掩码成空格
//!    （Dart 的 `for (k < blockEnd.length)`），所以 `/* a */` 七个字符全变空格；
//! 4. `/` 的三条分支顺序：`//` 行注释 → `/*` 块注释（且 profile 必须有 blockComment）
//!    → JS 正则字面量（`_looksLikeRegexStart` 只有前一个非空白字符属于
//!    `(,=:[!&|?{};+-*%~^<>` 时才算正则，否则是除号）；
//!    **注意**：正则分支命中后只跳过、不掩码（Dart 原样保留）；
//! 5. `--` 行注释（sql 族）、`#` 行注释（hash 族）、`<!-- -->`（xml 族）各自紧跟其后；
//! 6. 字符串分支：Rust 生命周期 `'a` 不算字符串（下一个字符是标识符起始且再下一个
//!    不是 `'`）；三引号必须先判（`i + 2 < n`）；普通字符串遇到 `\n` 直接 break
//!    （= 未闭合），`\'` 两个字符一起跳；sql 族的 `''` 是转义；
//!    **字符串内容不掩码**（Dart 也没掩码，只做「有没有闭合」的判断）；
//! 7. 全角标点检查 + 标识符收集 + 数字吞噬（只吃 ASCII 字母数字和 `.`）依次进行，
//!    全角字符同时满足「是标识符起始」——两条都会发生，别提前 continue；
//! 8. 括号栈：开括号入栈；闭括号栈空 → `extra-bracket`；不匹配 → `bracket-mismatch`
//!    但**照样出栈**（Dart 先 `removeLast()` 再判断）。
//!
//! 返回约定（与 `extras.rs` / `textkit.rs` / `textstats.rs` 一致）：
//! - 成功：`0`，`out_counts[0..4]` 写回 4 张表各需要多少个 `i32`；
//! - `-1`：入参非法（空指针、未知标志位、块注释串非法、长度超 `i32`）；
//! - `-2`：输出缓冲区不足，`out_counts` 已写好「需要多少」，调用方扩容后重试。

const LF: u16 = 10;
const QUOTE: u16 = 0x22;
const APOS: u16 = 0x27;
const BACKSLASH: u16 = 0x5c;
const SPACE: u16 = 32;

pub const F_SLASH_COMMENT: i32 = 1;
pub const F_JS_REGEX: i32 = 2;
pub const F_SQL_COMMENT: i32 = 4;
pub const F_HASH_COMMENT: i32 = 8;
pub const F_BLOCK_COMMENT: i32 = 16;
pub const F_AT_VERBATIM: i32 = 32;
pub const F_RUST_APOSTROPHE: i32 = 64;
pub const F_TRIPLE_QUOTE: i32 = 128;
const F_ALL: i32 = 255;

/// 事件码（Dart 侧 `switch` 成对应的 `LintDiagnostic`）。
pub const EV_STR_VERBATIM: i32 = 0;
pub const EV_STR_TRIPLE: i32 = 1;
pub const EV_STR_PLAIN: i32 = 2;
pub const EV_FULL_WIDTH: i32 = 3;
pub const EV_EXTRA_BRACKET: i32 = 4;
pub const EV_MISMATCH: i32 = 5;

/// 事件记录的宽度：`[start, len, code, p1, p2, p3]`。
pub const EVENT_STRIDE: usize = 6;

#[inline]
pub(crate) fn is_id_start(c: u16) -> bool {
    c == 0x24 || c == 0x5f || (0x41..=0x5a).contains(&c) || (0x61..=0x7a).contains(&c) || c > 0x7f
}

#[inline]
pub(crate) fn is_id_part(c: u16) -> bool {
    is_id_start(c) || (0x30..=0x39).contains(&c)
}

#[inline]
fn is_digit(c: u16) -> bool {
    (0x30..=0x39).contains(&c)
}

/// Dart `_fullWidthOf(c) != null`（返回的那个字符就是 `c` 自身）。
#[inline]
pub(crate) fn is_full_width(c: u16) -> bool {
    matches!(
        c,
        0xFF1B | 0xFF0C | 0xFF08 | 0xFF09 | 0xFF1D | 0x201C | 0x201D | 0x2018 | 0x2019 | 0xFF5B
            | 0xFF5D | 0xFF05 | 0xFF1A | 0x3002 | 0xFF01
    )
}

/// Dart `_looksLikeRegexStart`：`/` 前面（跳过空白）是「值结束」的字符 → 除号。
pub(crate) fn looks_like_regex_start(src: &[u16], slash_index: usize) -> bool {
    let mut k = slash_index as isize - 1;
    while k >= 0 {
        let c = src[k as usize];
        if c == 0x20 || c == 0x09 || c == LF || c == 0x0d {
            k -= 1;
            continue;
        }
        return matches!(
            c,
            0x28 | 0x2c | 0x3d | 0x3a | 0x5b | 0x21 | 0x26 | 0x7c | 0x3f | 0x7b | 0x7d | 0x3b
                | 0x2b | 0x2d | 0x2a | 0x25 | 0x7e | 0x5e | 0x3c | 0x3e
        );
    }
    true
}

/// Dart `_skipRegexLiteral`：返回结束位置（含标志位），失败 `-1`。
pub(crate) fn skip_regex_literal(src: &[u16], start: usize) -> isize {
    let n = src.len();
    let mut i = start + 1;
    let mut in_class = false;
    while i < n {
        let c = src[i];
        if c == 0x5c {
            i += 2;
            continue;
        }
        if c == LF {
            return -1;
        }
        if c == 0x5b {
            in_class = true;
        }
        if c == 0x5d {
            in_class = false;
        }
        if c == 0x2f && !in_class {
            i += 1;
            while i < n && (0x61..=0x7a).contains(&src[i]) {
                i += 1;
            }
            return i as isize;
        }
        i += 1;
    }
    -1
}

/// Dart `_lineOfOffset`（1 基行号）= 1 + `src[0..min(offset, n))` 里 `\n` 的个数。
///
/// Dart 那份是**每次诊断都从头数一遍**（O(offset)），这里用一次性的换行位置表
/// + 二分，结果完全相同但不会出现「诊断多 → 二次方」的退化。
fn line_of_offset(src: &[u16], table: &mut Option<Vec<u32>>, offset: usize) -> i32 {
    let n = src.len();
    let limit = if offset < n { offset } else { n };
    let tbl = table.get_or_insert_with(|| {
        let mut v: Vec<u32> = Vec::new();
        for (idx, &c) in src.iter().enumerate() {
            if c == LF {
                v.push(idx as u32);
            }
        }
        v
    });
    1 + tbl.partition_point(|&p| (p as usize) < limit) as i32
}

/// 扫描结果。`idents/lines/stack/events` 都是扁平 `i32` 表：
/// - `idents`：`[start, end]` 一对；
/// - `lines`：`[lineTop, lineDelta]` 一对；
/// - `stack`：`[ch, at]` 一对（**栈底在前**）；
/// - `events`：`EVENT_STRIDE` 个一组 `[start, len, code, p1, p2, p3]`，按发生顺序。
pub struct ScanOut {
    pub masked: Vec<u16>,
    pub idents: Vec<i32>,
    pub lines: Vec<i32>,
    pub stack: Vec<i32>,
    pub events: Vec<i32>,
}

#[inline]
fn push_event(events: &mut Vec<i32>, start: usize, len: i32, code: i32, p1: i32, p2: i32, p3: i32) {
    events.push(start as i32);
    events.push(len);
    events.push(code);
    events.push(p1);
    events.push(p2);
    events.push(p3);
}

/// 内核。返回 `Err(())` 只在入参非法时（标志位不认识 / 块注释串超长）。
pub fn code_scan_core(
    src: &[u16],
    flags: i32,
    block_open: &[u16],
    block_close: &[u16],
) -> Result<ScanOut, ()> {
    if flags & !F_ALL != 0 {
        return Err(());
    }
    let n = src.len();
    if n > i32::MAX as usize {
        return Err(());
    }
    let p_slash = flags & F_SLASH_COMMENT != 0;
    let p_js_regex = flags & F_JS_REGEX != 0;
    let p_sql = flags & F_SQL_COMMENT != 0;
    let p_hash = flags & F_HASH_COMMENT != 0;
    let p_block = flags & F_BLOCK_COMMENT != 0;
    let p_verbatim = flags & F_AT_VERBATIM != 0;
    let p_rust_apos = flags & F_RUST_APOSTROPHE != 0;
    let p_triple = flags & F_TRIPLE_QUOTE != 0;
    if p_block && (block_open.is_empty() || block_close.is_empty()) {
        return Err(());
    }

    let mut units: Vec<u16> = src.to_vec();
    let mut idents: Vec<i32> = Vec::new();
    let mut stack: Vec<(u16, usize)> = Vec::new();
    let mut lines: Vec<i32> = Vec::new();
    let mut events: Vec<i32> = Vec::new();
    let mut newlines: Option<Vec<u32>> = None;

    let mut line_start_depth: usize = 0;
    let mut line_top: i32 = 0;
    let mut i: usize = 0;
    let mut in_line_comment = false;
    let mut block_end: Option<&[u16]> = None;

    while i < n {
        let c = src[i];

        if c == LF {
            lines.push(line_top);
            // Dart 的 `stack.length - lineStartDepth` **可以是负数**（栈被弹空后
            // 深度小于本行起始深度），必须是 i32 相减而不是 usize 相减。
            lines.push(stack.len() as i32 - line_start_depth as i32);
            line_start_depth = stack.len();
            line_top = match stack.last() {
                Some(&(ch, _)) => ch as i32,
                None => 0,
            };
        }

        if in_line_comment {
            if c != LF {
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
            if c != LF {
                units[i] = SPACE;
            }
            i += 1;
            continue;
        }

        // 注释起始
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
                block_end = Some(block_close);
                units[i] = SPACE;
                units[i + 1] = SPACE;
                i += 2;
                continue;
            }
            if p_js_regex && looks_like_regex_start(src, i) {
                let end = skip_regex_literal(src, i);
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
        if p_block && i + block_open.len() <= n && &src[i..i + block_open.len()] == block_open {
            block_end = Some(block_close);
            for k in 0..block_open.len() {
                units[i + k] = SPACE;
            }
            i += block_open.len();
            continue;
        }

        // C# 逐字字符串 @"..."：内部只有 "" 表示一个引号，反斜杠不转义。
        if p_verbatim && c == 0x40 && i + 1 < n && src[i + 1] == QUOTE {
            let start = i;
            i += 2;
            let mut closed = false;
            while i < n {
                if src[i] == QUOTE {
                    if i + 1 < n && src[i + 1] == QUOTE {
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
                push_event(&mut events, start, 2, EV_STR_VERBATIM, 0, 0, 0);
            }
            continue;
        }

        // 字符串
        if c == QUOTE || c == APOS {
            // Rust 生命周期：'a、'static —— 不是字符串。
            if p_rust_apos && c == APOS && i + 1 < n && is_id_start(src[i + 1]) {
                let next = if i + 2 < n { src[i + 2] } else { SPACE };
                if next != APOS {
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
                    if ch == BACKSLASH {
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
                    push_event(&mut events, start, 3, EV_STR_TRIPLE, 0, 0, 0);
                }
                continue;
            }

            let start = i;
            i += 1;
            let mut closed = false;
            while i < n {
                let ch = src[i];
                if ch == BACKSLASH {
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
                if ch == LF {
                    break;
                }
                i += 1;
            }
            if !closed {
                push_event(&mut events, start, 1, EV_STR_PLAIN, 0, 0, 0);
            }
            continue;
        }

        // 全角标点混进代码
        if is_full_width(c) {
            push_event(&mut events, i, 1, EV_FULL_WIDTH, c as i32, 0, 0);
        }

        // 标识符
        if is_id_start(c) {
            let start = i;
            i += 1;
            while i < n && is_id_part(src[i]) {
                i += 1;
            }
            idents.push(start as i32);
            idents.push(i as i32);
            continue;
        }

        if is_digit(c) {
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

        // 括号
        if c == 0x7b || c == 0x28 || c == 0x5b {
            stack.push((c, i));
            i += 1;
            continue;
        }
        if c == 0x7d || c == 0x29 || c == 0x5d {
            if stack.is_empty() {
                push_event(&mut events, i, 1, EV_EXTRA_BRACKET, c as i32, 0, 0);
            } else {
                let (open_ch, open_at) = stack.pop().unwrap();
                let want = if open_ch == 0x7b {
                    0x7d
                } else if open_ch == 0x28 {
                    0x29
                } else {
                    0x5d
                };
                if c != want {
                    let ln = line_of_offset(src, &mut newlines, open_at);
                    push_event(&mut events, i, 1, EV_MISMATCH, want as i32, open_ch as i32, ln);
                }
            }
            i += 1;
            continue;
        }

        i += 1;
    }

    let mut stack_out: Vec<i32> = Vec::with_capacity(stack.len() * 2);
    for &(ch, at) in &stack {
        stack_out.push(ch as i32);
        stack_out.push(at as i32);
    }

    Ok(ScanOut {
        masked: units,
        idents,
        lines,
        stack: stack_out,
        events,
    })
}

/// 词法/掩码扫描（Dart `code_lint.dart::_scanAndCheck` 的前半段）。
///
/// `units_ptr` 是**入参兼出参**：进来的原始 code unit 流，出去时已被原地掩码
/// （注释内容换成空格），Dart 侧直接读它建掩码文本，省掉一次 `fromCharCodes`
/// 之后再做 `codeUnits` 的往返。
///
/// `out_counts` 固定 4 个槽：`[events, idents, lines, stack]` 各自需要多少个 `i32`。
///
/// 返回：`0` 成功；`-2` 缓冲区不够（`out_counts` 已写好需求，重填 `units` 后重试）；
/// `-1` 入参非法。
///
/// # Safety
/// `units_ptr` 指向 `len` 个可写 u16；四个 out 指针各指向对应 cap 个可写 i32
/// （cap 为 0 时允许为 null）；`out_counts` 指向 4 个可写 i32。
#[no_mangle]
#[allow(clippy::too_many_arguments)]
pub extern "C" fn pp_code_scan(
    units_ptr: *mut u16,
    len: usize,
    flags: i32,
    block_open: u32,
    block_open_len: i32,
    block_close: u32,
    block_close_len: i32,
    out_events: *mut i32,
    events_cap: usize,
    out_idents: *mut i32,
    idents_cap: usize,
    out_lines: *mut i32,
    lines_cap: usize,
    out_stack: *mut i32,
    stack_cap: usize,
    out_counts: *mut i32,
) -> i32 {
    if out_counts.is_null() {
        return -1;
    }
    if len > 0 && units_ptr.is_null() {
        return -1;
    }
    if block_open_len < 0 || block_open_len > 4 || block_close_len < 0 || block_close_len > 4 {
        return -1;
    }

    let mut open_buf: Vec<u16> = Vec::new();
    let mut close_buf: Vec<u16> = Vec::new();
    for k in 0..block_open_len as usize {
        open_buf.push(((block_open >> (8 * k)) & 0xff) as u16);
    }
    for k in 0..block_close_len as usize {
        close_buf.push(((block_close >> (8 * k)) & 0xff) as u16);
    }

    let src: &[u16] = if len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(units_ptr as *const u16, len) }
    };
    let out = match code_scan_core(src, flags, &open_buf, &close_buf) {
        Ok(v) => v,
        Err(_) => return -1,
    };

    let need = [
        out.events.len(),
        out.idents.len(),
        out.lines.len(),
        out.stack.len(),
    ];
    let counts = unsafe { std::slice::from_raw_parts_mut(out_counts, 4) };
    for k in 0..4 {
        counts[k] = need[k] as i32;
    }

    if need[0] > events_cap || need[1] > idents_cap || need[2] > lines_cap || need[3] > stack_cap {
        return -2;
    }

    unsafe {
        if need[0] > 0 {
            std::slice::from_raw_parts_mut(out_events, need[0]).copy_from_slice(&out.events);
        }
        if need[1] > 0 {
            std::slice::from_raw_parts_mut(out_idents, need[1]).copy_from_slice(&out.idents);
        }
        if need[2] > 0 {
            std::slice::from_raw_parts_mut(out_lines, need[2]).copy_from_slice(&out.lines);
        }
        if need[3] > 0 {
            std::slice::from_raw_parts_mut(out_stack, need[3]).copy_from_slice(&out.stack);
        }
        if len > 0 {
            std::slice::from_raw_parts_mut(units_ptr, len).copy_from_slice(&out.masked);
        }
    }
    0
}

// ---------------------------------------------------------------------------
// 单测：向量由独立的 Python 模型（逐行复刻 code_lint.dart::_scanAndCheck）生成
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    fn hex_u16(s: &str) -> Vec<u16> {
        let b = s.as_bytes();
        let mut out = Vec::with_capacity(b.len() / 4);
        let mut i = 0;
        while i + 4 <= b.len() {
            let hi = (b[i] as char).to_digit(16).unwrap() as u16;
            let lo = (b[i + 1] as char).to_digit(16).unwrap() as u16;
            let hi2 = (b[i + 2] as char).to_digit(16).unwrap() as u16;
            let lo2 = (b[i + 3] as char).to_digit(16).unwrap() as u16;
            out.push((hi << 12) | (lo << 8) | (hi2 << 4) | lo2);
            i += 4;
        }
        out
    }

    fn pack(bytes: &str) -> u32 {
        let mut v = 0u32;
        for (k, b) in bytes.bytes().enumerate() {
            v |= (b as u32) << (8 * k);
        }
        v
    }

    #[test]
    fn code_scan_matches_python_vectors() {
        const RAW: &str = include_str!("codelint_vectors.txt");
        let mut checked = 0usize;
        let mut total_events = 0usize;
        for (ln, line) in RAW.lines().enumerate() {
            if line.trim().is_empty() {
                continue;
            }
            let f: Vec<&str> = line.split('|').collect();
            assert_eq!(f.len(), 9, "第 {} 行字段数不对: {}", ln + 1, line);
            let flags = i32::from_str_radix(f[0], 16).unwrap();
            let open_str = f[1];
            let close_str = f[2];
            let src = hex_u16(f[3]);
            let want_masked = hex_u16(f[4]);
            let want_idents: Vec<i32> = if f[5] == "-" {
                Vec::new()
            } else {
                f[5]
                    .split(';')
                    .flat_map(|p| p.split(':').map(|x| x.parse::<i32>().unwrap()))
                    .collect()
            };
            let want_lines: Vec<i32> = if f[6] == "-" {
                Vec::new()
            } else {
                f[6]
                    .split(';')
                    .flat_map(|p| p.split(':').map(|x| x.parse::<i32>().unwrap()))
                    .collect()
            };
            let want_stack: Vec<i32> = if f[7] == "-" {
                Vec::new()
            } else {
                f[7]
                    .split(';')
                    .flat_map(|p| p.split(':').map(|x| x.parse::<i32>().unwrap()))
                    .collect()
            };
            let want_events: Vec<i32> = if f[8] == "-" {
                Vec::new()
            } else {
                f[8]
                    .split(';')
                    .flat_map(|p| p.split(':').map(|x| x.parse::<i32>().unwrap()))
                    .collect()
            };

            // 向量里的 open/close 是 ASCII 十六进制字节串
            let ob: Vec<u16> = (0..open_str.len() / 2)
                .map(|k| u16::from_str_radix(&open_str[k * 2..k * 2 + 2], 16).unwrap())
                .collect();
            let cb: Vec<u16> = (0..close_str.len() / 2)
                .map(|k| u16::from_str_radix(&close_str[k * 2..k * 2 + 2], 16).unwrap())
                .collect();

            let r = code_scan_core(&src, flags, &ob, &cb).expect("core 应成功");
            assert_eq!(r.masked, want_masked, "第 {} 行 masked{}, src={:?}", ln + 1, flags, src);
            assert_eq!(r.idents, want_idents, "第 {} 行 idents", ln + 1);
            assert_eq!(r.lines, want_lines, "第 {} 行 lines", ln + 1);
            assert_eq!(r.stack, want_stack, "第 {} 行 stack", ln + 1);
            assert_eq!(r.events, want_events, "第 {} 行 events", ln + 1);
            checked += 1;
            total_events += want_events.len() / EVENT_STRIDE;
        }
        assert!(checked >= 500, "向量数 {} 少于 500", checked);
        assert!(total_events > 0, "向量里应该覆盖到诊断事件");
        eprintln!("code_scan 向量：{} 条（含 {} 条诊断事件）全部一致", checked, total_events);
    }

    /// FFI 协议：`-1` 入参非法、`-2` 缓冲区不足（且写好需求）、`0` 成功且原地掩码。
    #[test]
    fn code_scan_ffi_protocol() {
        let text: Vec<u16> = "int a = 1; // 注释\n/* b */ (x".encode_utf16().collect();
        let mut buf = text.clone();
        let mut counts = [0i32; 4];
        let mut events = vec![0i32; 64];
        let mut idents = vec![0i32; 64];
        let mut lines = vec![0i32; 64];
        let mut stack = vec![0i32; 64];
        let r = pp_code_scan(
            buf.as_mut_ptr(),
            buf.len(),
            F_SLASH_COMMENT | F_BLOCK_COMMENT,
            pack("/*"),
            2,
            pack("*/"),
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
        );
        assert_eq!(r, 0);
        assert_eq!(counts[0], 0, "这段文本没有诊断事件");
        assert!(counts[1] >= 4, "ident 数");
        assert_eq!(counts[2], 2, "两行 → 2 条 lineTop/delta");
        assert_eq!(counts[3], 2, "栈里剩一个 '('");
        let masked: String = String::from_utf16(&buf).unwrap();
        assert_eq!(masked, "int a = 1;      \n        (x");

        // 缓冲区不够 → -2，并且需求写在 counts 里，输入不被污染
        let mut small_events: Vec<i32> = Vec::new();
        let mut small_idents: Vec<i32> = Vec::new();
        let mut small_lines: Vec<i32> = Vec::new();
        let mut small_stack: Vec<i32> = Vec::new();
        let mut buf2 = text.clone();
        let mut counts2 = [0i32; 4];
        let r2 = pp_code_scan(
            buf2.as_mut_ptr(),
            buf2.len(),
            F_SLASH_COMMENT | F_BLOCK_COMMENT,
            pack("/*"),
            2,
            pack("*/"),
            2,
            small_events.as_mut_ptr(),
            0,
            small_idents.as_mut_ptr(),
            0,
            small_lines.as_mut_ptr(),
            0,
            small_stack.as_mut_ptr(),
            0,
            counts2.as_mut_ptr(),
        );
        assert_eq!(r2, -2);
        assert_eq!(&counts2[..4], &counts[..4]);
        assert_eq!(buf2, text, "-2 时不要动输入缓冲区");

        // 入参校验
        let mut c = [0i32; 4];
        assert_eq!(
            pp_code_scan(
                std::ptr::null_mut(),
                0,
                0,
                0,
                0,
                0,
                0,
                std::ptr::null_mut(),
                0,
                std::ptr::null_mut(),
                0,
                std::ptr::null_mut(),
                0,
                std::ptr::null_mut(),
                0,
                c.as_mut_ptr()
            ),
            0,
            "空输入是合法的（0 长度）"
        );
        assert_eq!(
            pp_code_scan(
                buf.as_mut_ptr(),
                1,
                0x4000,
                0,
                0,
                0,
                0,
                std::ptr::null_mut(),
                0,
                std::ptr::null_mut(),
                0,
                std::ptr::null_mut(),
                0,
                std::ptr::null_mut(),
                0,
                c.as_mut_ptr()
            ),
            -1,
            "未知标志位"
        );
        assert_eq!(
            pp_code_scan(
                buf.as_mut_ptr(),
                1,
                F_BLOCK_COMMENT,
                0,
                0,
                0,
                0,
                std::ptr::null_mut(),
                0,
                std::ptr::null_mut(),
                0,
                std::ptr::null_mut(),
                0,
                std::ptr::null_mut(),
                0,
                c.as_mut_ptr()
            ),
            -1,
            "有块注释标志却没有块注释串"
        );
        assert_eq!(
            pp_code_scan(
                buf.as_mut_ptr(),
                1,
                0,
                0,
                5,
                0,
                0,
                std::ptr::null_mut(),
                0,
                std::ptr::null_mut(),
                0,
                std::ptr::null_mut(),
                0,
                std::ptr::null_mut(),
                0,
                c.as_mut_ptr()
            ),
            -1,
            "块注释串超过 4 个字节"
        );
    }

    /// 括号不匹配的行号用的是「开括号所在行」，且多条不匹配不会越界。
    #[test]
    fn code_scan_mismatch_line_numbers() {
        let src: Vec<u16> = "{\n\n)\n".encode_utf16().collect();
        let r = code_scan_core(&src, 0, &[], &[]).unwrap();
        // 第 1 行的 `{` 在第 3 行遇到 `)`
        assert_eq!(r.events, vec![3, 1, EV_MISMATCH, 0x7d, 0x7b, 1]);
        assert!(r.stack.is_empty());
    }
}
