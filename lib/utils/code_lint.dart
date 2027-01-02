/*
 * Copyright 2026 Hongen Wang All rights reserved.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      https://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

// 多语言语法检查（静态、零依赖、纯 Dart）。
//
// 设计要点
// 1. **按语言画像分派**，不按语言各写一套：画像（LintProfile）从 lang_meta 的语言族
//    推导出「注释语法 / 字符串语法 / 要不要分号 / 是否缩进敏感 / 块怎么闭合」，
//    190+ 种语言自动落族；新增语言只要落进某个族就有检查能力。
// 2. **宁可漏报，不可误报**。每条规则都为真实代码里的合法写法留了豁免：字符串与
//    注释里的括号、C 预处理行、VB 的单行 If、C++ 的 if (auto x = f())、Rust 的
//    生命周期 'a、C# 的逐字字符串 @"..."、JS 的正则字面量……见各规则注释。
// 3. **不只查大括号语言**：bash / lua / ruby / matlab / pascal / vb / fortran / ada
//    这类用 end 收尾的语言走「块关键字配对」；HTML 走标签配平；Markdown 查代码围栏；
//    ini/properties 查行格式；YAML 查 tab 缩进；Makefile 查命令行是否用了 tab。
// 4. 消息中英双语：check(chinese: ...)，非中文用户看到英文而不是中文。
library;

import 'dart:convert';

import 'package:proxypin/native/rust_diff.dart';
import 'package:proxypin/utils/code_keywords.dart';
import 'package:proxypin/utils/lang_meta.dart';
import 'package:xml/xml.dart';

/// 诊断严重程度。
enum LintSeverity { error, warning, info }

/// 一条诊断。
class LintDiagnostic {
  /// 1 开始的行号。
  final int line;

  /// 1 开始的列号。
  final int column;

  /// 在全文里的字符偏移。
  final int start;

  /// 命中的字符数（可为 0，表示「在某处插入」）。
  final int length;

  final LintSeverity severity;

  /// 规则标识（unclosed-string / extra-bracket / missing-semicolon / case-mismatch …）。
  final String code;

  final String message;

  /// 人能读的修法说明。
  final String? suggestion;

  /// 一键修复时替换 [start, start+length) 的文本；null 表示不可自动修。
  final String? replacement;

  const LintDiagnostic({
    required this.line,
    required this.column,
    required this.start,
    required this.length,
    required this.severity,
    required this.code,
    required this.message,
    this.suggestion,
    this.replacement,
  });

  bool get fixable => replacement != null;

  @override
  String toString() => 'line $line:$column ${severity.name} [$code] $message';
}

/// 一次检查的结果。
class LintReport {
  final List<LintDiagnostic> diagnostics;
  final LintProfile profile;
  final String language;

  /// 文本过大，已跳过检查。
  final bool skipped;

  const LintReport({
    required this.diagnostics,
    required this.profile,
    required this.language,
    this.skipped = false,
  });

  static const LintReport empty = LintReport(
    diagnostics: <LintDiagnostic>[],
    profile: LintProfile(),
    language: '',
  );

  int get errorCount => diagnostics.where((d) => d.severity == LintSeverity.error).length;

  int get warningCount => diagnostics.where((d) => d.severity == LintSeverity.warning).length;

  int get infoCount => diagnostics.where((d) => d.severity == LintSeverity.info).length;

  bool get isEmpty => diagnostics.isEmpty;

  /// 可自动修复的诊断数。
  int get fixableCount => diagnostics.where((d) => d.fixable).length;

  LintSeverity? get worst {
    if (errorCount > 0) return LintSeverity.error;
    if (warningCount > 0) return LintSeverity.warning;
    if (infoCount > 0) return LintSeverity.info;
    return null;
  }

  /// 只要某一级别的诊断（UI 过滤用）。
  LintReport filter(Set<LintSeverity> levels) => LintReport(
        diagnostics: diagnostics.where((d) => levels.contains(d.severity)).toList(growable: false),
        profile: profile,
        language: language,
        skipped: skipped,
      );
}

/// 语言画像：决定「这个语言怎么识别字符串 / 注释 / 块 / 语句结束」。
class LintProfile {
  /// 语言 key（小写，re_highlight 的标识），用于语言专属规则。
  final String key;

  /// XML / HTML 这类标记语言。
  final bool markup;

  /// 严格标记：走 XML 解析器（xml / svg / xhtml）。
  final bool strictMarkup;

  /// HTML 家族：只做标签配平（不做括号/分号）。
  final bool htmlTags;

  /// 完全不做语法扫描（纯文本、Markdown 正文、HTTP 报文等）。
  final bool skipAll;

  /// 是「编程语言」而不是数据格式 / 标记语言 / 配置文件 / 纯文本。
  ///
  /// 控制台只对编程语言开放：JSON、YAML、Markdown、纯文本这些没有「运行时」概念，
  /// 给一个能算表达式的控制台只会让人困惑。
  final bool programming;

  /// 只看代码围栏（Markdown）。
  final bool fenceCheck;

  /// JSON（走严格解析器）。
  final bool json;

  /// 缩进敏感（Python / YAML / Ruby…）。
  final bool indented;

  /// 「冒号结尾必须缩进」的语言（Python / Ruby / Julia）。
  final bool blockIndent;

  /// 语句必须以分号结束。
  final bool semicolons;

  /// 大小写敏感（SQL / VB / Pascal / Fortran / Ada 不敏感，跳过大小写纠错）。
  final bool caseSensitive;

  /// 支持三引号字符串（Python / Kotlin / Swift…）。
  final bool tripleQuote;

  /// Rust：单引号可能是生命周期标记（'a），不是字符串。
  final bool rustApostrophe;

  /// C#：支持逐字字符串 @"..." 与原始字符串 """..."""。
  final bool atVerbatim;

  /// JS / TS：支持正则字面量 /.../。
  final bool jsRegex;

  /// CSS 家族：块内声明需要分号。
  final bool cssDecls;

  /// ini / properties / toml：每行必须是 key = value 或 [section]。
  final bool iniLike;

  /// YAML：禁止 tab 缩进。
  final bool yamlLike;

  /// Makefile：命令行必须用 tab。
  final bool makefileLike;

  /// `#` 行注释。
  final bool hashComment;

  /// `--` 行注释（SQL / Lua / Haskell）。
  final bool sqlComment;

  /// `//` 行注释（C 家族）。
  final bool slashComment;

  /// 块注释定界符（C 家族 `/* */`、标记语言 `<!-- -->`）。
  final (String, String)? blockComment;

  /// 供 UI 展示的规则标签（技术词，不翻译）。
  final List<String> traits;

  const LintProfile({
    this.key = '',
    this.markup = false,
    this.strictMarkup = false,
    this.htmlTags = false,
    this.skipAll = false,
    this.programming = false,
    this.fenceCheck = false,
    this.json = false,
    this.indented = false,
    this.blockIndent = false,
    this.semicolons = false,
    this.caseSensitive = true,
    this.tripleQuote = false,
    this.rustApostrophe = false,
    this.atVerbatim = false,
    this.jsRegex = false,
    this.cssDecls = false,
    this.iniLike = false,
    this.yamlLike = false,
    this.makefileLike = false,
    this.hashComment = false,
    this.sqlComment = false,
    this.slashComment = false,
    this.blockComment,
    this.traits = const <String>[],
  });
}

/// 语法检查入口。
class CodeLint {
  /// 超过这个字符数就不检查（避免在 UI 线程上卡死）。
  static const int maxCheckLength = 2 * 1024 * 1024;

  /// 按语言名 / 语言 key 推导画像。
  static LintProfile profileOf(String langLabel, String? langKey) {
    final key = (langKey ?? '').toLowerCase();
    final label = langLabel.toLowerCase();
    final family = langFamilyOf(key: key.isEmpty ? null : key, label: langLabel);
    bool oneOf(List<String> list) => list.contains(key);

    final json = key == 'json' || label == 'json';
    final htmlTags = oneOf(['html', 'htm', 'vue', 'svelte']) ||
        (key.isEmpty && (label.contains('html') || label.contains('vue')));
    final strictMarkup = oneOf(['xml', 'svg', 'xhtml']) || (key.isEmpty && label.contains('xml'));
    final fenceCheck = oneOf(['markdown', 'md']) || label.contains('markdown');
    final plain = oneOf(['plaintext', 'text', 'log', 'diff', 'http', 'csv']) ||
        label == 'plain text' ||
        label.contains('plain');
    final skipAll = fenceCheck || plain;
    final markup = htmlTags || strictMarkup;

    final indented = oneOf([
          'python', 'yaml', 'yml', 'ruby', 'toml', 'ini', 'makefile', 'dockerfile', //
          'cmake', 'nginx', 'properties', 'julia', 'coffeescript', 'sass', 'stylus',
        ]) ||
        label.startsWith('python');
    final blockIndent =
        key == 'python' || key == 'ruby' || key == 'julia' || label.startsWith('python');
    final semicolons = oneOf([
      'c', 'cpp', 'csharp', 'cs', 'java', 'javascript', 'typescript', //
      'dart', 'php', 'objectivec', 'objc', 'groovy', 'scala', 'zig',
    ]);
    final caseSensitive =
        !oneOf(['sql', 'vb', 'vbnet', 'visualbasic', 'pascal', 'delphi', 'fortran', 'ada', 'basic']);
    final tripleQuote = oneOf([
          'python', 'kotlin', 'swift', 'groovy', 'scala', 'julia', 'dart', 'csharp', 'cs',
        ]) ||
        label.startsWith('python');
    final hashComment = family == LangFamily.hash ||
        oneOf([
          'python', 'ruby', 'perl', 'r', 'yaml', 'yml', 'bash', 'sh', 'shell', 'zsh', //
          'powershell', 'ps1', 'makefile', 'dockerfile', 'cmake', 'nginx', 'toml', 'ini',
          'properties', 'elixir', 'julia', 'coffeescript', 'conf', 'dotenv',
        ]) ||
        label.startsWith('python') ||
        label.startsWith('shell');
    final sqlComment =
        family == LangFamily.sql || oneOf(['sql', 'lua', 'haskell', 'ada']);
    final slashComment = family == LangFamily.c || family == LangFamily.lisp;

    final yamlLikeKeys = oneOf(['yaml', 'yml']);
    final iniLikeKeys = oneOf(['ini', 'properties', 'conf', 'dotenv', 'toml']);

    (String, String)? blockComment;
    if (family == LangFamily.c) blockComment = ('/*', '*/');
    if (family == LangFamily.xml) blockComment = ('<!--', '-->');

    final traits = <String>['brackets'];
    if (json) {
      traits.insert(0, 'json');
    } else if (strictMarkup) {
      traits.insert(0, 'xml');
    } else if (htmlTags) {
      traits.insert(0, 'tags');
    } else if (fenceCheck) {
      traits.insert(0, 'fence');
    } else if (plain) {
      traits.insert(0, 'plain');
    }
    if (semicolons) traits.add('semicolon');
    if (indented) traits.add('indent');
    if (_pairRules.containsKey(key)) traits.add('blocks');

    final cssDecls = oneOf(['css', 'scss', 'less', 'sass', 'stylus']);
    final programming = !(json ||
        markup ||
        skipAll ||
        yamlLikeKeys ||
        iniLikeKeys ||
        key == 'makefile' ||
        cssDecls ||
        plain) &&
        (key.isNotEmpty ||
            !(label.contains('text') || label.contains('plain') || label.contains('log')));

    return LintProfile(
      key: key,
      markup: markup,
      strictMarkup: strictMarkup,
      htmlTags: htmlTags,
      skipAll: skipAll,
      programming: programming,
      fenceCheck: fenceCheck,
      json: json,
      indented: indented,
      blockIndent: blockIndent,
      semicolons: semicolons,
      caseSensitive: caseSensitive,
      tripleQuote: tripleQuote,
      rustApostrophe: key == 'rust',
      atVerbatim: key == 'csharp' || key == 'cs',
      jsRegex: key == 'javascript' || key == 'typescript' || key == 'coffeescript',
      cssDecls: cssDecls,
      iniLike: iniLikeKeys,
      yamlLike: yamlLikeKeys,
      makefileLike: key == 'makefile',
      hashComment: hashComment,
      sqlComment: sqlComment,
      slashComment: slashComment,
      blockComment: blockComment,
      traits: List<String>.unmodifiable(traits),
    );
  }

  /// 检查整份文本。返回按位置排序的诊断。
  ///
  /// [chinese] 决定消息语言：中文用户看中文，其余看英文。
  /// 「这一行还没写完」类的诊断：光标就停在这行时不该报。
  ///
  /// 真实 IDE 在补全阶段不会因为你刚打了半个词就喊「缺分号」——编译器只在
  /// 整个语句/表达式结束时才判断完整性。这里给编辑器一个「编辑中行」的口子。
  static const Set<String> incompleteCodes = <String>{
    'missing-semicolon',
    'missing-paren',
    'case-colon',
    'unclosed-preproc',
    'type-body',
    'unclosed-string',
    'unclosed-bracket',
    'extra-bracket',
    'block-unclosed',
    'fence-unclosed',
    'tag-unclosed',
    'markup',
    'json-header',
  };

  static LintReport check(
    String source, {
    required String langLabel,
    String? langKey,
    bool chinese = true,
    Set<String> disabledRules = const <String>{},
    int? editingLine,
    /// 是否启用「排版风格」类规则（行尾空白 / 连续空行 / 文件末尾换行）。
    /// 这类规则不是「编译不过」，默认关掉——VS 里也是交给格式化工具而不是错误列表。
    bool styleRules = false,
  }) {
    final profile = profileOf(langLabel, langKey);
    final blocked = styleRules
        ? disabledRules
        : <String>{...disabledRules, ...LintRules.styleCodes};
    final ctx = _Ctx(chinese);
    if (source.length > maxCheckLength) {
      return LintReport(
        diagnostics: const <LintDiagnostic>[],
        profile: profile,
        language: langLabel,
        skipped: true,
      );
    }
    if (source.trim().isEmpty) {
      return LintReport(diagnostics: const <LintDiagnostic>[], profile: profile, language: langLabel);
    }

    final index = _LineIndex(source);
    final out = <LintDiagnostic>[];

    void add(
      int start,
      int length,
      LintSeverity severity,
      String code,
      String message, {
      String? suggestion,
      String? replacement,
    }) {
      if (blocked.contains(code)) return;
      final offset = start < 0 ? 0 : (start > source.length ? source.length : start);
      final line = index.lineOf(offset);
      out.add(LintDiagnostic(
        line: line + 1,
        column: offset - index.starts[line] + 1,
        start: offset,
        length: length,
        severity: severity,
        code: code,
        message: message,
        suggestion: suggestion,
        replacement: replacement,
      ));
    }

    if (profile.skipAll) {
      if (profile.fenceCheck) _checkFences(source, ctx, add);
    } else if (profile.json) {
      _checkJson(source, ctx, add);
    } else if (profile.strictMarkup) {
      _checkMarkup(source, ctx, add);
    } else if (profile.htmlTags) {
      _checkHtmlTags(source, ctx, add);
    } else {
      _scanAndCheck(source, profile, langLabel, langKey, ctx, add);
    }

    // 光标所在行（用户正在打的那行）不报「还没写完」类问题：
    // 刚敲到 `cons`、`Console.W` 就说缺分号，是这条路最吵的地方。
    if (editingLine != null) {
      out.removeWhere((d) => d.line == editingLine && incompleteCodes.contains(d.code));
    }
    out.sort((a, b) {
      final byPos = a.start.compareTo(b.start);
      return byPos != 0 ? byPos : a.severity.index.compareTo(b.severity.index);
    });
    return LintReport(diagnostics: out, profile: profile, language: langLabel);
  }

  /// 把一批可自动修复的诊断写回文本。
  static String applyFixes(String source, Iterable<LintDiagnostic> diagnostics) {
    final fixes = diagnostics.where((d) => d.fixable).toList()
      ..sort((a, b) => b.start.compareTo(a.start));
    var out = source;
    var guard = -1;
    for (final d in fixes) {
      final end = d.start + d.length;
      if (end > out.length) continue;
      if (guard >= 0 && end > guard) continue;
      out = out.replaceRange(d.start, end, d.replacement!);
      guard = d.start;
    }
    return out;
  }

  /// 增量检查：只在「纯追加」且文本已经很大时启用，其余走全量。
  ///
  /// 编辑器里最常见的改动是「在末尾继续打字」，而大文件全量重扫会越来越慢。
  /// 这里保留旧诊断里未受影响的部分，只对新增片段再做一次检查；
  /// 跨行的结论（括号未闭合、标签未闭合、块未闭合、JSON/XML 整体解析）
  /// 在追加后可能失效，一律丢弃重算。
  static LintReport checkIncremental({
    required String previous,
    required LintReport previousReport,
    required String current,
    required String langLabel,
    String? langKey,
    bool chinese = true,
    Set<String> disabledRules = const <String>{},
    int? editingLine,
    bool styleRules = false,
  }) {
    LintReport full() => check(current,
        langLabel: langLabel,
        langKey: langKey,
        chinese: chinese,
        disabledRules: disabledRules,
        editingLine: editingLine,
        styleRules: styleRules);
    if (previous.length < 32768 ||
        current.length < previous.length ||
        !current.startsWith(previous)) {
      return full();
    }
    // 只在「整篇结构」上才有意义的诊断：增量片段单独看必然报（缺右括号、标签没闭合、
    // JSON 解析不了…），所以这些一律交给全量检查，增量里直接丢弃。
    const volatile = <String>{
      'unclosed-bracket', 'unclosed-string', 'markup', 'json-header', 'jsonc', //
      'tag-unclosed', 'tag-unmatched', 'tag-mismatch', 'extra-bracket',
      'block-unclosed', 'fence-unclosed',
      // 未声明名字依赖「全文出现次数」，增量只看得到尾部片段，必然误报。
      'unknown-identifier',
    };
    // 回退到**行首**再做增量。
    //
    // 直接 `substring(previous.length)` 几乎总是从某一行的中间切开的（上一版末尾
    // 通常不是换行），而检查器是按「完整文档」写的：从半行开始会让缩进判断失去参照、
    // 第一行的列号也对不上。对齐到行首后，被重算的那一行正好是「用户正在打的那行」，
    // 前半部分的旧诊断丢弃，交给新结果统一给出。
    var boundary = previous.lastIndexOf('\n');
    boundary = boundary < 0 ? 0 : boundary + 1;
    final delta = current.substring(boundary);
    final tail = check(delta,
        langLabel: langLabel,
        langKey: langKey,
        chinese: chinese,
        disabledRules: disabledRules,
        styleRules: styleRules);
    final startLine = _lineNoOf(current, boundary);

    final merged = <LintDiagnostic>[];
    for (final d in previousReport.diagnostics) {
      // 起点在重算区间内，或跨过边界的诊断，一律丢弃（会被下面重新算出来）。
      if (d.start >= boundary || d.start + d.length > boundary) continue;
      if (volatile.contains(d.code)) continue;
      merged.add(d);
    }
    for (final d in tail.diagnostics) {
      if (volatile.contains(d.code)) continue;
      final offset = d.start + boundary;
      final line = startLine + d.line - 1;
      merged.add(LintDiagnostic(
        line: line,
        column: d.column,
        start: offset,
        length: d.length,
        severity: d.severity,
        code: d.code,
        message: d.message,
        suggestion: d.suggestion,
        replacement: d.replacement != null ? d.replacement : null,
      ));
    }
    if (editingLine != null) {
      merged.removeWhere((d) => d.line == editingLine && incompleteCodes.contains(d.code));
    }
    merged.sort((a, b) {
      final byPos = a.start.compareTo(b.start);
      return byPos != 0 ? byPos : a.severity.index.compareTo(b.severity.index);
    });
    return LintReport(diagnostics: merged, profile: profileOf(langLabel, langKey), language: langLabel);
  }

  static int _lineNoOf(String src, int offset) {
    var line = 1;
    final limit = offset < src.length ? offset : src.length;
    for (var i = 0; i < limit; i++) {
      if (src.codeUnitAt(i) == _lf) line++;
    }
    return line;
  }

  // ------------------------------ JSON / XML ------------------------------

  static void _checkJson(String src, _Ctx ctx, _Add add) {
    try {
      jsonDecode(src);
      return;
    } on FormatException catch (e) {
      final offset = (e.offset ?? 0).clamp(0, src.length);
      // JSONC（带注释 / 尾逗号）：很多配置文件长这样，当硬错误会误报。
      // 去掉注释与尾逗号还能解析，就只提示「严格的 JSON 解析器会拒绝」。
      if (_parsesAsJsonc(src)) {
        add(offset, 1, LintSeverity.info, 'jsonc', ctx.t('这是 JSONC（含注释或尾逗号），严格 JSON 解析器会拒绝', 'JSONC (comments/trailing comma) - strict JSON parsers reject this'));
        return;
      }
      add(offset, 1, LintSeverity.error, 'json-header', 'JSON: ${e.message}',
          suggestion: ctx.t('检查该位置附近的引号、逗号与括号', 'check quotes, commas and brackets near here'));
    }
  }

  static bool _parsesAsJsonc(String src) {
    try {
      // 去掉行注释 / 块注释 / 尾逗号
      var text = src.replaceAll(RegExp(r'/\*[\s\S]*?\*/'), '');
      // 注意：replaceAll 不支持 $1 分组引用，必须用 replaceAllMapped。
      text = text.replaceAllMapped(RegExp(r'(^|[\s\[,])//[^\n]*'), (m) => m.group(1) ?? '');
      text = text.replaceAll(RegExp(r',(\s*[}\]])'), r'$1');
      jsonDecode(text);
      return true;
    } catch (_) {
      return false;
    }
  }

  static void _checkMarkup(String src, _Ctx ctx, _Add add) {
    try {
      XmlDocument.parse(src);
    } catch (e) {
      add(0, 0, LintSeverity.error, 'markup', 'XML: ${e.toString()}',
          suggestion: ctx.t('检查标签是否成对闭合', 'check that every tag is closed'));
    }
  }

  // ------------------------------ 词法扫描 ------------------------------

  static const int _lf = 10;
  static const int _quote = 0x22;
  static const int _apos = 0x27;
  static const int _backslash = 0x5c;

  static bool _isIdStart(int c) =>
      c == 0x24 || c == 0x5f || (c >= 0x41 && c <= 0x5a) || (c >= 0x61 && c <= 0x7a) || c > 0x7f;

  static bool _isIdPart(int c) => _isIdStart(c) || (c >= 0x30 && c <= 0x39);

  static bool _isDigit(int c) => c >= 0x30 && c <= 0x39;

  /// 词法/掩码扫描的 Dart 实现（内核不可用 / 短文本时走这条）。
  ///
  /// 返回掩码文本；[idents] / [stack] / [lineTops] / [lineDeltas] 由调用方传进来收集。
  /// 这段状态机与 `rust/src/codelint.rs::code_scan_core` 逐条等价，
  /// 向量见 `rust/src/codelint_vectors.txt`（547 条）与 `test/rust_code_scan_test.dart`。
  static String _scanDart(
    String src,
    LintProfile p,
    _Ctx ctx,
    _Add add,
    List<_Ident> idents,
    List<_Open> stack,
    List<int> lineTops,
    List<int> lineDeltas,
  ) {
    final n = src.length;
    final units = src.codeUnits.toList();
    var lineStartDepth = 0;
    var lineTop = 0;
    var i = 0;
    var inLineComment = false;
    String? blockEnd;

    while (i < n) {
      final c = src.codeUnitAt(i);

      if (c == _lf) {
        lineTops.add(lineTop);
        lineDeltas.add(stack.length - lineStartDepth);
        lineStartDepth = stack.length;
        lineTop = stack.isEmpty ? 0 : stack.last.ch;
      }

      if (inLineComment) {
        if (c != _lf) units[i] = 32;
        else inLineComment = false;
        i++;
        continue;
      }

      if (blockEnd != null) {
        if (src.startsWith(blockEnd, i)) {
          for (var k = 0; k < blockEnd.length && i + k < n; k++) {
            units[i + k] = 32;
          }
          i += blockEnd.length;
          blockEnd = null;
          continue;
        }
        if (c != _lf) units[i] = 32;
        i++;
        continue;
      }

      // 注释起始
      if (p.slashComment && c == 0x2f && i + 1 < n) {
        final c2 = src.codeUnitAt(i + 1);
        if (c2 == 0x2f) {
          inLineComment = true;
          units[i] = 32;
          units[i + 1] = 32;
          i += 2;
          continue;
        }
        if (c2 == 0x2a && p.blockComment != null) {
          blockEnd = p.blockComment!.$2;
          units[i] = 32;
          units[i + 1] = 32;
          i += 2;
          continue;
        }
        // JS 正则字面量：/ 出现在运算符、括号、逗号之后时是正则，不是除号或注释。
        // 不处理会把 /abc/ 里的 // 当成行注释，整行后面的代码全被「吃掉」。
        if (p.jsRegex && _looksLikeRegexStart(src, i)) {
          final end = _skipRegexLiteral(src, i);
          if (end > i) {
            i = end;
            continue;
          }
        }
      }
      if (p.sqlComment && c == 0x2d && i + 1 < n && src.codeUnitAt(i + 1) == 0x2d) {
        inLineComment = true;
        units[i] = 32;
        units[i + 1] = 32;
        i += 2;
        continue;
      }
      if (p.hashComment && c == 0x23) {
        // 例外：CSS 的 #id（css 家族本就不开 hashComment）、Rust 的 #[attr]（族是 c）
        inLineComment = true;
        units[i] = 32;
        i++;
        continue;
      }
      if (p.blockComment != null && src.startsWith(p.blockComment!.$1, i)) {
        blockEnd = p.blockComment!.$2;
        for (var k = 0; k < p.blockComment!.$1.length; k++) {
          units[i + k] = 32;
        }
        i += p.blockComment!.$1.length;
        continue;
      }

      // C# 逐字字符串 @"..."：内部只有 "" 表示一个引号，反斜杠不转义。
      if (p.atVerbatim && c == 0x40 && i + 1 < n && src.codeUnitAt(i + 1) == _quote) {
        final start = i;
        i += 2;
        var closed = false;
        while (i < n) {
          if (src.codeUnitAt(i) == _quote) {
            if (i + 1 < n && src.codeUnitAt(i + 1) == _quote) {
              i += 2;
              continue;
            }
            i++;
            closed = true;
            break;
          }
          i++;
        }
        if (!closed) {
          add(start, 2, LintSeverity.error, 'unclosed-string', ctx.t('逐字字符串未闭合', 'unterminated verbatim string'),
              suggestion: ctx.t('补上结尾的引号', 'add the closing quote'));
        }
        continue;
      }

      // 字符串
      if (c == _quote || c == _apos) {
        // Rust 生命周期：'a、'static —— 不是字符串。
        if (p.rustApostrophe && c == _apos && i + 1 < n && _isIdStart(src.codeUnitAt(i + 1))) {
          final next = i + 2 < n ? src.codeUnitAt(i + 2) : 32;
          if (next != _apos) {
            i++;
            continue;
          }
        }
        if (p.tripleQuote &&
            i + 2 < n &&
            src.codeUnitAt(i + 1) == c &&
            src.codeUnitAt(i + 2) == c) {
          final start = i;
          i += 3;
          var closed = false;
          while (i < n) {
            final ch = src.codeUnitAt(i);
            if (ch == _backslash) {
              i += 2;
              continue;
            }
            if (ch == c &&
                i + 2 < n &&
                src.codeUnitAt(i + 1) == c &&
                src.codeUnitAt(i + 2) == c) {
              i += 3;
              closed = true;
              break;
            }
            i++;
          }
          if (!closed) {
            add(start, 3, LintSeverity.error, 'unclosed-string', ctx.t('三引号字符串未闭合', 'unterminated triple-quoted string'),
                suggestion: ctx.t('补上结尾的三引号', 'add the closing triple quote'));
          }
          continue;
        }

        final start = i;
        i++;
        var closed = false;
        while (i < n) {
          final ch = src.codeUnitAt(i);
          if (ch == _backslash) {
            i += 2;
            continue;
          }
          if (ch == c) {
            if (p.sqlComment && i + 1 < n && src.codeUnitAt(i + 1) == c) {
              i += 2;
              continue;
            }
            i++;
            closed = true;
            break;
          }
          if (ch == _lf) break;
          i++;
        }
        if (!closed) {
          add(start, 1, LintSeverity.error, 'unclosed-string', ctx.t('字符串未闭合', 'unterminated string'),
              suggestion: ctx.t('这一行的引号没有配对，检查是否漏了结尾引号', 'the quote is not paired - check the closing quote'));
        }
        continue;
      }

      // 全角标点混进代码（中文输入法最容易踩的坑，扫描时才知道在不在字符串里）
      final fullWidth = _fullWidthOf(c);
      if (fullWidth != null) {
        add(
            i,
            1,
            LintSeverity.warning,
            'full-width',
            ctx.t('代码里混入了全角符号「$fullWidth」', 'full-width character "$fullWidth" in code'),
            suggestion: ctx.t('换成半角符号', 'use the ASCII version'));
      }

      // 标识符
      if (_isIdStart(c)) {
        final start = i;
        i++;
        while (i < n && _isIdPart(src.codeUnitAt(i))) {
          i++;
        }
        idents.add(_Ident(src.substring(start, i), start));
        continue;
      }

      if (_isDigit(c)) {
        i++;
        // 只吃 ASCII 字母数字（0x1F、1e3、1_000）：不能用 _isIdPart，
        // 它把 >0x7f 也算进去，中文输入法的全角标点会被当成数字尾巴吃掉。
        while (i < n) {
          final ch = src.codeUnitAt(i);
          final ascii =
              (ch >= 0x30 && ch <= 0x39) || (ch >= 0x61 && ch <= 0x7a) || (ch >= 0x41 && ch <= 0x5a) || ch == 0x5f;
          if (ascii || ch == 0x2e) {
            i++;
          } else {
            break;
          }
        }
        continue;
      }

      // 括号
      if (c == 0x7b || c == 0x28 || c == 0x5b) {
        stack.add(_Open(c, i));
        i++;
        continue;
      }
      if (c == 0x7d || c == 0x29 || c == 0x5d) {
        if (stack.isEmpty) {
          add(i, 1, LintSeverity.error, 'extra-bracket',
              ctx.t('多余的 ${String.fromCharCode(c)}：前面没有对应的开括号', 'extra ${String.fromCharCode(c)}: no matching opener'),
              suggestion: ctx.t('删掉这个括号', 'delete it'), replacement: '');
        } else {
          final open = stack.removeLast();
          final want = open.ch == 0x7b
              ? 0x7d
              : open.ch == 0x28
                  ? 0x29
                  : 0x5d;
          if (c != want) {
            add(
                i,
                1,
                LintSeverity.error,
                'bracket-mismatch',
                ctx.t(
                    '括号不匹配：这里应该是 ${String.fromCharCode(want)}（对应第 ${_lineOfOffset(src, open.at)} 行的 ${String.fromCharCode(open.ch)}）',
                    'mismatched bracket: expected ${String.fromCharCode(want)} for the ${String.fromCharCode(open.ch)} on line ${_lineOfOffset(src, open.at)}'));
          }
        }
        i++;
        continue;
      }

      i++;
    }

    return String.fromCharCodes(units);
  }

  /// 画像 → 内核标志位（与 `rust/src/codelint.rs` 的 `F_*` 对应）。
  static int _kernelFlags(LintProfile p) {
    var f = 0;
    if (p.slashComment) f |= 1;
    if (p.jsRegex) f |= 2;
    if (p.sqlComment) f |= 4;
    if (p.hashComment) f |= 8;
    if (p.blockComment != null) f |= 16;
    if (p.atVerbatim) f |= 32;
    if (p.rustApostrophe) f |= 64;
    if (p.tripleQuote) f |= 128;
    return f;
  }

  /// 内核事件 → 诊断（每 6 个 int 一条：`[start, len, code, p1, p2, p3]`）。
  /// 文案必须与 Dart 状态机里那几处 `add(...)` 逐字相同。
  static void _emitKernelEvents(List<int> ev, _Ctx ctx, _Add add) {
    for (var k = 0; k + 5 < ev.length; k += 6) {
      final start = ev[k];
      final len = ev[k + 1];
      switch (ev[k + 2]) {
        case 0: // 逐字字符串 @" 未闭合
          add(start, len, LintSeverity.error, 'unclosed-string', ctx.t('逐字字符串未闭合', 'unterminated verbatim string'),
              suggestion: ctx.t('补上结尾的引号', 'add the closing quote'));
          break;
        case 1: // 三引号未闭合
          add(start, len, LintSeverity.error, 'unclosed-string', ctx.t('三引号字符串未闭合', 'unterminated triple-quoted string'),
              suggestion: ctx.t('补上结尾的三引号', 'add the closing triple quote'));
          break;
        case 2: // 普通字符串未闭合
          add(start, len, LintSeverity.error, 'unclosed-string', ctx.t('字符串未闭合', 'unterminated string'),
              suggestion: ctx.t('这一行的引号没有配对，检查是否漏了结尾引号', 'the quote is not paired - check the closing quote'));
          break;
        case 3: // 全角标点
          final ch = String.fromCharCode(ev[k + 3]);
          add(start, len, LintSeverity.warning, 'full-width', ctx.t('代码里混入了全角符号「$ch」', 'full-width character "$ch" in code'),
              suggestion: ctx.t('换成半角符号', 'use the ASCII version'));
          break;
        case 4: // 多余的闭括号
          final cb = String.fromCharCode(ev[k + 3]);
          add(start, len, LintSeverity.error, 'extra-bracket',
              ctx.t('多余的 $cb：前面没有对应的开括号', 'extra $cb: no matching opener'),
              suggestion: ctx.t('删掉这个括号', 'delete it'), replacement: '');
          break;
        case 5: // 括号不匹配
          final want = String.fromCharCode(ev[k + 3]);
          final openCh = String.fromCharCode(ev[k + 4]);
          final line = ev[k + 5];
          add(
              start,
              len,
              LintSeverity.error,
              'bracket-mismatch',
              ctx.t('括号不匹配：这里应该是 $want（对应第 $line 行的 $openCh）',
                  'mismatched bracket: expected $want for the $openCh on line $line'));
          break;
      }
    }
  }

  static void _scanAndCheck(
    String src,
    LintProfile p,
    String langLabel,
    String? langKey,
    _Ctx ctx,
    _Add add,
  ) {
    final idents = <_Ident>[];
    final stack = <_Open>[];
    final lineTops = <int>[];
    final lineDeltas = <int>[];
    // 先试 Rust 内核（`pp_code_scan`）：一次 FFI 拿到「掩码文本 + 诊断事件 + 标识符
    // 区间 + 行表 + 未闭合括号栈」。内核不可用 / 文本太短 / 入参不合适 → 回退 Dart。
    final kernel = RustDiff.codeScan(src, _kernelFlags(p), p.blockComment?.$1 ?? '', p.blockComment?.$2 ?? '');
    final String masked;
    if (kernel != null) {
      masked = kernel.masked;
      _emitKernelEvents(kernel.events, ctx, add);
      final ids = kernel.idents;
      for (var k = 0; k + 1 < ids.length; k += 2) {
        idents.add(_Ident(src.substring(ids[k], ids[k + 1]), ids[k]));
      }
      final ln = kernel.lines;
      for (var k = 0; k + 1 < ln.length; k += 2) {
        lineTops.add(ln[k]);
        lineDeltas.add(ln[k + 1]);
      }
      final st = kernel.stack;
      for (var k = 0; k + 1 < st.length; k += 2) {
        stack.add(_Open(st[k], st[k + 1]));
      }
    } else {
      masked = _scanDart(src, p, ctx, add, idents, stack, lineTops, lineDeltas);
    }

    if (stack.isNotEmpty) {
      final tail = StringBuffer();
      for (final open in stack.reversed) {
        tail.writeCharCode(open.ch == 0x7b
            ? 0x7d
            : open.ch == 0x28
                ? 0x29
                : 0x5d);
      }
      add(
        src.length,
        0,
        LintSeverity.error,
        'unclosed-bracket',
        ctx.t('有 ${stack.length} 个括号没有闭合（最后一个在第 ${_lineOfOffset(src, stack.last.at)} 行）',
            '${stack.length} unclosed bracket(s), last one on line ${_lineOfOffset(src, stack.last.at)}'),
        suggestion: ctx.t('在末尾补上 $tail', 'append $tail'),
        replacement: tail.toString(),
      );
    }

    // 行级检查（分号 / `case` 冒号 / 缩进 / 样式 / 预处理配对）五段都是「把整篇文本
    // 切成行数组再逐行判定」的结构，这里一次下沉到内核（`pp_line_lint_scan`）：它
    // 复用词法扫描的掩码流和行表，不再分配五份行数组，`#if` 配对也不再对整篇文本跑
    // `multiLine` 正则（那种正则只可能命中行首）。内核不可用（文本太短 / 含非 ASCII
    // 空白 / 调用失败）时五段各自走原来的 Dart 实现，结果逐条一致。
    final lineFlags = (p.semicolons ? 3 : 0) |
        (p.indented ? (4 | (p.blockIndent ? 8 : 0)) : 0) |
        (p.programming ? 16 : 0) |
        (p.semicolons ? 32 : 0);
    final List<int>? lineKernel = lineFlags == 0
        ? null
        : RustDiff.lineScan(src, masked, lineTops, lineDeltas, lineFlags)?.toList();

    if (p.semicolons) {
      _checkSemicolons(src, masked, lineTops, lineDeltas, ctx, add, kernel: lineKernel);
      // 下面这几条只对「大括号 + 分号」语言有意义：Swift / Go / Rust 的 if 不要求括号，
      // Python 根本没有 #if，硬套只会误报。
      _checkControlParens(masked, ctx, add);
      _checkCaseLabels(src, masked, ctx, add, kernel: lineKernel);
      _checkPreprocessor(masked, ctx, add, kernel: lineKernel);
      // 语义类的提示同理：Python 单行一个裸词可能是合法表达式，误报风险高。
      _checkUnknownIdentifiers(src, idents, langLabel, langKey, ctx, add);
      _checkMemberSpelling(masked, langLabel, langKey, ctx, add);
    }
    if (p.caseSensitive) _checkCase(src, idents, langLabel, langKey, ctx, add);
    if (p.indented) _checkIndent(src, p.blockIndent, ctx, add, kernel: lineKernel);
    if (p.semicolons || p.slashComment) _checkAssignmentCondition(src, langLabel, ctx, add);
    if (p.cssDecls) _checkCssDecls(src, ctx, add);
    if (p.iniLike) _checkIni(src, ctx, add);
    if (p.yamlLike) _checkYaml(src, ctx, add);
    if (p.makefileLike) _checkMakefile(src, ctx, add);
    _checkBlockPairs(src, masked, p.key, ctx, add);
    if (p.programming) _checkStyle(src, ctx, add, kernel: lineKernel);
  }

  /// `/` 之前是「值」结束的字符时才是除法，否则是正则字面量起始。
  static bool _looksLikeRegexStart(String src, int slashIndex) {
    var k = slashIndex - 1;
    while (k >= 0) {
      final c = src[k];
      if (c == ' ' || c == '\t' || c == '\n' || c == '\r') {
        k--;
        continue;
      }
      return '(,=:[!&|?{};+-*%~^<>'.contains(c);
    }
    return true;
  }

  /// 从 `/` 开始跳过一个正则字面量，返回结束位置（含标志位）；失败返回 -1。
  static int _skipRegexLiteral(String src, int start) {
    var i = start + 1;
    var inClass = false;
    while (i < src.length) {
      final c = src[i];
      if (c == '\\') {
        i += 2;
        continue;
      }
      if (c == '\n') return -1;
      if (c == '[') inClass = true;
      if (c == ']') inClass = false;
      if (c == '/' && !inClass) {
        i++;
        while (i < src.length && _asciiLowerRe.hasMatch(src[i])) {
          i++;
        }
        return i;
      }
      i++;
    }
    return -1;
  }

  // ------------------------------ 分号 ------------------------------

  /// 整行只是一个名字链：`cons`、`Console.W`、`System.Console.WriteLine`。
  static final RegExp _bareNameChain =
      RegExp(r'^[A-Za-z_$][\w$]*(\s*\.\s*[A-Za-z_$][\w$]*)*$');

  // 下面这几个正则原来写在「每行 / 每处命中」的循环体里，每次现建一个 `RegExp(...)`：
  // 编译一次几十微秒，两万行的文件跑一轮检查就是几百上千次多余编译（编辑器每
  // 650ms 跑一次全量/增量检查）。RegExp 实例不可变，提到 static final 完全等价。
  /// 整行形如 `label:`（switch/标签语句 / 构造初始化列表的行首）。
  static final RegExp _labelLineRe = RegExp(r'^[\w$]+\s*:\s*$');

  /// `if (auto p = f())` 这类带声明的初始化语句（合法的「条件里赋值」）。
  static final RegExp _initDeclRe = RegExp(
      r'^\s*(auto|const|var|let|int|long|float|double|char|bool|bool\?|[A-Z][\w<>?]*)\s+[\w$]+\s*=');

  /// 单个 ASCII 小写字母（JS 正则字面量的标志位）。
  static final RegExp _asciiLowerRe = RegExp(r'[a-z]');

  static void _checkSemicolons(
    String src,
    String masked,
    List<int> lineTops,
    List<int> lineDeltas,
    _Ctx ctx,
    _Add add, {
    List<int>? kernel,
  }) {
    // 内核路径：`[offset, len, kind, p1]` 一组，kind 0 = 缺分号、1 = 缺 `{`。
    // 判定（行首关键字、名字链、上一行/下一行上下文…）全部在 Rust 里，这里只把
    // 事件翻成本地化消息。
    if (kernel != null) {
      for (var k = 0; k + 3 < kernel.length; k += 4) {
        final kind = kernel[k + 2];
        if (kind != 0 && kind != 1) continue;
        final at = kernel[k];
        if (kind == 1) {
          _addTypeBody(at, ctx, add);
        } else {
          _addMissingSemicolon(at, ctx, add);
        }
      }
      return;
    }
    final rawLines = src.split('\n');
    final maskLines = masked.split('\n');
    var offset = 0;
    // 这些行首是「块头 / 预处理 / 标签 / 修饰符」，本来就不该有分号。
    // 只有「块头 / 预处理 / 标签 / 注释」才不需要分号。
    // return / throw / yield / static / using / import 这些后面照样要分号，
    // 列进来会把真错误放过去（漏报比误报更难发现）。
    const skipHeads = <String>[
      'case ', 'default', 'else', 'do', 'try', 'finally', 'catch', 'template', //
      '@', '#', 'public:', 'private:', 'protected:', 'internal:', '//', '/*', '*', '}',
      // C# 泛型约束行（`where T : class`）与构造函数初始化列表（`: base(...)`）
      'where ', ':',
    ];

    for (var line = 0; line < maskLines.length && line < rawLines.length; line++) {
      final mask = maskLines[line];
      final lineStart = offset;
      offset += rawLines[line].length + 1;

      final trimmedRight = _trimRight(mask);
      if (trimmedRight.isEmpty) continue;
      if (mask.trim().isEmpty) continue;

      // 语句跨行：本行有没闭合的开括号，或行首就处在 ( / [ 里面。
      // 不能只看「栈深 > 0」——函数体的 { 一直开着，那样会把整个函数体都跳过。
      if (line < lineDeltas.length) {
        if (lineDeltas[line] > 0) continue;
        final top = lineTops[line];
        if (top == 0x28 || top == 0x5b) continue;
      }

      final head = mask.trimLeft();
      var skip = false;
      for (final h in skipHeads) {
        if (head.startsWith(h)) {
          skip = true;
          break;
        }
      }
      if (skip) continue;
      // 单独的 `}` / `};` 之后的行首，或者行首是 `label:` 形式
      if (_labelLineRe.hasMatch(head)) continue;

      // 整行只是一个「名字链」（`cons` / `Console.W` / `System.Console`）：
      // 用户还在拼名字，不是「写完语句忘了分号」。真实编译器这时也会顺带报一条
      // 「; expected」，但对编辑器来说这是纯噪音 —— 真正该说的是「这个名字不存在
      // 或者还没敲完」，见 _checkUnknownIdentifiers。
      if (_bareNameChain.hasMatch(head.trim())) continue;

      final lastChar = trimmedRight[trimmedRight.length - 1];
      // 注意：`)` / `]` 不在这里一刀切跳过 —— `Console.WriteLine("hi")`、`arr[0]`
      // 这类「漏了分号」正是最常见的编译错误，以前被整类放过。块头 / 声明 / 特性
      // 在下面单独豁免。
      if (';{},:'.contains(lastChar)) continue;
      if ('+-*/%&|^<>=,:?([.~!'.contains(lastChar)) continue;

      // 下一行以 { 或 : 开头 → 本行是块头 / 构造初始化列表
      var nextHead = '';
      for (var k = line + 1; k < maskLines.length; k++) {
        final t = maskLines[k].trim();
        if (t.isEmpty) continue;
        nextHead = t;
        break;
      }
      if (nextHead.startsWith('{') || nextHead.startsWith(':') || nextHead.startsWith('=>')) {
        continue;
      }

      // 上一行是运算符结尾 → 本行是续行
      if (line > 0) {
        final prev = _trimRight(maskLines[line - 1]);
        if (prev.isNotEmpty) {
          final pc = prev[prev.length - 1];
          if ('+-*/%&|^<>=,:?(['.contains(pc)) continue;
        }
      }
      if (head.startsWith('.') || head.startsWith('?') || head.startsWith(')') || head.startsWith(']')) {
        continue;
      }

      // `)` 结尾：块头（if / for / 方法声明 / using / lock…）不算语句，
      // 其余（方法调用、return f(x)）漏分号要报。
      if (lastChar == ')') {
        if (_isBlockHeaderLine(head)) continue;
      } else if (lastChar == ']') {
        // C# 特性 `[Serializable]`、C 的 `int a[]` 声明行
        if (head.startsWith('[')) continue;
      }

      // 类型 / 命名空间声明行：少了 `{` 时报「缺 {」而不是「缺分号」——
      // 后者虽然也能指出问题，但对不上用户看到的东西。
      if (_typeDeclHead.hasMatch(head)) {
        _addTypeBody(lineStart + trimmedRight.length, ctx, add);
        continue;
      }

      _addMissingSemicolon(lineStart + trimmedRight.length, ctx, add);
    }
  }

  /// 「这行可能缺少分号」（消息 / 建议 / 替换文本与原来的内联写法逐字一致，
  /// 内核路径与 Dart 回退路径共用，保证两条路只有一处文案）。
  static void _addMissingSemicolon(int at, _Ctx ctx, _Add add) {
    add(
      at,
      0,
      LintSeverity.warning,
      'missing-semicolon',
      ctx.t('这行可能缺少分号', 'missing semicolon'),
      suggestion: ctx.t('补上 ;', 'add ;'),
      replacement: ';',
    );
  }

  /// 「类型声明后面缺 `{`」。
  static void _addTypeBody(int at, _Ctx ctx, _Add add) {
    add(
      at,
      0,
      LintSeverity.warning,
      'type-body',
      ctx.t('这个类型声明后面缺少「{」', 'missing "{" after this type declaration'),
      suggestion: ctx.t('补上 {', 'add {'),
      replacement: '{',
    );
  }

  // ------------------------------ 语句「形状」 ------------------------------

  static const List<String> _blockHeadKeywords = <String>[
    'if ', 'if(', 'while ', 'while(', 'for ', 'for(', 'foreach ', 'foreach(', //
    'switch ', 'switch(', 'using ', 'using(', 'lock ', 'lock(', 'fixed ',
    'else ', 'do ', 'try', 'catch', 'finally', 'unsafe', 'checked', 'unchecked',
  ];

  /// 这一行是「块头 / 成员声明」——结尾的 `)` 不代表一条语句结束。
  static bool _isBlockHeaderLine(String head) {
    final h = head.trimLeft();
    for (final k in _blockHeadKeywords) {
      if (h.startsWith(k)) return true;
    }
    // 带修饰符的成员声明：`public void M()` / `static async Task<int> M()`
    return _modifierHead.hasMatch(h);
  }

  static final RegExp _typeDeclHead = RegExp(
      r'^(?:public\s+|private\s+|protected\s+|internal\s+|static\s+|abstract\s+|sealed\s+|partial\s+|new\s+)*'
      r'(?:class|struct|interface|enum|namespace|record)\b');

  static final RegExp _modifierHead = RegExp(
      r'^(?:public|private|protected|internal|static|async|override|virtual|abstract|sealed|extern|unsafe|partial|readonly|const|final)\b');

  /// `if (…)` / `while (…)` / `for (…)` 这类关键字后面必须紧跟 `(`。
  ///
  /// 漏写左括号是很常见的「根本编译不过」，而纯靠括号配平发现不了：少的是**左**括号，
  /// 于是右括号会被报成「多余」，报错位置完全是另一处。
  static final RegExp _ctrlRe = RegExp(r'\b(if|while|for|foreach|switch|lock|fixed)\b');

  static void _checkControlParens(String masked, _Ctx ctx, _Add add) {
    // 内核路径：一次 FFI 拿到所有「关键字后面没跟 `(`」的位置（`[start, len]` 一组）。
    // 判定逻辑全在 Rust 里，这里只取回关键字本身拼消息。
    final kernel = RustDiff.controlParenScan(masked);
    if (kernel != null) {
      for (var k = 0; k + 1 < kernel.length; k += 2) {
        final start = kernel[k];
        final len = kernel[k + 1];
        _addMissingParen(masked.substring(start, start + len), start, len, ctx, add);
      }
      return;
    }
    for (final m in _ctrlRe.allMatches(masked)) {
      final word = m.group(1)!;
      // 只认「语句位置」上的关键字（前面是行首 / ; { } ) : 或 else / do / in）。
      // 这样 `x switch { ... }`（switch 表达式）、`obj.if` 这类不会误判。
      //
      // 原来这里是 `masked.substring(0, m.start).trimRight()` —— 每命中一次就把
      // 整段前缀拷一份（2 MB 文本 × 几百个 if = 几百 MB 的拷贝 + 同样多的分配）。
      // 改成从 `m.start` 往回扫，只读不分配，语义完全一样。
      var end = m.start;
      while (end > 0 && _isDartWs(masked.codeUnitAt(end - 1))) {
        end--;
      }
      final prevChar = end == 0 ? '' : masked[end - 1];
      // `_prevWordRe = [A-Za-z_]\w*$`：结尾那串 \w 里，从第一个 [A-Za-z_] 起的后缀
      // （Dart 正则左中最先匹配，所以 `1else` 取到的是 `else`）。
      var ws = end;
      while (ws > 0 && _isWordUnit(masked.codeUnitAt(ws - 1))) {
        ws--;
      }
      var p = ws;
      while (p < end && !_isWordStartUnit(masked.codeUnitAt(p))) {
        p++;
      }
      final prevWord = p < end ? masked.substring(p, end) : '';
      final statementPos = end == 0 ||
          ';{}):'.contains(prevChar) ||
          prevWord == 'else' ||
          prevWord == 'do' ||
          prevWord == 'in';
      if (!statementPos) continue;

      var j = m.end;
      while (j < masked.length && (masked[j] == ' ' || masked[j] == '\t')) {
        j++;
      }
      if (j >= masked.length) continue;
      final next = masked[j];
      if (next == '(' || next == '\n' || next == '\r') continue;
      _addMissingParen(word, m.start, word.length, ctx, add);
    }
  }

  /// 整行是否只有空白（不分配子串；`line.trim().isEmpty` 在带缩进的行上会造一个新串）。
  static bool _isBlankLine(String s) {
    for (var i = 0; i < s.length; i++) {
      if (!_isDartWs(s.codeUnitAt(i))) return false;
    }
    return true;
  }

  /// Dart `String.trim` 认的空白（Unicode White_Space + BOM）。
  /// 语义与 `String.trim` 一致；内核遇到这些非 ASCII 空白会主动放弃，回退到这里。
  static bool _isDartWs(int c) =>
      c == 0x20 ||
      (c >= 0x09 && c <= 0x0D) ||
      c == 0x85 ||
      c == 0xA0 ||
      c == 0x1680 ||
      (c >= 0x2000 && c <= 0x200A) ||
      c == 0x2028 ||
      c == 0x2029 ||
      c == 0x202F ||
      c == 0x205F ||
      c == 0x3000 ||
      c == 0xFEFF;

  /// 正则 `\w`（Dart 非 unicode 语义）= `[A-Za-z0-9_]`。
  static bool _isWordUnit(int c) =>
      (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F;

  /// 正则里 `[A-Za-z_]` 的成员（`\w` 去掉数字）。
  static bool _isWordStartUnit(int c) =>
      (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F;

  /// 「关键字后面必须跟 `(`」的诊断（两条路径共用同一份文案）。
  static void _addMissingParen(String word, int start, int len, _Ctx ctx, _Add add) {
    add(
      start,
      len,
      LintSeverity.error,
      'missing-paren',
      ctx.t('「$word」后面必须跟括号「(」', '"$word" must be followed by "("'),
      suggestion: ctx.t('检查这一句是不是漏了左括号', 'check whether the opening parenthesis is missing'),
    );
  }

  /// `case X` 少了结尾的冒号。少了它 switch 整段都编译不过。
  static void _checkCaseLabels(String src, String masked, _Ctx ctx, _Add add, {List<int>? kernel}) {
    if (kernel != null) {
      // 内核里 kind 2 = `case` 缺冒号；偏移是「行首 + 右侧裁剪后的行长度」。
      for (var k = 0; k + 3 < kernel.length; k += 4) {
        if (kernel[k + 2] != 2) continue;
        _addCaseColon(kernel[k], ctx, add);
      }
      return;
    }
    final rawLines = src.split('\n');
    final maskLines = masked.split('\n');
    var offset = 0;
    for (var i = 0; i < maskLines.length && i < rawLines.length; i++) {
      final lineStart = offset;
      offset += rawLines[i].length + 1;
      final mask = _trimRight(maskLines[i]);
      if (mask.isEmpty) continue;
      final t = mask.trimLeft();
      if (t != 'case' && !t.startsWith('case ')) continue;
      if (t.endsWith(':') || t.endsWith('{') || t.endsWith(',')) continue;
      _addCaseColon(lineStart + mask.length, ctx, add);
    }
  }

  /// 「case 后面缺少冒号」的诊断（两条路径共用同一份文案）。
  static void _addCaseColon(int at, _Ctx ctx, _Add add) {
    add(
      at,
      0,
      LintSeverity.warning,
      'case-colon',
      ctx.t('case 后面缺少冒号「:」', 'missing ":" after case'),
      suggestion: ctx.t('补上 :', 'add :'),
      replacement: ':',
    );
  }

  /// `#if / #region` 配对（C / C++ / C# / Objective-C）。
  ///
  /// 少了 `#endif` 的后果是整段代码被吞掉，报错往往出现在几百行之外。
  static final RegExp _preprocRe = RegExp(
      r'^[ \t]*#(if|ifdef|ifndef|elif|else|endif|region|endregion)\b',
      multiLine: true);

  static void _checkPreprocessor(String masked, _Ctx ctx, _Add add, {List<int>? kernel}) {
    // 内核路径：`#if` / `#region` 配对全在 Rust 里做完了（kind 7/8 = 多余的收尾，
    // kind 9/10 = 到文件末尾都没闭合，`len` 分别是匹配长度 / 固定 3 / 固定 7）。
    if (kernel != null) {
      for (var k = 0; k + 3 < kernel.length; k += 4) {
        final kind = kernel[k + 2];
        if (kind < 7 || kind > 10) continue;
        final at = kernel[k];
        final len = kernel[k + 1];
        switch (kind) {
          case 7:
            _addPreprocExtra(at, len, false, ctx, add);
          case 8:
            _addPreprocExtra(at, len, true, ctx, add);
          case 9:
            _addPreprocUnclosed(at, false, ctx, add);
          case 10:
            _addPreprocUnclosed(at, true, ctx, add);
        }
      }
      return;
    }
    final ifStack = <int>[];
    final regionStack = <int>[];
    for (final m in _preprocRe.allMatches(masked)) {
      final kind = m.group(1)!;
      switch (kind) {
        case 'if':
        case 'ifdef':
        case 'ifndef':
          ifStack.add(m.start);
        case 'endif':
          if (ifStack.isEmpty) {
            _addPreprocExtra(m.start, m.end - m.start, false, ctx, add);
          } else {
            ifStack.removeLast();
          }
        case 'region':
          regionStack.add(m.start);
        case 'endregion':
          if (regionStack.isEmpty) {
            _addPreprocExtra(m.start, m.end - m.start, true, ctx, add);
          } else {
            regionStack.removeLast();
          }
      }
    }
    for (final at in ifStack) {
      _addPreprocUnclosed(at, false, ctx, add);
    }
    for (final at in regionStack) {
      _addPreprocUnclosed(at, true, ctx, add);
    }
  }

  /// 多余的 `#endif` / `#endregion`。
  static void _addPreprocExtra(int at, int len, bool region, _Ctx ctx, _Add add) {
    add(
      at,
      len,
      LintSeverity.warning,
      'unclosed-preproc',
      region
          ? ctx.t('#endregion 没有对应的 #region', '#endregion without a matching #region')
          : ctx.t('#endif 没有对应的 #if', '#endif without a matching #if'),
    );
  }

  /// 到文件末尾都没闭合的 `#if` / `#region`（`len` 是固定值 3 / 7，与 Dart 一致）。
  static void _addPreprocUnclosed(int at, bool region, _Ctx ctx, _Add add) {
    add(
      at,
      region ? 7 : 3,
      LintSeverity.warning,
      'unclosed-preproc',
      region
          ? ctx.t('这个 #region 到文件末尾都没有 #endregion', 'this #region is never closed with #endregion')
          : ctx.t('这个 #if 到文件末尾都没有 #endif', 'this #if is never closed with #endif'),
    );
  }

  // ------------------------------ 大小写 ------------------------------

  static void _checkCase(
    String src,
    List<_Ident> idents,
    String langLabel,
    String? langKey,
    _Ctx ctx,
    _Add add,
  ) {
    if (idents.isEmpty) return;
    final known = _knownWords(langLabel, langKey);
    if (known.isEmpty) return;

    final declared = <String>{};
    for (final m in RegExp(
            r'\b(?:class|interface|struct|enum|namespace|function|func|def|var|let|const|val|record|macro|type)\s+([A-Za-z_$][\w$]*)')
        .allMatches(src)) {
      declared.add(m.group(1)!);
    }

    final counts = <String, int>{};
    for (final id in idents) {
      counts[id.text] = (counts[id.text] ?? 0) + 1;
    }
    // 一个词如果写错了一次、后面又写对过，说明用户知道正确写法，不必提示。
    final seen = <String>{};
    var emitted = 0;
    for (final id in idents) {
      if (emitted >= 12) break;
      final text = id.text;
      if (text.length < 3) continue;
      if (declared.contains(text)) continue;
      if (seen.contains(text)) continue;
      final canonical = known[text.toLowerCase()];
      if (canonical == null || canonical == text) continue;
      if ((counts[canonical] ?? 0) > 0) continue;
      seen.add(text);
      emitted++;
      add(
        id.start,
        text.length,
        LintSeverity.info,
        'case-mismatch',
        ctx.t('「$text」大小写可能写错了，该语言里写作「$canonical」',
            '"$text" may be misspelled - it is written "$canonical" in this language'),
        suggestion: ctx.t('改成 $canonical', 'change to $canonical'),
        replacement: canonical,
      );
    }
  }

  // ------------------------------ 未声明的名字 / 拼写 ------------------------------

  /// 整行只写了一个词时（`cons`），给出「这个名字不存在」而不是「缺分号」。
  ///
  /// 没有类型系统就不做真的语义分析，这里只处理最确定的一种情况：
  /// **本文件里只出现一次、且独占一行**的词 —— 它要么还没敲完，要么敲错了。
  /// 命中「大小写不敏感前缀」或「只差一个字符」时给出更具体的猜测。
  static void _checkUnknownIdentifiers(
    String src,
    List<_Ident> idents,
    String langLabel,
    String? langKey,
    _Ctx ctx,
    _Add add,
  ) {
    if (idents.isEmpty) return;
    // 不再 `src.split('\n')` 建整份行数组：这里只需要「某个标识符所在的那一行」
    // （`_lineTextAt` 只切那一段）。
    final counts = <String, int>{};
    for (final id in idents) {
      counts[id.text] = (counts[id.text] ?? 0) + 1;
    }

    // 候选池：本语言的关键字 / 标准库名 + 本文件里用过两次以上的词。
    final pool = <String, String>{};
    for (final w in CodeKeywords.forLanguage(langLabel, langKey ?? '')) {
      if (w.length < 2 || !_isIdStart(w.codeUnitAt(0))) continue;
      pool.putIfAbsent(w.toLowerCase(), () => w);
    }
    final docWords = <String, String>{};
    for (final e in counts.entries) {
      if (e.value < 2) continue;
      final lower = e.key.toLowerCase();
      final prev = docWords[lower];
      if (prev == null || (counts[prev] ?? 0) < e.value) docWords[lower] = e.key;
    }
    // 文件里自己的写法优先（用户显然在用它），关键字表只用来兜底。
    pool.addAll(docWords);

    var emitted = 0;
    final seen = <String>{};
    for (final id in idents) {
      if (emitted >= 6) break;
      final text = id.text;
      if (text.length < 3) continue;
      if (!seen.add(text)) continue;
      if ((counts[text] ?? 0) > 1) continue; // 出现多次：当作已声明过
      if (_lineTextAt(src, id.start) != text) continue; // 只处理独占一行的裸词
      final lower = text.toLowerCase();
      // 本身就是已知写法、或者只是大小写不对：都交给 case-mismatch，别重复报。
      if (pool.containsKey(lower)) continue;

      String? near;
      var nearScore = 0;
      for (final e in pool.entries) {
        final cand = e.value;
        var score = 0;
        if (lower.length >= 3 && e.key.startsWith(lower)) {
          // 大写开头（类型 / 命名空间 / 静态类）更像「还没敲完的类型名」。
          score = _isUpperStart(cand) ? 4 : 2;
        } else if (lower.length >= 4 && _withinOneEdit(lower, e.key)) {
          score = 1;
        }
        if (score == 0) continue;
        if (score > nearScore ||
            (score == nearScore && cand.length < (near?.length ?? 1 << 20))) {
          near = cand;
          nearScore = score;
        }
      }

      emitted++;
      add(
        id.start,
        text.length,
        LintSeverity.info,
        'unknown-identifier',
        near == null
            ? ctx.t('「$text」这个名字没有声明过，可能还没写完或者敲错了',
                '"$text" is not declared - incomplete or misspelled')
            : ctx.t('「$text」这个名字没有声明过，是不是想写「$near」？',
                '"$text" is not declared - did you mean "$near"?'),
        suggestion: near == null
            ? null
            : ctx.t('改成 $near（如果确实是它）', 'change to $near if that is what you meant'),
      );
    }
  }

  /// 点号后面的成员名拼错（`Console.WritLine`）。
  ///
  /// 只处理「本文件里只出现一次」的成员名，并在语言关键字 / 标准库表里找一个
  /// 「只差一个字母」且大小写风格一致的候选——这种情况下几乎都是打字漏字。
  static final RegExp _memberAccessRe = RegExp(r'\.\s*([A-Za-z_]\w*)');

  static void _checkMemberSpelling(
    String masked,
    String langLabel,
    String? langKey,
    _Ctx ctx,
    _Add add,
  ) {
    final words = CodeKeywords.forLanguage(langLabel, langKey ?? '');
    if (words.isEmpty) return;
    final pool = <String, String>{};
    for (final w in words) {
      if (w.length < 4 || !_isIdStart(w.codeUnitAt(0))) continue;
      pool.putIfAbsent(w.toLowerCase(), () => w);
    }
    if (pool.isEmpty) return;

    final counts = <String, int>{};
    for (final m in _memberAccessRe.allMatches(masked)) {
      final name = m.group(1)!;
      counts[name] = (counts[name] ?? 0) + 1;
    }

    var emitted = 0;
    final seen = <String>{};
    for (final m in _memberAccessRe.allMatches(masked)) {
      if (emitted >= 5) break;
      final name = m.group(1)!;
      if (name.length < 4) continue;
      if ((counts[name] ?? 0) > 1) continue;
      if (!seen.add(name)) continue;
      final lower = name.toLowerCase();
      if (pool.containsKey(lower)) continue; // 本身就是已知 API
      String? near;
      for (final e in pool.entries) {
        // 只差一个字母还不够：`Add` 与 `Any`、`Max` 与 `Min` 也就差一个字母，
        // 但它们是完全不同的成员。要求前 3 个字母一致，才像是「打漏/打错了一个字母」。
        if (e.key.length < 5 || lower.length < 5) continue;
        if (!lower.startsWith(e.key.substring(0, 3))) continue;
        if (!_withinOneEdit(lower, e.key)) continue;
        // 大小写风格要一致，否则 String 与 string 之间会互猜个没完。
        if (_isUpperStart(name) != _isUpperStart(e.value)) continue;
        near = e.value;
        break;
      }
      if (near == null) continue;
      final at = m.start + m.group(0)!.indexOf(name);
      emitted++;
      add(
        at,
        name.length,
        LintSeverity.info,
        'member-spelling',
        ctx.t('「$name」可能拼错了，是不是「$near」？', '"$name" may be misspelled - did you mean "$near"?'),
        suggestion: ctx.t('改成 $near（如果确实是它）', 'change to $near if that is what you meant'),
      );
    }
  }

  static bool _isUpperStart(String s) =>
      s.isNotEmpty && s.codeUnitAt(0) >= 0x41 && s.codeUnitAt(0) <= 0x5a;

  /// 两个词是否只差一个字符（插入 / 删除 / 替换），用于「打错字」的猜测。
  static bool _withinOneEdit(String a, String b) {
    final la = a.length;
    final lb = b.length;
    if ((la - lb).abs() > 1) return false;
    if (la == lb) {
      var diff = 0;
      for (var i = 0; i < la; i++) {
        if (a.codeUnitAt(i) != b.codeUnitAt(i)) {
          diff++;
          if (diff > 1) return false;
        }
      }
      return diff == 1;
    }
    final longer = la > lb ? a : b;
    final shorter = la > lb ? b : a;
    var i = 0;
    var j = 0;
    var skipped = false;
    while (i < longer.length && j < shorter.length) {
      if (longer.codeUnitAt(i) == shorter.codeUnitAt(j)) {
        i++;
        j++;
        continue;
      }
      if (skipped) return false;
      skipped = true;
      i++;
    }
    return true;
  }

  // ------------------------------ 缩进 ------------------------------

  static void _checkIndent(String src, bool blockIndent, _Ctx ctx, _Add add, {List<int>? kernel}) {
    if (kernel != null) {
      // 内核里 kind 3 = 混合制表符缩进（len = 缩进宽度）、
      // kind 4 = 块缩进（len = 缩进宽度，p1 = 这一行的原始长度）。
      for (var k = 0; k + 3 < kernel.length; k += 4) {
        final kind = kernel[k + 2];
        if (kind != 3 && kind != 4) continue;
        final lineStart = kernel[k];
        final indent = kernel[k + 1];
        if (kind == 3) {
          _addMixedIndent(lineStart, indent, ctx, add);
          continue;
        }
        final rawLen = kernel[k + 3];
        final trimmed = src.substring(lineStart + indent, lineStart + rawLen);
        _addBlockIndent(lineStart, indent, _prevNonEmptyIndent(src, lineStart), trimmed, ctx, add);
      }
      return;
    }
    final lines = src.split('\n');
    var offset = 0;
    var prevIndent = 0;
    var prevTrimmed = '';
    for (final raw in lines) {
      final lineStart = offset;
      offset += raw.length + 1;
      final trimmed = raw.trimLeft();
      if (trimmed.isEmpty) continue;
      final indent = raw.length - trimmed.length;
      final lead = raw.substring(0, indent);

      if (lead.contains(' ') && lead.contains('\t')) {
        _addMixedIndent(lineStart, indent, ctx, add);
      }

      if (blockIndent && prevTrimmed.endsWith(':') && !prevTrimmed.startsWith('#')) {
        if (indent <= prevIndent) {
          _addBlockIndent(lineStart, indent, prevIndent, trimmed, ctx, add);
        }
      }

      prevIndent = indent;
      prevTrimmed = _trimRight(raw);
    }
  }

  /// 表意文字缩进：这一行同时用了空格和制表符。
  static void _addMixedIndent(int lineStart, int indent, _Ctx ctx, _Add add) {
    add(lineStart, indent, LintSeverity.warning, 'mixed-indent',
        ctx.t('这一行同时用了空格和制表符缩进', 'this line mixes spaces and tabs'),
        suggestion: ctx.t('统一改成空格（该语言对缩进敏感）', 'use spaces only'));
  }

  /// 上一行以「:」结尾时，这一行应该缩进一层。
  static void _addBlockIndent(
      int lineStart, int indent, int prevIndent, String trimmed, _Ctx ctx, _Add add) {
    final newIndent = ' ' * (prevIndent + 4);
    add(lineStart, indent, LintSeverity.warning, 'block-indent',
        ctx.t('上一行以「:」结尾，这一行应该缩进一层', 'previous line ends with ":" - this line should be indented'),
        suggestion: ctx.t('再缩进 4 个空格', 'indent by 4 spaces'), replacement: newIndent + trimmed);
  }

  /// [lineStart] 这一行之前、最近一个非空行的缩进宽度（= Dart 循环里的 `prevIndent`）。
  /// 只有「块缩进」诊断才会调它（极少见），从行首往回找一行即可，比让内核多带一个
  /// 字段划算。
  static int _prevNonEmptyIndent(String src, int lineStart) {
    // `lineStart - 1` 就是当前行前面那个 `\n`，所以上一行的内容是 [start, lineStart-1)。
    var lineEnd = lineStart - 1;
    while (lineEnd > 0) {
      final nl = lineEnd > 1 ? src.lastIndexOf('\n', lineEnd - 1) : -1;
      final start = nl + 1;
      final raw = src.substring(start, lineEnd);
      final trimmed = raw.trimLeft();
      if (trimmed.isNotEmpty) return raw.length - trimmed.length;
      if (nl < 0) return 0;
      lineEnd = nl;
    }
    return 0;
  }

  // ------------------------------ 条件里赋值 ------------------------------

  /// `if (` / `while (`（原来每次检查都现建一个 RegExp）。
  static final RegExp _assignCondRe = RegExp(r'\b(?:if|while)\s*\(');

  static void _checkAssignmentCondition(String src, String langLabel, _Ctx ctx, _Add add) {
    final re = _assignCondRe;
    for (final m in re.allMatches(src)) {
      var i = m.end;
      var depth = 1;
      final start = i;
      while (i < src.length && depth > 0) {
        final c = src[i];
        if (c == '(') depth++;
        if (c == ')') depth--;
        if (depth == 0) break;
        i++;
      }
      if (depth != 0) continue;
      final inner = src.substring(start, i);
      // C++/C# 的 if (auto p = f()) / if (var x = ...) 是合法的初始化语句。
      if (_initDeclRe.hasMatch(inner)) {
        continue;
      }
      for (var k = 0; k < inner.length; k++) {
        if (inner[k] != '=') continue;
        final prev = k > 0 ? inner[k - 1] : '';
        final next = k + 1 < inner.length ? inner[k + 1] : '';
        if (next == '=' || prev == '=' || prev == '!' || prev == '<' || prev == '>' || prev == ':' || prev == '~') {
          continue;
        }
        if (next == '>') continue;
        add(
          start + k,
          1,
          LintSeverity.warning,
          'assign-in-condition',
          ctx.t('条件里用了赋值「=」，是不是想写「==」？', 'assignment "=" inside a condition - did you mean "=="?'),
          suggestion: ctx.t('如果不是故意赋值，改成 ==', 'use == unless the assignment is intended'),
        );
        break;
      }
    }
  }

  // ------------------------------ 块关键字配对（非大括号语言） ------------------------------

  static void _checkBlockPairs(String src, String masked, String key, _Ctx ctx, _Add add) {
    final rules = _pairRules[key];
    if (rules == null || rules.isEmpty) return;
    // 逐行扫，不再 `masked.split('\n')` 建行数组（2 MB 的脚本就是几万个子串 + 一个
    // 列表）；空行判断用不分配子串的 `_isBlankLine`（`line.trim().isEmpty` 在带缩进
    // 的行上会现造一个字符串）。
    // 另外：收尾正则若是 `^` 锚定（非 multiLine），一行里最多命中一次 → `hasMatch`
    // 就够，不必走 `allMatches(...).length` 给每个命中造 RegExpMatch + 迭代器。
    final anchored = <bool>[
      for (final r in rules) r.close.pattern.startsWith('^') && !r.close.isMultiLine,
    ];
    final opens = List<int>.filled(rules.length, 0);
    final closes = List<int>.filled(rules.length, 0);
    final lastLine = List<int>.filled(rules.length, -1);

    var lineIndex = 0;
    var pos = 0;
    final n = masked.length;
    while (true) {
      final nl = masked.indexOf('\n', pos);
      final line = masked.substring(pos, nl < 0 ? n : nl);
      if (!_isBlankLine(line)) {
        for (var r = 0; r < rules.length; r++) {
          final rule = rules[r];
          final hasOpen = rule.open.hasMatch(line);
          final closeCount =
              anchored[r] ? (rule.close.hasMatch(line) ? 1 : 0) : rule.close.allMatches(line).length;
          // 同一行里既开又关（`if ...; fi` / `begin x end`）：自平衡，不计。
          if (hasOpen && closeCount > 0) {
            lastLine[r] = lineIndex;
            continue;
          }
          if (hasOpen) opens[r]++;
          if (closeCount > 0) closes[r] += closeCount;
          if (hasOpen || closeCount > 0) lastLine[r] = lineIndex;
        }
      }
      lineIndex++;
      if (nl < 0) break;
      pos = nl + 1;
    }

    for (var r = 0; r < rules.length; r++) {
      final diff = opens[r] - closes[r];
      if (diff == 0) continue;
      final rule = rules[r];
      final at = _offsetOfLine(src, lastLine[r] < 0 ? lineIndex - 1 : lastLine[r]);
      if (diff > 0) {
        add(
          at,
          0,
          LintSeverity.warning,
          'block-unclosed',
          ctx.t('${rule.name} 少了 ${diff} 个「${rule.closeName}」', '${rule.name} is missing $diff "${rule.closeName}"'),
          suggestion: ctx.t('检查是不是有块没有闭合', 'check for an unclosed block'),
        );
      } else {
        add(
          at,
          0,
          LintSeverity.warning,
          'block-extra',
          ctx.t('多出 ${-diff} 个「${rule.closeName}」，没有对应的「${rule.openName}」',
              '${-diff} extra "${rule.closeName}" without a matching "${rule.openName}"'),
          suggestion: ctx.t('删掉多余的收尾关键字', 'remove the extra terminator'),
        );
      }
    }
  }

  // ------------------------------ HTML 标签配平 ------------------------------

  static const Set<String> _voidTags = <String>{
    'area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input', 'link', 'meta', //
    'param', 'source', 'track', 'wbr', '!doctype',
  };

  /// `<script>` / `<style>` 整块（这两个模式原来在每次检查里现建，提到这里编译一次）。
  static final RegExp _htmlRawScriptRe =
      RegExp(r'<script\b[^>]*>[\s\S]*?</script\s*>', caseSensitive: false);
  static final RegExp _htmlRawStyleRe =
      RegExp(r'<style\b[^>]*>[\s\S]*?</style\s*>', caseSensitive: false);

  /// HTML 标签 / 注释 / PI 的整块匹配（同上，原来每次检查都现建一个）。
  static final RegExp _htmlTagRe = RegExp(
      "<!--[\\s\\S]*?-->|<![^>]*>|<\\?[^>]*\\?>|<\\/?([a-zA-Z][\\w:-]*)((?:\\\"[^\\\"]*\\\"|'[^']*'|[^>\\\"'])*)>");

  static void _checkHtmlTags(String src, _Ctx ctx, _Add add) {
    // script / style 里的 `<` 不是标签，先整体挖掉（长度用空格补齐以保留偏移）。
    var text = src;
    for (final rawBlock in <RegExp>[_htmlRawScriptRe, _htmlRawStyleRe]) {
      text = text.replaceAllMapped(rawBlock, (m) => ' ' * m.group(0)!.length);
    }

    final re = _htmlTagRe;
    final stack = <(String, int)>[];
    for (final m in re.allMatches(text)) {
      final raw = m.group(0)!;
      if (raw.startsWith('<!--') || raw.startsWith('<!') || raw.startsWith('<?')) continue;
      final name = (m.group(1) ?? '').toLowerCase();
      if (name.isEmpty) continue;
      final selfClose = raw.endsWith('/>') || _voidTags.contains(name);
      final isClose = raw.startsWith('</');
      if (isClose) {
        if (stack.isEmpty) {
          add(m.start, raw.length, LintSeverity.error, 'tag-unmatched',
              ctx.t('多余的 </$name>：前面没有对应的开标签', 'extra </$name>: no matching open tag'));
          continue;
        }
        final (openName, openAt) = stack.removeLast();
        if (openName != name) {
          add(
              m.start,
              raw.length,
              LintSeverity.error,
              'tag-mismatch',
              ctx.t('标签不匹配：<$openName>（第 ${_lineOfOffset(src, openAt)} 行）被 </$name> 关闭',
                  'tag mismatch: <$openName> (line ${_lineOfOffset(src, openAt)}) closed by </$name>'));
        }
      } else if (!selfClose) {
        stack.add((name, m.start));
      }
    }
    if (stack.isNotEmpty) {
      final (name, at) = stack.last;
      add(
        src.length,
        0,
        LintSeverity.error,
        'tag-unclosed',
        ctx.t('有 ${stack.length} 个标签没有闭合（最后一个 <$name> 在第 ${_lineOfOffset(src, at)} 行）',
            '${stack.length} unclosed tag(s), last one <$name> on line ${_lineOfOffset(src, at)}'),
        suggestion: ctx.t('补上 </$name>', 'append </$name>'),
      );
    }
  }

  // ------------------------------ Markdown 围栏 ------------------------------

  static void _checkFences(String src, _Ctx ctx, _Add add) {
    final lines = src.split('\n');
    var offset = 0;
    var backticks = 0;
    var tildes = 0;
    var lastBacktickOffset = 0;
    var lastTildeOffset = 0;
    for (final line in lines) {
      final head = line.trimLeft();
      if (head.startsWith('```')) {
        backticks++;
        lastBacktickOffset = offset;
      } else if (head.startsWith('~~~')) {
        tildes++;
        lastTildeOffset = offset;
      }
      offset += line.length + 1;
    }
    if (backticks.isOdd) {
      add(lastBacktickOffset, 3, LintSeverity.warning, 'fence-unclosed',
          ctx.t('代码块围栏 ``` 没有闭合', 'code fence ``` is not closed'),
          suggestion: ctx.t('在文末补一行 ```', 'add a closing ``` line'));
    }
    if (tildes.isOdd) {
      add(lastTildeOffset, 3, LintSeverity.warning, 'fence-unclosed',
          ctx.t('代码块围栏 ~~~ 没有闭合', 'code fence ~~~ is not closed'),
          suggestion: ctx.t('在文末补一行 ~~~', 'add a closing ~~~ line'));
    }
  }

  // ------------------------------ ini / properties ------------------------------

  static void _checkIni(String src, _Ctx ctx, _Add add) {
    final lines = src.split('\n');
    var offset = 0;
    final seen = <String>{};
    String? section;
    for (final line in lines) {
      final lineStart = offset;
      offset += line.length + 1;
      final trimmed = line.trim();
      if (trimmed.isEmpty || trimmed.startsWith('#') || trimmed.startsWith(';')) continue;
      if (trimmed.startsWith('[') && trimmed.endsWith(']')) {
        section = trimmed;
        seen.clear();
        continue;
      }
      // properties / ini 支持行尾反斜杠续行
      if (trimmed.endsWith('\\')) continue;
      final eq = trimmed.indexOf('=');
      final colon = trimmed.indexOf(':');
      final sep = eq >= 0 ? eq : colon;
      if (sep <= 0) {
        add(lineStart, line.length, LintSeverity.warning, 'ini-line',
            ctx.t('这一行既不是 [section] 也不是 key = value', 'not a [section] and not key = value'),
            suggestion: ctx.t('补上 = 与值，或改成注释', 'add "= value" or make it a comment'));
        continue;
      }
      final name = trimmed.substring(0, sep).trim().toLowerCase();
      if (!seen.add(name)) {
        add(lineStart, sep, LintSeverity.info, 'ini-duplicate',
            ctx.t('「${trimmed.substring(0, sep).trim()}」在 ${section ?? '全局'} 段里重复出现',
                'duplicate key "${trimmed.substring(0, sep).trim()}" in ${section ?? 'global'}'));
      }
    }
  }

  // ------------------------------ YAML ------------------------------

  static void _checkYaml(String src, _Ctx ctx, _Add add) {
    final lines = src.split('\n');
    var offset = 0;
    for (final line in lines) {
      final lineStart = offset;
      offset += line.length + 1;
      final trimmed = line.trimLeft();
      if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
      if (line.startsWith('\t')) {
        add(lineStart, 1, LintSeverity.error, 'yaml-tab',
            ctx.t('YAML 不允许用 tab 缩进', 'YAML does not allow tab indentation'),
            suggestion: ctx.t('换成空格', 'use spaces'));
      }
    }
  }

  // ------------------------------ Makefile ------------------------------

  static void _checkMakefile(String src, _Ctx ctx, _Add add) {
    final lines = src.split('\n');
    var offset = 0;
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final lineStart = offset;
      offset += line.length + 1;
      if (line.trim().isEmpty || line.trimLeft().startsWith('#')) continue;
      if (line.startsWith('\t')) continue;
      // 上一行是 target（含冒号、不以 tab 开头）而本行用空格缩进 → 命令行的 tab 被编辑器换成了空格
      if (line.startsWith('  ') && i > 0) {
        final prev = lines[i - 1].trimRight();
        if (prev.contains(':') && !prev.startsWith('\t') && !prev.endsWith('\\')) {
          add(lineStart, line.length - line.trimLeft().length, LintSeverity.error, 'makefile-tab',
              ctx.t('Makefile 的命令行必须以 tab 开头', 'Makefile recipe lines must start with a tab'),
              suggestion: ctx.t('把行首缩进换成 tab', 'replace the indentation with a tab'));
        }
      }
    }
  }

  // ------------------------------ CSS 声明 ------------------------------

  static void _checkCssDecls(String src, _Ctx ctx, _Add add) {
    final lines = src.split('\n');
    var offset = 0;
    var depth = 0;
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final lineStart = offset;
      offset += line.length + 1;
      for (final ch in line.split('')) {
        if (ch == '{') depth++;
        if (ch == '}') depth = depth > 0 ? depth - 1 : 0;
      }
      final trimmed = _trimRight(line).trim();
      if (trimmed.isEmpty || depth == 0) continue;
      if (trimmed.startsWith('//') || trimmed.startsWith('/*') || trimmed.startsWith('*')) continue;
      if (trimmed.startsWith('@')) continue;
      final last = trimmed[trimmed.length - 1];
      if (';{},'.contains(last)) continue;
      if (!trimmed.contains(':')) continue;
      // 值跨行（下一行缩进更深或本行以 ( , [ 结尾）→ 不判
      var nextHead = '';
      for (var k = i + 1; k < lines.length; k++) {
        final t = lines[k].trim();
        if (t.isEmpty) continue;
        nextHead = t;
        break;
      }
      if (nextHead.startsWith('}') || nextHead.startsWith(')')) continue;
      add(
        lineStart + _trimRight(line).length,
        0,
        LintSeverity.warning,
        'css-semicolon',
        ctx.t('这条声明可能缺少分号', 'missing semicolon after this declaration'),
        suggestion: ctx.t('补上 ;', 'add ;'),
        replacement: ';',
      );
    }
  }

  // ------------------------------ 已知词（大小写纠错用） ------------------------------

  static final Map<String, Map<String, String>> _knownCache = <String, Map<String, String>>{};

  static Map<String, String> _knownWords(String langLabel, String? langKey) {
    final cacheKey = '${langKey ?? ''}|$langLabel';
    final cached = _knownCache[cacheKey];
    if (cached != null) return cached;

    // forLanguage 的 key 是非空 String（默认 ''），langKey 可能为 null。
    final words = CodeKeywords.forLanguage(langLabel, langKey ?? '');
    final lower = <String, String>{};
    final dup = <String>{};
    for (final w in words) {
      if (w.length < 3) continue;
      if (!_isIdStart(w.codeUnitAt(0))) continue;
      final l = w.toLowerCase();
      if (l == w) continue; // 全小写词（关键字）不作大小写纠错目标
      final existing = lower[l];
      if (existing != null && existing != w) dup.add(l);
      lower[l] = w;
    }
    for (final d in dup) {
      lower.remove(d);
    }
    _knownCache[cacheKey] = lower;
    return lower;
  }

  // ------------------------------ 排版风格（默认关） ------------------------------

  /// 行尾空白 / 连续空行 / 文件末尾换行。
  ///
  /// 这三条不影响编译，所以归到「风格」里默认关——真要看的时候在设置里打开。
  static void _checkStyle(String src, _Ctx ctx, _Add add, {List<int>? kernel}) {
    if (kernel != null) {
      // kind 5 = 行尾空白（len = 尾随空白个数）、kind 6 = 连续空行（len = 0）。
      for (var k = 0; k + 3 < kernel.length; k += 4) {
        final kind = kernel[k + 2];
        if (kind == 5) {
          _addTrailingSpace(kernel[k], kernel[k + 1], ctx, add);
        } else if (kind == 6) {
          _addBlankLines(kernel[k], ctx, add);
        }
      }
      _addEofNewline(src, ctx, add);
      return;
    }
    final lines = src.split('\n');
    var offset = 0;
    var blankRun = 0;
    for (final raw in lines) {
      final lineStart = offset;
      offset += raw.length + 1;
      // CRLF：先把 \r 摘掉再判断，否则每一行都会被算成「行尾空白」。
      final body = raw.endsWith('\r') ? raw.substring(0, raw.length - 1) : raw;
      final trimmed = _trimRight(body);
      if (body.trim().isNotEmpty && trimmed.length != body.length) {
        _addTrailingSpace(lineStart + trimmed.length, body.length - trimmed.length, ctx, add);
      }
      if (body.trim().isEmpty) {
        blankRun++;
        if (blankRun == 3) {
          _addBlankLines(lineStart, ctx, add);
        }
      } else {
        blankRun = 0;
      }
    }
    _addEofNewline(src, ctx, add);
  }

  /// 行尾有多余空白。
  static void _addTrailingSpace(int at, int trailing, _Ctx ctx, _Add add) {
    add(
      at,
      trailing,
      LintSeverity.info,
      'trailing-space',
      ctx.t('行尾有多余的空格', 'trailing whitespace'),
      suggestion: ctx.t('删掉行尾空白', 'remove it'),
      replacement: '',
    );
  }

  /// 连续空行超过两行（只在第 3 个空行上报一条）。
  static void _addBlankLines(int lineStart, _Ctx ctx, _Add add) {
    add(
      lineStart,
      0,
      LintSeverity.info,
      'blank-lines',
      ctx.t('连续空行超过两行', 'more than two consecutive blank lines'),
      suggestion: ctx.t('留一两个空行就够', 'keep one or two blank lines'),
    );
  }

  /// 文件末尾没有换行（O(1) 判断，两条路径共用）。
  static void _addEofNewline(String src, _Ctx ctx, _Add add) {
    if (src.isEmpty || src.endsWith('\n')) return;
    add(
      src.length,
      0,
      LintSeverity.info,
      'eof-newline',
      ctx.t('文件末尾没有换行', 'no newline at end of file'),
      suggestion: ctx.t('补一个换行', 'add a newline'),
      replacement: '\n',
    );
  }

  // ------------------------------ 工具 ------------------------------

  static String? _fullWidthOf(int c) {
    switch (c) {
      case 0xFF1B:
        return '；';
      case 0xFF0C:
        return '，';
      case 0xFF08:
        return '（';
      case 0xFF09:
        return '）';
      case 0xFF1D:
        return '＝';
      case 0x201C:
        return '“';
      case 0x201D:
        return '”';
      case 0x2018:
        return '‘';
      case 0x2019:
        return '’';
      case 0xFF5B:
        return '｛';
      case 0xFF5D:
        return '｝';
      case 0xFF05:
        return '％';
      case 0xFF1A:
        return '：';
      case 0x3002:
        return '。';
      case 0xFF01:
        return '！';
    }
    return null;
  }

  static String _trimRight(String s) {
    var end = s.length;
    while (end > 0) {
      final c = s.codeUnitAt(end - 1);
      if (c == 32 || c == 9 || c == 13) {
        end--;
      } else {
        break;
      }
    }
    return end == s.length ? s : s.substring(0, end);
  }

  /// `offset` 所在那一行的内容（去掉首尾空白）。只切这一行，不做整份 `split('\n')`。
  ///
  /// 与 `src.split('\n')[lineOf(offset)].trim()` 逐字一致：行首 = 上一个 `\n` 之后，
  /// 行尾 = 下一个 `\n`（没有则到文本末尾）。
  static String _lineTextAt(String src, int offset) {
    final start = offset <= 0 ? 0 : src.lastIndexOf('\n', offset - 1) + 1;
    var end = src.indexOf('\n', offset);
    if (end < 0) end = src.length;
    return src.substring(start, end).trim();
  }

  static int _offsetOfLine(String src, int line) {
    if (line <= 0) return 0;
    var count = 0;
    for (var i = 0; i < src.length; i++) {
      if (src.codeUnitAt(i) == _lf) {
        count++;
        if (count == line) return i + 1;
      }
    }
    return src.length;
  }

  static int _lineOfOffset(String src, int offset) {
    var line = 1;
    final limit = offset < src.length ? offset : src.length;
    for (var i = 0; i < limit; i++) {
      if (src.codeUnitAt(i) == _lf) line++;
    }
    return line;
  }

  /// 非大括号语言的「块关键字配对」表。
  ///
  /// 只统计**行首**的开关键字（Ruby 的 `x = 1 if y` 这种修饰语不算），
  /// 且同一行里既开又关（`if ...; fi`）的跳过，避免误报。
  static final Map<String, List<_PairRule>> _pairRules = <String, List<_PairRule>>{
    'bash': <_PairRule>[
      _PairRule(RegExp(r'^\s*if\b'), RegExp(r'\bfi\b'), 'if … fi', 'if', 'fi'),
      _PairRule(RegExp(r'^\s*case\b'), RegExp(r'\besac\b'), 'case … esac', 'case', 'esac'),
      _PairRule(RegExp(r'^\s*(for|while|until|select)\b'), RegExp(r'\bdone\b'), '循环 … done', '循环', 'done'),
    ],
    'sh': <_PairRule>[
      _PairRule(RegExp(r'^\s*if\b'), RegExp(r'\bfi\b'), 'if … fi', 'if', 'fi'),
      _PairRule(RegExp(r'^\s*case\b'), RegExp(r'\besac\b'), 'case … esac', 'case', 'esac'),
      _PairRule(RegExp(r'^\s*(for|while|until|select)\b'), RegExp(r'\bdone\b'), '循环 … done', '循环', 'done'),
    ],
    'zsh': <_PairRule>[
      _PairRule(RegExp(r'^\s*if\b'), RegExp(r'\bfi\b'), 'if … fi', 'if', 'fi'),
      _PairRule(RegExp(r'^\s*case\b'), RegExp(r'\besac\b'), 'case … esac', 'case', 'esac'),
      _PairRule(RegExp(r'^\s*(for|while|until|select)\b'), RegExp(r'\bdone\b'), '循环 … done', '循环', 'done'),
    ],
    'lua': <_PairRule>[
      _PairRule(RegExp(r'^\s*(if|for|while|function)\b'), RegExp(r'^\s*end\b'), 'block … end', 'block', 'end'),
      _PairRule(RegExp(r'^\s*repeat\b'), RegExp(r'^\s*until\b'), 'repeat … until', 'repeat', 'until'),
    ],
    'ruby': <_PairRule>[
      _PairRule(
          RegExp(r'^\s*(if|unless|case|begin|while|until|for|def|class|module|do)\b'),
          RegExp(r'^\s*end\b'),
          'block … end',
          'block',
          'end'),
    ],
    'crystal': <_PairRule>[
      _PairRule(RegExp(r'^\s*(if|unless|case|def|class|module|while|until|begin)\b'), RegExp(r'^\s*end\b'),
          'block … end', 'block', 'end'),
    ],
    'elixir': <_PairRule>[
      _PairRule(RegExp(r'^\s*(def|defp|defmodule|if|unless|case|cond|with|for|try|receive)\b'),
          RegExp(r'^\s*end\b'), 'block … end', 'block', 'end'),
    ],
    'matlab': <_PairRule>[
      _PairRule(RegExp(r'^\s*(if|for|parfor|while|switch|function|try)\b'), RegExp(r'^\s*end\b'), 'block … end',
          'block', 'end'),
    ],
    'octave': <_PairRule>[
      _PairRule(RegExp(r'^\s*(if|for|while|switch|function|try)\b'), RegExp(r'^\s*end\b'), 'block … end',
          'block', 'end'),
    ],
    'pascal': <_PairRule>[
      _PairRule(RegExp(r'^\s*begin\b', caseSensitive: false), RegExp(r'^\s*end\b', caseSensitive: false),
          'begin … end', 'begin', 'end'),
    ],
    'delphi': <_PairRule>[
      _PairRule(RegExp(r'^\s*begin\b', caseSensitive: false), RegExp(r'^\s*end\b', caseSensitive: false),
          'begin … end', 'begin', 'end'),
    ],
    'vb': <_PairRule>[
      _PairRule(
          RegExp(r'^\s*(public |private |protected |friend |shared )*(sub|function|class|module|property)\b',
              caseSensitive: false),
          RegExp(r'^\s*end\s+(sub|function|class|module|property)\b', caseSensitive: false),
          'Sub/Function … End Sub',
          'Sub/Function',
          'End Sub'),
    ],
    'vbnet': <_PairRule>[
      _PairRule(
          RegExp(r'^\s*(public |private |protected |friend |shared )*(sub|function|class|module|property)\b',
              caseSensitive: false),
          RegExp(r'^\s*end\s+(sub|function|class|module|property)\b', caseSensitive: false),
          'Sub/Function … End Sub',
          'Sub/Function',
          'End Sub'),
    ],
    'fortran': <_PairRule>[
      _PairRule(RegExp(r'^\s*do\b', caseSensitive: false), RegExp(r'^\s*end\s*do\b', caseSensitive: false),
          'do … end do', 'do', 'end do'),
      _PairRule(RegExp(r'^\s*if\b.*\bthen\b', caseSensitive: false), RegExp(r'^\s*end\s*if\b', caseSensitive: false),
          'if … end if', 'if', 'end if'),
      // 只认「单独一行的 end」，否则 end do / end if 会被重复计数
      _PairRule(RegExp(r'^\s*(subroutine|function)\b', caseSensitive: false),
          RegExp(r'^\s*end\s*$', caseSensitive: false), 'function … end', 'subroutine/function', 'end'),
    ],
    'ada': <_PairRule>[
      _PairRule(RegExp(r'^\s*begin\b', caseSensitive: false), RegExp(r'^\s*end\b', caseSensitive: false),
          'begin … end', 'begin', 'end'),
    ],
  };
}

class _PairRule {
  final RegExp open;
  final RegExp close;

  /// 人类可读的名字，例如 `if … fi`。
  final String name;
  final String openName;
  final String closeName;

  const _PairRule(this.open, this.close, this.name, this.openName, this.closeName);
}

/// 双语消息。
class _Ctx {
  final bool chinese;
  const _Ctx(this.chinese);

  String t(String zh, String en) => chinese ? zh : en;
}

typedef _Add = void Function(
  int start,
  int length,
  LintSeverity severity,
  String code,
  String message, {
  String? suggestion,
  String? replacement,
});

class _Ident {
  final String text;
  final int start;
  const _Ident(this.text, this.start);
}

class _Open {
  final int ch;
  final int at;
  const _Open(this.ch, this.at);
}

/// 行首偏移索引（行号 ↔ 偏移）。
class _LineIndex {
  final List<int> starts;

  _LineIndex(String src) : starts = _build(src);

  static List<int> _build(String src) {
    final list = <int>[0];
    for (var i = 0; i < src.length; i++) {
      if (src.codeUnitAt(i) == 10) list.add(i + 1);
    }
    return list;
  }

  int lineOf(int offset) {
    var lo = 0;
    var hi = starts.length - 1;
    if (offset <= 0) return 0;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (starts[mid] <= offset) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }
}

/// 一条可开关的检查规则。
class LintRule {
  final String code;
  final String nameZh;
  final String nameEn;

  /// 「排版风格」类规则：默认关，开了才查（不检查也不影响编译）。
  final bool style;

  const LintRule(this.code, this.nameZh, this.nameEn, {this.style = false});
}

/// 全部规则清单（设置面板按这个列出开关）。
class LintRules {
  static const List<LintRule> all = <LintRule>[
    LintRule('unclosed-string', '字符串 / 块注释未闭合', 'Unterminated string or comment'),
    LintRule('unclosed-bracket', '括号未闭合', 'Unclosed bracket'),
    LintRule('extra-bracket', '多余的括号', 'Extra bracket'),
    LintRule('bracket-mismatch', '括号类型不匹配', 'Mismatched bracket'),
    LintRule('missing-semicolon', '缺少分号', 'Missing semicolon'),
    LintRule('missing-paren', '关键字后面缺括号', 'Missing parenthesis after keyword'),
    LintRule('case-colon', 'case 后面缺冒号', 'Missing colon after case'),
    LintRule('type-body', '类型声明缺 {', 'Missing "{" after type declaration'),
    LintRule('unclosed-preproc', '#if / #region 不配对', 'Unbalanced #if / #region'),
    LintRule('case-mismatch', '大小写可能写错', 'Possible casing mistake'),
    LintRule('unknown-identifier', '名字没有声明过（拼写 / 没写完）', 'Undeclared identifier (spelling)'),
    LintRule('member-spelling', '成员名可能拼错', 'Possible typo in member name'),
    LintRule('mixed-indent', '缩进混用空格与 tab', 'Mixed spaces and tabs'),
    LintRule('block-indent', '缺少一级缩进', 'Missing indentation'),
    LintRule('assign-in-condition', '条件里用了赋值', 'Assignment inside condition'),
    LintRule('full-width', '代码里混入全角符号', 'Full-width character in code'),
    LintRule('json-header', 'JSON 语法错误', 'JSON syntax error'),
    LintRule('jsonc', 'JSONC（注释 / 尾逗号）', 'JSONC (comments / trailing comma)'),
    LintRule('markup', 'XML 语法错误', 'XML syntax error'),
    LintRule('tag-unmatched', '多余的闭合标签', 'Unmatched closing tag'),
    LintRule('tag-mismatch', '标签不匹配', 'Mismatched tag'),
    LintRule('tag-unclosed', '标签未闭合', 'Unclosed tag'),
    LintRule('fence-unclosed', '代码围栏未闭合', 'Unclosed code fence'),
    LintRule('ini-line', 'ini 行格式错误', 'Bad ini line'),
    LintRule('ini-duplicate', 'ini 重复键', 'Duplicate ini key'),
    LintRule('yaml-tab', 'YAML 用了 tab 缩进', 'YAML tab indentation'),
    LintRule('makefile-tab', 'Makefile 命令行不是 tab', 'Makefile recipe not tab-indented'),
    LintRule('css-semicolon', 'CSS 声明缺分号', 'CSS missing semicolon'),
    LintRule('block-unclosed', '代码块未闭合（if/fi、begin/end…）', 'Unclosed block (if/fi, begin/end…)'),
    LintRule('block-extra', '多余的块结尾', 'Extra block terminator'),
    // 排版风格（默认关）
    LintRule('trailing-space', '行尾多余空格', 'Trailing whitespace', style: true),
    LintRule('blank-lines', '连续空行过多', 'Too many blank lines', style: true),
    LintRule('eof-newline', '文件末尾缺换行', 'Missing newline at end of file', style: true),
  ];

  /// 排版风格类规则的代码（默认禁用，`styleRules` 打开才生效）。
  static const Set<String> styleCodes = <String>{
    'trailing-space',
    'blank-lines',
    'eof-newline',
  };

  static LintRule? byCode(String code) {
    for (final rule in all) {
      if (rule.code == code) return rule;
    }
    return null;
  }
}
