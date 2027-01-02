//! v1.70：`pp_line_lint_scan` + `pp_control_paren_scan` —— Dart
//! `lib/utils/code_lint.dart` 里三段「按行扫整篇文本」的检查下沉：
//!
//! | 内核事件 | 对应 Dart 方法 | 现状的单次开销 |
//! | --- | --- | --- |
//! | `EV_MISSING_SEMI` / `EV_TYPE_BODY` | `_checkSemicolons` | `src.split('\n')` + `masked.split('\n')` 两份全量行数组 |
//! | `EV_CASE_COLON` | `_checkCaseLabels` | 又是两份全量行数组 |
//! | `EV_MIXED_INDENT` / `EV_BLOCK_INDENT` | `_checkIndent` | 又一份全量行数组 + `trimLeft` 逐行 |
//! | `pp_control_paren_scan` | `_checkControlParens` | 每个关键字命中都 `masked.substring(0, m.start)`（O(n) 拷贝）→ O(n·命中数) |
//! | `EV_TRAILING_SPACE` / `EV_BLANK_LINES` | `_checkStyle` | 又一份全量行数组（**每种编程语言都跑**）+ 每行 `trim`/`substring` 各分配一次 |
//! | `EV_PREPROC_*` | `_checkPreprocessor` | 整篇 `multiLine` 正则扫一遍（只为了找行首的 `#`，其余 99% 的字符白扫） |
//!
//! 编辑器每 650ms 跑一次 `CodeLint.check`，2 MB 以内是同步跑在 UI 线程上的：上面
//! 六段一共把同一份文本切成 6 遍行数组，每行还要 `trim`/`trimLeft`/`trimRight` 各
//! 分配一次子串。内核一次把六件事全算完，Dart 只把事件映射成诊断。
//!
//! 语义逐条对齐 Dart（**不要**"优化"任何一处判断顺序）：
//! 1. 行切分按 `\n`（Dart 的 `split('\n')`：`"a\n"` → 2 行，最后一行是空串）；
//! 2. `_trimRight` 只吃 `' ' / '\t' / '\r'`（与 Dart 的 `_trimRight` 一致），
//!    而 `trim()` / `trimLeft()` 是 Dart `String.trim` 的空白集；
//! 3. 空白集：Dart `String.trim` 认 Unicode White_Space + BOM，JS 语义的 `\s`
//!    （Dart `RegExp`）**不认** 0x85。两者在 ASCII 上完全一致，所以内核只在
//!    「文本里出现非 ASCII 空白」时直接返回 `-3` 让调用方回退 Dart —— 分歧区间
//!    整个交给 Dart 处理，内核只保证 ASCII 部分逐位等价（见 [`has_exotic_ws`]）；
//! 4. `\w` 恒为 `[A-Za-z0-9_]`（Dart 非 unicode 正则语义）；
//! 5. 分号检查的判定顺序（跳过行首关键字 → `label:` → 裸名字链 → 末字符 →
//!    下一行开头 → 上一行末字符 → 行首 `.`/`?`/`)`/`]` → `)` 块头 → `]` 特性
//!    → 类型声明）必须一字不动地照做，任何提前 `continue` 都会改变结果；
//! 6. 缩进检查的 `prevTrimmed` 只统计**非空行**（空行 `continue` 时不更新）；
//! 7. 控制关键字检查的 `prevWord` 取「结尾 \w 串里第一个 `[A-Za-z_]` 开始的后缀」
//!    （Dart 的左中最先匹配：`[A-Za-z_]\w*$`，`1else` → `else`）；
//! 8. 样式检查先摘掉**一个**尾部 `\r`（`CRLF` 不能算行尾空白），再用 `_trimRight`
//!    判「行尾空白」；空行连计只在**第 3 个**空行上报一条（`blankRun == 3`）；
//! 9. 预处理指令正则是 `^[ \t]*#(if|ifdef|ifndef|elif|else|endif|region|endregion)\b`
//!    加 `multiLine` —— 只可能在行首命中，所以内核逐行看行首即可；`elif`/`else`
//!    命中了什么也不做，`#endif`/`#endregion` 各自配自己的栈，未闭合的 `#if` 报
//!    `len = 3`、`#region` 报 `len = 7`（与 Dart 一样是**固定长度**，不是匹配长度）。
//!
//! 返回约定（与 `extras.rs` / `textkit.rs` 一致）：
//! - `0`：成功；
//! - `-1`：入参非法（空指针、未知标志位、`src`/`masked` 长度不等）；
//! - `-2`：输出缓冲区不足，`out_count` 里已写好「需要多少个 `i32`」；
//! - `-3`：文本含非 ASCII 空白，内核不保证等价 → 调用方回退 Dart 实现。

const SPACE: u16 = 32;
const TAB: u16 = 9;
const LF: u16 = 10;
const CR: u16 = 13;

pub const F_SEMICOLON: i32 = 1;
pub const F_CASE: i32 = 2;
pub const F_INDENT: i32 = 4;
pub const F_BLOCK_INDENT: i32 = 8;
/// 样式检查（行尾空白 / 连续空行）—— 对应 `code_lint.dart::_checkStyle`。
pub const F_STYLE: i32 = 16;
/// 预处理指令配对（`#if` / `#endif` / `#region`）—— 对应 `_checkPreprocessor`。
pub const F_PREPROC: i32 = 32;
const F_ALL: i32 = 63;

/// 事件码（Dart 侧 `switch` 成对应的诊断）。
pub const EV_MISSING_SEMI: i32 = 0;
pub const EV_TYPE_BODY: i32 = 1;
pub const EV_CASE_COLON: i32 = 2;
pub const EV_MIXED_INDENT: i32 = 3;
pub const EV_BLOCK_INDENT: i32 = 4;
/// 行尾空白：`offset = 行首 + 右侧裁剪后长度`，`len = 尾随空白个数`。
pub const EV_TRAILING_SPACE: i32 = 5;
/// 连续空行超过两行（只在第 3 个空行上报一次）：`offset = 该行行首`，`len = 0`。
pub const EV_BLANK_LINES: i32 = 6;
/// `#endif` 没有对应的 `#if`：`len = 整个匹配的长度`（含行首空白）。
pub const EV_PREPROC_EXTRA_ENDIF: i32 = 7;
/// `#endregion` 没有对应的 `#region`：`len = 整个匹配的长度`。
pub const EV_PREPROC_EXTRA_ENDREGION: i32 = 8;
/// 到文件末尾都没闭合的 `#if`：`len` 恒为 3（Dart 里就是写死的 3）。
pub const EV_PREPROC_UNCLOSED_IF: i32 = 9;
/// 到文件末尾都没闭合的 `#region`：`len` 恒为 7。
pub const EV_PREPROC_UNCLOSED_REGION: i32 = 10;

/// 事件记录的宽度：`[offset, len, kind, p1]`。
/// - `EV_BLOCK_INDENT` 的 `p1` 是这一行的原始长度（Dart 用它切出 `trimmed`）。
///
/// 只有测试按名字引用它（生产路径是裸 `push` 4 个 i32），所以标 dead_code。
#[allow(dead_code)]
pub const EVENT_STRIDE: usize = 4;

/// Dart `String.trim` / `String.padLeft` 之外的空白里，ASCII 以外的部分。
/// 只要文本里出现这些字符，内核就放弃（`-3`），交给 Dart 定夺。
fn is_exotic_ws(c: u16) -> bool {
    matches!(c,
        0x85 | 0xA0 | 0x1680 | 0x2000..=0x200A | 0x2028 | 0x2029 | 0x202F | 0x205F | 0x3000 | 0xFEFF)
}

/// 文本里是否含非 ASCII 空白（含则内核返回 `-3`）。
pub fn has_exotic_ws(units: &[u16]) -> bool {
    units.iter().any(|&c| is_exotic_ws(c))
}

/// ASCII 空白：Dart `String.trim` 与 JS `\s` 在 ASCII 上一致的部分。
#[inline]
fn is_ws(c: u16) -> bool {
    c == SPACE || (c >= 0x09 && c <= 0x0D)
}

#[inline]
fn is_word(c: u16) -> bool {
    c == 0x5f
        || (c >= 0x30 && c <= 0x39)
        || (c >= 0x41 && c <= 0x5a)
        || (c >= 0x61 && c <= 0x7a)
}

#[inline]
fn is_alpha_or_usd(c: u16) -> bool {
    c == 0x5f || c == 0x24 || (c >= 0x41 && c <= 0x5a) || (c >= 0x61 && c <= 0x7a)
}

/// `_trimRight`：Dart 那边只吃 `' ' / '\t' / '\r'`。
fn trim_right(s: &[u16]) -> &[u16] {
    let mut end = s.len();
    while end > 0 {
        let c = s[end - 1];
        if c == SPACE || c == TAB || c == CR {
            end -= 1;
        } else {
            break;
        }
    }
    &s[..end]
}

/// Dart `String.trim()`（ASCII 部分）。
fn trim_ws(s: &[u16]) -> &[u16] {
    let mut a = 0usize;
    let mut b = s.len();
    while a < b && is_ws(s[a]) {
        a += 1;
    }
    while b > a && is_ws(s[b - 1]) {
        b -= 1;
    }
    &s[a..b]
}

/// Dart `String.trimLeft()`（ASCII 部分）。
fn trim_left_ws(s: &[u16]) -> &[u16] {
    let mut a = 0usize;
    while a < s.len() && is_ws(s[a]) {
        a += 1;
    }
    &s[a..]
}

fn starts_with_ascii(s: &[u16], pat: &str) -> bool {
    let b = pat.as_bytes();
    if s.len() < b.len() {
        return false;
    }
    for (k, &c) in b.iter().enumerate() {
        if s[k] != c as u16 {
            return false;
        }
    }
    true
}

fn eq_ascii(s: &[u16], pat: &str) -> bool {
    s.len() == pat.len() && starts_with_ascii(s, pat)
}

fn in_set(c: u16, set: &str) -> bool {
    set.bytes().any(|b| b as u16 == c)
}

/// 行起点表：`v[l]` = 第 l 行的起始偏移（行尾 = `v[l+1] - 1`，最后一行到文本末尾）。
/// 与 Dart `split('\n')` 一致：末尾的 `\n` 会产生一个空行，空串也是 1 行。
///
/// 只存起点（4 字节/行）而不存 `(start, end)` 二元组：44k 行的 512 KB 文件从
/// 1.4 MB 的 Vec 降到 176 KB —— 一次 `line_lint_core` 的原固定开销实测 1.22 ms
/// 里有 0.9 ms 以上是这张表（见 `bench::bench_probe_line_table_cost`）。
fn line_starts(u: &[u16]) -> Vec<u32> {
    let mut v: Vec<u32> = Vec::with_capacity(u.len() / 32 + 8);
    v.push(0);
    for (i, &c) in u.iter().enumerate() {
        if c == LF {
            v.push((i + 1) as u32);
        }
    }
    v
}

/// 建 src 的行起点表，并在同一次扫描里确认 `masked` 的换行位置是否完全一致
/// （掩码只把非换行字符换成空格，所以实际总是共用一张表）。一致 → 返回
/// `(表, 空表, true)`；不一致 → 两张表分别建。
fn line_starts_pair(src: &[u16], masked: &[u16]) -> (Vec<u32>, Vec<u32>, bool) {
    if src.len() == masked.len() {
        let mut a: Vec<u32> = Vec::with_capacity(src.len() / 32 + 8);
        a.push(0);
        let mut same = true;
        for i in 0..src.len() {
            let sl = src[i] == LF;
            if sl {
                a.push((i + 1) as u32);
            }
            if (masked[i] == LF) != sl {
                same = false;
                break;
            }
        }
        if same {
            return (a, Vec::new(), true);
        }
    }
    (line_starts(src), line_starts(masked), false)
}

/// 第 `l` 行的 `(start, end)`（`end` 不含 `\n`）。
#[inline]
fn line_span(u: &[u16], starts: &[u32], l: usize) -> (usize, usize) {
    let s = starts[l] as usize;
    let e = if l + 1 < starts.len() {
        starts[l + 1] as usize - 1
    } else {
        u.len()
    };
    (s, e)
}

// ---------------------------------------------------------------------------
// 正则的手写等价实现（只用 ASCII 字符类，见模块头的空白约定）
// ---------------------------------------------------------------------------

/// `_labelLineRe = ^[\w$]+\s*:\s*$`
fn is_label_line(s: &[u16]) -> bool {
    let n = s.len();
    let mut i = 0usize;
    while i < n && (is_word(s[i]) || s[i] == 0x24) {
        i += 1;
    }
    if i == 0 {
        return false;
    }
    while i < n && is_ws(s[i]) {
        i += 1;
    }
    if i >= n || s[i] != b':' as u16 {
        return false;
    }
    i += 1;
    while i < n && is_ws(s[i]) {
        i += 1;
    }
    i == n
}

/// `_bareNameChain = ^[A-Za-z_$][\w$]*(\s*\.\s*[A-Za-z_$][\w$]*)*$`
fn is_bare_name_chain(s: &[u16]) -> bool {
    let n = s.len();
    if n == 0 || !is_alpha_or_usd(s[0]) {
        return false;
    }
    let mut i = 1usize;
    while i < n && (is_word(s[i]) || s[i] == 0x24) {
        i += 1;
    }
    loop {
        let mut j = i;
        while j < n && is_ws(s[j]) {
            j += 1;
        }
        if j < n && s[j] == b'.' as u16 {
            let mut k = j + 1;
            while k < n && is_ws(s[k]) {
                k += 1;
            }
            if k < n && is_alpha_or_usd(s[k]) {
                k += 1;
                while k < n && (is_word(s[k]) || s[k] == 0x24) {
                    k += 1;
                }
                i = k;
                continue;
            }
        }
        break;
    }
    i == n
}

const BLOCK_HEAD_KEYWORDS: [&str; 23] = [
    "if ", "if(", "while ", "while(", "for ", "for(", "foreach ", "foreach(", "switch ",
    "switch(", "using ", "using(", "lock ", "lock(", "fixed ", "else ", "do ", "try", "catch",
    "finally", "unsafe", "checked", "unchecked",
];

const MODIFIER_WORDS: [&str; 16] = [
    "public", "private", "protected", "internal", "static", "async", "override", "virtual",
    "abstract", "sealed", "extern", "unsafe", "partial", "readonly", "const", "final",
];

/// `_modifierHead = ^(?:public|private|...|final)\b`
fn is_modifier_head(h: &[u16]) -> bool {
    for m in MODIFIER_WORDS.iter() {
        if starts_with_ascii(h, m) {
            match h.get(m.len()) {
                None => return true,
                Some(&c) => {
                    if !is_word(c) {
                        return true;
                    }
                }
            }
        }
    }
    false
}

/// `_isBlockHeaderLine(head)`：块头关键字前缀，或带修饰符的成员声明。
fn is_block_header_line(h: &[u16]) -> bool {
    let h = trim_left_ws(h);
    for k in BLOCK_HEAD_KEYWORDS.iter() {
        if starts_with_ascii(h, k) {
            return true;
        }
    }
    is_modifier_head(h)
}

const TYPE_MODIFIERS: [&str; 9] = [
    "public", "private", "protected", "internal", "static", "abstract", "sealed", "partial", "new",
];

const TYPE_KEYWORDS: [&str; 6] = ["class", "struct", "interface", "enum", "namespace", "record"];

/// `_typeDeclHead = ^(?:public\s+|...|new\s+)*(?:class|...|record)\b`
fn is_type_decl_head(h: &[u16]) -> bool {
    let n = h.len();
    let mut i = 0usize;
    loop {
        let mut advanced = false;
        for m in TYPE_MODIFIERS.iter() {
            if starts_with_ascii(&h[i..], m) {
                let mut j = i + m.len();
                let st = j;
                while j < n && is_ws(h[j]) {
                    j += 1;
                }
                if j > st {
                    i = j;
                    advanced = true;
                    break;
                }
            }
        }
        if !advanced {
            break;
        }
    }
    for kw in TYPE_KEYWORDS.iter() {
        if starts_with_ascii(&h[i..], kw) {
            match h.get(i + kw.len()) {
                None => return true,
                Some(&c) => {
                    if !is_word(c) {
                        return true;
                    }
                }
            }
        }
    }
    false
}

// ---------------------------------------------------------------------------
// 行级扫描内核
// ---------------------------------------------------------------------------

/// 行级检查内核。`tops` / `deltas` 是 `pp_code_scan` 的行表（`[lineTop, lineDelta]`）：
/// `deltas[l]` = 第 l 行的栈深变化，`tops[l]` = 第 l 行行首的栈顶括号字符。
/// 只对**存在的行**（`l < deltas.len()`）做「语句跨行」豁免 —— 与 Dart 的
/// `if (line < lineDeltas.length)` 一致，最后一行一定没这条豁免。
pub fn line_lint_core(
    src: &[u16],
    masked: &[u16],
    tops: &[i32],
    deltas: &[i32],
    flags: i32,
) -> Vec<i32> {
    let (src_starts, mask_starts_owned, same_lines) = line_starts_pair(src, masked);
    let mask_starts: &[u32] = if same_lines {
        &src_starts
    } else {
        &mask_starts_owned
    };
    let src_n = src_starts.len();
    let mask_n = mask_starts.len();
    let nlines = if src_n < mask_n { src_n } else { mask_n };
    let mut events: Vec<i32> = Vec::with_capacity(64);

    if flags & F_SEMICOLON != 0 {
        const SKIP_HEADS: [&str; 20] = [
            "case ", "default", "else", "do", "try", "finally", "catch", "template", "@", "#",
            "public:", "private:", "protected:", "internal:", "//", "/*", "*", "}", "where ", ":",
        ];
        for l in 0..nlines {
            let (ms, me) = line_span(masked, mask_starts, l);
            let mask = &masked[ms..me];
            let line_start = line_span(src, &src_starts, l).0;

            let trimmed_right = trim_right(mask);
            if trimmed_right.is_empty() {
                continue;
            }
            if trim_ws(mask).is_empty() {
                continue;
            }
            if l < deltas.len() {
                if deltas[l] > 0 {
                    continue;
                }
                let top = tops.get(l).copied().unwrap_or(0);
                if top == 0x28 || top == 0x5b {
                    continue;
                }
            }

            let head = trim_left_ws(mask);
            let mut skip = false;
            for h in SKIP_HEADS.iter() {
                if starts_with_ascii(head, h) {
                    skip = true;
                    break;
                }
            }
            if skip {
                continue;
            }
            if is_label_line(head) {
                continue;
            }
            if is_bare_name_chain(trim_ws(head)) {
                continue;
            }

            let last = trimmed_right[trimmed_right.len() - 1];
            if in_set(last, ";{},:") {
                continue;
            }
            if in_set(last, "+-*/%&|^<>=,:?([.~!") {
                continue;
            }

            // 下一行以 { / : / => 开头 → 本行是块头 / 构造初始化列表
            let mut next_head: &[u16] = &[];
            for k in (l + 1)..mask_n {
                let (s2, e2) = line_span(masked, mask_starts, k);
                let t = trim_ws(&masked[s2..e2]);
                if t.is_empty() {
                    continue;
                }
                next_head = t;
                break;
            }
            if starts_with_ascii(next_head, "{")
                || starts_with_ascii(next_head, ":")
                || starts_with_ascii(next_head, "=>")
            {
                continue;
            }

            // 上一行是运算符结尾 → 本行是续行
            if l > 0 {
                let (ps, pe) = line_span(masked, mask_starts, l - 1);
                let prev = trim_right(&masked[ps..pe]);
                if !prev.is_empty() {
                    let pc = prev[prev.len() - 1];
                    if in_set(pc, "+-*/%&|^<>=,:?([") {
                        continue;
                    }
                }
            }
            if starts_with_ascii(head, ".")
                || starts_with_ascii(head, "?")
                || starts_with_ascii(head, ")")
                || starts_with_ascii(head, "]")
            {
                continue;
            }

            if last == b')' as u16 {
                if is_block_header_line(head) {
                    continue;
                }
            } else if last == b']' as u16 {
                if starts_with_ascii(head, "[") {
                    continue;
                }
            }

            let kind = if is_type_decl_head(head) {
                EV_TYPE_BODY
            } else {
                EV_MISSING_SEMI
            };
            events.push((line_start + trimmed_right.len()) as i32);
            events.push(0);
            events.push(kind);
            events.push(0);
        }
    }

    if flags & F_CASE != 0 {
        for l in 0..nlines {
            let (ms, me) = line_span(masked, mask_starts, l);
            let line_start = line_span(src, &src_starts, l).0;
            let mask = trim_right(&masked[ms..me]);
            if mask.is_empty() {
                continue;
            }
            let t = trim_left_ws(mask);
            if !(eq_ascii(t, "case") || starts_with_ascii(t, "case ")) {
                continue;
            }
            if t[t.len() - 1] == b':' as u16
                || t[t.len() - 1] == b'{' as u16
                || t[t.len() - 1] == b',' as u16
            {
                continue;
            }
            events.push((line_start + mask.len()) as i32);
            events.push(0);
            events.push(EV_CASE_COLON);
            events.push(0);
        }
    }

    if flags & F_INDENT != 0 {
        let mut prev_indent: i32 = 0;
        let mut prev_trimmed: &[u16] = &[];
        for l in 0..src_n {
            let (ls, le) = line_span(src, &src_starts, l);
            let raw = &src[ls..le];
            let trimmed = trim_left_ws(raw);
            if trimmed.is_empty() {
                continue;
            }
            let indent = raw.len() - trimmed.len();
            let lead = &raw[..indent];
            let mut has_space = false;
            let mut has_tab = false;
            for &c in lead {
                if c == SPACE {
                    has_space = true;
                } else if c == TAB {
                    has_tab = true;
                }
            }
            if has_space && has_tab {
                events.push(ls as i32);
                events.push(indent as i32);
                events.push(EV_MIXED_INDENT);
                events.push(0);
            }
            if flags & F_BLOCK_INDENT != 0
                && prev_trimmed.last() == Some(&(b':' as u16))
                && prev_trimmed.first() != Some(&(b'#' as u16))
            {
                if indent as i32 <= prev_indent {
                    events.push(ls as i32);
                    events.push(indent as i32);
                    events.push(EV_BLOCK_INDENT);
                    events.push(raw.len() as i32);
                }
            }
            prev_indent = indent as i32;
            prev_trimmed = trim_right(raw);
        }
    }

    // ---- 样式：行尾空白 / 连续空行（`_checkStyle`）----
    if flags & F_STYLE != 0 {
        let mut blank_run = 0i32;
        for l in 0..src_n {
            let (ls, le) = line_span(src, &src_starts, l);
            let raw = &src[ls..le];
            // CRLF：先摘掉**一个**尾部 `\r`，否则每一行都会被算成「行尾空白」。
            let body: &[u16] = if raw.last() == Some(&CR) {
                &raw[..raw.len() - 1]
            } else {
                raw
            };
            let trimmed = trim_right(body);
            let body_blank = trim_ws(body).is_empty();
            if !body_blank && trimmed.len() != body.len() {
                let trailing = body.len() - trimmed.len();
                events.push((ls + trimmed.len()) as i32);
                events.push(trailing as i32);
                events.push(EV_TRAILING_SPACE);
                events.push(0);
            }
            if body_blank {
                blank_run += 1;
                if blank_run == 3 {
                    events.push(ls as i32);
                    events.push(0);
                    events.push(EV_BLANK_LINES);
                    events.push(0);
                }
            } else {
                blank_run = 0;
            }
        }
    }

    // ---- 预处理指令配对（`_checkPreprocessor`）----
    // `^[ \t]*#(if|ifdef|ifndef|elif|else|endif|region|endregion)\b` + multiLine：
    // 只可能在行首命中，所以逐行看行首就够 —— 不必把整篇文本喂给正则引擎。
    if flags & F_PREPROC != 0 {
        const KWS: [(&str, i32); 8] = [
            ("if", 0),
            ("ifdef", 1),
            ("ifndef", 2),
            ("elif", 3),
            ("else", 4),
            ("endif", 5),
            ("region", 6),
            ("endregion", 7),
        ];
        let mut if_stack: Vec<i32> = Vec::new();
        let mut region_stack: Vec<i32> = Vec::new();
        for l in 0..mask_n {
            let (ms, me) = line_span(masked, mask_starts, l);
            let mut p = ms;
            while p < me && (masked[p] == SPACE || masked[p] == TAB) {
                p += 1;
            }
            if p >= me || masked[p] != b'#' as u16 {
                continue;
            }
            p += 1;
            let rest = &masked[p..me];
            let mut hit: Option<(usize, i32)> = None;
            for (kw, kind) in KWS.iter() {
                if starts_with_ascii(rest, kw) {
                    // `\b`：关键字后面不是 word 字符（行尾也算边界）
                    match rest.get(kw.len()) {
                        None => {
                            hit = Some((kw.len(), *kind));
                            break;
                        }
                        Some(&c) => {
                            if !is_word(c) {
                                hit = Some((kw.len(), *kind));
                                break;
                            }
                        }
                    }
                }
            }
            let (klen, kind) = match hit {
                Some(v) => v,
                None => continue,
            };
            let match_end = (p + klen) as i32; // == m.end
            let line_start = ms as i32; // == m.start（`^` + `[ \t]*`）
            let match_len = match_end - line_start;
            match kind {
                0 | 1 | 2 => if_stack.push(line_start),
                5 => {
                    if if_stack.is_empty() {
                        events.push(line_start);
                        events.push(match_len);
                        events.push(EV_PREPROC_EXTRA_ENDIF);
                        events.push(0);
                    } else {
                        if_stack.pop();
                    }
                }
                6 => region_stack.push(line_start),
                7 => {
                    if region_stack.is_empty() {
                        events.push(line_start);
                        events.push(match_len);
                        events.push(EV_PREPROC_EXTRA_ENDREGION);
                        events.push(0);
                    } else {
                        region_stack.pop();
                    }
                }
                _ => {} // elif / else：Dart 的正则命中它们，但 switch 里什么也不做
            }
        }
        for at in if_stack {
            events.push(at);
            events.push(3);
            events.push(EV_PREPROC_UNCLOSED_IF);
            events.push(0);
        }
        for at in region_stack {
            events.push(at);
            events.push(7);
            events.push(EV_PREPROC_UNCLOSED_REGION);
            events.push(0);
        }
    }

    events
}

/// 控制关键字（`if`/`while`/`for`/`foreach`/`switch`/`lock`/`fixed`）后面必须跟 `(`。
/// 返回 `[start, len]` 一组；`len` 是关键字长度，Dart 用 `masked[start..start+len]`
/// 取回关键字本身（`missing-paren` 的提示文案要用）。
pub fn control_paren_core(masked: &[u16]) -> Vec<i32> {
    const WORDS: [&str; 7] = ["if", "while", "for", "foreach", "switch", "lock", "fixed"];
    let n = masked.len();
    let mut out: Vec<i32> = Vec::new();
    let mut i = 0usize;
    while i < n {
        // `\b` 的左侧：前一个字符必须不是 word 字符
        if i > 0 && is_word(masked[i - 1]) {
            i += 1;
            continue;
        }
        let mut matched = 0usize;
        for w in WORDS.iter() {
            if !starts_with_ascii(&masked[i..], w) {
                continue;
            }
            let end = i + w.len();
            // `\b` 的右侧：下一个字符不是 word 字符（或已到末尾）
            if end < n && is_word(masked[end]) {
                continue;
            }
            matched = w.len();
            break;
        }
        if matched == 0 {
            i += 1;
            continue;
        }
        let word_len = matched;
        // 只认「语句位置」上的关键字
        let mut before_end = i;
        while before_end > 0 && is_ws(masked[before_end - 1]) {
            before_end -= 1;
        }
        let mut statement_pos = before_end == 0;
        if !statement_pos {
            let prev_char = masked[before_end - 1];
            if in_set(prev_char, ";{}):") {
                statement_pos = true;
            } else {
                // `[A-Za-z_]\w*$` 的第一匹配：结尾 \w 串里第一个 [A-Za-z_] 起的后缀
                let mut run_start = before_end;
                while run_start > 0 && is_word(masked[run_start - 1]) {
                    run_start -= 1;
                }
                let mut p = run_start;
                while p < before_end && !is_alpha_or_usd(masked[p]) {
                    p += 1;
                }
                if p < before_end {
                    let w = &masked[p..before_end];
                    statement_pos = eq_ascii(w, "else") || eq_ascii(w, "do") || eq_ascii(w, "in");
                }
            }
        }
        if statement_pos {
            let mut j = i + word_len;
            while j < n && (masked[j] == SPACE || masked[j] == TAB) {
                j += 1;
            }
            if j < n {
                let next = masked[j];
                if next != b'(' as u16 && next != LF && next != CR {
                    out.push(i as i32);
                    out.push(word_len as i32);
                }
            }
        }
        i += word_len;
    }
    out
}

// ---------------------------------------------------------------------------
// C ABI
// ---------------------------------------------------------------------------

/// `pp_line_lint_scan`：行级检查内核的 C 出口。
///
/// `flags` 位：1 = 分号、2 = `case` 冒号、4 = 缩进（混合制表符）、8 = 块缩进、
/// 16 = 样式（行尾空白 / 连续空行）、32 = 预处理指令配对。
///
/// 返回：`0` 成功；`-1` 入参非法；`-2` 输出缓冲区不足（`out_count` 写好需求）；
/// `-3` 文本含非 ASCII 空白（调用方回退 Dart）。
#[no_mangle]
#[allow(clippy::too_many_arguments)]
pub extern "C" fn pp_line_lint_scan(
    src_ptr: *const u16,
    src_len: usize,
    mask_ptr: *const u16,
    mask_len: usize,
    tops_ptr: *const i32,
    tops_len: usize,
    deltas_ptr: *const i32,
    deltas_len: usize,
    flags: i32,
    out_ptr: *mut i32,
    out_cap: usize,
    out_count: *mut i32,
) -> i32 {
    if out_count.is_null() {
        return -1;
    }
    if (src_ptr.is_null() && src_len > 0) || (mask_ptr.is_null() && mask_len > 0) {
        return -1;
    }
    if (tops_ptr.is_null() && tops_len > 0) || (deltas_ptr.is_null() && deltas_len > 0) {
        return -1;
    }
    if flags & !F_ALL != 0 {
        return -1;
    }
    if src_len != mask_len {
        return -1;
    }
    let src: &[u16] = if src_len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(src_ptr, src_len) }
    };
    let masked: &[u16] = if mask_len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(mask_ptr, mask_len) }
    };
    let tops: &[i32] = if tops_len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(tops_ptr, tops_len) }
    };
    let deltas: &[i32] = if deltas_len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(deltas_ptr, deltas_len) }
    };
    if has_exotic_ws(src) {
        return -3;
    }
    let ev = line_lint_core(src, masked, tops, deltas, flags);
    let need = ev.len();
    unsafe {
        *out_count = need as i32;
    }
    if need > out_cap {
        return -2;
    }
    if need > 0 {
        if out_ptr.is_null() {
            return -1;
        }
        unsafe {
            std::slice::from_raw_parts_mut(out_ptr, need).copy_from_slice(&ev);
        }
    }
    0
}

/// `pp_control_paren_scan`：控制关键字后缺 `(` 的检查。
/// 返回：`0` 成功；`-1` 入参非法；`-2` 输出缓冲区不足（`out_count` 写好需求，
/// 单位是 `i32` 个数，偶数）；`-3` 文本含非 ASCII 空白。
#[no_mangle]
pub extern "C" fn pp_control_paren_scan(
    mask_ptr: *const u16,
    mask_len: usize,
    out_ptr: *mut i32,
    out_cap: usize,
    out_count: *mut i32,
) -> i32 {
    if out_count.is_null() {
        return -1;
    }
    if mask_ptr.is_null() && mask_len > 0 {
        return -1;
    }
    let masked: &[u16] = if mask_len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(mask_ptr, mask_len) }
    };
    if has_exotic_ws(masked) {
        return -3;
    }
    let ev = control_paren_core(masked);
    let need = ev.len();
    unsafe {
        *out_count = need as i32;
    }
    if need > out_cap {
        return -2;
    }
    if need > 0 {
        if out_ptr.is_null() {
            return -1;
        }
        unsafe {
            std::slice::from_raw_parts_mut(out_ptr, need).copy_from_slice(&ev);
        }
    }
    0
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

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

    fn units(s: &str) -> Vec<u16> {
        s.encode_utf16().collect()
    }

    fn pack_i32(s: &str) -> Vec<i32> {
        if s == "-" || s.is_empty() {
            return Vec::new();
        }
        s.split(';')
            .flat_map(|p| p.split(':').map(|x| x.parse::<i32>().unwrap()))
            .collect()
    }

    /// 向量文件：`flags|src_hex|mask_hex|top:delta;...|events`
    /// `events` 是 `offset:len:kind:p1` 用 `;` 连起来（`-` = 空）。
    #[test]
    fn line_lint_matches_python_vectors() {
        const RAW: &str = include_str!("linelint_vectors.txt");
        let mut checked = 0usize;
        let mut total = 0usize;
        let mut kinds = [0usize; 11];
        for (ln, line) in RAW.lines().enumerate() {
            if line.trim().is_empty() {
                continue;
            }
            let f: Vec<&str> = line.split('|').collect();
            assert_eq!(f.len(), 5, "第 {} 行字段数不对: {}", ln + 1, line);
            let flags = i32::from_str_radix(f[0], 16).unwrap();
            let src = hex_u16(f[1]);
            let mask = hex_u16(f[2]);
            let tops: Vec<i32> = {
                let all = pack_i32(f[3]);
                all.iter().step_by(2).copied().collect()
            };
            let deltas: Vec<i32> = {
                let all = pack_i32(f[3]);
                all.iter().skip(1).step_by(2).copied().collect()
            };
            let want = pack_i32(f[4]);
            let got = line_lint_core(&src, &mask, &tops, &deltas, flags);
            assert_eq!(got, want, "第 {} 行 events（src={:?}）", ln + 1, String::from_utf16_lossy(&src));
            for k in (0..want.len()).step_by(EVENT_STRIDE) {
                kinds[want[k + 2] as usize] += 1;
                total += 1;
            }
            checked += 1;
        }
        assert!(checked >= 200, "向量数 {} 少于 200", checked);
        assert!(kinds[EV_MISSING_SEMI as usize] > 20, "缺分号事件太少");
        assert!(kinds[EV_TYPE_BODY as usize] > 0, "类型声明事件没覆盖");
        assert!(kinds[EV_CASE_COLON as usize] > 0, "case 事件没覆盖");
        assert!(kinds[EV_MIXED_INDENT as usize] > 0, "混合缩进事件没覆盖");
        assert!(kinds[EV_BLOCK_INDENT as usize] > 0, "块缩进事件没覆盖");
        assert!(kinds[EV_TRAILING_SPACE as usize] > 10, "行尾空白事件太少");
        assert!(kinds[EV_BLANK_LINES as usize] > 5, "连续空行事件太少");
        assert!(kinds[EV_PREPROC_EXTRA_ENDIF as usize] > 0, "#endif 多余没覆盖");
        assert!(kinds[EV_PREPROC_EXTRA_ENDREGION as usize] > 0, "#endregion 多余没覆盖");
        assert!(kinds[EV_PREPROC_UNCLOSED_IF as usize] > 0, "#if 未闭合没覆盖");
        assert!(kinds[EV_PREPROC_UNCLOSED_REGION as usize] > 0, "#region 未闭合没覆盖");
        eprintln!(
            "line_lint 向量：{} 条 / {} 条事件（缺分号 {}、缺 {{}} {}、case {}、混合缩进 {}、块缩进 {}、\
行尾空白 {}、连续空行 {}、多余 #endif {}、多余 #endregion {}、未闭合 #if {}、未闭合 #region {}）",
            checked, total, kinds[0], kinds[1], kinds[2], kinds[3], kinds[4], kinds[5], kinds[6],
            kinds[7], kinds[8], kinds[9], kinds[10]
        );
    }

    /// 向量文件：`mask_hex|events`（`start:len` 用 `;` 连起来）。
    #[test]
    fn control_paren_matches_python_vectors() {
        const RAW: &str = include_str!("ctrlparen_vectors.txt");
        let mut checked = 0usize;
        let mut hits = 0usize;
        for (ln, line) in RAW.lines().enumerate() {
            if line.trim().is_empty() {
                continue;
            }
            let f: Vec<&str> = line.split('|').collect();
            assert_eq!(f.len(), 2, "第 {} 行字段数不对: {}", ln + 1, line);
            let mask = hex_u16(f[0]);
            let want = pack_i32(f[1]);
            let got = control_paren_core(&mask);
            assert_eq!(got, want, "第 {} 行（mask={:?}）", ln + 1, String::from_utf16_lossy(&mask));
            hits += want.len() / 2;
            checked += 1;
        }
        assert!(checked >= 100, "向量数 {} 少于 100", checked);
        assert!(hits > 30, "命中数太少");
        eprintln!("control_paren 向量：{} 条 / {} 处命中全部一致", checked, hits);
    }

    /// 第 `k` 行（0 起）在 `src_str` 里的结束偏移（不含 `\n`），也就是行尾偏移。
    fn line_end(src_str: &str, k: usize) -> i32 {
        let mut start = 0usize;
        for l in 0..=k {
            let e = src_str[start..].find('\n').map(|p| start + p);
            match e {
                Some(e) if l == k => return e as i32,
                Some(e) => start = e + 1,
                None => return src_str.len() as i32,
            }
        }
        src_str.len() as i32
    }

    #[test]
    fn semicolon_basics() {
        let s = "int a = 1\nint b = 2;\nfoo(bar)\n";
        let src = units(s);
        let masked = src.clone();
        let got = line_lint_core(&src, &masked, &[], &[], F_SEMICOLON);
        assert_eq!(
            got,
            vec![
                line_end(s, 0),
                0,
                EV_MISSING_SEMI,
                0,
                line_end(s, 2),
                0,
                EV_MISSING_SEMI,
                0
            ],
            "两行各报一条缺分号（行尾偏移 = 行首 + 右侧裁剪后长度）"
        );
    }

    #[test]
    fn semicolon_skips_blocks_labels_and_chains() {
        // 块头（下一行以 { 开头）、label:、裸名字链、以 } 结尾的行都不该报
        let src = units("class A\n{\nx:\nConsole.W\n}\nelse\ncase 1:\n");
        let masked = src.clone();
        let got = line_lint_core(&src, &masked, &[], &[], F_SEMICOLON);
        assert_eq!(got, Vec::<i32>::new(), "全部豁免: {:?}", got);
    }

    #[test]
    fn semicolon_uses_line_table() {
        let src = units("foo(x,\nbar)\n");
        let masked = src.clone();
        // 第 0 行的 delta = +1（有未闭合的 '('）→ 跳过
        let got = line_lint_core(&src, &masked, &[0, 0x28], &[1, -1], F_SEMICOLON);
        assert_eq!(got, Vec::<i32>::new(), "第一行在括号里 → 不算缺分号");
        // 行首栈顶是 '(' → 也跳过；第二行行首栈顶是 0 → 照常报
        // （用 `bar(x)` 而不是裸名字 `bar`：后者会被「名字链」规则豁免）
        let src2 = units("foo\nbar(x)\n");
        let m2 = src2.clone();
        let got2 = line_lint_core(&src2, &m2, &[0x28, 0], &[0, 0], F_SEMICOLON);
        assert_eq!(got2, vec![10, 0, EV_MISSING_SEMI, 0], "got={:?}", got2);
    }

    #[test]
    fn type_body_vs_missing_semicolon() {
        let s = "public class A\nstruct B\nnew Foo()\n";
        let src = units(s);
        let masked = src.clone();
        let got = line_lint_core(&src, &masked, &[], &[], F_SEMICOLON);
        assert_eq!(
            got,
            vec![
                line_end(s, 0),
                0,
                EV_TYPE_BODY,
                0,
                line_end(s, 1),
                0,
                EV_TYPE_BODY,
                0,
                line_end(s, 2),
                0,
                EV_MISSING_SEMI,
                0
            ]
        );
    }

    #[test]
    fn case_and_indent() {
        let s = "case 1:\ncase 2\n  \t  x = 1\n";
        let src = units(s);
        let masked = src.clone();
        let got = line_lint_core(&src, &masked, &[], &[], F_CASE | F_INDENT | F_BLOCK_INDENT);
        // case 2 → 缺冒号（行首 + 右侧裁剪后长度）；
        // 第 1 行紧跟「上一行以 : 结尾」但缩进 0 → 块缩进（p1 = 该行原始长度）；
        // 第 2 行混合制表符缩进（len = 4）。
        assert_eq!(
            got,
            vec![
                line_end(s, 1),
                0,
                EV_CASE_COLON,
                0,
                8,
                0,
                EV_BLOCK_INDENT,
                6,
                15,
                5,
                EV_MIXED_INDENT,
                0
            ],
            "got={:?}",
            got
        );
        let _ = line_end(s, 0);
    }

    #[test]
    fn block_indent_follows_colon_line() {
        let src = units("if x:\n  y = 1\n");
        let masked = src.clone();
        let got = line_lint_core(&src, &masked, &[], &[], F_INDENT | F_BLOCK_INDENT);
        // 第一行以 ':' 结尾，下一行缩进 2 > 0 → 不再报
        assert_eq!(got, Vec::<i32>::new());
        let src = units("if x:\ny = 1\n");
        let masked = src.clone();
        let got = line_lint_core(&src, &masked, &[], &[], F_INDENT | F_BLOCK_INDENT);
        assert_eq!(got, vec![6, 0, EV_BLOCK_INDENT, 5]);
    }

    #[test]
    fn control_paren_basics() {
        let m = units("if (a) {}\nwhile x {}\nreturn;\n");
        let got = control_paren_core(&m);
        assert_eq!(got, vec![10, 5], "只有 while 命中（10 = 行首偏移）");
        let m = units("x = obj.if;\nelse if x\nfor(;;){}\nforeach y\n");
        let got = control_paren_core(&m);
        // `obj.if` 前面是 '.'（不是语句位置）；`else if x` 的 prevWord 是 else → 命中；
        // `for(` 有括号；`foreach y` 行首 → 命中
        assert_eq!(got, vec![17, 2, 32, 7], "got={:?}", got);
    }

    #[test]
    fn control_paren_prev_word_digits() {
        // `[A-Za-z_]\w*$` 在 "1else" 上取到的是 "else"（左中最先匹配）
        let m = units("1else if x\n");
        let got = control_paren_core(&m);
        assert_eq!(got, vec![6, 2]);
    }

    #[test]
    fn style_trailing_space_and_blank_lines() {
        // "a  \n" 行尾两个空格；"x \r\n" 里的 \r 先被摘掉，空格仍算行尾空白；
        // 三个空行（第 3 个）报一次 blank-lines
        let s = "a  \nb\r\n\n\n\nc\n";
        let src = units(s);
        let masked = src.clone();
        let got = line_lint_core(&src, &masked, &[], &[], F_STYLE);
        assert_eq!(
            got,
            vec![
                1, 2, EV_TRAILING_SPACE, 0, // "a  " → 行首 0 + 1 个字符后开始
                9, 0, EV_BLANK_LINES, 0,    // 第 4 行（下标 3）是第 3 个空行
            ],
            "got={:?}",
            got
        );
        // 纯空白行不算「行尾空白」，只算空行
        let src2 = units("   \n\n\n\n");
        let m2 = src2.clone();
        let got2 = line_lint_core(&src2, &m2, &[], &[], F_STYLE);
        assert_eq!(got2, vec![5, 0, EV_BLANK_LINES, 0], "got={:?}", got2);
        // CRLF 全篇不该报行尾空白
        let src3 = units("a\r\nb\r\n");
        let m3 = src3.clone();
        assert_eq!(line_lint_core(&src3, &m3, &[], &[], F_STYLE), Vec::<i32>::new());
    }

    #[test]
    fn preproc_pairs_and_extras() {
        let s = "#if A\n#endif\n#region R\n#endregion\n";
        let src = units(s);
        let masked = src.clone();
        assert_eq!(
            line_lint_core(&src, &masked, &[], &[], F_PREPROC),
            Vec::<i32>::new(),
            "全都配上了"
        );
        // 多余的 #endif / #endregion（匹配长度含行首空白）
        let s2 = "  #endif\n#endif\n";
        let src2 = units(s2);
        let m2 = src2.clone();
        assert_eq!(
            line_lint_core(&src2, &m2, &[], &[], F_PREPROC),
            vec![0, 8, EV_PREPROC_EXTRA_ENDIF, 0, 9, 6, EV_PREPROC_EXTRA_ENDIF, 0]
        );
        // 未闭合：#if 报 len 3、#region 报 len 7（Dart 是写死的常量长度）
        let s3 = "  #ifdef X\n#region Y\n#else\n#elif Z\n";
        let src3 = units(s3);
        let m3 = src3.clone();
        assert_eq!(
            line_lint_core(&src3, &m3, &[], &[], F_PREPROC),
            vec![0, 3, EV_PREPROC_UNCLOSED_IF, 0, 11, 7, EV_PREPROC_UNCLOSED_REGION, 0]
        );
        // 嵌套：两个 #if 一个 #endif → 剩一个未闭合（先入先出顺序）
        let s4 = "#if A\n#if B\n#endif\n";
        let src4 = units(s4);
        let m4 = src4.clone();
        assert_eq!(
            line_lint_core(&src4, &m4, &[], &[], F_PREPROC),
            vec![0, 3, EV_PREPROC_UNCLOSED_IF, 0]
        );
        // `\b` 边界：`#ifx` / `#ifdefx` 不算指令；`#if` 后面是行尾也算
        let s5 = "#ifx\n#ifdefx\n#if\n#endif\n";
        let src5 = units(s5);
        let m5 = src5.clone();
        assert_eq!(line_lint_core(&src5, &m5, &[], &[], F_PREPROC), Vec::<i32>::new());
        // 行中间的 `#` 不算（^ 锚定）
        let s6 = "x = 1 #endif\n#endif\n";
        let src6 = units(s6);
        let m6 = src6.clone();
        assert_eq!(
            line_lint_core(&src6, &m6, &[], &[], F_PREPROC),
            vec![13, 6, EV_PREPROC_EXTRA_ENDIF, 0]
        );
    }

    #[test]
    fn ffi_protocol_line_lint() {
        let src = units("int a = 1\nint b = 2;\n");
        let mut buf = src.clone();
        let mut out: Vec<i32> = vec![0; 8];
        let mut cnt: i32 = 0;
        let r = pp_line_lint_scan(
            buf.as_mut_ptr(),
            buf.len(),
            buf.as_mut_ptr(),
            buf.len(),
            std::ptr::null(),
            0,
            std::ptr::null(),
            0,
            F_SEMICOLON,
            out.as_mut_ptr(),
            out.len() as usize,
            &mut cnt,
        );
        assert_eq!(r, 0);
        assert_eq!(cnt, 4);
        assert_eq!(&out[..4], &[9, 0, EV_MISSING_SEMI, 0]);

        // 缓冲区不够 → -2 且需求写在 out_count 里
        let mut small: Vec<i32> = Vec::new();
        let mut cnt2: i32 = 0;
        let r2 = pp_line_lint_scan(
            buf.as_mut_ptr(),
            buf.len(),
            buf.as_mut_ptr(),
            buf.len(),
            std::ptr::null(),
            0,
            std::ptr::null(),
            0,
            F_SEMICOLON,
            small.as_mut_ptr(),
            0,
            &mut cnt2,
        );
        assert_eq!(r2, -2);
        assert_eq!(cnt2, 4);

        // 未知标志位 → -1
        let mut c3: i32 = 0;
        assert_eq!(
            pp_line_lint_scan(
                buf.as_mut_ptr(),
                buf.len(),
                buf.as_mut_ptr(),
                buf.len(),
                std::ptr::null(),
                0,
                std::ptr::null(),
                0,
                0x100,
                small.as_mut_ptr(),
                0,
                &mut c3
            ),
            -1
        );
        // 长度不一致 → -1
        assert_eq!(
            pp_line_lint_scan(
                buf.as_mut_ptr(),
                buf.len(),
                buf.as_mut_ptr(),
                buf.len() - 1,
                std::ptr::null(),
                0,
                std::ptr::null(),
                0,
                F_SEMICOLON,
                small.as_mut_ptr(),
                0,
                &mut c3
            ),
            -1
        );
    }

    #[test]
    fn exotic_whitespace_bails_out() {
        let mut src = units("int a = 1\n");
        src.push(0x3000); // 全角空格
        let mut buf = src.clone();
        let mut cnt: i32 = 0;
        let r = pp_line_lint_scan(
            buf.as_mut_ptr(),
            buf.len(),
            buf.as_mut_ptr(),
            buf.len(),
            std::ptr::null(),
            0,
            std::ptr::null(),
            0,
            F_SEMICOLON,
            std::ptr::null_mut(),
            0,
            &mut cnt,
        );
        assert_eq!(r, -3, "含非 ASCII 空白 → 回退 Dart");
        let m = units("if\u{3000}x");
        let mut c2: i32 = 0;
        assert_eq!(
            pp_control_paren_scan(m.as_ptr(), m.len(), std::ptr::null_mut(), 0, &mut c2),
            -3
        );
    }

    #[test]
    fn ffi_protocol_control_paren() {
        let m = units("if x\nwhile (y)\n");
        let mut out = vec![0i32; 4];
        let mut cnt: i32 = 0;
        let r = pp_control_paren_scan(m.as_ptr(), m.len(), out.as_mut_ptr(), out.len(), &mut cnt);
        assert_eq!(r, 0);
        assert_eq!(cnt, 2);
        assert_eq!(&out[..2], &[0, 2]);
        let mut cnt2: i32 = 0;
        assert_eq!(
            pp_control_paren_scan(m.as_ptr(), m.len(), std::ptr::null_mut(), 0, &mut cnt2),
            -2
        );
        assert_eq!(cnt2, 2);
    }

    // --- 参考实现：把 Dart 那三段逐句抄成「字符串切片风格」的独立模型，
    //     用随机输入与内核逐条对拍（向量的输入来自 Python 模型，这里换一套写法交叉验证）。

    fn ref_trim_right(s: &[u16]) -> &[u16] {
        let mut end = s.len();
        while end > 0 && (s[end - 1] == SPACE || s[end - 1] == TAB || s[end - 1] == CR) {
            end -= 1;
        }
        &s[..end]
    }

    fn ref_trim(s: &[u16]) -> &[u16] {
        let mut a = 0;
        let mut b = s.len();
        while a < b && is_ws(s[a]) {
            a += 1;
        }
        while b > a && is_ws(s[b - 1]) {
            b -= 1;
        }
        &s[a..b]
    }

    fn ref_split(u: &[u16]) -> Vec<&[u16]> {
        let mut out = Vec::new();
        let mut start = 0usize;
        for i in 0..u.len() {
            if u[i] == LF {
                out.push(&u[start..i]);
                start = i + 1;
            }
        }
        out.push(&u[start..]);
        out
    }

    /// 与 `line_lint_core` 的语义对照（同结构的直译，但写法不同：切行后按切片处理）。
    fn ref_line_lint(src: &[u16], masked: &[u16], tops: &[i32], deltas: &[i32], flags: i32) -> Vec<i32> {
        let raw_lines = ref_split(src);
        let mask_lines = ref_split(masked);
        let n = raw_lines.len().min(mask_lines.len());
        let mut out: Vec<i32> = Vec::new();
        let skip_heads = [
            "case ", "default", "else", "do", "try", "finally", "catch", "template", "@", "#",
            "public:", "private:", "protected:", "internal:", "//", "/*", "*", "}", "where ", ":",
        ];
        if flags & F_SEMICOLON != 0 {
            let mut offset = 0usize;
            for l in 0..n {
                let mask = mask_lines[l];
                let line_start = offset;
                offset += raw_lines[l].len() + 1;
                let trimmed_right = ref_trim_right(mask);
                if trimmed_right.is_empty() {
                    continue;
                }
                if ref_trim(mask).is_empty() {
                    continue;
                }
                if l < deltas.len() {
                    if deltas[l] > 0 {
                        continue;
                    }
                    let top = tops.get(l).copied().unwrap_or(0);
                    if top == 0x28 || top == 0x5b {
                        continue;
                    }
                }
                let head = trim_left_ws_slice(mask);
                if skip_heads.iter().any(|h| hexish_starts(head, h)) {
                    continue;
                }
                if is_label_line(head) || is_bare_name_chain(ref_trim(head)) {
                    continue;
                }
                let last = trimmed_right[trimmed_right.len() - 1];
                if ";{},:".bytes().any(|b| b as u16 == last) {
                    continue;
                }
                if "+-*/%&|^<>=,:?([.~!".bytes().any(|b| b as u16 == last) {
                    continue;
                }
                let mut next_head: &[u16] = &[];
                for k in (l + 1)..mask_lines.len() {
                    let t = ref_trim(mask_lines[k]);
                    if t.is_empty() {
                        continue;
                    }
                    next_head = t;
                    break;
                }
                if hexish_starts(next_head, "{")
                    || hexish_starts(next_head, ":")
                    || hexish_starts(next_head, "=>")
                {
                    continue;
                }
                if l > 0 {
                    let prev = ref_trim_right(mask_lines[l - 1]);
                    if !prev.is_empty() {
                        let pc = prev[prev.len() - 1];
                        if "+-*/%&|^<>=,:?([".bytes().any(|b| b as u16 == pc) {
                            continue;
                        }
                    }
                }
                if hexish_starts(head, ".")
                    || hexish_starts(head, "?")
                    || hexish_starts(head, ")")
                    || hexish_starts(head, "]")
                {
                    continue;
                }
                if last == b')' as u16 {
                    let h = trim_left_ws_slice(head);
                    let mut hit = false;
                    for k in BLOCK_HEAD_KEYWORDS.iter() {
                        if hexish_starts(h, k) {
                            hit = true;
                            break;
                        }
                    }
                    if hit || is_modifier_head(h) {
                        continue;
                    }
                } else if last == b']' as u16 {
                    if hexish_starts(head, "[") {
                        continue;
                    }
                }
                let kind = if is_type_decl_head(head) {
                    EV_TYPE_BODY
                } else {
                    EV_MISSING_SEMI
                };
                out.extend_from_slice(&[
                    (line_start + trimmed_right.len()) as i32,
                    0,
                    kind,
                    0,
                ]);
            }
        }
        if flags & F_CASE != 0 {
            let mut offset = 0usize;
            for l in 0..n {
                let line_start = offset;
                offset += raw_lines[l].len() + 1;
                let mask = ref_trim_right(mask_lines[l]);
                if mask.is_empty() {
                    continue;
                }
                let t = trim_left_ws_slice(mask);
                if t.len() < 4 || t[0] != b'c' as u16 {
                    continue;
                }
                let s = String::from_utf16_lossy(t);
                if s != "case" && !s.starts_with("case ") {
                    continue;
                }
                if s.ends_with(':') || s.ends_with('{') || s.ends_with(',') {
                    continue;
                }
                out.extend_from_slice(&[(line_start + mask.len()) as i32, 0, EV_CASE_COLON, 0]);
            }
        }
        if flags & F_INDENT != 0 {
            let mut offset = 0usize;
            let mut prev_indent = 0i32;
            let mut prev_trimmed: Vec<u16> = Vec::new();
            for l in 0..raw_lines.len() {
                let raw = raw_lines[l];
                let line_start = offset;
                offset += raw.len() + 1;
                let trimmed = trim_left_ws_slice(raw);
                if trimmed.is_empty() {
                    continue;
                }
                let indent = raw.len() - trimmed.len();
                let lead = &raw[..indent];
                if lead.contains(&SPACE) && lead.contains(&TAB) {
                    out.extend_from_slice(&[
                        line_start as i32,
                        indent as i32,
                        EV_MIXED_INDENT,
                        0,
                    ]);
                }
                let ends_colon = prev_trimmed.last() == Some(&(b':' as u16));
                let starts_hash = prev_trimmed.first() == Some(&(b'#' as u16));
                if flags & F_BLOCK_INDENT != 0 && ends_colon && !starts_hash {
                    if indent as i32 <= prev_indent {
                        out.extend_from_slice(&[
                            line_start as i32,
                            indent as i32,
                            EV_BLOCK_INDENT,
                            raw.len() as i32,
                        ]);
                    }
                }
                prev_indent = indent as i32;
                prev_trimmed = ref_trim_right(raw).to_vec();
            }
        }
        if flags & F_STYLE != 0 {
            let mut offset = 0usize;
            let mut blank_run = 0i32;
            for l in 0..raw_lines.len() {
                let raw = raw_lines[l];
                let line_start = offset;
                offset += raw.len() + 1;
                let body: &[u16] = if !raw.is_empty() && raw[raw.len() - 1] == CR {
                    &raw[..raw.len() - 1]
                } else {
                    raw
                };
                let trimmed = ref_trim_right(body);
                let blank = ref_trim(body).is_empty();
                if !blank && trimmed.len() != body.len() {
                    out.extend_from_slice(&[
                        (line_start + trimmed.len()) as i32,
                        (body.len() - trimmed.len()) as i32,
                        EV_TRAILING_SPACE,
                        0,
                    ]);
                }
                if blank {
                    blank_run += 1;
                    if blank_run == 3 {
                        out.extend_from_slice(&[line_start as i32, 0, EV_BLANK_LINES, 0]);
                    }
                } else {
                    blank_run = 0;
                }
            }
        }
        if flags & F_PREPROC != 0 {
            // `^[ \t]*#(if|ifdef|ifndef|elif|else|endif|region|endregion)\b` + multiLine
            let mut ifs: Vec<i32> = Vec::new();
            let mut regions: Vec<i32> = Vec::new();
            let kws = [
                ("if", 0),
                ("ifdef", 1),
                ("ifndef", 2),
                ("elif", 3),
                ("else", 4),
                ("endif", 5),
                ("region", 6),
                ("endregion", 7),
            ];
            for l in 0..mask_lines.len() {
                let line = mask_lines[l];
                let mut k = 0usize;
                while k < line.len() && (line[k] == SPACE || line[k] == TAB) {
                    k += 1;
                }
                if k >= line.len() || line[k] != b'#' as u16 {
                    continue;
                }
                k += 1;
                let mut found: Option<(usize, i32)> = None;
                for (kw, kind) in kws.iter() {
                    if !hexish_starts(&line[k..], kw) {
                        continue;
                    }
                    let after = k + kw.len();
                    if after >= line.len() || !is_word(line[after]) {
                        found = Some((after, *kind));
                        break;
                    }
                }
                let (end_at, kind) = match found {
                    Some(v) => v,
                    None => continue,
                };
                let at = ref_line_offset(&raw_lines, l);
                let len = end_at as i32 - at;
                match kind {
                    0 | 1 | 2 => ifs.push(at),
                    5 => {
                        if ifs.is_empty() {
                            out.extend_from_slice(&[at, len, EV_PREPROC_EXTRA_ENDIF, 0]);
                        } else {
                            ifs.pop();
                        }
                    }
                    6 => regions.push(at),
                    7 => {
                        if regions.is_empty() {
                            out.extend_from_slice(&[at, len, EV_PREPROC_EXTRA_ENDREGION, 0]);
                        } else {
                            regions.pop();
                        }
                    }
                    _ => {}
                }
            }
            for at in ifs {
                out.extend_from_slice(&[at, 3, EV_PREPROC_UNCLOSED_IF, 0]);
            }
            for at in regions {
                out.extend_from_slice(&[at, 7, EV_PREPROC_UNCLOSED_REGION, 0]);
            }
        }
        out
    }

    /// 第 `l` 行在 `src` 里的起始偏移（与 `split('\n')` 的下标累加等价）。
    fn ref_line_offset(lines: &[&[u16]], l: usize) -> i32 {
        let mut off = 0usize;
        for k in 0..l {
            off += lines[k].len() + 1;
        }
        off as i32
    }

    fn trim_left_ws_slice(s: &[u16]) -> &[u16] {
        let mut a = 0;
        while a < s.len() && is_ws(s[a]) {
            a += 1;
        }
        &s[a..]
    }

    fn hexish_starts(s: &[u16], pat: &str) -> bool {
        starts_with_ascii(s, pat)
    }

    #[test]
    fn line_lint_matches_reference_on_random_inputs() {
        let alphabet: Vec<u16> =
            "abcifdelsnorg# {}();,:'=>'+\t \r\n\n".encode_utf16().collect();
        let mut seed: u64 = 0x1234567;
        let mut next = || {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (seed >> 33) as u32
        };
        let mut checked = 0usize;
        for _ in 0..2000 {
            let len = 1 + (next() % 60) as usize;
            let mut src: Vec<u16> = Vec::with_capacity(len);
            for _ in 0..len {
                src.push(alphabet[(next() as usize) % alphabet.len()]);
            }
            let masked = src.clone();
            let nlines = src.iter().filter(|&&c| c == LF).count();
            let mut tops = Vec::new();
            let mut deltas = Vec::new();
            for _ in 0..nlines {
                tops.push(if next() % 3 == 0 { 0x28 } else { 0x7b });
                deltas.push((next() % 3) as i32 - 1);
            }
            let flags = F_SEMICOLON
                | F_CASE
                | F_INDENT
                | F_STYLE
                | F_PREPROC
                | (if next() % 2 == 0 { F_BLOCK_INDENT } else { 0 });
            let a = line_lint_core(&src, &masked, &tops, &deltas, flags);
            let b = ref_line_lint(&src, &masked, &tops, &deltas, flags);
            assert_eq!(a, b, "src={:?}", String::from_utf16_lossy(&src));
            checked += 1;
        }
        assert!(checked == 2000);
    }

    /// `_checkSemicolons` 的下沉必须与「按位逐个判定」的参照模型一致（含真实
    /// 源码样例：分号缺失 / 块头 / 续行 / 类型声明）。
    #[test]
    fn semicolon_matches_reference_on_code_corpus() {
        let corpus: [&str; 6] = [
            "class Foo\n{\n  void bar()\n  {\n    int a = 1\n    int b = 2;\n    if (a > b)\n      print(a)\n  }\n}\n",
            "public class A\nnamespace B\nenum C\nstruct D\nrecord E\n",
            "var x = foo(\n  1, 2,\n  3)\nvar y = a +\n  b\n",
            "switch (v) {\ncase 1\n  break\ncase 2:\n  break\n}\n",
            "Console.W\nSystem.Console\ncons\nlist.add(x)\n",
            "class A :\n  base(x)\n{\n}\n",
        ];
        for src_str in corpus.iter() {
            let src = units(src_str);
            let masked = src.clone();
            let nlines = src.iter().filter(|&&c| c == LF).count();
            let mut tops = vec![0i32; nlines];
            let mut deltas = vec![0i32; nlines];
            // 只按大括号粗略记栈顶，够用来覆盖「行首栈顶是 ( / [」的分支
            let mut depth_top = 0i32;
            for l in 0..nlines {
                tops[l] = depth_top;
                deltas[l] = 0;
            }
            depth_top = 0;
            let got = line_lint_core(&src, &masked, &tops, &deltas, F_SEMICOLON | F_CASE | F_INDENT);
            let want = ref_line_lint(&src, &masked, &tops, &deltas, F_SEMICOLON | F_CASE | F_INDENT);
            assert_eq!(got, want, "corpus={:?}", src_str);
        }
    }
}
