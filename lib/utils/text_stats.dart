/// 文本统计（行数 / 词数 / 字符数 / 字节数，外加换行与缩进这类结构信息）。
///
/// 三条热路径（`utf8LengthOfRange`、`TextStats.of`、`TextStructure.of`）都有 Rust 内核
/// （`rust/src/textstats.rs` 的 `pp_utf8_len` / `pp_text_stats` / `pp_text_structure`），
/// 语义与这里的 Dart 实现逐位一致，内核不可用时自动回退 Dart。
library;

import 'package:proxypin/native/rust_diff.dart';

/// 一段文本的统计结果（Notepad++ 的「文档摘要」、VS Code 的 Word Count）。
class TextStats {
  const TextStats({
    this.lines = 0,
    this.words = 0,
    this.chars = 0,
    this.charsNoSpace = 0,
    this.bytes = 0,
    this.maxLineLength = 0,
    this.longestLine = 0,
    this.paragraphs = 0,
  });

  /// 行数。末尾那个换行不算「多一行」（和编辑器状态栏口径一致）。
  final int lines;

  /// 空白分隔的「词」数。
  ///
  /// 中文一长串会被算成 1 个词 —— 想要「字数」看 [charsNoSpace]，它更接近
  /// 中文写作里的字数。
  final int words;

  /// 字符数（含空白和换行）。
  final int chars;

  /// 字符数（不含空白和换行）。
  final int charsNoSpace;

  /// UTF-8 字节数（存盘时大概多大）。
  final int bytes;

  /// 最长一行的字符数。
  final int maxLineLength;

  /// 最长那一行的行号（1 开始）。
  final int longestLine;

  /// 段落数（连续非空行算一段）。
  final int paragraphs;

  /// 统计整段文本。
  static TextStats of(String text) {
    if (text.isEmpty) return const TextStats();
    // Rust 内核（与下面的 Dart 扫描逐位一致，`textstats.rs` 单测里用 264 条向量钉死）；
    // 大文档（几 MB）上省掉的是逐码元的分支判定。失败就回退下面的实现。
    final native = RustDiff.textStats(text, 0, text.length);
    if (native != null) return _fromNative(native);
    var lines = 1;
    var words = 0;
    var charsNoSpace = 0;
    var maxLineLength = 0;
    var longestLine = 1;
    var paragraphs = 0;
    var bytes = 0;
    var lineLength = 0;
    var line = 1;
    var inWord = false;
    var inParagraph = false;
    // 当前这一行是否已经有非空白字符 —— 段落只在**空行**处断开，
    // 换行本身不是段落边界（否则「a\nb」会被算成两段）。
    var lineHasContent = false;

    for (var i = 0; i < text.length; i++) {
      final c = text.codeUnitAt(i);
      // UTF-8 字节数直接按码元累加，避免为了统计体积再 utf8.encode 整篇复制一份
      if (c < 0x80) {
        bytes += 1;
      } else if (c < 0x800) {
        bytes += 2;
      } else if (c >= 0xD800 &&
          c <= 0xDBFF &&
          i + 1 < text.length &&
          (text.codeUnitAt(i + 1) & 0xFC00) == 0xDC00) {
        bytes += 4;
      } else if (c >= 0xDC00 &&
          c <= 0xDFFF &&
          i > 0 &&
          (text.codeUnitAt(i - 1) & 0xFC00) == 0xD800) {
        // 已随高代理按 4 字节计过
      } else {
        bytes += 3;
      }
      if (c == 10) {
        if (lineLength > maxLineLength) {
          maxLineLength = lineLength;
          longestLine = line;
        }
        line++;
        lineLength = 0;
        inWord = false;
        if (!lineHasContent) inParagraph = false;
        lineHasContent = false;
        // 末尾的换行不算新的一行。
        if (i != text.length - 1) lines++;
        continue;
      }
      if (c == 13) continue; // \r\n 里的 \r 不算内容
      lineLength++;
      final space = c == 32 || c == 9;
      if (space) {
        inWord = false;
      } else {
        charsNoSpace++;
        lineHasContent = true;
        if (!inWord) {
          words++;
          inWord = true;
        }
        if (!inParagraph) {
          paragraphs++;
          inParagraph = true;
        }
      }
    }
    if (lineLength > maxLineLength) {
      maxLineLength = lineLength;
      longestLine = line;
    }
    return TextStats(
      lines: lines,
      words: words,
      chars: text.length,
      charsNoSpace: charsNoSpace,
      bytes: bytes,
      maxLineLength: maxLineLength,
      longestLine: longestLine,
      paragraphs: paragraphs,
    );
  }

  /// 内核返回的 8 项 → [TextStats]。
  static TextStats _fromNative(List<int> v) => TextStats(
        lines: v[0],
        words: v[1],
        chars: v[2],
        charsNoSpace: v[3],
        bytes: v[4],
        maxLineLength: v[5],
        longestLine: v[6],
        paragraphs: v[7],
      );

  /// 统计 [start, end) 这一段（越界会 clamp，反过来传也行）。
  static TextStats ofRange(String text, int start, int end) {
    if (text.isEmpty) return const TextStats();
    var a = start.clamp(0, text.length);
    var b = end.clamp(0, text.length);
    if (a > b) {
      final t = a;
      a = b;
      b = t;
    }
    if (a == b) return const TextStats();
    // 区间直接扫，不再 substring 复制一份（选中半个 10 MB 文档时那是白拷贝 9 MB）。
    final native = RustDiff.textStats(text, a, b);
    if (native != null) return _fromNative(native);
    return of(text.substring(a, b));
  }

  bool get isEmpty => chars == 0;

  /// 人性化的体积。
  static String formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  /// 带千分位的数字（`1234567` → `1,234,567`）。
  ///
  /// 统计面板上一眼看得出量级，比数一串数字省事。
  static String formatCount(int value) {
    final text = value.toString();
    if (text.length <= 3) return text;
    final out = StringBuffer();
    for (var i = 0; i < text.length; i++) {
      if (i > 0 && (text.length - i) % 3 == 0) out.write(',');
      out.write(text[i]);
    }
    return out.toString();
  }

  /// MCP 的 `text_stats` 用：把统计摊平成 JSON。
  Map<String, dynamic> toJson() => {
        'lines': lines,
        'words': words,
        'chars': chars,
        'chars_no_space': charsNoSpace,
        'bytes_utf8': bytes,
        'longest_line': {'line': longestLine, 'length': maxLineLength},
        'paragraphs': paragraphs,
      };
}


/// 换行符 / 空白行 / 缩进这类「结构」信息。
///
/// 与 [TextStats] 分开的理由：[TextStats.of] 已经在算词数、段落这类需要逐字符
/// 走状态的指标，硬塞进去容易改坏它；而大多数调用方（文档摘要）并不关心
/// 「换行符是 LF 还是 CRLF」。这个类是给「排查/校验」场景用的 —— MCP 的
/// `text_stats` 与状态栏。
class TextStructure {
  const TextStructure({
    this.blankLines = 0,
    this.trailingBlankLines = 0,
    this.linesWithTrailingWhitespace = 0,
    this.maxIndent = 0,
    this.hasTabIndent = false,
    this.newline = 'none',
    this.lfCount = 0,
    this.crlfCount = 0,
    this.crCount = 0,
  });

  /// 空行（空串或只有空白字符）。
  final int blankLines;

  /// 末尾连续空行数。
  final int trailingBlankLines;

  /// 行尾带空白（空格 / 制表符）的行数。
  final int linesWithTrailingWhitespace;

  /// 最大行首缩进（字符数，Tab 记 1）。
  final int maxIndent;

  /// 是否出现过 Tab 缩进。
  final bool hasTabIndent;

  /// 换行符风格：`none` / `lf` / `crlf` / `cr` / `mixed`。
  final String newline;

  final int lfCount;
  final int crlfCount;
  final int crCount;

  /// 单遍扫描。不建中间行数组（`split('\n')` 会把大文本拆成几十万个字符串）。
  static TextStructure of(String text) {
    final native = RustDiff.textStructure(text);
    if (native != null) {
      return TextStructure(
        blankLines: native[0],
        trailingBlankLines: native[1],
        linesWithTrailingWhitespace: native[2],
        maxIndent: native[3],
        hasTabIndent: native[4] != 0,
        lfCount: native[5],
        crlfCount: native[6],
        crCount: native[7],
        newline: switch (native[8]) {
          1 => 'lf',
          2 => 'crlf',
          3 => 'cr',
          4 => 'mixed',
          _ => 'none',
        },
      );
    }
    final len = text.length;
    var lines = 0;
    var blanks = 0;
    var trailingWs = 0;
    var lastContentLine = 0;
    var maxIndent = 0;
    var tabIndent = false;

    var crlf = 0, lf = 0, cr = 0;
    var pendingCr = false;

    var indent = 0;
    var started = false;
    var lastNonSpace = -1;
    var lineLen = 0;

    void endLine() {
      lines++;
      if (lastNonSpace < 0) {
        blanks++;
      } else {
        lastContentLine = lines;
        if (lastNonSpace < lineLen) trailingWs++;
      }
      if (indent > maxIndent) maxIndent = indent;
      indent = 0;
      started = false;
      lastNonSpace = -1;
      lineLen = 0;
    }

    for (var i = 0; i < len; i++) {
      final c = text.codeUnitAt(i);
      if (c == 13) {
        pendingCr = true;
        continue;
      }
      if (c == 10) {
        if (pendingCr) {
          crlf++;
          pendingCr = false;
        } else {
          lf++;
        }
        endLine();
        continue;
      }
      if (pendingCr) {
        cr++;
        pendingCr = false;
      }
      lineLen++;
      final space = c == 32 || c == 9;
      if (space) {
        if (!started) {
          indent++;
          if (c == 9) tabIndent = true;
        }
      } else {
        started = true;
        lastNonSpace = lineLen;
      }
    }
    if (pendingCr) cr++;
    // 末尾换行不额外算一行（与 [TextStats.of] 口径一致）。
    if (len > 0 && text.codeUnitAt(len - 1) != 10) endLine();

    final kinds = (crlf > 0 ? 1 : 0) + (lf > 0 ? 1 : 0) + (cr > 0 ? 1 : 0);
    final newline = kinds == 0
        ? 'none'
        : kinds > 1
            ? 'mixed'
            : (crlf > 0 ? 'crlf' : (cr > 0 ? 'cr' : 'lf'));

    return TextStructure(
      blankLines: blanks,
      trailingBlankLines: lines - lastContentLine,
      linesWithTrailingWhitespace: trailingWs,
      maxIndent: maxIndent,
      hasTabIndent: tabIndent,
      newline: newline,
      lfCount: lf,
      crlfCount: crlf,
      crCount: cr,
    );
  }

  Map<String, dynamic> toJson() => {
        'blank_lines': blankLines,
        'trailing_blank_lines': trailingBlankLines,
        'lines_with_trailing_whitespace': linesWithTrailingWhitespace,
        'max_indent': maxIndent,
        'has_tab_indent': hasTabIndent,
        'newline': newline,
        'newline_counts': {'lf': lfCount, 'crlf': crlfCount, 'cr': crCount},
      };
}

/// 整段文本的 UTF-8 字节数（只数长度，不分配 `Uint8List`）。
///
/// 状态栏每次选区变化都要算一次，不能为了一个数字产生垃圾。
int utf8LengthOf(String text) => utf8LengthOfRange(text, 0, text.length);

/// `[start, end)` 区间的 UTF-8 字节数（选区统计用，越界自动收敛）。
int utf8LengthOfRange(String text, int start, int end) {
  var a = start < 0 ? 0 : start;
  var b = end > text.length ? text.length : end;
  if (a > b) {
    final t = a;
    a = b;
    b = t;
  }
  // 状态栏每次选区变化都要算一次（选区可能很长），走内核：一趟 u16 扫描、零分配。
  final native = RustDiff.utf8Length(text, a, b);
  if (native != null) return native;
  var bytes = 0;
  for (var i = a; i < b; i++) {
    final c = text.codeUnitAt(i);
    if (c < 0x80) {
      bytes += 1;
    } else if (c < 0x800) {
      bytes += 2;
    } else if (c >= 0xD800 && c <= 0xDBFF) {
      // 合法的高位代理后面跟低位代理，合起来 4 字节；孤立代理编码成 U+FFFD（3 字节）
      if (i + 1 < b) {
        final d = text.codeUnitAt(i + 1);
        if (d >= 0xDC00 && d <= 0xDFFF) {
          bytes += 4;
          i++;
        } else {
          bytes += 3;
        }
      } else {
        bytes += 3;
      }
    } else {
      bytes += 3;
    }
  }
  return bytes;
}
