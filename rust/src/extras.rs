//! v2 扩展内核：
//! - `pp_find_all` / `pp_multipart_split`：非重叠字节模式定位（替代 Dart 朴素 O(n·m) 扫描）
//! - `pp_json_path`：极简 JSONPath 求值，返回命中值的**原文 JSON 切片**（不建对象树）
//! - `pp_proto_dump`：protobuf wire format 盲解扁平节点流（单遍扫描，不重复判定）

// ---------------------------------------------------------------------------
// 通用：非重叠字节模式定位
// ---------------------------------------------------------------------------

/// 在 `hay` 中从 `start` 起不重叠地查找 `needle`，把位置写入 `out`。
/// 返回匹配数量；-1 = 参数非法；-2 = 输出缓冲不足。
/// （不重叠语义与 Dart `Multipart.parse` 的推进方式一致：search = idx + needle.len()）
#[no_mangle]
pub extern "C" fn pp_find_all(
    hay_ptr: *const u8,
    hay_len: usize,
    needle_ptr: *const u8,
    needle_len: usize,
    out_ptr: *mut i32,
    out_capacity: usize,
) -> i32 {
    if (hay_ptr.is_null() && hay_len > 0) || needle_ptr.is_null() || needle_len == 0 {
        return -1;
    }
    let hay: &[u8] = if hay_len == 0 { &[] } else { unsafe { std::slice::from_raw_parts(hay_ptr, hay_len) } };
    let needle = unsafe { std::slice::from_raw_parts(needle_ptr, needle_len) };
    if needle_len > hay_len {
        return 0;
    }
    let first = needle[0];
    let mut out: Vec<i32> = Vec::new();
    let mut i = 0usize;
    while i + needle_len <= hay_len {
        // 先找首字节，绝大多数位置一次比较就跳过
        let mut j = i;
        let mut found = usize::MAX;
        while j + needle_len <= hay_len {
            if hay[j] == first && &hay[j..j + needle_len] == needle {
                found = j;
                break;
            }
            j += 1;
        }
        if found == usize::MAX {
            break;
        }
        out.push(found as i32);
        i = found + needle_len;
    }
    if out.len() > out_capacity || (out_ptr.is_null() && !out.is_empty()) {
        return -2;
    }
    unsafe {
        let dst = std::slice::from_raw_parts_mut(out_ptr, out.len());
        dst.copy_from_slice(&out);
    }
    out.len() as i32
}

/// multipart boundary 分隔符定位（等价于 pp_find_all 的专用入口，语义更清晰）。
#[no_mangle]
pub extern "C" fn pp_multipart_split(
    body_ptr: *const u8,
    body_len: usize,
    boundary_ptr: *const u8,
    boundary_len: usize,
    out_ptr: *mut i32,
    out_capacity: usize,
) -> i32 {
    pp_find_all(body_ptr, body_len, boundary_ptr, boundary_len, out_ptr, out_capacity)
}

// ---------------------------------------------------------------------------
// JSONPath：不建对象树，直接给原文切片
// ---------------------------------------------------------------------------

#[inline]
fn j_skip_ws(b: &[u8], mut i: usize) -> usize {
    while i < b.len() && matches!(b[i], b' ' | b'\n' | b'\r' | b'\t') {
        i += 1;
    }
    i
}

/// `i` 指向 `"`，返回闭合引号之后的位置。
fn j_scan_string(b: &[u8], i: usize) -> Option<usize> {
    if i >= b.len() || b[i] != b'"' {
        return None;
    }
    let mut j = i + 1;
    while j < b.len() {
        let c = b[j];
        if c == b'\\' {
            j += 2;
            continue;
        }
        if c == b'"' {
            return Some(j + 1);
        }
        j += 1;
    }
    None
}

/// 从 `i` 开始扫描一个 JSON value，返回其结束位置（不含尾随空白）。
fn j_scan_value(b: &[u8], i: usize, depth: u32) -> Option<usize> {
    if depth > 512 {
        return None;
    }
    let i = j_skip_ws(b, i);
    if i >= b.len() {
        return None;
    }
    match b[i] {
        b'"' => j_scan_string(b, i),
        b'{' => {
            let mut j = j_skip_ws(b, i + 1);
            if j < b.len() && b[j] == b'}' {
                return Some(j + 1);
            }
            if j >= b.len() {
                return None;
            }
            loop {
                j = j_skip_ws(b, j);
                let ke = j_scan_string(b, j)?;
                j = j_skip_ws(b, ke);
                if j >= b.len() || b[j] != b':' {
                    return None;
                }
                j = j_skip_ws(b, j + 1);
                j = j_scan_value(b, j, depth + 1)?;
                j = j_skip_ws(b, j);
                if j >= b.len() {
                    return None;
                }
                if b[j] == b',' {
                    j += 1;
                    continue;
                }
                if b[j] == b'}' {
                    return Some(j + 1);
                }
                return None;
            }
        }
        b'[' => {
            let mut j = j_skip_ws(b, i + 1);
            if j < b.len() && b[j] == b']' {
                return Some(j + 1);
            }
            if j >= b.len() {
                return None;
            }
            loop {
                j = j_scan_value(b, j, depth + 1)?;
                j = j_skip_ws(b, j);
                if j >= b.len() {
                    return None;
                }
                if b[j] == b',' {
                    j += 1;
                    continue;
                }
                if b[j] == b']' {
                    return Some(j + 1);
                }
                return None;
            }
        }
        _ => {
            let mut j = i;
            while j < b.len() && !matches!(b[j], b',' | b'}' | b']' | b' ' | b'\n' | b'\r' | b'\t') {
                j += 1;
            }
            if j == i {
                None
            } else {
                Some(j)
            }
        }
    }
}

/// 解码 JSON 字符串（`start` 指向开头引号，`end` 指向闭合引号之后），返回 UTF-8 字节。
fn j_decode_string(b: &[u8], start: usize, end: usize) -> Vec<u8> {
    let mut out = Vec::with_capacity(end.saturating_sub(start));
    let mut i = start + 1;
    let stop = end.saturating_sub(1);
    while i < stop {
        let c = b[i];
        if c != b'\\' {
            out.push(c);
            i += 1;
            continue;
        }
        i += 1;
        if i >= stop {
            break;
        }
        let e = b[i];
        i += 1;
        match e {
            b'"' => out.push(b'"'),
            b'\\' => out.push(b'\\'),
            b'/' => out.push(b'/'),
            b'b' => out.push(0x08),
            b'f' => out.push(0x0c),
            b'n' => out.push(b'\n'),
            b'r' => out.push(b'\r'),
            b't' => out.push(b'\t'),
            b'u' => {
                let cp = j_hex4(b, i).unwrap_or(0xFFFD);
                i += 4;
                let mut ch = cp;
                // 处理代理对
                if (0xD800..0xDC00).contains(&cp) && i + 5 < stop + 1 && i + 1 < stop && b[i] == b'\\' && b[i + 1] == b'u' {
                    if let Some(lo) = j_hex4(b, i + 2) {
                        if (0xDC00..0xE000).contains(&lo) {
                            ch = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                            i += 6;
                        }
                    }
                }
                if let Some(c) = char::from_u32(ch) {
                    let mut buf = [0u8; 4];
                    out.extend_from_slice(c.encode_utf8(&mut buf).as_bytes());
                } else {
                    out.extend_from_slice("\u{FFFD}".as_bytes());
                }
            }
            other => out.push(other),
        }
    }
    out
}

fn j_hex4(b: &[u8], i: usize) -> Option<u32> {
    if i + 4 > b.len() {
        return None;
    }
    let mut v = 0u32;
    for k in 0..4 {
        let c = b[i + k];
        let d = match c {
            b'0'..=b'9' => (c - b'0') as u32,
            b'a'..=b'f' => (c - b'a' + 10) as u32,
            b'A'..=b'F' => (c - b'A' + 10) as u32,
            _ => return None,
        };
        v = (v << 4) | d;
    }
    Some(v)
}

/// 取 JSON 节点（span=(s,e)，s 指向值的首字节）的「分类」。
fn j_span_kind(b: &[u8], s: usize) -> u8 {
    if s >= b.len() {
        return 0;
    }
    match b[s] {
        b'{' => 1, // object
        b'[' => 2, // array
        _ => 0,    // scalar
    }
}

/// 枚举对象成员：返回 (key 字节, value span)。
fn j_object_members(b: &[u8], start: usize, end: usize) -> Vec<(Vec<u8>, (usize, usize))> {
    let mut out = Vec::new();
    let mut j = j_skip_ws(b, start + 1);
    if j < end && b[j] == b'}' {
        return out;
    }
    while j < end {
        j = j_skip_ws(b, j);
        let ke = match j_scan_string(b, j) {
            Some(v) => v,
            None => break,
        };
        let key = j_decode_string(b, j, ke);
        j = j_skip_ws(b, ke);
        if j >= end || b[j] != b':' {
            break;
        }
        j = j_skip_ws(b, j + 1);
        let vs = j;
        let ve = match j_scan_value(b, vs, 0) {
            Some(v) => v,
            None => break,
        };
        out.push((key, (vs, ve)));
        j = j_skip_ws(b, ve);
        if j < end && b[j] == b',' {
            j += 1;
            continue;
        }
        break;
    }
    out
}

/// 枚举数组元素 span。
fn j_array_items(b: &[u8], start: usize, end: usize) -> Vec<(usize, usize)> {
    let mut out = Vec::new();
    let mut j = j_skip_ws(b, start + 1);
    if j < end && b[j] == b']' {
        return out;
    }
    while j < end {
        let vs = j_skip_ws(b, j);
        let ve = match j_scan_value(b, vs, 0) {
            Some(v) => v,
            None => break,
        };
        out.push((vs, ve));
        j = j_skip_ws(b, ve);
        if j < end && b[j] == b',' {
            j += 1;
            continue;
        }
        break;
    }
    out
}

enum JTok {
    Wild,
    Index(i64),
    Key(Vec<u8>),
}

fn j_parse_path(p: &[u8]) -> Option<Vec<JTok>> {
    let mut i = 0usize;
    while i < p.len() && (p[i] == b'$' || p[i] == b'.') {
        i += 1;
    }
    let mut toks = Vec::new();
    while i < p.len() {
        let c = p[i];
        if c == b'.' {
            i += 1;
            continue;
        }
        if c == b'[' {
            let close = match p[i..].iter().position(|&x| x == b']') {
                Some(k) => i + k,
                // 与 Dart 一致：非法 bracket → 空结果
                None => return None,
            };
            let inner = trim_ascii(&p[i + 1..close]);
            if inner == b"*" {
                toks.push(JTok::Wild);
            } else {
                let bare: Vec<u8> = inner.iter().copied().filter(|&x| x != b'\'' && x != b'"').collect();
                match std::str::from_utf8(&bare).ok().and_then(|s| s.parse::<i64>().ok()) {
                    Some(n) => toks.push(JTok::Index(n)),
                    None => toks.push(JTok::Key(bare)),
                }
            }
            i = close + 1;
            continue;
        }
        let mut j = i;
        while j < p.len() && p[j] != b'.' && p[j] != b'[' {
            j += 1;
        }
        if j > i {
            toks.push(JTok::Key(p[i..j].to_vec()));
        }
        i = j;
    }
    Some(toks)
}

fn trim_ascii(mut s: &[u8]) -> &[u8] {
    while let Some(&f) = s.first() {
        if matches!(f, b' ' | b'\n' | b'\r' | b'\t') {
            s = &s[1..];
        } else {
            break;
        }
    }
    while let Some(&l) = s.last() {
        if matches!(l, b' ' | b'\n' | b'\r' | b'\t') {
            s = &s[..s.len() - 1];
        } else {
            break;
        }
    }
    s
}

/// 极简 JSONPath（`a.b[0].c` / `a.b[*].c` / `["k"]` / `$` 前缀可省），
/// 直接返回命中值的**原文 JSON 切片**（`[u32 LE len][UTF-8 字节]` 重复）。
///
/// 返回命中个数（≥0）；-1 = JSON 非法 / 参数非法；-2 = 输出缓冲区不足（请扩容重试）。
/// 路径语法与 Dart `McpServer._jsonPathHits` 一致；数据不可解析时返回 -1 由调用方回退。
#[no_mangle]
pub extern "C" fn pp_json_path(
    json_ptr: *const u8,
    json_len: usize,
    path_ptr: *const u8,
    path_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
) -> i32 {
    if (json_ptr.is_null() && json_len > 0) || (path_ptr.is_null() && path_len > 0) {
        return -1;
    }
    let b: &[u8] = if json_len == 0 { &[] } else { unsafe { std::slice::from_raw_parts(json_ptr, json_len) } };
    let p: &[u8] = if path_len == 0 { &[] } else { unsafe { std::slice::from_raw_parts(path_ptr, path_len) } };
    let root_start = j_skip_ws(b, 0);
    let root_end = match j_scan_value(b, root_start, 0) {
        Some(e) => e,
        None => return -1,
    };
    // 严格校验：顶层 value 之后不允许再有非空白内容（与 jsonDecode 一致）
    if j_skip_ws(b, root_end) != b.len() {
        return -1;
    }

    let toks = match j_parse_path(p) {
        Some(t) => t,
        None => return 0,
    };
    let mut cur: Vec<(usize, usize)> = vec![(root_start, root_end)];
    for t in toks.iter() {
        let mut next: Vec<(usize, usize)> = Vec::new();
        for &(s, e) in cur.iter() {
            let kind = j_span_kind(b, s);
            match t {
                JTok::Wild => {
                    if kind == 1 {
                        for (_, sp) in j_object_members(b, s, e) {
                            next.push(sp);
                        }
                    } else if kind == 2 {
                        next.extend(j_array_items(b, s, e));
                    }
                }
                JTok::Index(idx) => {
                    if kind == 2 && *idx >= 0 {
                        let items = j_array_items(b, s, e);
                        if (*idx as usize) < items.len() {
                            next.push(items[*idx as usize]);
                        }
                    }
                }
                JTok::Key(k) => {
                    if kind == 1 {
                        for (mk, sp) in j_object_members(b, s, e) {
                            if &mk == k {
                                next.push(sp);
                            }
                        }
                    }
                }
            }
        }
        cur = next;
        if cur.is_empty() {
            break;
        }
    }

    let mut total = 0usize;
    for &(s, e) in cur.iter() {
        total += 4 + (e - s);
    }
    if total > out_cap || (out_ptr.is_null() && total > 0) {
        return -2;
    }
    let mut pos = 0usize;
    for &(s, e) in cur.iter() {
        let len = (e - s) as u32;
        unsafe {
            let dst = std::slice::from_raw_parts_mut(out_ptr.add(pos), 4 + (e - s));
            dst[..4].copy_from_slice(&len.to_le_bytes());
            dst[4..].copy_from_slice(&b[s..e]);
        }
        pos += 4 + (e - s);
    }
    cur.len() as i32
}

// ---------------------------------------------------------------------------
// protobuf wire format 盲解（与 Dart GrpcDecoder.parseProto 语义等价）
// ---------------------------------------------------------------------------

const PROTO_MAX_DEPTH: usize = 6;
const PROTO_MAX_FIELDS: usize = 200;

/// 节点种类（与 Dart 侧重建设定一致）
const PK_VARINT: i32 = 0;
const PK_FIXED64: i32 = 1;
const PK_FIXED32: i32 = 2;
const PK_STRING: i32 = 3;
const PK_MESSAGE: i32 = 4;
const PK_BYTES: i32 = 5;

fn p_read_varint(b: &[u8], start: usize) -> Option<(u64, usize)> {
    let mut result: u64 = 0;
    let mut shift: u32 = 0;
    let mut i = start;
    while i < b.len() && shift < 64 {
        let byte = b[i];
        result |= ((byte & 0x7f) as u64) << shift;
        i += 1;
        if byte & 0x80 == 0 {
            return Some((result, i));
        }
        shift += 7;
    }
    None
}

/// 能干净解析的字节数；解析不动返回 -1（对应 Dart `_protoLength`）。
fn p_proto_length(b: &[u8]) -> i64 {
    let mut i = 0usize;
    let mut guard = 0usize;
    while i < b.len() {
        if guard > PROTO_MAX_FIELDS {
            return -1;
        }
        guard += 1;
        let tag = match p_read_varint(b, i) {
            Some(v) => v,
            None => return -1,
        };
        i = tag.1;
        let number = tag.0 >> 3;
        let wire = tag.0 & 0x7;
        if number == 0 {
            return -1;
        }
        match wire {
            0 => {
                let v = match p_read_varint(b, i) {
                    Some(v) => v,
                    None => return -1,
                };
                i = v.1;
            }
            1 => i += 8,
            2 => {
                let len = match p_read_varint(b, i) {
                    Some(v) => v,
                    None => return -1,
                };
                i = len.1;
                let size = len.0 as usize;
                if size as u64 > usize::MAX as u64 {
                    return -1;
                }
                i = i.saturating_add(size);
            }
            5 => i += 4,
            _ => return -1,
        }
        if i > b.len() {
            return -1;
        }
    }
    i as i64
}

fn p_consumes_all(b: &[u8]) -> bool {
    p_proto_length(b) == b.len() as i64
}

fn p_as_text(b: &[u8]) -> bool {
    if b.is_empty() {
        return false;
    }
    let s = match std::str::from_utf8(b) {
        Ok(s) => s,
        Err(_) => return false,
    };
    if s.is_empty() {
        return false;
    }
    let mut printable = 0usize;
    let mut total = 0usize;
    for ch in s.chars() {
        total += 1;
        let c = ch as u32;
        if c == 0x09 || c == 0x0A || c == 0x0D || (c >= 0x20 && c != 0x7F) {
            printable += 1;
        }
    }
    printable * 10 >= total * 9
}

type PNode = [i32; 6]; // depth, field_lo, field_hi, wire|kind<<4, lo, hi

/// 写一个节点：字段号按 64 位位模式拆成两半（与 Dart `tag.value >> 3` 的算术右移位模式一致），
/// wire_type 与 kind 打包进一个 i32（wire 占低 4 位、kind 占高位）。
fn push_node(out: &mut Vec<PNode>, depth: usize, number: i64, wire: i32, kind: i32, lo: i32, hi: i32) {
    out.push([
        depth as i32,
        number as i32,
        (number >> 32) as i32,
        wire | (kind << 4),
        lo,
        hi,
    ]);
}

/// 递归导出一个消息的节点流；`depth` 对应 Dart parseProto 的 depth 参数。
fn p_dump(b: &[u8], base: usize, depth: usize, out: &mut Vec<PNode>) {
    if b.is_empty() || depth > PROTO_MAX_DEPTH {
        return;
    }
    let mut i = 0usize;
    let mut count = 0usize;
    while i < b.len() && count < PROTO_MAX_FIELDS {
        let tag = match p_read_varint(b, i) {
            Some(v) => v,
            None => break,
        };
        i = tag.1;
        // 与 Dart int（64 位有符号）`tag.value >> 3` 的位模式保持一致
        let number = ((tag.0 as i64) >> 3) as i64;
        let wire = (tag.0 & 0x7) as i32;
        if number == 0 {
            break;
        }
        match wire {
            0 => {
                let v = match p_read_varint(b, i) {
                    Some(v) => v,
                    None => return,
                };
                i = v.1;
                push_node(out, depth, number, wire, PK_VARINT, v.0 as i32, (v.0 >> 32) as i32);
                count += 1;
            }
            1 => {
                if i + 8 > b.len() {
                    return;
                }
                let mut arr = [0u8; 8];
                arr.copy_from_slice(&b[i..i + 8]);
                let v = u64::from_le_bytes(arr);
                i += 8;
                push_node(out, depth, number, wire, PK_FIXED64, v as i32, (v >> 32) as i32);
                count += 1;
            }
            2 => {
                let len = match p_read_varint(b, i) {
                    Some(v) => v,
                    None => return,
                };
                i = len.1;
                let size = len.0;
                if size > (b.len() - i) as u64 {
                    return;
                }
                let size = size as usize;
                let sub = &b[i..i + size];
                i += size;
                p_emit_length_delimited(base, depth, number, sub, out);
                count += 1;
            }
            5 => {
                if i + 4 > b.len() {
                    return;
                }
                let v = u32::from_le_bytes([b[i], b[i + 1], b[i + 2], b[i + 3]]);
                i += 4;
                push_node(out, depth, number, wire, PK_FIXED32, v as i32, 0);
                count += 1;
            }
            _ => return,
        }
    }
}

/// length-delimited 判定：可打印文本 → 嵌套消息（严格吃完整段）→ 原始字节。
fn p_emit_length_delimited(base: usize, depth: usize, number: i64, b: &[u8], out: &mut Vec<PNode>) {
    if b.is_empty() {
        push_node(out, depth, number, 2, PK_MESSAGE, 0, 0);
        return;
    }
    if p_as_text(b) {
        let off = (b.as_ptr() as usize).wrapping_sub(base) as i32;
        push_node(out, depth, number, 2, PK_STRING, off, b.len() as i32);
        return;
    }
    if depth < PROTO_MAX_DEPTH {
        let mut nested: Vec<PNode> = Vec::new();
        p_dump(b, base, depth + 1, &mut nested);
        if !nested.is_empty() && p_consumes_all(b) {
            push_node(out, depth, number, 2, PK_MESSAGE, 0, 0);
            out.extend(nested);
            return;
        }
    }
    let off = (b.as_ptr() as usize).wrapping_sub(base) as i32;
    push_node(out, depth, number, 2, PK_BYTES, off, b.len() as i32);
}

/// protobuf 盲解：输出扁平节点流，每节点 6 个 i32：
/// `[depth, field_lo, field_hi, wire|(kind<<4), lo, hi]`（field 号拆两半以容纳 64 位位模式）。
/// - kind: 0=varint（lo/hi 拼 u64）、1=fixed64（lo/hi）、2=fixed32（lo）、
///   3=string（lo=相对调用方 data 的偏移，hi=长度）、4=message（lo=hi=0）、5=bytes（lo/hi 为相对调用方 data 的偏移与长度）
/// - 返回节点数（≥0）；-1 = 参数非法；-2 = 输出容量不足（out_capacity 以**节点数**计）。
#[no_mangle]
pub extern "C" fn pp_proto_dump(
    data_ptr: *const u8,
    data_len: usize,
    start_depth: i32,
    out_ptr: *mut i32,
    out_nodes_capacity: usize,
) -> i32 {
    if (data_ptr.is_null() && data_len > 0) || start_depth < 0 {
        return -1;
    }
    let b: &[u8] = if data_len == 0 { &[] } else { unsafe { std::slice::from_raw_parts(data_ptr, data_len) } };
    let mut nodes: Vec<PNode> = Vec::new();
    p_dump(b, b.as_ptr() as usize, start_depth as usize, &mut nodes);
    if nodes.len() > out_nodes_capacity || (out_ptr.is_null() && !nodes.is_empty()) {
        return -2;
    }
    unsafe {
        let dst = std::slice::from_raw_parts_mut(out_ptr, nodes.len() * 6);
        for (idx, n) in nodes.iter().enumerate() {
            for k in 0..6 {
                dst[idx * 6 + k] = n[k];
            }
        }
    }
    nodes.len() as i32
}

#[cfg(test)]
mod tests {
    use super::*;

    fn find_all(hay: &[u8], needle: &[u8], cap: usize) -> (i32, Vec<i32>) {
        let mut out = vec![-1i32; cap];
        let n = pp_find_all(hay.as_ptr(), hay.len(), needle.as_ptr(), needle.len(), out.as_mut_ptr(), cap);
        if n >= 0 {
            out.truncate(n as usize);
        }
        (n, out)
    }

    #[test]
    fn find_all_non_overlapping() {
        assert_eq!(find_all(b"aaaa", b"aa", 8), (2, vec![0, 2]));
        assert_eq!(find_all(b"xx--b--yy", b"--b", 8), (1, vec![2]));
        assert_eq!(find_all(b"abc", b"zz", 8), (0, vec![]));
        assert_eq!(find_all(b"", b"a", 8), (0, vec![]));
        assert_eq!(find_all(b"abc", b"", 8).0, -1);
        assert_eq!(find_all(b"aaaa", b"aa", 1).0, -2);
        // 与 Multipart.parse 的推进一致（不重叠）
        assert_eq!(find_all(b"----b----b--", b"----b", 8), (2, vec![0, 5]));
    }

    fn json_path(json: &str, path: &str, cap: usize) -> (i32, Vec<String>) {
        let mut out = vec![0u8; cap];
        let n = pp_json_path(
            json.as_ptr(), json.len(), path.as_ptr(), path.len(), out.as_mut_ptr(), cap,
        );
        let mut hits = Vec::new();
        if n >= 0 {
            let mut pos = 0usize;
            for _ in 0..n {
                let len = u32::from_le_bytes(out[pos..pos + 4].try_into().unwrap()) as usize;
                pos += 4;
                hits.push(String::from_utf8(out[pos..pos + len].to_vec()).unwrap());
                pos += len;
            }
        }
        (n, hits)
    }

    #[test]
    fn json_path_basic_and_advanced() {
        let j = r#"{"a":{"b":[1,2,{"c":"x"}]},"d\"q":true,"arr":[{"k":10},{"k":20}]}"#;
        assert_eq!(json_path(j, "", 4096), (1, vec![j.to_string()]));
        assert_eq!(json_path(j, "$", 4096), (1, vec![j.to_string()]));
        assert_eq!(json_path(j, "a.b[1]", 4096), (1, vec!["2".to_string()]));
        assert_eq!(json_path(j, "a.b[2].c", 4096), (1, vec!["\"x\"".to_string()]));
        assert_eq!(json_path(j, "a.b[*]", 4096), (3, vec!["1".to_string(), "2".to_string(), r#"{"c":"x"}"#.to_string()]));
        assert_eq!(json_path(j, r#"d"q"#, 4096), (1, vec!["true".to_string()]));
        assert_eq!(json_path(j, r#"zzz"q"#, 4096), (0, vec![]));
        // 路径方括号只去引号、不做反斜杠反转义（与 Dart 语义一致）
        assert_eq!(json_path(j, r#"["d\"q"]"#, 4096), (0, vec![]));
        assert_eq!(json_path(j, "arr[*].k", 4096), (2, vec!["10".to_string(), "20".to_string()]));
        assert_eq!(json_path(j, "arr[5]", 4096), (0, vec![]));
        assert_eq!(json_path(j, "missing", 4096), (0, vec![]));
        assert_eq!(json_path(j, "a.b[", 4096).0, 0);
        assert_eq!(json_path("{bad", "a", 4096).0, -1);
        assert_eq!(json_path("{} x", "a", 4096).0, -1);
        assert_eq!(json_path(j, "a.b[*]", 3).0, -2);
        // 转义与代理对
        let j2 = r#"{"k":"\u4e2d\u6587","p":"\ud83d\ude00","n":-1.5e3}"#;
        assert_eq!(json_path(j2, r#"["k"]"#, 128), (1, vec!["\"\\u4e2d\\u6587\"".to_string()]));
        assert_eq!(json_path(j2, "n", 128), (1, vec!["-1.5e3".to_string()]));
    }

    fn proto_dump(data: &[u8], depth: i32, cap: usize) -> (i32, Vec<[i32; 6]>) {
        let mut out = vec![0i32; cap * 6];
        let n = pp_proto_dump(data.as_ptr(), data.len(), depth, out.as_mut_ptr(), cap);
        let mut nodes = Vec::new();
        if n > 0 {
            for k in 0..n as usize {
                nodes.push([out[k * 6], out[k * 6 + 1], out[k * 6 + 2], out[k * 6 + 3], out[k * 6 + 4], out[k * 6 + 5]]);
            }
        }
        (n, nodes)
    }

    fn varint(mut v: u64) -> Vec<u8> {
        let mut o = Vec::new();
        loop {
            let b = (v & 0x7f) as u8;
            v >>= 7;
            if v == 0 {
                o.push(b);
                break;
            }
            o.push(b | 0x80);
        }
        o
    }

    #[test]
    fn proto_dump_fields_and_nesting() {
        // field 1 varint=150, field 2 string="hi", field 3 nested{4:7}, field 5 fixed32
        let mut buf = Vec::new();
        buf.extend(varint((1 << 3) | 0));
        buf.extend(varint(150));
        buf.extend(varint((2 << 3) | 2));
        buf.extend(varint(2));
        buf.extend_from_slice(b"hi");
        let mut nested = Vec::new();
        nested.extend(varint((4 << 3) | 0));
        nested.extend(varint(7));
        buf.extend(varint((3 << 3) | 2));
        buf.extend(varint(nested.len() as u64));
        buf.extend_from_slice(&nested);
        buf.extend(varint((5 << 3) | 5));
        buf.extend_from_slice(&0x01020304u32.to_le_bytes());

        let (n, nodes) = proto_dump(&buf, 0, 32);
        assert_eq!(n, 5, "{:?}", nodes);
        let wire_kind = |w: i32, k: i32| w | (k << 4);
        assert_eq!(nodes[0][0], 0);
        assert_eq!(nodes[0][1], 1);
        assert_eq!(nodes[0][3], wire_kind(0, PK_VARINT));
        assert_eq!(nodes[0][4], 150);
        assert_eq!(nodes[1][1], 2);
        assert_eq!(nodes[1][3], wire_kind(2, PK_STRING));
        assert_eq!(nodes[1][4], 5); // offset of "hi" in buf
        assert_eq!(nodes[1][5], 2);
        assert_eq!(nodes[2][1], 3);
        assert_eq!(nodes[2][3], wire_kind(2, PK_MESSAGE));
        assert_eq!(nodes[3][0], 1);
        assert_eq!(nodes[3][1], 4);
        assert_eq!(nodes[3][3], wire_kind(0, PK_VARINT));
        assert_eq!(nodes[3][4], 7);
        assert_eq!(nodes[4][1], 5);
        assert_eq!(nodes[4][3], wire_kind(5, PK_FIXED32));
        assert_eq!(nodes[4][4], 0x01020304u32 as i32);

        // bytes：非文本且不能干净解析
        let raw = [0xffu8, 0x00, 0x01, 0x02];
        let mut buf2 = Vec::new();
        buf2.extend(varint((9 << 3) | 2));
        buf2.extend(varint(raw.len() as u64));
        buf2.extend_from_slice(&raw);
        let (_, nodes2) = proto_dump(&buf2, 0, 8);
        assert_eq!(nodes2[0][1], 9);
        assert_eq!(nodes2[0][3], wire_kind(2, PK_BYTES));
        let off = nodes2[0][4] as usize;
        let len = nodes2[0][5] as usize;
        assert_eq!(&buf2[off..off + len], &raw[..]);

        // 截断：读完的字段保留，坏字段丢弃
        let mut cut = buf.clone();
        cut.truncate(cut.len() - 3);
        let (n3, nodes3) = proto_dump(&cut, 0, 32);
        assert!(n3 >= 3);
        assert_eq!(nodes3[2][3] >> 4, PK_MESSAGE);
        assert_eq!(nodes3[3][4], 7);
    }
}
