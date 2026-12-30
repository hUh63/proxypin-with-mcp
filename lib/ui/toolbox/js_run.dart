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
import 'package:proxypin/utils/code_lint.dart';
import 'package:proxypin/utils/js_compiler.dart';
import 'package:proxypin/utils/platform.dart';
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
    if (resetEnvironment) {
      flutterJs?.dispose();
      flutterJs = null;
    }
    super.dispose();
  }

  void _appendOutput(String text, {Color color = Colors.white}) {
    _outTexts.add(text);
    outLines.add(Text(text, style: TextStyle(color: color, fontSize: 13)));
  }

  void _scrollOutputToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (outputScrollController.hasClients) {
        outputScrollController.jumpTo(outputScrollController.position.maxScrollExtent);
      }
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
    final color = level == 'error' ? Colors.red : (level == 'warn' ? Colors.orangeAccent : Colors.white);
    setState(() {
      _appendOutput(output, color: color);
    });
    _scrollOutputToEnd();
  }

  Future<void> _runCode() async {
    FocusScope.of(context).unfocus();
    setState(() {
      outLines.clear();
      _outTexts.clear();
    });
    try {
      // while(true) / 永不 resolve 的 promise 会把页面挂死：旧实现没有任何超时。
      var jsResult = await flutterJs!.evaluateAsync(code.text).timeout(const Duration(seconds: 10));
      if (jsResult.isPromise || jsResult.rawResult is Future) {
        jsResult = await flutterJs!.handlePromise(jsResult).timeout(const Duration(seconds: 10));
      }
      if (!mounted) return;
      if (jsResult.isError) {
        setState(() => _appendOutput(jsResult.toString(), color: Colors.red));
      } else {
        final value = jsResult.stringResult;
        if (value.isNotEmpty && value != 'undefined' && value != 'null') {
          setState(() => _appendOutput('=> $value', color: Colors.lightBlueAccent));
        }
      }
    } on TimeoutException {
      if (!mounted) return;
      setState(() => _appendOutput(localizations.jsRunTimeout, color: Colors.red));
    } catch (e) {
      if (!mounted) return;
      setState(() => _appendOutput('$e', color: Colors.red));
    }
    _scrollOutputToEnd();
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

  Widget _moreMenu(Color primaryColor) {
    return PopupMenuButton<String>(
      tooltip: localizations.editorMore,
      padding: EdgeInsets.zero,
      icon: Icon(Icons.more_vert, color: primaryColor, size: 20),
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
    Color primaryColor = Theme.of(context).colorScheme.primary;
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
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                const SizedBox(width: 4),
                LintBadge(listenable: _lintBinding.report, onTap: () => _gotoIssue(1)),
                const Spacer(),
                _moreMenu(primaryColor),
                //选择文件
                ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        visualDensity: VisualDensity.compact),
                    onPressed: () async {
                      final picked = await FilePicker.pickFile(type: FileType.custom, allowedExtensions: ['js']);
                      final path = picked?.path;

                      if (path != null) {
                        File file = File(path);
                        String content = await file.readAsString();
                        if (!mounted) return;
                        code.text = content;
                        setState(() {});
                        _lintBinding.refresh(code, langLabel: 'JavaScript', langKey: 'javascript');
                      }
                    },
                    icon: const Icon(Icons.folder_open, size: 18),
                    label: Text(AppLocalizations.of(context)!.commonFile)),
                const SizedBox(width: 8),
                FilledButton.icon(
                    style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        visualDensity: VisualDensity.compact),
                    onPressed: _runCode,
                    icon: const Icon(Icons.play_arrow_rounded),
                    label: Text(AppLocalizations.of(context)!.commonRun)),
                const SizedBox(width: 8),
              ]),
              const SizedBox(height: 4),
              SizedBox(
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
              Row(children: [
                const SizedBox(width: 10),
                Text("${localizations.output}:",
                    style: TextStyle(fontSize: 16, color: primaryColor, fontWeight: FontWeight.w500)),
                const SizedBox(width: 15),
                //copy
                IconButton(
                    tooltip: localizations.copy,
                    icon: Icon(Icons.copy, color: primaryColor, size: 18),
                    onPressed: () {
                      if (_outTexts.isEmpty) return;
                      Clipboard.setData(ClipboardData(text: _outTexts.join("\n")));
                      FlutterToastr.show(localizations.copied, context, duration: 3);
                    }),
                const Spacer(),
                IconButton(
                    tooltip: localizations.editorConsoleClear,
                    icon: Icon(Icons.cleaning_services_outlined, color: primaryColor, size: 18),
                    onPressed: _clearOutput),
              ]),
              Expanded(
                  child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      color: Colors.grey.shade800,
                      child: Scrollbar(
                          controller: outputScrollController,
                          thumbVisibility: true,
                          trackVisibility: true,
                          child: SingleChildScrollView(
                              controller: outputScrollController,
                              child: SelectionArea(
                                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: outLines)))))), 
            ])));
  }
}
