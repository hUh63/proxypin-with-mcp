import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:code_forge/code_forge.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:re_highlight/styles/monokai-sublime.dart';
import 'package:flutter_js/flutter_js.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/ui/component/search/finder.dart';
import 'package:proxypin/ui/component/lint_binding.dart';
import 'package:proxypin/utils/platform.dart';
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

  ScrollController outputScrollController = ScrollController();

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

  dynamic consoleLog(dynamic args) async {
    // 引擎里 setTimeout 排队的回调可能在页面 dispose 之后才触发
    if (!mounted) return null;
    var level = args.removeAt(0);
    String output = args.join(' ');
    if (level == 'info') level = 'warn';
    setState(() {
      outLines.add(Text(output,
          style: TextStyle(color: level == 'error' ? Colors.red : Colors.white, fontSize: 13)));
    });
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
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  LintBadge(listenable: _lintBinding.report),
                  //选择文件
                  ElevatedButton.icon(
                      onPressed: () async {
                        final picked = await FilePicker.pickFile(type: FileType.custom, allowedExtensions: ['js']);
                        final path = picked?.path;

                        if (path != null) {
                          File file = File(path);
                          String content = await file.readAsString();
                          if (!mounted) return;
                          code.text = content;
                          setState(() {});
                        }
                      },
                      icon: const Icon(Icons.folder_open),
                      label: Text(AppLocalizations.of(context)!.commonFile)),
                  const SizedBox(width: 15),
                  FilledButton.icon(
                      onPressed: () async {
                        outLines.clear();
                        //失去焦点
                        FocusScope.of(context).unfocus();
                        try {
                          // while(true) / 永不 resolve 的 promise 会把页面挂死：
                          // 旧实现没有任何超时，也没有「停止」入口。
                          var jsResult =
                              await flutterJs!.evaluateAsync(code.text).timeout(const Duration(seconds: 10));
                          if (jsResult.isPromise || jsResult.rawResult is Future) {
                            jsResult = await flutterJs!.handlePromise(jsResult).timeout(const Duration(seconds: 10));
                          }
                          if (!mounted) return;
                          if (jsResult.isError) {
                            setState(() {
                              outLines.add(
                                  Text(jsResult.toString(), style: const TextStyle(color: Colors.red, fontSize: 13)));
                            });
                          }
                        } on TimeoutException {
                          if (!mounted) return;
                          setState(() {
                            outLines.add(
                                Text('执行超时（10 秒），脚本可能进入死循环', style: const TextStyle(color: Colors.red, fontSize: 13)));
                          });
                        }
                      },
                      icon: const Icon(Icons.play_arrow_rounded),
                      label: Text(AppLocalizations.of(context)!.commonRun)),
                  const SizedBox(width: 10),
                ],
              ),
              const SizedBox(height: 8),
              SizedBox(
                  height: MediaQuery.of(context).size.height * 0.43,
                  child: CodeForge(
                    controller: code,
                    language: langJavascript,
                    editorTheme: monokaiSublimeTheme,
                    autoFocus: true,
                    enableGuideLines: false,
                    finderBuilder: (c, controller) => FindPanelView(controller: controller),
                    textStyle: const TextStyle(fontSize: 13),
                  
                    enableMinimap: false,)),
              Row(children: [
                const SizedBox(width: 10),
                Text("${localizations.output}:",
                    style: TextStyle(fontSize: 16, color: primaryColor, fontWeight: FontWeight.w500)),
                const SizedBox(width: 15),
                //copy
                IconButton(tooltip: localizations.copy, 
                    icon: Icon(Icons.copy, color: primaryColor, size: 18),
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: outLines.join("\n")));
                      FlutterToastr.show(localizations.copied, context, duration: 3);
                    }),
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
