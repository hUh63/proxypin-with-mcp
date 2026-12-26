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

import 'dart:convert';
import 'dart:io';

import 'package:code_forge/code_forge.dart';
import 'package:proxypin/utils/code_lint.dart';
import 'package:proxypin/utils/editor_config.dart';
import 'package:path_provider/path_provider.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/ui/toolbox/console_state.dart';

/// 一个打开的编辑文档。
///
/// 每个文档持有自己的 [CodeForgeController] / [UndoRedoController] / [FindController]，
/// 因此切换文档时文本、撤销重做栈、搜索状态都能保留（对应 MT「多文件编辑」的体验）。
class EditorDocument {
  final String id;
  String name;
  String? path;
  String langLabel;

  /// 置顶（排在列表最前）
  bool pinned;

  /// 保留：退出编辑器时不移除，并落盘以便下次进入恢复
  bool retained;

  /// 书签（**字符偏移**，不是行号）。
  ///
  /// 存行号的话，在上面插一行，下面的书签就会指到隔壁行上；
  /// 存偏移再在文本变化时重映射，才能做到「跟着代码走」（VS 就是这样）。
  final Set<int> bookmarks = <int>{};

  /// 折叠着的区域起始行（0 起）。
  ///
  /// 折叠状态原来是纯会话内的：切走再切回来，几十行的折叠全散了。长文件里
  /// 「先把这几个函数折起来，专心看下一段」是很常用的姿势，值得跟着文档存下来。
  List<int> foldedLines = <int>[];

  /// 每个书签「前面的 20 个字符」，用来在整份替换（重载 / 换编码）后重新定位。
  /// 只靠偏移的话，整份替换后所有书签会挤到同一个位置。
  final Map<int, String> bookmarkHeads = <int, String>{};

  /// 连续几次被嗅探判成「纯文本」。连续 3 次就锁定，不再嗅探（避免来回抖）。
  int plainSniffStreak = 0;

  /// 从所在项目的 `.editorconfig` 读到的约定（缩进/换行/行尾空白/末尾换行）。
  /// 打开文件时加载一次，保存时按它执行 —— 项目约定优先于编辑器的全局偏好。
  EditorProperties? editorConfig;

  /// 上次的光标偏移（只在「从缓存恢复」时用一次，之后以 controller 为准）。
  int lastCaret = -1;

  /// 有未写回磁盘的修改。
  ///
  /// 挂在文档上而不是页面状态里：多文档时切来切去，「这份改没改过」
  /// 是每份文件自己的属性，放在页面里会被切文档顺手清掉。
  bool dirty = false;

  /// 磁盘上的内容（打开 / 保存 / 重载时同步）。用来算「相对磁盘改了哪些行」，
  /// 行号栏画绿 / 蓝 / 红三条标记（VS 的源代码管理差异条）。
  /// 按文档存：切来切去时每份文件有自己的基线。
  String? diskBaseline;

  late final CodeForgeController controller;
  late final UndoRedoController undoController;
  late final FindController findController;

  /// 这份文件的换行符（`\n` / `\r\n` / `\r`）。
  ///
  /// 打开时按内容检测，保存时按它写回 —— 不能让「页面上的全局偏好」决定，
  /// 否则打开一个 CRLF 文件、改一个字保存，整个文件的换行符就被统一改写了。
  String newline = '\n';

  /// 语言是「按内容嗅探」猜出来的（扩展名给不出语言时）。
  ///
  /// 只有这种语言才允许随内容变化重新判断 —— 用户手动选的语言不该被嗅探改掉。
  bool langSniffed = false;

  /// 这份文件实际用的编码名（打开时检测 / 用户手动切换）。
  ///
  /// null = 跟随全局偏好（新建文件、或没检测出来）。放文档上是为了
  /// 「打开 GBK 文件」不会把全局编码改掉，进而污染下一个另存为。
  String? encodingName;

  /// 光标导航历史（「后退 / 前进」用，存字符偏移）。
  ///
  /// 挂在文档上而不是页面状态里：多文档时有的一份文件几万字、有的几行，
  /// 共用一条偏移栈等于「在 A 文件后退，跳到 B 文件的第 N 个字符」，
  /// 位置完全是错的。
  final List<int> navStack = <int>[];
  int navIndex = -1;

  /// 最近编辑过的位置（字符偏移，最多 20 个）。同样按文档分开记。
  final List<int> recentEdits = <int>[];

  /// 最近一次语法检查结果（切换文档时直接恢复标记，不用重跑）。
  LintReport? lint;

  /// 产生 [lint] 时的文本快照（增量检查要拿它和新文本比）。
  String? lintText;

  /// 这份文档的控制台状态（输出 / 命令历史 / 会话变量）。
  ///
  /// 挂在文档上而不是面板上：收起面板、切到别的文件再回来，之前算过的东西还在。
  ConsoleState? console;

  /// 取控制台状态（首次访问时创建）。
  ConsoleState get consoleState => console ??= ConsoleState();

  EditorDocument({
    required this.id,
    required this.name,
    this.path,
    this.langLabel = 'Plain Text',
    this.pinned = false,
    this.retained = false,
    String text = '',
  }) {
    controller = CodeForgeController();
    undoController = UndoRedoController();
    findController = FindController(controller);
    if (text.isNotEmpty) controller.text = text;
  }

  String get text => controller.text;

  set text(String value) => controller.text = value;

  void dispose() {
    findController.dispose();
    undoController.dispose();
    controller.dispose();
  }
}

/// 编辑器文档注册表（进程内单例 + 磁盘持久化）。
class EditorDocuments {
  EditorDocuments._();

  static final EditorDocuments instance = EditorDocuments._();

  final List<EditorDocument> _docs = [];
  int _seq = 0;
  bool _restored = false;

  /// 上一次激活的文档 id，用于下次进入编辑器时恢复现场。
  String? _activeId;

  List<EditorDocument> get docs => List.unmodifiable(_docs);

  bool get isEmpty => _docs.isEmpty;

  String? get activeId => _activeId;

  void set activeId(String? id) => _activeId = id;

  EditorDocument? byId(String id) {
    for (final d in _docs) {
      if (d.id == id) return d;
    }
    return null;
  }

  EditorDocument create({
    required String name,
    String text = '',
    String? path,
    String langLabel = 'Plain Text',
    bool retained = false,
  }) {
    _seq++;
    final id = 'd${DateTime.now().microsecondsSinceEpoch}_$_seq';
    final doc = EditorDocument(
      id: id,
      name: name,
      path: path,
      langLabel: langLabel,
      retained: retained,
      text: text,
    );
    _docs.add(doc);
    return doc;
  }

  void remove(String id) {
    final index = _docs.indexWhere((d) => d.id == id);
    if (index < 0) return;
    final doc = _docs.removeAt(index);
    doc.dispose();
    if (_activeId == id) {
      _activeId = _docs.isEmpty ? null : _docs.first.id;
    }
  }

  /// 拖动排序；置顶文档始终保持在最前。
  void reorder(int oldIndex, int newIndex) {
    if (oldIndex < 0 || oldIndex >= _docs.length) return;
    var target = newIndex;
    if (target > oldIndex) target -= 1;
    if (target < 0) target = 0;
    if (target >= _docs.length) target = _docs.length - 1;
    final doc = _docs.removeAt(oldIndex);
    _docs.insert(target, doc);
  }

  void moveToTop(String id) {
    final index = _docs.indexWhere((d) => d.id == id);
    if (index <= 0) return;
    final doc = _docs.removeAt(index);
    _docs.insert(0, doc);
  }

  void replaceAll(List<EditorDocument> docs) {
    _docs
      ..clear()
      ..addAll(docs);
  }

  // ---------- 持久化 ----------

  Future<Directory> _dir() async {
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}/text_editor');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// 落盘串行链：所有调用点（新建 / 删除 / 置顶 / 拖拽 / 关闭）都是 `unawaited` 的，
  /// 两路同时跑会「一边删目录、一边写文件」，最容易丢的正是保留文档。
  Future<void>? _persistChain;

  bool _persistPending = false;

  /// 上一次成功落盘时的文本版本（id → controller.contentVersion）。
  ///
  /// 以前存的是整份正文、靠 `String ==` 判断「有没有变」——1MB 的文档就是
  /// 一次 1MB 的逐字节比较，而且每份文档都要比一次。内核本来就有
  /// `contentVersion`（只在文本真变时 +1），存版本号就是 O(1)。
  final Map<String, int> _lastWriteVersion = <String, int>{};

  /// 只落盘「保留」的文档；其余视为临时文件，退出即丢。
  Future<void> persist() {
    // 连点置顶 / 连续拖拽会排很多次全量写盘，而每次写的都是「当前内存快照」，
    // 所以只要还没轮到它开始写，就可以合并成一个。
    if (_persistPending) return _persistChain ?? Future<void>.value();
    _persistPending = true;
    final next = (_persistChain ?? Future<void>.value()).then((_) {
      _persistPending = false;
      return _persistNow();
    });
    // 失败也不该卡住后面的写盘。
    _persistChain = next.catchError((_) {});
    return next;
  }

  Future<void> _persistNow() async {
    try {
      final dir = await _dir();
      final kept = _docs.where((d) => d.retained).toList();
      final manifest = <Map<String, dynamic>>[];
      // 先「写新的」再「清旧的」：原来的顺序是先删干净再写，
      // 中途失败（磁盘满 / 被系统杀掉）会让磁盘上什么都不剩。
      final keepNames = <String>{'manifest.json'};
      // 已关闭/取消保留的文档不必再记「上次写了什么」。
      _lastWriteVersion.removeWhere((id, _) => !kept.any((d) => d.id == id));
      for (final d in kept) {
        final cache = File('${dir.path}/${d.id}.txt');
        // 置顶 / 拖拽 / 关闭都会触发一次全量落盘，但正文通常一个字都没改。
        // 内容没变且磁盘上文件还在就跳过写 —— 50 份保留文档时能省 49 次全量写。
        final version = d.controller.contentVersion;
        final unchanged =
            _lastWriteVersion[d.id] == version && await cache.exists();
        if (!unchanged) {
          await cache.writeAsString(d.text);
          _lastWriteVersion[d.id] = version;
        }
        keepNames.add('${d.id}.txt');
        manifest.add({
          'id': d.id,
          'name': d.name,
          'path': d.path,
          'langLabel': d.langLabel,
          'pinned': d.pinned,
          'folded': d.foldedLines,
          // 书签存偏移 + 偏移前 20 个字符：正文被大幅删改后偏移会漂，
          // 有这段「上下文」就能在恢复时找回来（纯偏移只能瞎猜）。
          'bookmarks': d.bookmarks.map((b) {
            final o = b.clamp(0, d.text.length);
            // 上下文已经在内存里维护着（页面侧跟着改动平移），直接用；
            // 只有刚加、还没同步过的书签才现场算一遍。
            final cached = d.bookmarkHeads[b];
            if (cached != null) return {'o': o, 'h': cached};
            final start = (o - 20).clamp(0, o);
            final end = (o + 20).clamp(o, d.text.length);
            return {
              'o': o,
              'h': '${d.text.substring(start, o)}\u0000${d.text.substring(o, end)}',
            };
          }).toList(),
          // 换行符与编码也要一起记：否则恢复后一保存，CRLF 文件被写成 LF、
          // GBK 文件被写成 UTF-8。
          'newline': d.newline,
          'encodingName': d.encodingName,
          // 光标位置：下次冷启动恢复时直接回到上次在看的地方。
          'caret': d.controller.selection.isValid
              ? d.controller.selection.baseOffset
              : d.lastCaret,
        });
      }
      await File('${dir.path}/manifest.json').writeAsString(jsonEncode({
        'docs': manifest,
        'activeId': _activeId,
      }));
      // 清掉不再需要的旧缓存（已关闭 / 取消保留的文档）。
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        if (keepNames.contains(name)) continue;
        try {
          await entity.delete();
        } catch (_) {
          // 删不掉就留着，下次再清
        }
      }
    } catch (e) {
      logger.w('persist text editor docs failed', error: e);
    }
  }

  /// 把一个持久化的书签恢复到当前正文上。
  ///
  /// 旧格式是裸 int（纯偏移）；新格式是 `{o, h}` —— `h` 是偏移前的 20 个字符。
  /// 先按偏移校验上下文，对不上再全文找 `h`（正文被大幅删改时偏移会漂）。
  static int? _resolveBookmark(Object? mark, String text) {
    if (mark is int) return (mark >= 0 && mark <= text.length) ? mark : null;
    if (mark is! Map) return null;
    final rawOffset = mark['o'];
    if (rawOffset is! int) return null;
    final head = mark['h'];
    if (head is String && head.isNotEmpty) {
      final sep = head.indexOf('\u0000');
      final left = sep < 0 ? head : head.substring(0, sep);
      final right = sep < 0 ? '' : head.substring(sep + 1);
      final o = rawOffset;
      // 先按原偏移校验「左边的上下文 + 右边的上下文」都对得上。
      final leftOk = left.isEmpty ||
          (o >= left.length && o <= text.length && text.substring(o - left.length, o) == left);
      final rightOk = right.isEmpty || text.startsWith(right, o.clamp(0, text.length));
      if (leftOk && rightOk) return o;
      // 对不上就全文找（取第一个左右都对得上的位置）。
      if (left.isNotEmpty || right.isNotEmpty) {
        final needle = left.isNotEmpty ? left : right;
        var at = text.indexOf(needle);
        var guard = 0;
        while (at >= 0 && guard++ < 200) {
          final cand = left.isNotEmpty ? at + left.length : at;
          if (right.isEmpty || text.startsWith(right, cand)) return cand;
          at = text.indexOf(needle, at + 1);
        }
      }
    }
    return (rawOffset >= 0 && rawOffset <= text.length) ? rawOffset : null;
  }

  /// 从磁盘恢复上次保留的文档；同一进程只执行一次。
  /// 返回「manifest 里有、但正文读不回来」的份数，供界面提示。
  Future<int> ensureRestored() async {
    if (_restored) return 0;
    _restored = true;
    var broken = 0;
    try {
      final dir = await _dir();
      final manifestFile = File('${dir.path}/manifest.json');
      if (!await manifestFile.exists()) return broken;
      final data = jsonDecode(await manifestFile.readAsString());
      if (data is! Map) return broken;
      final list = data['docs'];
      if (list is! List) return broken;

      final restored = <EditorDocument>[];
      for (final raw in list) {
        if (raw is! Map) continue;
        final id = raw['id'] as String?;
        if (id == null || id.isEmpty) continue;
        final file = File('${dir.path}/$id.txt');
        if (!await file.exists()) {
          broken++;
          continue;
        }
        // 单份缓存读失败（写盘时断电、文件被别的进程清掉）不能连带丢掉其它文档 ——
        // 原来这里一抛，外层 catch 一吞，整批保留文档全没了。
        String text;
        try {
          text = await file.readAsString();
        } catch (e) {
          logger.w('restore text editor doc failed: $id', error: e);
          broken++;
          continue;
        }
        if (byId(id) != null) continue;
        final doc = EditorDocument(
          id: id,
          name: raw['name'] as String? ?? id,
          path: raw['path'] as String?,
          langLabel: raw['langLabel'] as String? ?? 'Plain Text',
          pinned: raw['pinned'] as bool? ?? false,
          retained: true,
          text: text,
        );
        final caret = raw['caret'];
        if (caret is int && caret >= 0) doc.lastCaret = caret;
        final nl = raw['newline'];
        if (nl == '\r\n' || nl == '\r' || nl == '\n') doc.newline = nl as String;
        doc.encodingName = raw['encodingName'] as String?;
        final folded = raw['folded'];
        if (folded is List) {
          for (final f in folded) {
            if (f is num && f >= 0) doc.foldedLines.add(f.toInt());
          }
        }
        final marks = raw['bookmarks'];
        if (marks is List) {
          for (final mark in marks) {
            final resolved = _resolveBookmark(mark, text);
            if (resolved != null) doc.bookmarks.add(resolved);
          }
        }
        restored.add(doc);
      }
      if (restored.isEmpty) return broken;
      // 置顶的排前面，其余保持磁盘顺序
      _docs.insertAll(0, restored.where((d) => d.pinned));
      _docs.addAll(restored.where((d) => !d.pinned));
      final activeId = data['activeId'] as String?;
      if (activeId != null && byId(activeId) != null) {
        _activeId = activeId;
      } else {
        _activeId = _docs.first.id;
      }
    } catch (e) {
      logger.w('restore text editor docs failed', error: e);
    }
    return broken;
  }
}
