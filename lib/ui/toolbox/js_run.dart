import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:code_forge/code_forge.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:re_highlight/styles/monokai-sublime.dart';
import 'package:flutter_js/flutter_js.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/ui/component/lint_issue_bar.dart';
import 'package:proxypin/ui/component/search/finder.dart';
import 'package:proxypin/ui/component/lint_binding.dart';
import 'package:proxypin/ui/component/tool_action_bar.dart';
import 'package:proxypin/utils/code_lint.dart';
import 'package:proxypin/utils/js_compiler.dart';
import 'package:proxypin/utils/platform.dart';
import 'package:proxypin/utils/text_file_reader.dart';
import 'package:proxypin/network/util/js_deobfuscator.dart';
import 'package:re_highlight/languages/javascript.dart';
import 'package:proxypin/network/components/js/file.dart';
import 'package:proxypin/network/components/js/md5.dart';
import 'package:proxypin/network/components/js/xhr.dart';

class JavaScript extends StatefulWidget {
  final String? windowId;

  const JavaScript({super.key, this.windowId});

  @override
  State<StatefulWidget> createState() {
    return _JavaScriptState();
  }
}

class _JavaScriptState extends State<JavaScript> {
  //重置环境
  static bool resetEnvironment = true;

  static JavascriptRuntime? flutterJs;

  /// 还活着的 JS 工具页数量。
  ///
  /// [flutterJs] 是 static 共享的（桌面多窗口会同时开两个 JS 页）：以前 dispose
  /// 无条件 `flutterJs?.dispose(); flutterJs = null;`，关掉其中一个窗口就把另一个
  /// 正在用的引擎释放掉，剩下那个页面下一次「运行」直接空指针崩溃。改成引用计数，
  /// 最后一个页面关闭时才释放。
  static int _livePages = 0;

  late CodeForgeController code;

  late final LintBinding _lintBinding = LintBinding();

  List<Text> outLines = [];

  /// 原始输出文本（复制用）。以前直接 `outLines.join('\n')`，Text 的 toString 是
  /// `Instance of 'Text'`，复制出来全是垃圾。
  final List<String> _outTexts = [];

  ScrollController outputScrollController = ScrollController();

  /// 被用户静音的问题级别（和编辑器的「问题栏」同一套语义）。
  Set<LintSeverity> _muted = <LintSeverity>{};

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  void initState() {
    super.initState();
    _livePages++;
    if (resetEnvironment || flutterJs == null) {
      flutterJs = getJavascriptRuntime(xhr: false);
    }
    // register channel callback
    final channelCallbacks = JavascriptRuntime.channelFunctionsRegistered[flutterJs!.getEngineInstanceId()];
    channelCallbacks!["ConsoleLog"] = consoleLog;
    Md5Bridge.registerMd5(flutterJs!);
    FileBridge.registerFile(flutterJs!);
    flutterJs?.enableFetch2(enabledProxy: true);

    code = CodeForgeController()..text = 'console.log("Hello, World!")';
    code.addListener(_onCodeChanged);
    _lintBinding.schedule(code, langLabel: 'JavaScript', langKey: 'javascript');
  }

  void _onCodeChanged() {
    _lintBinding.schedule(code, langLabel: 'JavaScript', langKey: 'javascript');
  }

  @override
  void dispose() {
    code.removeListener(_onCodeChanged);
    _lintBinding.dispose();
    code.dispose();
    outputScrollController.dispose();
    if (_livePages > 0) _livePages--;
    if (resetEnvironment && _livePages == 0) {
      flutterJs?.dispose();
      flutterJs = null;
    }
    super.dispose();
  }

  void _appendOutput(String text, {Color? color}) {
    final cs = Theme.of(context).colorScheme;
    _outTexts.add(text);
    outLines.add(Text(text, style: TextStyle(color: color ?? cs.onSurface, fontSize: 13)));
  }

  void _scrollOutputToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // 回调是下一帧才跑的：这期间页面可能已经销毁（controller 也一起 dispose 了）。
      if (!mounted || !outputScrollController.hasClients) return;
      outputScrollController.jumpTo(outputScrollController.position.maxScrollExtent);
    });
  }

  dynamic consoleLog(dynamic args) async {
    // 引擎里 setTimeout 排队的回调可能在页面 dispose 之后才触发
    if (!mounted) return null;
    // 不同版本引擎传参形态不一：可能为空、可能是 List、也可能是单个值
    final list = args is List ? List<dynamic>.from(args) : <dynamic>[args];
    var level = list.isNotEmpty ? '${list.removeAt(0)}' : 'log';
    String output = list.join(' ');
    if (level == 'info') level = 'warn';
    final cs = Theme.of(context).colorScheme;
    final color = level == 'error'
        ? cs.error
        : (level == 'warn' ? cs.tertiary : cs.onSurface);
    setState(() {
      _appendOutput(output, color: color);
    });
    _scrollOutputToEnd();
  }

  Future<void> _runCode() async {
    final cs = Theme.of(context).colorScheme;
    // 取本地的引擎引用：跑的过程中页面可能被关掉（dispose 会把静态 flutterJs 置空），
    // 继续用 `flutterJs!` 会在 await 之后空指针崩溃。
    final runtime = flutterJs;
    if (runtime == null) return;
    FocusScope.of(context).unfocus();
    setState(() {
      outLines.clear();
      _outTexts.clear();
    });
    try {
      // while(true) / 永不 resolve 的 promise 会把页面挂死：旧实现没有任何超时。
      var jsResult = await runtime.evaluateAsync(code.text).timeout(const Duration(seconds: 10));
      if (jsResult.isPromise || jsResult.rawResult is Future) {
        jsResult = await runtime.handlePromise(jsResult).timeout(const Duration(seconds: 10));
      }
      if (!mounted) return;
      if (jsResult.isError) {
        setState(() => _appendOutput(jsResult.toString(), color: cs.error));
      } else {
        final value = jsResult.stringResult;
        if (value.isNotEmpty && value != 'undefined' && value != 'null') {
          setState(() => _appendOutput('=> $value', color: cs.primary));
        }
      }
    } on TimeoutException {
      if (!mounted) return;
      setState(() => _appendOutput(localizations.jsRunTimeout, color: cs.error));
    } catch (e) {
      if (!mounted) return;
      setState(() => _appendOutput('$e', color: cs.error));
    }
    _scrollOutputToEnd();
  }

  /// 选择 JS 文件：容错解码（UTF-8 / GBK / Latin-1）并给出编码或失败提示。
  Future<void> _pickFile() async {
    try {
      final picked = await FilePicker.pickFile(type: FileType.custom, allowedExtensions: ['js']);
      final path = picked?.path;
      if (path == null || !mounted) return;
      final loaded = await readTextFileLenient(File(path));
      if (!mounted) return;
      if (loaded.encoding == 'unknown') {
        FlutterToastr.show('${localizations.fail}: $path', context, duration: 3);
        return;
      }
      setState(() => code.text = loaded.text);
      _lintBinding.refresh(code, langLabel: 'JavaScript', langKey: 'javascript');
      final hints = <String>[];
      if (loaded.encoding != 'UTF-8') hints.add('${localizations.editorEncoding}: ${loaded.encoding}');
      if (loaded.truncated) hints.add(localizations.diffFileTruncated);
      if (hints.isNotEmpty) FlutterToastr.show(hints.join(' · '), context, duration: 3);
    } catch (e) {
      if (!mounted) return;
      FlutterToastr.show('${localizations.fail}: $e', context, duration: 3);
    }
  }

  void _clearOutput() {
    setState(() {
      outLines.clear();
      _outTexts.clear();
    });
  }

  /// 立即做一次语法检查（不等防抖）并刷新问题栏。
  void _checkNow() {
    final report = _lintBinding.refresh(code, langLabel: 'JavaScript', langKey: 'javascript');
    setState(() {});
    final n = report.diagnostics.length;
    if (n > 0) {
      FlutterToastr.show('${localizations.editorLintIssues}: $n', context, duration: 2);
    } else {
      FlutterToastr.show(localizations.editorLintClean, context, duration: 2);
    }
  }

  Future<void> _formatCode() async {
    final text = code.text;
    if (text.trim().isEmpty) return;
    try {
      final pretty = await JsDeobfuscator.beautify(text);
      if (!mounted) return;
      if (pretty != text) {
        code.text = pretty;
        setState(() {});
        _lintBinding.refresh(code, langLabel: 'JavaScript', langKey: 'javascript');
        FlutterToastr.show(localizations.format, context, duration: 2);
      }
    } catch (e) {
      if (!mounted) return;
      FlutterToastr.show('${localizations.format}: $e', context, duration: 3);
    }
  }

  void _minifyCode() {
    final text = code.text;
    if (text.trim().isEmpty) return;
    final result = JsCompiler.minify(text);
    if (result == null) {
      FlutterToastr.show(localizations.editorMinifyAggressiveUnsupported, context, duration: 3);
      return;
    }
    code.text = result;
    setState(() {});
    _lintBinding.refresh(code, langLabel: 'JavaScript', langKey: 'javascript');
    FlutterToastr.show(localizations.editorMinify, context, duration: 2);
  }

  Future<void> _saveAs() async {
    try {
      final uri = await FilePicker.saveFile(
        fileName: 'script.js',
        bytes: utf8.encode(code.text),
        type: FileType.custom,
        allowedExtensions: ['js'],
      );
      if (!mounted) return;
      if (uri != null) FlutterToastr.show(localizations.exportSuccess, context, duration: 2);
    } catch (e) {
      if (!mounted) return;
      FlutterToastr.show('${localizations.saveAs}: $e', context, duration: 3);
    }
  }

  void _jumpToDiagnostic(LintDiagnostic d) {
    final len = code.text.length;
    final off = d.start < 0 ? 0 : (d.start > len ? len : d.start);
    code.selection = TextSelection.collapsed(offset: off);
    try {
      code.scrollToLine(d.line - 1 < 0 ? 0 : d.line - 1);
    } catch (_) {}
    setState(() {});
  }

  void _fixDiagnostic(LintDiagnostic d) {
    final rep = d.replacement;
    if (rep == null) return;
    final text = code.text;
    if (d.start < 0 || d.start + d.length > text.length) return;
    code.replaceRange(d.start, d.start + d.length, rep);
    _lintBinding.refresh(code, langLabel: 'JavaScript', langKey: 'javascript');
    setState(() {});
  }

  void _gotoIssue(int delta) {
    final ds = _lintBinding.report.value?.diagnostics ?? const <LintDiagnostic>[];
    if (ds.isEmpty) return;
    final sorted = List<LintDiagnostic>.of(ds)..sort((a, b) => a.start.compareTo(b.start));
    final cur = code.selection.baseOffset;
    final LintDiagnostic target;
    if (delta > 0) {
      target = sorted.firstWhere((d) => d.start > cur, orElse: () => sorted.first);
    } else {
      target = sorted.lastWhere((d) => d.start < cur, orElse: () => sorted.last);
    }
    _jumpToDiagnostic(target);
  }

  Widget _moreMenu() {
    final cs = Theme.of(context).colorScheme;
    return PopupMenuButton<String>(
      tooltip: localizations.editorMore,
      padding: EdgeInsets.zero,
      icon: Icon(Icons.more_vert_outlined, color: cs.onSurfaceVariant, size: 20),
      onSelected: (v) {
        switch (v) {
          case 'check':
            _checkNow();
          case 'format':
            unawaited(_formatCode());
          case 'minify':
            _minifyCode();
          case 'clear':
            _clearOutput();
          case 'copyCode':
            Clipboard.setData(ClipboardData(text: code.text));
            FlutterToastr.show(localizations.copied, context, duration: 2);
          case 'save':
            unawaited(_saveAs());
        }
      },
      itemBuilder: (_) => [
        PopupMenuItem(
          value: 'check',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.fact_check_outlined, size: 18),
            title: Text(localizations.editorLint, style: const TextStyle(fontSize: 13)),
          ),
        ),
        PopupMenuItem(
          value: 'format',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.format_align_left, size: 18),
            title: Text(localizations.format, style: const TextStyle(fontSize: 13)),
          ),
        ),
        PopupMenuItem(
          value: 'minify',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.compress, size: 18),
            title: Text(localizations.editorMinify, style: const TextStyle(fontSize: 13)),
          ),
        ),
        const PopupMenuDivider(),
        PopupMenuItem(
          value: 'copyCode',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.copy_all_outlined, size: 18),
            title: Text(localizations.copy, style: const TextStyle(fontSize: 13)),
          ),
        ),
        PopupMenuItem(
          value: 'clear',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.cleaning_services_outlined, size: 18),
            title: Text(localizations.editorConsoleClear, style: const TextStyle(fontSize: 13)),
          ),
        ),
        PopupMenuItem(
          value: 'save',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.save_alt, size: 18),
            title: Text(localizations.saveAs, style: const TextStyle(fontSize: 13)),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
        resizeToAvoidBottomInset: false,
        appBar: AppBar(title: const Text("JavaScript", style: TextStyle(fontSize: 16)), centerTitle: true),
        body: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: () {
              if (Platforms.isMobile()) {
                FocusScope.of(context).unfocus();
                SystemChannels.textInput.invokeMethod('TextInput.hide');
              }
            },
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              ToolActionBar(
                leading: LintBadge(listenable: _lintBinding.report, onTap: () => _gotoIssue(1)),
                children: [
                  _moreMenu(),
                  ToolActionButton(
                      icon: ToolIcons.openFile, tooltip: localizations.commonFile, onPressed: _pickFile),
                  FilledButton.icon(
                      style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          visualDensity: VisualDensity.compact),
                      onPressed: _runCode,
                      icon: const Icon(Icons.play_arrow_rounded, size: 18),
                      label: Text(localizations.commonRun, style: const TextStyle(fontSize: 12.5))),
                ],
              ),
              ToolSectionCard(
                margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
                child: SizedBox(
                    height: MediaQuery.of(context).size.height * 0.40,
                    child: CodeForge(
                      controller: code,
                      language: langJavascript,
                      editorTheme: monokaiSublimeTheme,
                      autoFocus: true,
                      enableGuideLines: false,
                      finderBuilder: (c, controller) => FindPanelView(controller: controller),
                      textStyle: const TextStyle(fontSize: 13),
                      enableMinimap: false)),
              ),
              // 语法问题（警告/错误）一行一条：点跳转、点修复；以前只有一个数字徽标，看不到具体问题
              ValueListenableBuilder<LintReport?>(
                valueListenable: _lintBinding.report,
                builder: (context, report, _) => LintIssueBar(
                  report: report,
                  muted: _muted,
                  maxRows: 2,
                  onMutedChanged: (m) => setState(() => _muted = m),
                  onJump: _jumpToDiagnostic,
                  onFix: _fixDiagnostic,
                  onPrevIssue: () => _gotoIssue(-1),
                  onNextIssue: () => _gotoIssue(1),
                ),
              ),
              ToolSectionCard(
                expand: true,
                title: '${localizations.output}:',
                trailing: SizedBox(
                  width: 104,
                  child: ToolActionBar(children: [
                    ToolActionButton(
                        icon: ToolIcons.copy,
                        tooltip: localizations.copy,
                        onPressed: _outTexts.isEmpty
                            ? null
                            : () {
                                Clipboard.setData(ClipboardData(text: _outTexts.join("\n")));
                                FlutterToastr.show(localizations.copied, context, duration: 3);
                              }),
                    ToolActionButton(
                        icon: ToolIcons.clear,
                        tooltip: localizations.editorConsoleClear,
                        onPressed: _clearOutput),
                  ]),
                ),
                child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: cs.surfaceContainerLowest,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: cs.outlineVariant),
                    ),
                    child: Scrollbar(
                        controller: outputScrollController,
                        thumbVisibility: true,
                        trackVisibility: true,
                        child: SingleChildScrollView(
                            controller: outputScrollController,
                            child: SelectionArea(
                                child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start, children: outLines))))),
              ),
            ])));
  }
}
