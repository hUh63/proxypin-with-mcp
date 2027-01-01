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

import 'dart:async';
import 'dart:convert';

import 'package:xml/xml.dart' as xml;
import 'dart:io';

import 'package:code_forge/code_forge.dart';
import 'package:proxypin/ui/component/multi_window_compat.dart';
import 'package:proxypin/ui/component/tool_action_bar.dart';
import 'package:proxypin/ui/component/long_press_selection.dart';
import 'package:file_picker/file_picker.dart';
import 'package:share_plus/share_plus.dart';
import 'package:proxypin/ui/component/search/highlight_text_document.dart'
    show
        HighlightStyledSegment,
        buildHighlightBaseSegments,
        buildHighlightDocumentLines;
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:proxypin/ui/component/editor_theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/utils/code_lint.dart';
import 'package:proxypin/utils/excel_export.dart';
import 'package:proxypin/ui/component/search/finder.dart';
import 'package:proxypin/utils/platform.dart';
import 'package:proxypin/ui/toolbox/text_editor.dart' show TextEditorPage;
import 'package:proxypin/ui/component/snippet_bar.dart';
import 'package:proxypin/ui/toolbox/dir_diff_page.dart';
import 'package:proxypin/ui/toolbox/hex_diff_page.dart';
import 'package:proxypin/ui/toolbox/image_diff_page.dart';
import 'package:proxypin/ui/toolbox/table_diff_page.dart';
import 'package:proxypin/ui/toolbox/three_way_merge.dart';
import 'package:proxypin/ui/toolbox/workspace_tree.dart';
import 'package:proxypin/utils/kv_file_store.dart';
import 'package:proxypin/utils/text_diff.dart';
import 'package:proxypin/utils/diff_ignore_rules.dart';
import 'package:proxypin/utils/text_diff_job.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/utils/text_patch.dart';
import 'package:proxypin/utils/text_editor_prefs.dart' show kTextEditorWorkspaceKey;
import 'package:proxypin/utils/text_file_reader.dart';
import 'package:proxypin/utils/tool_snippets.dart';
import 'package:proxypin/utils/smart_completion.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:proxypin/ui/component/utils.dart' as ui_cm;

/// 文本对比工具
/// - 左右两个 CodeForge 输入；
/// - 差异按块（连续 delete/insert）分类为新增 / 修改 / 删除并染色；
/// - 上一处 / 下一处会同时滚动两侧并把光标定位到差异处；
/// - 长按某处差异可把它「应用到另一侧」对应位置；
/// - 退出时询问是否保留内容，保留后下次进入自动恢复。
///
/// @author Hongen Wang

/// 路径分隔符（顶层：多处使用，避免每处各建一个正则）。
final RegExp _kPathSepRe = RegExp(r'[/\\]');

class TextDiffPage extends StatefulWidget {
  final String? windowId;
  final String? initialLeft;
  final String? initialRight;

  /// 是否把内容写进「上次对比」（默认是）。从别处临时比较一段选区时传 false，
  /// 否则退出后用户原来的对比内容会被这段选区顶掉。
  final bool persist;

  /// 两侧的名字（显示在标题栏「原文件 · xxx」处）。目录对比点开某一条时传相对路径，
  /// 否则两边都只显示「原文件 / 新文件」，看不出在比哪个文件。
  final String? initialLeftName;
  final String? initialRightName;

  const TextDiffPage({
    super.key,
    this.windowId,
    this.initialLeft,
    this.initialRight,
    this.persist = true,
    this.initialLeftName,
    this.initialRightName,
  });

  @override
  State<TextDiffPage> createState() => _TextDiffPageState();
}

/// 一次「接受」操作的快照（见 [_TextDiffPageState._applyStack]）。
class _ApplyRecord {
  /// 改动的是左侧编辑器还是右侧。
  final bool toLeft;
  final String before;
  final String after;

  const _ApplyRecord({
    required this.toLeft,
    required this.before,
    required this.after,
  });
}

class _TextDiffPageState extends State<TextDiffPage> {
  static const String _storeKey = 'text_diff_content_v1';

  /// 最近几次对比的快照（最多 5 组）：「刚才那两段怎么改的」可以回看。
  static const String _swipeHintKey = 'text_diff_swipe_hint_v1';
  static const String _tabsKey = 'text_diff_tabs_v1';
  bool _swipeHintDone = false;
  static const String _historyKey = 'text_diff_history_v1';
  static const int _historyLimit = 5;
  bool _historyWriting = false;

  /// 历史的内存副本：`_pushHistory` 每次都要先读一遍历史（最多 5 组 × 1MB）、
  /// 插一条、再写回去。大文件对比时这个读写循环是纯浪费，缓存在内存里即可
  /// （它本来就是这个页面自己刚写的内容）。
  List<Map<String, dynamic>>? _historyCache;

  /// 上次写盘的指纹：改个忽略选项、切个视图都会触发 `_compare` → `_persistNow`，
  /// 内容没变就没必要把 2MB 重新编码再写一遍。String.hashCode 首次算完会缓存，
  /// 后续比较是 O(1)。
  int? _persistFp;

  /// 并排还是上下。默认并排（左右两侧），用户切过就记住。
  static const String _sideKey = 'text_diff_side_by_side_v1';
  static const String _fontKey = 'text_diff_font_size_v1';

  /// 自动换行：手机上长行不换行就只能一直往右滑，很费劲。
  static const String _wrapKey = 'text_diff_wrap_v1';
  bool _sideBySide = true;

  late final CodeForgeController _left;
  late final CodeForgeController _right;
  late final UndoRedoController _leftUndo;
  late final UndoRedoController _rightUndo;
  late final FindController _findLeft;
  late final FindController _findRight;

  /// 自动换行：手机上长行不换行就只能一直往右滑，很费劲。
  /// 编辑视图（CodeForge 的 lineWrap）和对比视图共用这一个开关。
  bool _wrap = true;

  /// 忽略大小写 / 忽略空白：比较时归一化，显示仍是原文。
  bool _ignoreCase = false;
  bool _ignoreWhitespace = false;

  /// 对齐并排视图（逐行对齐、差异上底色）。
  ///
  /// 默认**关**（进页面就落在编辑态）：对比页最常见的动作是「贴/改两段文本」，
  /// 一进来是只读的对齐视图，很容易让人以为这里不能输入。想并排看差异时点
  /// 工具栏的对比按钮切过去，选择会记住。
  bool _aligned = false;

  /// 「差异列表」里已看过的块下标（只为 review 进度，不持久化）。
  final Set<int> _reviewed = {};
  static const String _alignedKey = 'text_diff_aligned_v1';

  /// 并排视图里左右两栏的宽度比例（0.15 ~ 0.85）：拖中间那条分隔线改。
  /// 手机上两栏等宽时，一边长行一边短行很常见，能拖一下就好读多了。
  double _splitRatio = 0.5;
  static const String _splitKey = 'text_diff_split_v1';

  /// 忽略空白行：一边多几个空行不算差异（Beyond Compare 的同名选项）。
  bool _ignoreBlank = false;

  /// 忽略注释：`//` `*` `#` 开头的行当作空行，行尾 ` //` 之后丢掉。
  bool _ignoreComments = false;

  /// 忽略数字差异（Beyond Compare 的 Ignore numbers）：时间戳、id、耗时这类
  /// 「同一行只差一个数」在日志对比里占了绝大多数噪音。
  bool _ignoreNumbers = false;

  /// 「接受某一块/全部接受」的快照栈，用来一步步回退。
  ///
  /// 存全文快照而不是区间：接受操作会让后面所有行号平移，区间回退极易错位；
  /// 对比场景下的文本通常只有几十 KB，快照的代价远小于出错的风险。
  final List<_ApplyRecord> _applyStack = [];

  /// 按行号对齐（Beyond Compare 的 Alignment → 按位置）：
  /// 不做内容匹配，左边第 i 行直接对右边第 i 行。改配置、改一列数值这类
  /// 「结构没动」的对比用它更好读 —— 内容对齐会因为插了一行而把下面整段挪位。
  bool _alignByLine = false;

  /// 手动标记的差异块下标（WinMerge / Beyond Compare 的「书签」）：
  /// 一次对比几十处差异时，先把要处理的几处标上，之后只在它们之间跳，
  /// 不用一路「下一处」翻过去。
  final Set<int> _marks = <int>{};

  /// 「忽略匹配某正则的行」——日志/抓包对比时最常见（时间戳、请求 id 每行都不同）。
  String _ignoreLineText = '';

  /// 「忽略规则」：可持久化的多条正则（时间戳 / traceId / 版本号 … 各一条），
  /// 与上面那条单行忽略合成一个 pattern 交给引擎。
  /// 单条忽略是「临时用一次」，规则是「这套日志以后都这么比」。
  final List<String> _ignoreRules = <String>[];
  RegExp? _ignoreRulesRe;
  Timer? _ruleTrialTimer;
  int? _ruleTrialHits;
  String? _ruleTrialPattern;

  /// 多条规则的合并签名（用于缓存键，避免每帧重新 join）
  String _ignoreRulesSig = '';

  /// 单条 + 多条规则合成后的正则（引擎只接受一个 pattern）。
  /// 合并逻辑抽在 [buildIgnorePattern] 里，可单测。
  void _rebuildIgnoreRulesRe() {
    _ignoreRulesRe = buildIgnorePattern(
      single: _ignoreLineText,
      rules: _ignoreRules,
    );
    _ignoreRulesSig = _ignoreRules.join('\u0001');
  }

  /// 「相似度配对」阈值（百分比）：一行被判成「修改」而不是「删+增」的门槛。
  ///
  /// Beyond Compare 的 similarity 设置。日志/JSON 里改动一两个字符的行很常见：
  /// 阈值高 → 只有几乎一样才算修改（更多红绿）；阈值低 → 更容易配成修改（橙）。
  int _pairSimilarityPct = 50;

  /// 忽略区域：从匹配 begin 的行到匹配 end 的行（含）整段不参与比较。
  ///
  /// 单行正则只能丢掉「像时间戳这种」整行；代码里的 GENERATED 模板段落、
  /// 自动生成的头部注释，必须按区间忽略才不误伤。
  String _regionBeginText = '';
  String _regionEndText = '';
  RegExp? _regionBeginRe;
  RegExp? _regionEndRe;

  /// 两栏的文件名（打开文件后显示在顶部标签里：「原文件 · xxx.txt」）。
  /// 对比会话（多 tab）。
  ///
  /// 只存「文本 + 名字 + 路径」，不把 controller / 计算结果搬进来 —— 那等于把整个 State
  /// 重写一遍，漏一个字段就是编译错。切会话 = 存档当前 → 载入目标 → 重算，
  /// 渲染路径一行都不用动。选项（忽略大小写 / 只显示差异…）是全局的，会话之间共享。
  final List<_DiffTab> _tabs = <_DiffTab>[_DiffTab()];
  int _tabIndex = 0;

  String _leftName = '';
  String _rightName = '';

  /// 两侧文件的完整路径（只有「从文件打开」的那侧有）。重新加载要用。
  String _leftPath = '';
  String _rightPath = '';

  /// 显示字号（底部 +/- 调节）。
  double _fontSize = 13.5;

  /// 对齐视图里的查找（vs 编辑视图的 FindPanelView：那个只能搜编辑器里的文本，
  /// 对齐视图是只读渲染，得自己实现一份）。
  bool _findOpen = false;
  final TextEditingController _findInput = TextEditingController();
  String _findQuery = '';
  bool _findCase = false;

  /// 当前命中在 [_findHitsCache] 里的下标。
  int _findCursor = 0;
  List<({bool left, int row})> _findHitsCache = const <({bool left, int row})>[];
  int? _findCurrentRow;
  String _findHitsKey = '';

  /// Tab 展开成几个空格（0 = 不展开，按原样显示）。
  ///
  /// 对比两份缩进风格不同的文件时，`\t` 和空格混用会让两边怎么都对不齐；
  /// 展开之后至少视觉上能对齐，也顺便看出「Tab 占了几列」。
  int _tabWidth = 0;
  static const String _tabWidthKey = 'text_diff_tab_width_v1';

  /// 对齐视图：左右各一个纵向滚动控制器（互相联动）+ 各一个横向滚动控制器（各自独立）。
  final ScrollController _leftV = ScrollController();
  final ScrollController _rightV = ScrollController();
  final ScrollController _leftH = ScrollController();
  final ScrollController _rightH = ScrollController();

  /// 防止「A 带动 B、B 又带动 A」的回路。
  bool _syncingScroll = false;

  /// 右侧「差异密度条」只在滚动时出现，停止 1.1 秒后淡出。
  ///
  /// 用户反馈：它常驻在右边，看起来像一条滚动条，还占横向空间。功能（点哪跳哪）
  /// 保留，只是平时不挡视线。
  final ValueNotifier<bool> _densityVisible = ValueNotifier<bool>(false);
  Timer? _densityTimer;

  void _bumpDensity() {
    _densityVisible.value = true;
    _densityTimer?.cancel();
    _densityTimer = Timer(const Duration(milliseconds: 1100), () {
      if (mounted) _densityVisible.value = false;
    });
  }

  /// 双指缩放状态。
  final Map<int, Offset> _pointers = <int, Offset>{};
  double? _pinchBase;
  double _pinchStartFont = 13.5;

  /// 内容宽度缓存（估算最长行，缩放后要重算）。
  double _leftWidth = 0;
  double _rightWidth = 0;
  String _widthKey = '';

  /// 只显示差异（相同行折叠成一行占位），对应 VS diff 的 hide unchanged。
  bool _onlyDiff = false;

  /// 「合并结果」的策略：0=全部用右侧，1=全部用左侧，2=逐块选择。
  int _mergeStrategy = 0;

  /// 逐块选择：块下标 → true 用右侧 / false 用左侧（缺省用右侧）。
  final Map<int, bool> _mergeChoice = {};

  /// 同步横向滚动：一栏往右看长行时另一栏跟着走（默认关，两栏独立更常用）。
  bool _syncH = false;
  bool _syncingH = false;

  /// 同步纵向滚动：并排看代码时一栏滚动另一栏跟着走（默认开）。
  /// 关掉后两栏各自独立——只想翻左边、右边停住对照时用。
  bool _syncV = true;

  /// 磁盘上的文件在别处被改过（mtime 变了）→ 顶部提示条。
  /// 不做的话，用户在编辑器里改完切回来，看到的还是打开那一刻的旧内容，
  /// 却以为是「现在磁盘上的样子」，据此下结论。
  /// 把当前编辑器的内容存回当前会话。
  void _stashTab() {
    if (_tabs.isEmpty) return;
    final idx = _tabIndex < 0 ? 0 : (_tabIndex >= _tabs.length ? _tabs.length - 1 : _tabIndex);
    final t = _tabs[idx];
    t.leftText = _left.text;
    t.rightText = _right.text;
    t.leftName = _leftName;
    t.rightName = _rightName;
    t.leftPath = _leftPath;
    t.rightPath = _rightPath;
  }

  /// 把某个会话的内容载入左右两栏并重算。
  void _resetSelectionToolbar() {
    _selSide = null;
    if (_selSideNotifier.value != null) _selSideNotifier.value = null;
  }

  void _applyTab(_DiffTab t) {
    _resetSelectionToolbar();
    _applyStack.clear();
    _leftUndo.clear();
    _rightUndo.clear();
    _leftName = t.leftName;
    _rightName = t.rightName;
    _leftPath = t.leftPath;
    _rightPath = t.rightPath;
    // 先改快照再赋值，避免监听器排多余的防抖比较（_compare 也会再取消一次）
    _leftSnapshot = t.leftText;
    _rightSnapshot = t.rightText;
    _left.text = t.leftText;
    _right.text = t.rightText;
    // 换内容后滚动位置没有意义，回到顶部。
    for (final c in [_leftV, _rightV, _leftH, _rightH]) {
      if (c.hasClients) {
        try {
          c.jumpTo(0);
        } catch (_) {}
      }
    }
    _staleDisk = false;
    _markDiskBaseline();
    _compare();
    _persistNow();
    setState(() {});
  }

  void _switchTab(int i) {
    if (i == _tabIndex || i < 0 || i >= _tabs.length) return;
    _stashTab();
    setState(() => _tabIndex = i);
    _applyTab(_tabs[i]);
    unawaited(_persistTabs());
  }

  void _newTab() {
    _stashTab();
    setState(() {
      _tabs.add(_DiffTab());
      _tabIndex = _tabs.length - 1;
    });
    _applyTab(_tabs[_tabIndex]);
    unawaited(_persistTabs());
  }

  void _closeTab(int i) {
    if (_tabs.length <= 1 || i < 0 || i >= _tabs.length) return;
    _stashTab();
    setState(() {
      _tabs.removeAt(i);
      if (_tabIndex > i) {
        _tabIndex--;
      } else if (_tabIndex == i && _tabIndex >= _tabs.length) {
        _tabIndex = _tabs.length - 1;
      }
    });
    _applyTab(_tabs[_tabIndex]);
    unawaited(_persistTabs());
  }

  bool _staleDisk = false;
  int _leftMtime = 0;
  int _rightMtime = 0;
  Timer? _staleTimer;

  /// 聚焦模式：只显示某一处差异（±[_focusContext] 行上下文），
  /// 配合底部「← 用右侧 / 用左侧 →」逐个块过一遍——多轮改动后逐块确认最省心。
  int? _focusBlock;

  /// 折叠「连续未变」的段落（VS Code 的 Fold Unchanged Regions）。
  bool _foldUnchanged = false;

  /// 已被用户手动展开的折叠段（值是折叠段在未折叠列表里的起始下标）。
  final Set<int> _expandedFolds = <int>{};

  /// 只看某一类差异（`added` / `deleted` / `modified`）；null = 全部。
  /// 对标 Beyond Compare 的「只显示新增/删除/修改」过滤。
  String? _typeFilter;

  /// 把空格显示成 `·`、Tab 显示成 `→`（仅对齐视图/只读预览）。
  /// 「看起来一模一样却标了修改」基本都是尾随空格或 Tab/空格混用，肉眼看不出来。
  bool _showSpace = false;

  /// 对齐视图的语法高亮：代码 diff 全是黑字时，几乎看不出结构（Beyond Compare /
  /// VS Code 的 diff 都带高亮）。按行缓存 token 样式，只在文本/语言/主题变化时重算。
  bool _syntax = true;
  List<List<HighlightStyledSegment>>? _leftTokens;
  List<List<HighlightStyledSegment>>? _rightTokens;

  /// 上次算 token 用的指纹：语言 + 两侧文本 + 主题 + 高亮开关。
  ///
  /// 用 record 而不是拼字符串：[_ensureTokens] 在 build 里每帧都要比一次，拼字符串
  /// 会每帧多分配一个几十字节的 String；同时也去掉了「长度 + hashCode 撞上就当成
  /// 同一份文本」的风险（撞了会画出上一次的高亮）。
  (String?, String, String, String, bool)? _tokenKey;

  /// 词级（字符级）高亮：关掉只看整行，几万行的超大文件更顺。
  bool _wordDiff = true;

  /// 接受一处差异后自动跳到下一处（逐块处理时不该每块都手动点「下一处」）。
  bool _autoAdvance = true;

  /// 识别「搬家」的块（A 处删、B 处增且内容一致），给它们标 ↕。
  bool _detectMoved = true;

  /// 「搬家」端点块下标（fromBlock 与 toBlock 的并集），只用于显示标记。
  Set<int> _movedEnds = <int>{};

  /// 差异列表的类型过滤：'' 全部 / added / deleted / modified / moved / unseen。
  /// 几十处差异混在一个列表里，找「新增的那几行」要一行行读；分个类一眼就到。
  String _listFilter = '';

  /// 差异列表里的文本搜索（块多的时候按内容找，比一格格翻快得多）。
  String _listQuery = '';

  /// 统一视图（单栏）：像 git / GitHub 的 unified diff，窄屏上比两栏好读。
  bool _unified = false;

  String _threePaneLabel(AppLocalizations l) => switch (_threePaneMode) {
        'on' => l.diffThreePaneOn,
        'off' => l.diffThreePaneOff,
        _ => l.diffThreePaneAuto,
      };

  /// 大屏三栏：右侧常驻差异块列表（对齐视图专用）。
  ///
  /// 三态：`auto` 按屏幕自适应（默认，够宽才开，不够给保守）、`on` 强制、
  /// `off` 关闭。强制开也要求 ≥720dp —— 再窄三栏就没有一栏能读了。
  String _threePaneMode = 'auto';

  /// 统一视图（不换行时）的横向滚动。
  final ScrollController _unifiedH = ScrollController();

  /// 「明明开了三栏却没出现」的原因，直接标在菜单项上。
  /// 以前只是不加勾，用户会以为开关坏了。
  String _threePaneHint(AppLocalizations l) {
    if (_threePaneActive) return '';
    if (_unified) return ' · ${l.diffThreePaneUnifiedHidden}';
    if (_threePaneMode == 'off') return '';
    return ' · ${l.diffThreePaneTooNarrow}';
  }

  /// 三栏当前是否生效。
  bool get _threePaneActive {
    if (_unified) return false;
    final w = MediaQuery.sizeOf(context).width;
    switch (_threePaneMode) {
      case 'on':
        return w >= 720;
      case 'off':
        return false;
      default:
        // auto：1080 是「两栏各 400+ 且第三栏 236」的舒适线；
        // 900~1080 之间两栏会掉到 300 以下，宁可不开（保守）。
        return w >= 1080;
    }
  }

  /// 忽略行尾空白：只抹掉每行末尾的空格/Tab，行内差异仍然比。
  /// （「忽略空白」是全量抹空白，适合格式化后的对比；这个是更精准的那一档。）
  bool _ignoreTrailing = false;

  /// 聚焦模式保留的上下文行数（可调：改一处字段只想看紧邻几行，看整段逻辑要更宽）。
  int _focusContext = 3;
  static const String _focusContextKey = 'text_diff_focus_context_v1';

  /// 对齐视图的行缓存：每次 build 重算 diff 太贵（几千行会明显顿）。
  List<DiffRow> _alignedRowsCache = const <DiffRow>[];
  String _alignedRowsKey = '';
  String? _summary;

  /// 差异块（用于导航、分类与整块替换）。
  List<DiffBlock> _blocks = [];

  /// 被用户「忽略此行」的行（存归一化后的文本，不是行号 —— 同一段噪音
  /// 往往在两侧都出现、行号却不同）。命中它的差异行会按「相等」渲染。
  final Set<String> _ignoredLines = <String>{};

  /// 忽略集合里每条的**原始文本**（key → 首次出现时的原文）。
  /// 「从忽略的行反推规则」必须用原文：集合里存的是按当前开关归一化后的
  /// 内容（开了忽略大小写就是小写），拿它生成正则会匹配不到真实行。
  final Map<String, String> _ignoredSamples = <String, String>{};

  /// [_ignoredLines] 的签名，供行缓存 key 使用（Set 的 hashCode 是 identity 的）。
  String _ignoredSig = '';

  /// 上一轮算好的行差异，以及它对应的缓存 key。
  ///
  /// 对齐视图的行列表和两侧装饰是**两份不同的数据**，但都只依赖同一份 diffs。
  /// 存下来就能把「每轮跑两遍 LCS」压成一遍（大文件上这是秒级差别）。
  List<LineDiff>? _lastDiffs;
  String _lastDiffsKey = '';
  int _navIndex = -1;

  /// 当前差异块内已跳到第几处字符级差异（0 基）。换块时归零。
  int _charStep = 0;

  /// 撤销 / 重做作用的对象：最近一次触摸的编辑器。
  bool _leftActive = true;

  /// 上一次对比时左右文本的快照；用来判断 listener 收到的变化是不是真改了文本。
  String _leftSnapshot = '';
  String _rightSnapshot = '';

  /// 退出确认已在处理中，避免重入。
  bool _leaving = false;

  Timer? _persistTimer;

  // 长按检测（Listener 只观察、不吃事件，故不影响选中与输入法）。
  /// 当前有文本选区的那一侧（true=左 / false=右 / null=无选区）；
  /// 用于在源码视图底部显示「搜索 / 选择 / 剪切 / 复制 / 粘贴 / 更多」工具条。
  bool? _selSide;
  final ValueNotifier<bool?> _selSideNotifier = ValueNotifier<bool?>(null);
  bool _syncingSel = false;
  /// 对齐视图长按选择交互状态机（源码视图由 code_forge 内核统一承载）。
  final LongPressSelectionState _selState = LongPressSelectionState();

  // ---------- 对齐视图（双栏只读渲染）的文本选择 ----------
  // 长按一行即选中（该行蓝底），保持按住上下拖动可跨多行扩展；底部浮出圆角
  // 6 键工具条，不出现系统选择手柄（对齐视图不是 TextField，没有浮动手柄）。
  bool _alignedSelLeft = true;
  int _alignedSelAnchor = -1; // 长按起始行的可见行下标
  int _alignedSelExtent = -1; // 当前拖动到的可见行下标
  final GlobalKey _leftPaneKey = GlobalKey();
  final GlobalKey _rightPaneKey = GlobalKey();

  bool get _hasAlignedSel => _alignedSelAnchor >= 0 && _alignedSelExtent >= 0;

  int get _alignedSelStart =>
      _alignedSelAnchor <= _alignedSelExtent ? _alignedSelAnchor : _alignedSelExtent;

  int get _alignedSelEnd =>
      _alignedSelAnchor <= _alignedSelExtent ? _alignedSelExtent : _alignedSelAnchor;

  void _clearAlignedSelection() {
    _selState.onTapBlank();
    if (_alignedSelAnchor < 0 && _alignedSelExtent < 0) return;
    _alignedSelAnchor = -1;
    _alignedSelExtent = -1;
  }

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  void initState() {
    SmartCompletion.load();
    SmartCompletion.enabled.addListener(_onSmartChanged);
    super.initState();
    _left = CodeForgeController()..text = widget.initialLeft ?? '';
    _right = CodeForgeController()..text = widget.initialRight ?? '';
    _leftName = widget.initialLeftName ?? '';
    _rightName = widget.initialRightName ?? '';
    _leftUndo = UndoRedoController();
    _rightUndo = UndoRedoController();
    _left.setUndoController(_leftUndo);
    _right.setUndoController(_rightUndo);
    _findLeft = FindController(_left);
    _findRight = FindController(_right);
    // 读取失败不影响使用（默认左右并排），但 catchError 必须返回同类型值，
    // 否则会逃逸成未捕获异步错误（这个坑踩过）。
    _leftV.addListener(_syncFromLeft);
    _rightV.addListener(_syncFromRight);
    // 每 3 秒看一眼两侧文件的修改时间（纯 stat，代价可忽略）。
    _staleTimer = Timer.periodic(const Duration(seconds: 3), (_) => _checkDiskChanged());
    // 横向同步：常驻监听，开关关闭时 `_syncHorizontal` 第一行就返回。
    _leftH.addListener(() => _syncHorizontal(_leftH, _rightH));
    _rightH.addListener(() => _syncHorizontal(_rightH, _leftH));
    unawaited(SharedPreferencesAsync().getBool(_wrapKey).then((v) {
      if (!mounted || v == null || v == _wrap) return;
      setState(() => _wrap = v);
    }).catchError((_) => null));
    unawaited(SharedPreferencesAsync().getDouble(_fontKey).then((v) {
      if (!mounted || v == null || v == _fontSize) return;
      setState(() => _fontSize = v.clamp(11.0, 22.0));
    }).catchError((_) => null));
    unawaited(SharedPreferencesAsync().getInt(_tabWidthKey).then((v) {
      if (!mounted || v == null || v == _tabWidth) return;
      setState(() {
        _tabWidth = v.clamp(0, 8);
        _findHitsKey = '';
      });
    }).catchError((_) => null));
    unawaited(SharedPreferencesAsync().getBool(_sideKey).then((v) {
      if (!mounted || v == null || v == _sideBySide) return;
      setState(() => _sideBySide = v);
    }).catchError((_) => null));
    unawaited(SharedPreferencesAsync().getBool(_alignedKey).then((v) {
      if (!mounted || v == null || v == _aligned) return;
      setState(() => _aligned = v);
    }).catchError((_) => null));
    unawaited(SharedPreferencesAsync().getDouble(_splitKey).then((v) {
      if (!mounted || v == null || v == _splitRatio) return;
      setState(() => _splitRatio = v.clamp(0.15, 0.85));
    }).catchError((_) => null));
    unawaited(SharedPreferencesAsync().getInt(_focusContextKey).then((v) {
      if (!mounted || v == null || v == _focusContext) return;
      setState(() => _focusContext = v.clamp(0, 20));
    }).catchError((_) => null));
    _loadOptions();
    unawaited(_loadPresets());

    _left.addListener(_onLeftChanged);
    _right.addListener(_onRightChanged);
    _leftUndo.addListener(_onUndoChanged);
    _rightUndo.addListener(_onUndoChanged);

    if (Platforms.isDesktop() && widget.windowId != null) {
      HardwareKeyboard.instance.addHandler(_onKeyEvent);
    }

    _restoreIfNeeded();
  }

  void _onSmartChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    SmartCompletion.enabled.removeListener(_onSmartChanged);
    _textDebounce?.cancel();
    _textDebounce = null;
    _staleTimer?.cancel();
    _optionsTimer?.cancel();
    _foldsTimer?.cancel();
    _leftV.dispose();
    _rightV.dispose();
    _leftH.dispose();
    _unifiedH.dispose();
    _rightH.dispose();
    _persistTimer?.cancel();
    _densityTimer?.cancel();
    _densityVisible.dispose();
    _selSideNotifier.dispose();
    _left.removeListener(_onLeftChanged);
    _right.removeListener(_onRightChanged);
    _leftUndo.removeListener(_onUndoChanged);
    _rightUndo.removeListener(_onUndoChanged);
    _findLeft.dispose();
    _findRight.dispose();
    _findInput.dispose();
    _left.dispose();
    _right.dispose();
    _leftUndo.dispose();
    _rightUndo.dispose();
    if (Platforms.isDesktop() && widget.windowId != null) {
      HardwareKeyboard.instance.removeHandler(_onKeyEvent);
    }
    super.dispose();
  }

  bool _onKeyEvent(KeyEvent event) {
    if (widget.windowId == null) return false;
    // F7 / Shift+F7 跳差异（VS、Beyond Compare 都是这个键），Ctrl+Enter 重比。
    if (event is KeyDownEvent) {
      if (event.logicalKey == LogicalKeyboardKey.f7) {
        _navigate(HardwareKeyboard.instance.isShiftPressed ? -1 : 1);
        return true;
      }
      final ctrl = HardwareKeyboard.instance.isControlPressed || HardwareKeyboard.instance.isMetaPressed;
      if (ctrl &&
          (event.logicalKey == LogicalKeyboardKey.enter ||
              event.logicalKey == LogicalKeyboardKey.numpadEnter)) {
        _compare();
        return true;
      }
    }
    if ((HardwareKeyboard.instance.isMetaPressed || HardwareKeyboard.instance.isControlPressed) &&
        event.logicalKey == LogicalKeyboardKey.keyW) {
      HardwareKeyboard.instance.removeHandler(_onKeyEvent);
      WindowController.fromWindowId(widget.windowId!).close();
      return true;
    }
    return false;
  }

  void _onUndoChanged() {
    if (mounted) setState(() {});
  }

  void _onLeftChanged() {
    _syncSelectionToolbar(true);
    if (_left.text == _leftSnapshot) return; // 选区 / 滚动等非文本变化忽略
    _onTextChange();
  }

  void _onRightChanged() {
    _syncSelectionToolbar(false);
    if (_right.text == _rightSnapshot) return;
    _onTextChange();
  }

  /// 跟踪哪一侧有非空选区（长按选词 / 拖把手）。只在「有没有选区/哪一侧」
  /// 变化时 setState，拖动把手期间不会让整页反复重建。
  void _syncSelectionToolbar(bool fromLeft) {
    if (_syncingSel) return;
    _syncingSel = true;
    try {
      final leftSel = !_left.selection.isCollapsed;
      final rightSel = !_right.selection.isCollapsed;
      if (leftSel && rightSel) {
        // 两侧同时有选区（先长按左边再长按右边）：只保留当前操作的那一侧
        if (fromLeft) {
          final off = _right.selection.baseOffset.clamp(0, _right.text.length);
          _right.setSelectionSilently(TextSelection.collapsed(offset: off));
        } else {
          final off = _left.selection.baseOffset.clamp(0, _left.text.length);
          _left.setSelectionSilently(TextSelection.collapsed(offset: off));
        }
      }
      final next = fromLeft
          ? (leftSel ? true : (rightSel ? false : null))
          : (rightSel ? false : (leftSel ? true : null));
      _selSide = next;
      if (_selSideNotifier.value != next) _selSideNotifier.value = next;
    } finally {
      _syncingSel = false;
    }
  }

  String _selectedTextOf(bool isLeft) {
    final c = isLeft ? _left : _right;
    final sel = c.selection;
    if (!sel.isValid || sel.isCollapsed) return '';
    final text = c.text;
    final start = sel.start.clamp(0, text.length);
    final end = sel.end.clamp(start, text.length);
    return text.substring(start, end);
  }

  void _clearSelection(bool isLeft) {
    final c = isLeft ? _left : _right;
    final off = c.selection.extentOffset.clamp(0, c.text.length);
    c.setSelectionSilently(TextSelection.collapsed(offset: off));
    _selSide = null;
    _selSideNotifier.value = null;
  }

  // ---------- 对齐视图的选择：开始 / 拖动 / 工具条动作 ----------

  void _beginAlignedSelection(bool left, int row) {
    _selState.onLongPressed();
    setState(() {
      _alignedSelLeft = left;
      _alignedSelAnchor = row;
      _alignedSelExtent = row;
    });
  }

  /// 把下标夹到 [0, hi]（int.clamp 在部分 Dart 版本返回 num，直接当索引可能编译错）。
  static int _clampIdx(int v, int hi) => v < 0 ? 0 : (v > hi ? hi : v);

  /// 把全局 Y 坐标换算成该侧对齐视图的可见行下标（按等行高估算）。
  int? _alignedRowIndexAt(bool left, double globalY, int count) {
    final box = (left ? _leftPaneKey : _rightPaneKey).currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return null;
    final localY = box.globalToLocal(Offset(0, globalY)).dy;
    final vCtrl = left ? _leftV : _rightV;
    final offset = vCtrl.hasClients ? vCtrl.offset : 0.0;
    final idx = ((localY + offset) / _rowHeight).floor();
    return _clampIdx(idx, count - 1);
  }

  void _updateAlignedSelection(double globalY) {
    if (_alignedSelAnchor < 0) return;
    // 滑动改选区时只隐藏菜单，保持已选文本（长按/点击选中区可重显）。
    _selState.hideMenuKeepSelection();
    final rows = _visibleRows(_alignedRows());
    if (rows.isEmpty) return;
    var row = _alignedRowIndexAt(_alignedSelLeft, globalY, rows.length);
    if (row == null) return;

    // 手指拖出可视区上下边界时按行滚动，让长文件也能选到屏幕外的行。
    final box =
        (_alignedSelLeft ? _leftPaneKey : _rightPaneKey).currentContext?.findRenderObject() as RenderBox?;
    final vCtrl = _alignedSelLeft ? _leftV : _rightV;
    if (box != null && box.hasSize && vCtrl.hasClients) {
      final localY = box.globalToLocal(Offset(0, globalY)).dy;
      double shift = 0;
      if (localY < 24) {
        shift = -_rowHeight * 2;
      } else if (localY > box.size.height - 24) {
        shift = _rowHeight * 2;
      }
      if (shift != 0) {
        final target = (vCtrl.offset + shift).clamp(0.0, vCtrl.position.maxScrollExtent).toDouble();
        if (target != vCtrl.offset) {
          vCtrl.jumpTo(target);
          row = _alignedRowIndexAt(_alignedSelLeft, globalY, rows.length) ?? row;
        }
      }
    }
    if (row != _alignedSelExtent) {
      final next = row;
      setState(() => _alignedSelExtent = next);
    }
  }

  /// 当前对齐视图选区的文本（缺失侧的行与折叠摘要行跳过）。
  String _alignedSelectedText() {
    if (!_hasAlignedSel) return '';
    final rows = _visibleRows(_alignedRows());
    if (rows.isEmpty) return '';
    final s = _clampIdx(_alignedSelStart, rows.length - 1);
    final e = _clampIdx(_alignedSelEnd, rows.length - 1);
    final buf = StringBuffer();
    var first = true;
    for (var i = s; i <= e; i++) {
      final r = rows[i];
      if (r.isFold) continue;
      final t = _alignedSelLeft ? r.leftText : r.rightText;
      if (t == null) continue;
      if (!first) buf.write('\n');
      buf.write(t);
      first = false;
    }
    return buf.toString();
  }

  void _expandAlignedSelection(int delta) {
    if (!_hasAlignedSel) return;
    final total = _visibleRows(_alignedRows()).length;
    if (total == 0) return;
    final next = _clampIdx(_alignedSelExtent + delta, total - 1);
    if (next == _alignedSelExtent) return;
    setState(() => _alignedSelExtent = next);
  }

  void _selectAllAligned() {
    final total = _visibleRows(_alignedRows()).length;
    if (total == 0) return;
    setState(() {
      _alignedSelAnchor = 0;
      _alignedSelExtent = total - 1;
    });
  }

  Future<void> _copyAlignedSelection() async {
    final text = _alignedSelectedText();
    if (text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    _toastText(localizations.copied);
  }

  void _searchAlignedSelection() {
    final needle = _alignedSelectedText().trim();
    if (needle.isEmpty) return;
    _leftActive = _alignedSelLeft;
    final f = _alignedSelLeft ? _findLeft : _findRight;
    if (!f.isActive) _toggleFind(f);
    f.findInputController.text = needle;
    f.find(needle);
    setState(_clearAlignedSelection);
  }

  Future<void> _showAlignedSelectionMore() async {
    final rows = _visibleRows(_alignedRows());
    final anchor = _alignedSelAnchor;
    final row = anchor >= 0 && anchor < rows.length ? rows[anchor] : null;
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            dense: true,
            leading: const Icon(Icons.content_copy, size: 20),
            title: Text(localizations.copy),
            onTap: () => Navigator.of(ctx).pop('copy'),
          ),
          ListTile(
            dense: true,
            leading: const Icon(Icons.search, size: 20),
            title: Text(localizations.search),
            onTap: () => Navigator.of(ctx).pop('search'),
          ),
          if (row != null && !row.isFold && _blockIndexAtRow(row) >= 0)
            ListTile(
              dense: true,
              leading: const Icon(Icons.input, size: 20),
              title: Text(localizations.diffSelectBlock),
              onTap: () => Navigator.of(ctx).pop('block'),
            ),
          ListTile(
            dense: true,
            leading: const Icon(Icons.highlight_off, size: 20),
            title: Text(localizations.diffClearSelection),
            onTap: () => Navigator.of(ctx).pop('clear'),
          ),
        ]),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'copy':
        await _copyAlignedSelection();
      case 'search':
        _searchAlignedSelection();
      case 'block':
        if (row != null) _showRowBlockMenu(row);
      case 'clear':
        setState(_clearAlignedSelection);
    }
  }

  bool textChanged = false;
  Timer? _textDebounce;

  void _onTextChange() {
    if (textChanged) return;
    textChanged = true;
    // 用可取消的 Timer：手动比较 / 换文件 / 交换两侧之后不必再等这一拍重复算一遍
    _textDebounce = Timer(const Duration(milliseconds: 500), () {
      _textDebounce = null;
      textChanged = false;
      if (!mounted) return;
      _compare();
    });
  }

  // ---------- 持久化 ----------

  Future<void> _restoreIfNeeded() async {
    if (!widget.persist) return;
    if (widget.initialLeft != null || widget.initialRight != null) return;
    try {
      final raw = await KvFileStore.read(_storeKey);
      if (raw == null || raw.isEmpty) return;
      final m = jsonDecode(raw) as Map<String, dynamic>;
      final l = (m['left'] as String?) ?? '';
      final r = (m['right'] as String?) ?? '';
      if (l.isEmpty && r.isEmpty) {
        // 上次的内容太大没存，只有名字/路径：说一声，免得用户以为「恢复坏了」。
        if (m['tooBig'] == true) {
          _leftName = (m['leftName'] as String?) ?? '';
          _rightName = (m['rightName'] as String?) ?? '';
          _toastText(localizations.diffRestoreTooBig);
        }
        return;
      }
      if (!mounted) return;
      _left.text = l;
      _right.text = r;
      // 文件名也要一起恢复：「原文件 · a.txt / 新文件 · b.txt」是这一页的主要
      // 信息之一，只存正文的话下次进来标签就退回「原文件/新文件」。
      _leftName = (m['leftName'] as String?) ?? '';
      _rightName = (m['rightName'] as String?) ?? '';
      // 路径也一起恢复：不恢复的话，下次进来「保存右侧 / 写回右侧文件 / 从磁盘重读」
      // 全部失效（路径是空的），只能重新选一遍文件。
      _leftPath = (m['leftPath'] as String?) ?? '';
      _rightPath = (m['rightPath'] as String?) ?? '';
      _compare();
    } catch (_) {
      // 忽略损坏的存档
    }
    await _restoreTabs();
    await _restoreFolds();
  }

  /// 恢复多会话。
  ///
  /// 只在「刚进页面、还是一个空会话」时生效：用户已经开始输入就绝不覆盖。
  /// 会话总文本超过 2MB 时 `_persistTabs` 本来就不存，这里自然拿不到东西。
  Future<void> _restoreTabs() async {
    if (_tabs.length > 1) return;
    if (_tabs.first.leftText.isNotEmpty || _tabs.first.rightText.isNotEmpty) return;
    try {
      final raw = await KvFileStore.read(_tabsKey);
      if (raw == null || raw.isEmpty) return;
      final m = jsonDecode(raw) as Map<String, dynamic>;
      final list = (m['tabs'] as List?) ?? const [];
      final tabs = <_DiffTab>[];
      for (final e in list) {
        if (e is! Map) continue;
        tabs.add(_DiffTab(
          leftText: (e['lt'] as String?) ?? '',
          rightText: (e['rt'] as String?) ?? '',
          leftName: (e['ln'] as String?) ?? '',
          rightName: (e['rn'] as String?) ?? '',
          leftPath: (e['lp'] as String?) ?? '',
          rightPath: (e['rp'] as String?) ?? '',
        ));
      }
      if (tabs.isEmpty || !mounted) return;
      final idx = (m['index'] as num?)?.toInt() ?? 0;
      setState(() {
        _tabs
          ..clear()
          ..addAll(tabs);
        _tabIndex = idx < 0 || idx >= _tabs.length ? 0 : idx;
      });
      _applyTab(_tabs[_tabIndex]);
    } catch (_) {
      // 存档坏了就当没有
    }
  }

  /// 保存所有会话（不含滚动位置：换会话后旧位置本来就没有意义）。
  Future<void> _persistTabs() async {
    if (!widget.persist) return;
    final total =
        _tabs.fold<int>(0, (a, t) => a + t.leftText.length + t.rightText.length);
    // 太大就整个不存（不是截断）：截断的会话载回来会让人以为内容丢了。
    if (total > 2000000) return;
    try {
      await KvFileStore.write(
          _tabsKey,
          jsonEncode({
            'index': _tabIndex,
            'tabs': [
              for (final t in _tabs)
                {
                  'lt': t.leftText,
                  'rt': t.rightText,
                  'ln': t.leftName,
                  'rn': t.rightName,
                  'lp': t.leftPath,
                  'rp': t.rightPath,
                }
            ],
          }));
    } catch (_) {}
  }

  void _schedulePersist() {
    _persistTimer?.cancel();
    _persistTimer = Timer(const Duration(milliseconds: 700), _persistNow);
  }

  Future<void> _persistNow() async {
    if (!widget.persist) return;
    try {
      // 正文走 KvFileStore（超过 24KB 自动落文件），不再塞进偏好，所以阈值
      // 可以放宽到 2MB —— 以前 400KB 就丢，比个大点的配置文件就白比一场。
      // 超限时名字/路径照存，至少知道上次比的是哪两个文件
      // （`_restoreIfNeeded` 会提示「内容太大未保存」）。
      final tooBig = _left.text.length + _right.text.length > 2000000;
      final fp = Object.hash(_left.text, _leftName, _rightName, _leftPath,
          _rightPath, tooBig);
      if (fp == _persistFp) return; // 内容没变，写盘和历史都不用动
      _persistFp = fp;
      await KvFileStore.write(
          _storeKey,
          jsonEncode({
            'left': tooBig ? '' : _left.text,
            'right': tooBig ? '' : _right.text,
            'leftName': _leftName,
            'rightName': _rightName,
            'leftPath': _leftPath,
            'rightPath': _rightPath,
            'tooBig': tooBig,
          }));
    } catch (_) {}
    unawaited(_pushHistory());
  }

  /// 把当前这对文本压进「最近对比」历史（同内容不重复，最多 5 组）。
  Future<void> _pushHistory() async {
    final left = _left.text;
    final right = _right.text;
    if (left.isEmpty && right.isEmpty) return;
    // 单组上限 1MB：历史是便利功能，5 组各 1MB 已经在磁盘上占 5MB 了。
    if (left.length + right.length > 1000000) return;
    if (_historyWriting) return;
    _historyWriting = true;
    try {
      List<Map<String, dynamic>> list;
      final cached = _historyCache;
      if (cached != null) {
        list = cached;
      } else {
        list = <Map<String, dynamic>>[];
        try {
          final raw = await KvFileStore.read(_historyKey);
          if (raw != null && raw.isNotEmpty) {
            for (final e in jsonDecode(raw) as List) {
              if (e is Map) list.add(Map<String, dynamic>.from(e));
            }
          }
        } catch (_) {
          // 历史坏了就当没有，别影响主流程
        }
        _historyCache = list;
      }
      if (list.isNotEmpty && list.first['left'] == left && list.first['right'] == right) return;
      list.insert(0, {
        'left': left,
        'right': right,
        'time': DateTime.now().millisecondsSinceEpoch,
      });
      while (list.length > _historyLimit) {
        list.removeLast();
      }
      await KvFileStore.write(_historyKey, jsonEncode(list));
    } catch (_) {
      // 历史只是便利功能，失败静默
    } finally {
      _historyWriting = false;
    }
  }

  /// 最近对比记录：点一条把左右两侧恢复成当时的内容。
  Future<void> _showDiffHistory() async {
    // 优先用内存副本（`_pushHistory` 刚写进去的就是它），没有才读盘。
    // 注意别写成 `var list = _historyCache; if (list == null) list = ...`：
    // 块里有 await 时流分析不再提升，后面 `list.length` 会报可空访问。
    List<Map<String, dynamic>> list;
    final cached = _historyCache;
    if (cached != null) {
      list = cached;
    } else {
      list = <Map<String, dynamic>>[];
      try {
        final raw = await KvFileStore.read(_historyKey);
        if (raw != null && raw.isNotEmpty) {
          list = [
            for (final e in jsonDecode(raw) as List)
              if (e is Map) Map<String, dynamic>.from(e),
          ];
        }
      } catch (_) {
        list = <Map<String, dynamic>>[];
      }
      _historyCache = list;
    }
    if (!mounted) return;
    if (list.isEmpty) {
      _toastText(localizations.diffHistoryEmpty);
      return;
    }
    final picked = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => ListView.builder(
        shrinkWrap: true,
        itemCount: list.length,
        itemBuilder: (ctx, i) {
          final item = list[i];
          final l = (item['left'] as String?) ?? '';
          final r = (item['right'] as String?) ?? '';
          final time = item['time'] is int
              ? DateTime.fromMillisecondsSinceEpoch(item['time'] as int)
              : null;
          final firstLine = (r.isEmpty ? l : r).split('\n').first.trim();
          return ListTile(
            dense: true,
            leading: Text('${i + 1}', style: const TextStyle(fontSize: 11)),
            title: Text(
              firstLine.isEmpty ? localizations.diffHistoryEmpty : firstLine,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12.5, fontFamily: 'monospace'),
            ),
            subtitle: Text(
              '${time == null ? '' : _historyTime(time)}  '
              'L${l.isEmpty ? 0 : '\n'.allMatches(l).length + 1} / '
              'R${r.isEmpty ? 0 : '\n'.allMatches(r).length + 1}',
              style: const TextStyle(fontSize: 10.5),
            ),
            onTap: () => Navigator.pop(ctx, i),
          );
        },
      ),
    );
    if (!mounted || picked == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        content: Text(localizations.diffHistoryRestore),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(localizations.cancel)),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(localizations.confirm)),
        ],
      ),
    );
    if (!mounted || ok != true) return;
    final item = list[picked];
    _left.text = (item['left'] as String?) ?? '';
    _right.text = (item['right'] as String?) ?? '';
    _leftUndo.clear();
    _rightUndo.clear();
    _leftName = '';
    _rightName = '';
    _navIndex = -1;
    _compare();
    setState(() {});
  }

  static String _historyTime(DateTime t) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
  }

  Future<void> _clearPersist() async {
    await KvFileStore.remove(_storeKey);
  }

  // ---------- 对比 ----------

  /// 两侧总字符数超过这个值就丢 isolate 算。
  ///
  /// 行级 LCS 是 O(n·m) 的 DP：几十万字符在手机上要卡 1~2 秒（中间还会触发一次
  /// 进度条都画不出来的长帧）。小文本起 isolate 反而更慢（要 10ms 上下），所以分档。
  static const int _isolateDiffThreshold = 300000;

  /// 行数阈值（两侧合计）。见 `DiffJobArgs.totalLines` 的说明。
  static const int _isolateLineThreshold = 20000;

  /// 上一次比较实际花了多少毫秒（同步/异步两条路径都记）。
  ///
  /// 这东西本身没有功能价值，但它是**唯一能让人自己看到「到底卡在哪」**的数字：
  /// 阈值该定多少、大文件到底慢在哪一段，看它比看我的估算靠谱。
  int? _lastDiffMs;

  /// `_visibleRows` 的结果缓存。
  ///
  /// 这个方法在「只显示差异 / 类型筛选 / 折叠未变区」时都是全量 O(n) 重算，
  /// 还会 new 出一批 DiffRow；而它的调用点有一半在 build 路径上（对齐视图、
  /// 统一视图、滚动定位）。两万行时每次重算几十毫秒，来回切开关就能看出顿。
  List<DiffRow>? _visCache;
  String _visKey = '';

  /// 对比序号：异步结果回来时和它对一下，过期就丢弃（用户可能已经又改又比了一轮）。
  int _compareSeq = 0;

  /// 正在后台算差异（只有大文件才会为 true）。
  bool _computing = false;

  DiffJobArgs _diffArgs() => DiffJobArgs(
        left: _left.text,
        right: _right.text,
        ignoreCase: _ignoreCase,
        ignoreWhitespace: _ignoreWhitespace,
        ignoreTrailingWhitespace: _ignoreTrailing,
        ignoreBlankLines: _ignoreBlank,
        ignoreComments: _ignoreComments,
        ignoreNumbers: _ignoreNumbers,
        alignByLine: _alignByLine,
        detectMoved: _detectMoved,
        ignoreLinePattern: _ignoreRulesRe?.pattern,
        ignoreRegionBegin: _regionBeginRe?.pattern,
        ignoreRegionEnd: _regionEndRe?.pattern,
        pairSimilarity: _pairSimilarityPct * 10,
      );

  void _compare() {
    _textDebounce?.cancel();
    _textDebounce = null;
    textChanged = false;
    // 序号必须在「空文本早退」之前递增：否则大文件 diff 正在后台算的时候用户把内容清空，
    // 早退不涨序号，后台旧结果回来时序号仍然对得上、又被画回空编辑器上。
    final seq = ++_compareSeq;
    // 先同步快照：随后 clearDecoration / notifyListeners 都会触发 listener，
    // 快照一致可让 _onLeftChanged 直接早退，避免多余的 1.2s 兜底重排。
    _leftSnapshot = _left.text;
    _rightSnapshot = _right.text;
    // 比较内容变了，上一轮的「已看」标记就不再有意义
    _reviewed.clear();
    // 块下标是按上一版内容算的，内容一变就会指到别的块上，一起清掉。
    _marks.clear();
    // 对齐视图选区的行下标同样按上一版 rows 算的，内容一变就失效。
    _clearAlignedSelection();
    _charDiffCache.clear();
    _visCache = null;
    if (_left.text.isEmpty && _right.text.isEmpty) {
      _lastDiffs = null;
      _lastDiffsKey = '';
      if (_computing || _summary != null || _blocks.isNotEmpty) {
        setState(() {
          _computing = false;
          _summary = null;
          _blocks = [];
          _navIndex = -1;
        });
      }
      return;
    }

    final args = _diffArgs();

    // 两个阈值任一超出就走 isolate：字符数管「长行」，行数管「多行」——
    // 行级 LCS 的代价跟行数走，3 万行的短行文件和 3 MB 的长行文件一样卡。
    if (args.totalChars <= _isolateDiffThreshold && args.totalLines <= _isolateLineThreshold) {
      if (_computing) setState(() => _computing = false);
      final sw = Stopwatch()..start();
      final result = runDiffJob(args);
      sw.stop();
      _lastDiffMs = sw.elapsedMilliseconds;
      _applyDiffResult(result);
      return;
    }

    // 大文件：丢后台算，期间顶部给一条进度条。
    // 这里记的是墙钟（含 isolate 启动 + 数据搬运），比纯计算耗时大一点，
    // 但对「用户等了多久」这个问题的答案更准确。
    final startedAt = DateTime.now();
    if (mounted) setState(() => _computing = true);
    unawaited(compute(runDiffJobFromMap, <String, Object?>{
      'left': args.left,
      'right': args.right,
      'ignoreCase': args.ignoreCase,
      'ignoreWhitespace': args.ignoreWhitespace,
      'ignoreTrailingWhitespace': args.ignoreTrailingWhitespace,
      'ignoreBlankLines': args.ignoreBlankLines,
      'ignoreComments': args.ignoreComments,
      'ignoreNumbers': args.ignoreNumbers,
      'alignByLine': args.alignByLine,
      'detectMoved': args.detectMoved,
      'ignoreLinePattern': args.ignoreLinePattern,
      'ignoreRegionBegin': args.ignoreRegionBegin,
      'ignoreRegionEnd': args.ignoreRegionEnd,
      'pairSimilarity': args.pairSimilarity,
    }).then<void>((result) {
      if (!mounted || seq != _compareSeq) return;
      setState(() {
        _computing = false;
        _lastDiffMs = DateTime.now().difference(startedAt).inMilliseconds;
      });
      // 算的过程中文本又变了：结果对应的已不是眼前的文本，丢掉（新一轮 _compare 会算）。
      if (_left.text != _leftSnapshot || _right.text != _rightSnapshot) return;
      _applyDiffResult(result);
    }, onError: (Object e, StackTrace st) {
      if (!mounted || seq != _compareSeq) return;
      setState(() => _computing = false);
      logger.w('diff in isolate failed: $e');
    }));
  }

  /// 把算好的结果画到两侧（整行底色 + 行号条 + 字符级高亮）并更新状态栏摘要。
  void _applyDiffResult(DiffJobResult result) {
    final blocks = result.blocks;
    // 提示放在渲染之后：这时才知道到底有没有差异块。
    // 只注册一次，别每次重算都往帧回调队列里塞一个。
    if (!_swipeHintDone) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _maybeShowSwipeHint(blocks.length));
    }
    final movedEnds = result.movedEnds;
    final stats = result.stats;
    _lastDiffs = result.diffs;
    _lastDiffsKey = _rowsCacheKey();

    final addBg = Colors.green.withValues(alpha: 0.16);
    final delBg = Colors.red.withValues(alpha: 0.16);
    final modBg = Colors.orange.withValues(alpha: 0.16);

    final leftDecos = <LineDecoration>[];
    final rightDecos = <LineDecoration>[];
    final leftGutter = <GutterDecoration>[];
    final rightGutter = <GutterDecoration>[];
    final leftHL = <SearchHighlight>[];
    final rightHL = <SearchHighlight>[];

    // 被「忽略此行」的文件几乎不需要按行取文本；只有真用过这个功能时才走
    // getLineText（它走内核行索引，但仍比直接画贵）。
    final hasIgnored = _ignoredLines.isNotEmpty;
    bool isIgnoredLine(CodeForgeController c, int line) =>
        hasIgnored && _ignoredLines.contains(_ignoreKeyOf(c.getLineText(line)));

    for (final b in blocks) {
      for (var i = 0; i < b.leftLines.length; i++) {
        final ln = b.leftLines[i];
        if (isIgnoredLine(_left, ln)) continue;
        final isMod = b.rightLocalOfLeft(i) != null;
        leftDecos.add(LineDecoration(
          id: 'ld-$ln',
          startLine: ln,
          endLine: ln,
          type: LineDecorationType.background,
          color: isMod ? modBg : delBg,
        ));
        leftGutter.add(GutterDecoration(
          id: 'lg-$ln',
          startLine: ln,
          endLine: ln,
          type: GutterDecorationType.colorBar,
          color: isMod ? Colors.orange : Colors.red,
        ));
      }
      for (var j = 0; j < b.rightLines.length; j++) {
        final ln = b.rightLines[j];
        if (isIgnoredLine(_right, ln)) continue;
        final isMod = b.leftLocalOfRight(j) != null;
        rightDecos.add(LineDecoration(
          id: 'rd-$ln',
          startLine: ln,
          endLine: ln,
          type: LineDecorationType.background,
          color: isMod ? modBg : addBg,
        ));
        rightGutter.add(GutterDecoration(
          id: 'rg-$ln',
          startLine: ln,
          endLine: ln,
          type: GutterDecorationType.colorBar,
          color: isMod ? Colors.orange : Colors.green,
        ));
      }

      // 配对行做字符级高亮（词级开关关掉时只保留整行底色）。
      if (!_wordDiff) continue;
      for (final pair in b.pairs) {
        final ll = b.leftLines[pair.left];
        final rl = b.rightLines[pair.right];
        final lt = _left.getLineText(ll);
        final rt = _right.getLineText(rl);
        // 字符级 LCS 也是 O(m·n)：压缩过的单行文件（几十万字符）必须跳过，
        // 否则一按「对比」就卡死。整行底色仍然会画，只是没有逐字高亮。
        if (lt.length > 3000 || rt.length > 3000) continue;
        final cd = diffChars(lt, rt);
        final lo = _left.getLineStartOffset(ll);
        final ro = _right.getLineStartOffset(rl);
        for (final r in cd.leftRanges) {
          leftHL.add(SearchHighlight(start: lo + r.start, end: lo + r.end));
        }
        for (final r in cd.rightRanges) {
          rightHL.add(SearchHighlight(start: ro + r.start, end: ro + r.end));
        }
      }
    }

    _left.clearLineDecorations();
    _left.clearGutterDecorations();
    _right.clearLineDecorations();
    _right.clearGutterDecorations();
    _left.addLineDecorations(leftDecos);
    _left.addGutterDecorations(leftGutter);
    _right.addLineDecorations(rightDecos);
    _right.addGutterDecorations(rightGutter);

    _left.searchHighlights = leftHL;
    _left.searchHighlightsChanged = true;
    _right.searchHighlights = rightHL;
    _right.searchHighlightsChanged = true;
    _left.notifyListeners();
    _right.notifyListeners();

    // 几万行的文本一次性全量渲染（含未变区）会把首帧拖到几百毫秒：
    // 自动切「只看差异 + 折叠未变区」，用户想全看可以在 ⋮ 里关掉。
    if (!_autoCompact && result.diffs.length > 50000 && (!_onlyDiff || !_foldUnchanged)) {
      _autoCompact = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        setState(() {
          _onlyDiff = true;
          _foldUnchanged = true;
          _expandedFolds.clear();
        });
        _toastText(localizations.diffAutoCompactHint);
      });
    }

    // 整块都被「忽略此行」吃掉的块不必留在导航里（点过去只会看到一片灰）。
    final visibleBlocks = hasIgnored
        ? blocks
            .where((b) =>
                b.leftLines.any((ln) => !isIgnoredLine(_left, ln)) ||
                b.rightLines.any((ln) => !isIgnoredLine(_right, ln)))
            .toList()
        : blocks;

    if (mounted) {
      setState(() {
        _blocks = visibleBlocks;
        _movedEnds = movedEnds;
        _navIndex = -1;
        _expandedFolds.clear();
        _applyPendingFolds();
        // 块数变了：聚焦下标越界就退出聚焦，否则保持在原块上。
        if (_focusBlock != null && _focusBlock! >= visibleBlocks.length) _focusBlock = null;
        _summary = stats.identical
            ? localizations.diffIdentical
            : localizations.diffSummaryDetail(stats.added, stats.deleted, stats.modified);
      });
    }
    _schedulePersist();
  }

  /// 跳到上一处（[delta] < 0）或下一处（[delta] > 0）差异，两侧一起滚动并把光标定位过去。
  void _navigate(int delta) {
    if (_blocks.isEmpty) return;
    var index = _navIndex;
    if (index < 0) {
      index = delta > 0 ? 0 : _blocks.length - 1;
    } else {
      index = (index + delta) % _blocks.length;
      if (index < 0) index += _blocks.length;
    }
    // 聚焦模式下「上一处/下一处」直接切到那一块（_jumpToBlock 里统一处理）。
    _jumpToBlock(index);
  }

  /// 这个块是否「只在一侧」：纯新增（只有右侧）或纯删除（只有左侧）。
  static bool _isOneSidedBlock(DiffBlock b) {
    if (b.leftLines.isEmpty && b.rightLines.isNotEmpty) return true;
    if (b.rightLines.isEmpty && b.leftLines.isNotEmpty) return true;
    return false;
  }

  /// 「只在一侧」的差异导航。
  ///
  /// 审代码时真正要看的是「多出来的是什么 / 删掉的是什么」，被修改的行往往是
  /// 无关噪音。这个入口就是 `_navigate` 去掉 modified 之后的版本，环绕、无结果时提示。
  void _navigateOneSided(int delta) {
    final n = _blocks.length;
    if (n == 0) return;
    final from = _navIndex >= 0 ? _navIndex : (delta > 0 ? -1 : n);
    for (var k = 1; k <= n; k++) {
      var i = (from + delta * k) % n;
      if (i < 0) i += n;
      if (_isOneSidedBlock(_blocks[i])) {
        _jumpToBlock(i);
        return;
      }
    }
    _toastText(localizations.diffNoOneSided);
  }

  /// 当前差异块里所有字符级差异的位置（左侧行号 + 列），按从上到下、从左到右排序。
  ///
  /// 一行的字符差异可能有几十处（压缩过的 JS / 单行 JSON），块级导航只能把你
  /// 带到这一行，还得自己横向找 —— 这个列表就是给「块内上一处/下一处」用的。
  List<({int line, int col})> _charSpotsInBlock(int index) {
    if (index < 0 || index >= _blocks.length) return const [];
    final b = _blocks[index];
    if (!b.isModify) return const [];
    final leftLines = _linesOfLeft();
    final rightLines =
        _linesOfRight();
    final out = <({int line, int col})>[];
    for (final p in b.pairs) {
      if (p.left >= b.leftLines.length || p.right >= b.rightLines.length) {
        continue;
      }
      final li = b.leftLines[p.left];
      final ri = b.rightLines[p.right];
      if (li < 0 || li >= leftLines.length || ri < 0 || ri >= rightLines.length) {
        continue;
      }
      final cd = _charDiffOf(leftLines[li], rightLines[ri]);
      if (cd == null) continue;
      if (cd.leftRanges.isEmpty) {
        // 纯新增行：光标放在行首就够看了。
        out.add((line: li, col: 0));
        continue;
      }
      for (final r in cd.leftRanges) {
        out.add((line: li, col: r.start));
      }
    }
    out.sort((a, b) => a.line != b.line ? a.line - b.line : a.col - b.col);
    return out;
  }

  /// 在当前块内跳到上一处（[delta] < 0）/ 下一处（[delta] > 0）字符级差异。
  void _navigateChar(int delta) {
    if (_navIndex < 0 || _navIndex >= _blocks.length) {
      _navigate(delta);
      return;
    }
    final spots = _charSpotsInBlock(_navIndex);
    if (spots.isEmpty) {
      _toastText(localizations.diffNoCharDiff);
      return;
    }
    if (!_wordDiff) {
      // 关掉了逐字差异就没有可跳的位置，顺手打开再说。
      setState(() => _wordDiff = true);
    }
    if (delta > 0) {
      _charStep = _charStep >= spots.length - 1 ? 0 : _charStep + 1;
    } else {
      _charStep = _charStep <= 0 ? spots.length - 1 : _charStep - 1;
    }
    final spot = spots[_charStep.clamp(0, spots.length - 1)];
    final lines =
        _linesOfLeft();
    if (spot.line >= 0 && spot.line < lines.length) {
      _jumpHorizontal(_leftH, lines[spot.line], spot.col);
    }
  }

  /// 跳到第 [i] 块：两侧编辑器定位 + 对齐视图滚动。
  ///
  /// 「上一处/下一处」「差异列表点击」「跳到下一处未看」三处共用一份实现，
  /// 免得改了一处忘另一处（之前就有过只改了导航、忘了列表点击）。
  /// 标记 / 取消标记当前差异块。
  void _toggleMark() {
    final i = _navIndex;
    if (i < 0 || i >= _blocks.length) {
      _toastText(localizations.diffMarkNeedBlock);
      return;
    }
    setState(() {
      if (!_marks.add(i)) _marks.remove(i);
    });
  }

  /// 在已标记的块之间跳转（[delta] > 0 向后，< 0 向前，两端环绕）。
  void _gotoMark(int delta) {
    if (_marks.isEmpty) {
      _toastText(localizations.diffMarkEmpty);
      return;
    }
    final sorted = _marks.toList()..sort();
    int target;
    if (_navIndex < 0) {
      target = delta > 0 ? sorted.first : sorted.last;
    } else if (delta > 0) {
      target = sorted.firstWhere((e) => e > _navIndex, orElse: () => sorted.first);
    } else {
      target = sorted.lastWhere((e) => e < _navIndex, orElse: () => sorted.last);
    }
    _jumpToBlock(target);
  }

  /// 跳到某块之后，把**横向**滚动挪到第一处字符级差异。
  ///
  /// 压缩过的 JS、单行 JSON 这种「一行几千字符」的文件里，字符改动几乎总在视口外，
  /// 只把行滚到屏幕上等于没定位。这里按「差异列 × 字符宽」算出像素位置再横滚过去。
  void _hScrollToCharDiff() {
    if (!_wordDiff) return;
    final i = _navIndex;
    if (i < 0 || i >= _blocks.length) return;
    final b = _blocks[i];
    if (!b.isModify) return;
    final leftLines = _linesOfLeft();
    final rightLines = _linesOfRight();
    for (final p in b.pairs) {
      if (p.left >= b.leftLines.length || p.right >= b.rightLines.length) continue;
      final li = b.leftLines[p.left];
      final ri = b.rightLines[p.right];
      if (li < 0 || li >= leftLines.length || ri < 0 || ri >= rightLines.length) continue;
      final cd = _charDiffOf(leftLines[li], rightLines[ri]);
      if (cd == null) continue;
      // 只动左栏：开启「横向同步」时右栏会跟着走，关了的话右栏保持原样也不碍事。
      if (cd.leftRanges.isNotEmpty) {
        _jumpHorizontal(_leftH, leftLines[li], cd.leftRanges.first.start);
        return;
      }
      if (cd.rightRanges.isNotEmpty) {
        _jumpHorizontal(_rightH, rightLines[ri], cd.rightRanges.first.start);
        return;
      }
    }
  }

  void _jumpHorizontal(ScrollController c, String line, int col) {
    if (!c.hasClients || col <= 0) return;
    final units = _displayUnits(line.substring(0, col.clamp(0, line.length)));
    // 39 = 行号栏宽度，0.62 = 等宽字体的「字宽 / 字号」比例（与 _ensureWidths 一致）。
    final x = 39 + units * _fontSize * 0.62 - c.position.viewportDimension * 0.35;
    c.jumpTo(x.clamp(0.0, c.position.maxScrollExtent));
  }

  void _jumpToBlock(int i) {
    if (i < 0 || i >= _blocks.length) return;
    final b = _blocks[i];
    setState(() {
      _navIndex = i;
      _charStep = 0;
      if (_focusBlock != null) _focusBlock = i;
    });
    _gotoLine(_left, b.leftStart);
    _gotoLine(_right, b.rightStart);
    _scrollToCurrentRow();
    _hScrollToCharDiff();
  }

  /// 从当前位置往后找第一块「还没勾已看」的，找不到返回 -1。
  int _firstUnreviewed() {
    if (_blocks.isEmpty) return -1;
    for (var k = 1; k <= _blocks.length; k++) {
      final i = (_navIndex + k) % _blocks.length;
      if (!_reviewed.contains(i)) return i;
    }
    return -1;
  }

  /// 对齐视图里滚到当前差异（留一行上下文）。两侧联动，动左边就会带动右边。
  void _scrollToCurrentRow() {
    if (!_aligned || !_leftV.hasClients) return;
    var rows = _visibleRows(_alignedRows());
    var i = _currentRowIndex(rows);
    if (i < 0 && _navIndex >= 0 && _navIndex < _blocks.length) {
      // 目标行落在「折叠未变区域」里：摘要行吃掉了那几行，于是按行号找不到，
      // 表现为「上一处/下一处按下去了但屏幕没动」。把覆盖它的那一段展开再定位。
      final b = _blocks[_navIndex];
      final fold =
          _foldStartCovering(_alignedRows(), b.leftStart + 1, b.rightStart + 1);
      if (fold != null && !_expandedFolds.contains(fold)) {
        setState(() => _expandedFolds.add(fold));
        rows = _visibleRows(_alignedRows());
        i = _currentRowIndex(rows);
      }
    }
    if (i < 0 || !_leftV.hasClients) return;
    final target = (i * _rowHeight - _rowHeight).clamp(0.0, _leftV.position.maxScrollExtent);
    _leftV.animateTo(target, duration: const Duration(milliseconds: 160), curve: Curves.easeOut);
  }

  /// [rows] 是**未折叠**的对齐行表。返回「覆盖这一行、且确实会被折叠成摘要」的那一段
  /// 的起点下标（`_expandedFolds` 里的值），找不到返回 null。
  ///
  /// `foldUnchangedRuns` 只折叠**连续 equal 且长度 > 6** 的段落，这里保持同一判据，
  /// 否则会去展开一个本来就没折叠的位置（白 setState 一次）。
  int? _foldStartCovering(List<DiffRow> rows, int wantLeft, int wantRight) {
    var i = 0;
    while (i < rows.length) {
      if (rows[i].type != DiffRowType.equal) {
        i++;
        continue;
      }
      var j = i;
      while (j < rows.length && rows[j].type == DiffRowType.equal) {
        j++;
      }
      if (j - i > 6) {
        for (var k = i; k < j; k++) {
          if (rows[k].leftLine == wantLeft || rows[k].rightLine == wantRight) {
            return i;
          }
        }
      }
      i = j;
    }
    return null;
  }

  /// 把编辑器滚动到 [line]（0-based），并在该行行首放置光标。两侧都会执行，
  /// 因此「上一处 / 下一处」会同时定位两个窗口。
  void _gotoLine(CodeForgeController controller, int line) {
    if (controller.lineCount == 0) return;
    final target = line.clamp(0, controller.lineCount - 1);
    try {
      controller.selection = TextSelection.collapsed(offset: controller.getLineStartOffset(target));
    } catch (_) {}
    try {
      controller.scrollToLine(target);
    } catch (_) {}
  }



  // ---------- 长按：把此处差异应用到另一侧 ----------

  void _onPointerDown(bool isLeft, PointerDownEvent e) {
    // 选区 / 剪切粘贴 / 快捷输入的目标侧。长按选词交给编辑器内核自己处理
    // （500ms 选中单词 + 拖把手扩展 + 跨行蓝色高亮），这里不再抢着弹菜单。
    if (_leftActive != isLeft) {
      setState(() => _leftActive = isLeft);
    }
  }

  // ---------- 文本选择后的底部工具条（源码视图） ----------

  void _searchSelection(bool isLeft) {
    final raw = _selectedTextOf(isLeft);
    final needle = raw.trim();
    if (needle.isEmpty) return;
    _leftActive = isLeft;
    final f = isLeft ? _findLeft : _findRight;
    if (!f.isActive) _toggleFind(f);
    f.findInputController.text = needle;
    f.find(needle);
    setState(() {});
  }

  Future<void> _cutSelection(bool isLeft) async {
    final c = isLeft ? _left : _right;
    final text = _selectedTextOf(isLeft);
    if (text.isEmpty) return;
    c.cut();
    _clearSelection(isLeft);
    if (mounted) _toastText(localizations.cut);
  }

  Future<void> _copySelection(bool isLeft) async {
    final text = _selectedTextOf(isLeft);
    if (text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    _toastText(localizations.copied);
  }

  Future<void> _pasteSelection(bool isLeft) async {
    final c = isLeft ? _left : _right;
    try {
      await c.paste();
    } catch (_) {
      return;
    }
    if (!mounted) return;
    _clearSelection(isLeft);
    _toastText(localizations.paste);
  }

  DiffBlock? _blockAtSelection(bool isLeft) {
    final c = isLeft ? _left : _right;
    try {
      final line = c.getLineAtOffset(c.selection.start.clamp(0, c.text.length));
      return _blockAtLine(isLeft, line);
    } catch (_) {
      return null;
    }
  }

  Future<void> _showSelectionActions(bool isLeft) async {
    final c = isLeft ? _left : _right;
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            dense: true,
            leading: const Icon(Icons.select_all, size: 20),
            title: Text(localizations.selectAll),
            onTap: () => Navigator.of(ctx).pop('all'),
          ),
          ListTile(
            dense: true,
            leading: const Icon(Icons.view_agenda_outlined, size: 20),
            title: Text(localizations.diffSelectBlock),
            onTap: () => Navigator.of(ctx).pop('block'),
          ),
          ListTile(
            dense: true,
            leading: const Icon(Icons.format_align_left, size: 20),
            title: Text(localizations.diffSelectLine),
            onTap: () => Navigator.of(ctx).pop('line'),
          ),
          ListTile(
            dense: true,
            leading: const Icon(Icons.highlight_off, size: 20),
            title: Text(localizations.diffClearSelection),
            onTap: () => Navigator.of(ctx).pop('clear'),
          ),
        ]),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'all':
        c.selectAll();
      case 'block':
        final b = _blockAtSelection(isLeft);
        final lines = b == null ? const <int>[] : (isLeft ? b.leftLines : b.rightLines);
        if (b == null || lines.isEmpty) {
          _toastText(localizations.diffNoChangeHere);
          return;
        }
        final startLine = lines.first.clamp(0, c.lineCount - 1);
        final endLine = lines.last.clamp(startLine, c.lineCount - 1);
        final startOff = c.getLineStartOffset(startLine);
        final endOff = endLine + 1 < c.lineCount ? c.getLineStartOffset(endLine + 1) : c.text.length;
        c.selection = TextSelection(baseOffset: startOff, extentOffset: endOff.clamp(startOff, c.text.length));
      case 'line':
        final line = c.getLineAtOffset(c.selection.start.clamp(0, c.text.length));
        final startOff = c.getLineStartOffset(line.clamp(0, c.lineCount - 1));
        final endOff = line + 1 < c.lineCount ? c.getLineStartOffset(line + 1) - 1 : c.text.length;
        c.selection = TextSelection(baseOffset: startOff, extentOffset: endOff.clamp(startOff, c.text.length));
      case 'clear':
        _clearSelection(isLeft);
    }
  }

  Future<void> _showSelectionMore(bool isLeft) async {
    final b = _blockAtSelection(isLeft);
    final canApply = b != null &&
        (isLeft ? b.leftLines.isNotEmpty : b.rightLines.isNotEmpty);
    final hasSel = _selectedTextOf(isLeft).isNotEmpty;
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (canApply)
            ListTile(
              dense: true,
              leading: const Icon(Icons.input, size: 20),
              title: Text(isLeft
                  ? localizations.diffReplaceBlockLeft
                  : localizations.diffReplaceBlockRight),
              onTap: () => Navigator.of(ctx).pop('apply'),
            ),
          if (hasSel)
            ListTile(
              dense: true,
              leading: const Icon(Icons.text_fields, size: 20),
              title: Text(localizations.diffCopySelected),
              onTap: () => Navigator.of(ctx).pop('copy'),
            ),
          ListTile(
            dense: true,
            leading: const Icon(Icons.select_all, size: 20),
            title: Text(localizations.selectAll),
            onTap: () => Navigator.of(ctx).pop('all'),
          ),
          ListTile(
            dense: true,
            leading: const Icon(Icons.highlight_off, size: 20),
            title: Text(localizations.diffClearSelection),
            onTap: () => Navigator.of(ctx).pop('clear'),
          ),
        ]),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'apply':
        if (b != null) _applyBlock(b, fromLeft: isLeft);
      case 'copy':
        await _copySelection(isLeft);
      case 'all':
        (isLeft ? _left : _right).selectAll();
      case 'clear':
        _clearSelection(isLeft);
    }
  }

  /// 顶部长按快捷菜单的动作表（对齐视图与源码视图共用；按钮样式见 LongPressSelectionBar）。
  LongPressMenuActions _selectionMenuActions() {
    final side = _selSide ?? true;
    return LongPressMenuActions(
      search: _aligned ? _searchAlignedSelection : () => _searchSelection(side),
      cut: _aligned ? null : () => _cutSelection(side),
      copy: _aligned ? _copyAlignedSelection : () => _copySelection(side),
      paste: _aligned ? null : () => _pasteSelection(side),
      selectAll: _aligned ? _selectAllAligned : () => _showSelectionActions(side),
      clear: _aligned ? _clearAlignedSelection : () => _clearSelection(side),
    );
  }

  DiffBlock? _blockAtLine(bool isLeft, int line) {
    for (final b in _blocks) {
      final lines = isLeft ? b.leftLines : b.rightLines;
      if (lines.contains(line)) return b;
    }
    // 空块（纯增 / 纯删）里光标可能落在块起止行上，做一次范围兜底匹配。
    for (final b in _blocks) {
      final lines = isLeft ? b.leftLines : b.rightLines;
      final start = isLeft ? b.leftStart : b.rightStart;
      if (lines.isEmpty && (line == start || line == start - 1)) return b;
    }
    return null;
  }

  /// 把 [b] 这一整块文本从 [fromLeft] 侧复制到另一侧对应位置。
  /// 统一的行区间换算：起始行和结束行都做 clamp，避免块下标过期后误拷/误删文件尾。
  ({int start, int end}) _lineSpan(CodeForgeController ctl, int startLine, int count) {
    final lineCount = ctl.lineCount;
    final a = startLine.clamp(0, lineCount > 0 ? lineCount - 1 : 0);
    final endLine = (a + count).clamp(a, lineCount);
    final start = ctl.getLineStartOffset(a);
    final end = endLine >= lineCount ? ctl.text.length : ctl.getLineStartOffset(endLine);
    return (start: start, end: end);
  }

  void _applyBlock(DiffBlock b, {required bool fromLeft}) {
    if (!mounted) return;
    final src = fromLeft ? _left : _right;
    final dst = fromLeft ? _right : _left;
    final srcStart = fromLeft ? b.leftStart : b.rightStart;
    final srcCount = fromLeft ? b.leftLines.length : b.rightLines.length;
    final dstStart = fromLeft ? b.rightStart : b.leftStart;
    final dstCount = fromLeft ? b.rightLines.length : b.leftLines.length;

    try {
      final srcSpan = _lineSpan(src, srcStart, srcCount);
      final srcText = src.text.substring(srcSpan.start, srcSpan.end);

      final dstSpan = _lineSpan(dst, dstStart, dstCount);
      final before = dst.text;
      dst.replaceRange(dstSpan.start, dstSpan.end, srcText);
      _rememberApply(toLeft: !fromLeft, before: before, after: dst.text);
      _compare();
      _toast(localizations.diffApplied);
      _advanceAfterApply(b, fromLeft: fromLeft);
    } catch (e) {
      _toast('${localizations.fail}: $e');
    }
  }

  /// 记一次「接受」操作，供「撤销上一次接受」回退。
  ///
  /// 超过 40 万字符不记：那时快照吃内存，而且这种规模的文件用户也不会一脸点接受。
  void _rememberApply({
    required bool toLeft,
    required String before,
    required String after,
  }) {
    if (after.length > 400000 || before.length > 400000) {
      _applyStack.clear();
      return;
    }
    _applyStack.add(_ApplyRecord(toLeft: toLeft, before: before, after: after));
    if (_applyStack.length > 20) _applyStack.removeAt(0);
  }

  /// 撤销上一次「接受」，再点一次退一步。
  void _undoApply() {
    while (_applyStack.isNotEmpty) {
      final r = _applyStack.removeLast();
      final c = r.toLeft ? _left : _right;
      // 这一批之后用户又手动改过：快照对不上，丢弃并继续往前找。
      if (c.text != r.after) continue;
      c.text = r.before;
      _compare();
      _toast(localizations.diffUndoApplyDone);
      return;
    }
    _toast(localizations.diffUndoApplyEmpty);
  }

  /// 接受这一块之后，自动落到「原位置之后的下一处」差异。
  ///
  /// 逐块处理时最烦的就是每接受一次都要手动点一下「下一处」——
  /// 尤其是「用右侧」连点十几块（Beyond Compare / WinMerge 默认都会自动前进）。
  ///
  /// 块下标在内容变化后是不可靠的（接受后这一块可能整块消失、后面的块下标全部前移），
  /// 所以要按「没被改动的那一侧的行号」重新定位：用左侧覆盖右侧时左侧不动、
  /// 用右侧覆盖左侧时右侧不动，拿稳定那侧的起点往后找第一块就是原位置。
  void _advanceAfterApply(DiffBlock b, {required bool fromLeft}) {
    if (!_autoAdvance || _blocks.isEmpty) return;
    final base = fromLeft ? b.leftStart : b.rightStart;
    var target = -1;
    for (var i = 0; i < _blocks.length; i++) {
      final start = fromLeft ? _blocks[i].leftStart : _blocks[i].rightStart;
      if (start > base) {
        target = i;
        break;
      }
    }
    // 后面没有了就停在最后一处，不绕回开头（绕回去看着像死循环，还容易误改）。
    if (target < 0) {
      if (_blocks.length <= 1) return;
      target = _blocks.length - 1;
    }
    if (target == _navIndex) return;
    setState(() => _navIndex = target);
    _jumpToBlock(target);
  }

  // ---------- 其它操作 ----------

  /// 清掉两侧高亮，但保留文本内容。
  void _clearHighlights() {
    _left.clearLineDecorations();
    _left.clearGutterDecorations();
    _right.clearLineDecorations();
    _right.clearGutterDecorations();
    if (_left.searchHighlights.isNotEmpty) {
      _left.searchHighlights = [];
      _left.searchHighlightsChanged = true;
      _left.notifyListeners();
    }
    if (_right.searchHighlights.isNotEmpty) {
      _right.searchHighlights = [];
      _right.searchHighlightsChanged = true;
      _right.notifyListeners();
    }
    setState(() {
      _summary = null;
      _blocks = [];
      _navIndex = -1;
    });
  }

  void _clearAll() {
    _resetSelectionToolbar();
    _applyStack.clear();
    // 两侧本来就是空文本时也要把文件名/路径/忽略项清掉（比如打开两个空文件后点清空）
    _leftSnapshot = '';
    _rightSnapshot = '';
    if (_left.text.isNotEmpty) _left.text = '';
    if (_right.text.isNotEmpty) _right.text = '';
    _marks.clear();
    _reviewed.clear();
    _expandedFolds.clear();
    _lastDiffs = null;
    _lastDiffsKey = '';
    _leftName = '';
    _rightName = '';
    _leftPath = '';
    _rightPath = '';
    _leftMtime = 0;
    _rightMtime = 0;
    _staleDisk = false;
    _leftUndo.clear();
    _rightUndo.clear();
    _clearHighlights();
    _compare();
    // 忽略集合是按内容存的，换了文件就该重新开始 —— 否则「A 文件里忽略的
    // 那行」会悄悄让 B 文件里同内容的差异消失。
    if (_ignoredLines.isNotEmpty) {
      _ignoredLines.clear();
      _ignoredSamples.clear();
      _ignoredSig = '';
    }
    _schedulePersist();
  }

  /// 读 [path] 到 [target] 那一侧（系统选择器和工作区文件树都走这里）。
  Future<void> _loadPathInto(String path, CodeForgeController target) async {
    try {
      // 不能直接 readAsString（严格 UTF-8）：GBK 的 .txt/.properties 会直接抛，
      // 用户看到的就是「文件打不开」。走带容错解码的公共入口。
      // 对比页专门给到 24MB：两侧各 24MB 的字符串 + diffs 还在可控范围，
      // 再大就建议先用其它方式切分（这里不做无上限加载，避免直接 OOM）。
      final content = await readTextFileLenient(File(path), maxBytes: 24 * 1024 * 1024);
      target.text = content.text;
      // 换成另一个文件了：上一份文件的「忽略此行」不该继续影响内容匹配。
      _ignoredLines.clear();
      _ignoredSamples.clear();
      _ignoredSig = '';
      if (!mounted) return;
      final name = path.split(Platform.pathSeparator).last;
      setState(() {
        if (identical(target, _left)) {
          _leftName = name;
          _leftPath = path;
        } else {
          _rightName = name;
          _rightPath = path;
        }
      });
      _markDiskBaseline();
      // 立即重比，不等输入防抖（之前从文件树/系统选择器选完文件要干等 1.2 秒才出差异）
      _compare();
      // 超过 8MB 只读了前 8MB：不提示的话，用户会拿着「后半段都一样」的结论做决定。
      if (content.truncated) _toast(localizations.diffFileTruncated);
    } catch (e) {
      _toast('${localizations.fail}: $e');
    }
  }

  /// 设过工作区时先问「从工作区点还是用系统选择器」。
  ///
  /// 对比的两份文件常常都在同一个项目里（改前/改后、两个模块的同名文件），
  /// 这时从目录树点两下就到位；而系统选择器每次都要从根目录重新翻。
  Future<String?> _workspaceRoot() async {
    try {
      final v = await SharedPreferencesAsync().getString(kTextEditorWorkspaceKey);
      return (v == null || v.isEmpty) ? null : v;
    } catch (_) {
      return null;
    }
  }

  Future<void> _openFileInto(CodeForgeController target) async {
    final ws = await _workspaceRoot();
    if (ws != null && mounted) {
      final how = await showModalBottomSheet<String>(
        context: context,
        showDragHandle: true,
        builder: (ctx) => SafeArea(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            ListTile(
              leading: const Icon(Icons.account_tree_outlined),
              title: Text(localizations.editorWorkspaceTree),
              subtitle: Text(ws, maxLines: 1, overflow: TextOverflow.ellipsis),
              onTap: () => Navigator.pop(ctx, 'ws'),
            ),
            ListTile(
              leading: const Icon(Icons.folder_open_outlined),
              title: Text(localizations.selectFile),
              onTap: () => Navigator.pop(ctx, 'picker'),
            ),
          ]),
        ),
      );
      if (!mounted || how == null) return;
      if (how == 'ws') {
        await WorkspaceTreeSheet.show(context,
            root: ws, onOpenFile: (p) => unawaited(_loadPathInto(p, target)));
        return;
      }
    }

    String? path;
    try {
      final picked = await FilePicker.pickFile(type: FileType.any);
      path = picked?.path;
    } catch (_) {
      final picked = await FilePicker.pickFile();
      path = picked?.path;
    }
    if (path == null) return;
    await _loadPathInto(path, target);
  }

  /// 从磁盘重新读两侧（文件在编辑器/别的工具里改过之后，回到这里刷新）。
  Future<void> _reloadFromDisk() async {
    if (_leftPath.isEmpty && _rightPath.isEmpty) {
      _toastText(localizations.diffNoFileToReload);
      return;
    }
    var n = 0;
    for (final isLeft in [true, false]) {
      final path = isLeft ? _leftPath : _rightPath;
      if (path.isEmpty) continue;
      try {
        final content = await readTextFileLenient(File(path), maxBytes: 24 * 1024 * 1024);
        if (!mounted) return;
        (isLeft ? _left : _right).text = content.text;
        n++;
        // 重读被截断时必须说清楚：不然用户会拿「后半段一样」的结论去做决定。
        if (content.truncated) _toastText(localizations.diffFileTruncated);
      } catch (e) {
        if (!mounted) return;
        _toast('${localizations.fail}: $e');
      }
    }
    if (!mounted) return;
    setState(() => _navIndex = -1);
    _markDiskBaseline();
    _compare();
    _toastText(localizations.diffReloaded(n));
  }

  void _toast(String msg) {
    if (!mounted) return;
    FlutterToastr.show(msg, context, duration: 3);
  }

  /// 退出确认：内容非空时询问是否保留，保留会写入存档供下次恢复。
  /// 返回 true=保留退出，false=不保留退出，null=取消。
  Future<bool?> _confirmExit() async {
    if (_left.text.isEmpty && _right.text.isEmpty) return false;
    return showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(localizations.diffExitKeepTitle),
        content: Text(localizations.diffExitKeepBody),
        actions: [
          TextButton(onPressed: () => Navigator.of(c).pop(null), child: Text(localizations.cancel)),
          TextButton(
            onPressed: () => Navigator.of(c).pop(false),
            child: Text(localizations.editorDiscard),
          ),
          FilledButton(
            onPressed: () => Navigator.of(c).pop(true),
            child: Text(localizations.diffKeep),
          ),
        ],
      ),
    );
  }

  Future<void> _handlePop() async {
    if (_leaving) return;
    _leaving = true;
    final keep = await _confirmExit();
    if (!mounted) return;
    if (keep == null) {
      _leaving = false;
      return; // 取消，留在页面
    }
    _persistTimer?.cancel();
    if (keep) {
      await _persistNow();
    } else {
      await _clearPersist();
    }
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  // ---------- UI ----------

  @override
  Widget build(BuildContext context) {
    bool isNewWindows = widget.windowId != null && Platform.isWindows;
    // 命中的行要跟着「忽略开关 / 只显示差异 / 聚焦块」一起变，统一在 build
    // 开头刷一次（带 key，没变就不重算）。
    _refreshFindHits();
    _ensureTokens();

    return Stack(children: [
      PopScope(
        canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _handlePop();
      },
      child: Scaffold(
        appBar: isNewWindows
            ? null
            : PreferredSize(
                preferredSize: Platforms.isDesktop() ? const Size.fromHeight(23) : const Size.fromHeight(36),
                child: AppBar(
                  title: Text(localizations.textDiff, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w300)),
                  centerTitle: true,
                ),
              ),
        // 桌面快捷键（对齐 Beyond Compare / Meld 的习惯）：
        //   F7 / Alt+↓ 下一处差异，Shift+F7 / Alt+↑ 上一处。
        // 只包 body，不动输入框自己的按键行为。
        body: CallbackShortcuts(
          bindings: <ShortcutActivator, VoidCallback>{
            const SingleActivator(LogicalKeyboardKey.f7): () => _navigate(1),
            const SingleActivator(LogicalKeyboardKey.f7, shift: true): () => _navigate(-1),
            const SingleActivator(LogicalKeyboardKey.arrowDown, alt: true): () => _navigate(1),
            const SingleActivator(LogicalKeyboardKey.arrowUp, alt: true): () => _navigate(-1),
          },
          child: Focus(
            autofocus: true,
            child: Column(children: [
          _tabBar(),
          _fileBar(),
          if (_computing)
            const SizedBox(
              height: 2,
              child: LinearProgressIndicator(minHeight: 2),
            ),
          if (_staleDisk) _staleBar(),
          Row(
            children: [
              Expanded(child: _legend()),
              _toolbar(),
            ],
          ),
          const Divider(height: 1, thickness: 0.3),
          Expanded(
            child: _aligned
                ? _alignedView()
                // 默认对齐视图（逐行对齐 + 行号列）；两侧都还空着时退回编辑视图，
                // 否则用户进来连输入框都看不到，得先去点 ✏️。
                : (!_aligned || (_left.text.isEmpty && _right.text.isEmpty))
                    ? (_sideBySide ? _wideLayout() : _narrowLayout())
                    : _alignedView(),
          ),
          if (_summary != null)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              child: Row(children: [
                Expanded(child: Text(_summary!, style: const TextStyle(fontSize: 14))),
                if (_blocks.isNotEmpty && _navIndex >= 0)
                  Text(
                    localizations.diffPosition(_navIndex + 1, _blocks.length),
                    style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.primary),
                  ),
              ]),
            ),
          // 快捷插入只在编辑视图有意义（对齐视图是只读渲染）。
          if (!_aligned) _snippetBar(),
          _bottomBar(),
          if (_findOpen) _findBar(),
          AnimatedBuilder(
            animation: Listenable.merge([_findLeft, _findRight]),
            builder: (_, __) => FindPanelView(
                controller: _leftActive ? _findLeft : _findRight),
          ),
        ]),
          ),
        ),
      ),
      ),
      AnimatedBuilder(
        animation: _selState,
        builder: (_, __) => _aligned && _selState.menuVisible && _selState.hasSelection
            ? LongPressSelectionBar(
                actions: _selectionMenuActions(),
                onBeforeAction: _selState.hideMenuKeepSelection,
                canEdit: !_aligned,
              )
            : const SizedBox.shrink(),
      ),
    ]);
  }

  /// 让两侧的 token 样式与当前内容对齐（文本/语言/主题/开关变了才重算）。
  void _ensureTokens() {
    final lang = _diffLang;
    final left = _left.text;
    final right = _right.text;
    final key = (lang, left, right, Theme.brightnessOf(context).name, _syntax);
    if (key == _tokenKey) return;
    _tokenKey = key;
    if (!_syntax || lang == null) {
      _leftTokens = null;
      _rightTokens = null;
      return;
    }
    _leftTokens = _tokenizeFor(left, lang);
    _rightTokens = _tokenizeFor(right, lang);
  }

  List<List<HighlightStyledSegment>>? _tokenizeFor(String text, String lang) {
    if (text.isEmpty) return const <List<HighlightStyledSegment>>[];
    // 解析是同步的，几百 KB 上会明显卡一帧；几万行的 diff 本来就该关高亮看。
    if (text.length > 300000) return null;
    try {
      final segments =
          buildHighlightBaseSegments(context, text, language: lang);
      return buildHighlightDocumentLines(segments)
          .map((line) => line.segments)
          .toList(growable: false);
    } catch (_) {
      return null;
    }
  }

  /// 语法高亮实际是否生效。
  ///
  /// Tab 展开与空白可视化会改写"显示用的文本"，token 就对不上了，所以那时让位；
  /// 查找高亮同理（同一段文本只能有一种底色）。
  bool get _syntaxActive {
    if (!_syntax || _tabWidth > 0 || _showSpace || _findQuery.isNotEmpty) {
      return false;
    }
    final left = _leftTokens;
    final right = _rightTokens;
    return (left != null && left.isNotEmpty) ||
        (right != null && right.isNotEmpty);
  }

  /// 对比的语言：按文件名后缀推（两侧都没有文件名时不高亮）。
  String? get _diffLang {
    final name = _leftName.isNotEmpty ? _leftName : _rightName;
    if (name.isEmpty) return null;
    final dot = name.lastIndexOf('.');
    if (dot < 0 || dot == name.length - 1) return null;
    return _langOfExt(name.substring(dot + 1).toLowerCase());
  }

  static String? _langOfExt(String ext) => switch (ext) {
        'dart' => 'dart',
        'js' || 'mjs' || 'cjs' || 'jsx' => 'javascript',
        'ts' || 'tsx' => 'typescript',
        'json' => 'json',
        'xml' || 'svg' || 'html' || 'htm' || 'vue' => 'xml',
        'css' => 'css',
        'scss' => 'scss',
        'less' => 'less',
        'yaml' || 'yml' => 'yaml',
        'md' || 'markdown' => 'markdown',
        'sql' => 'sql',
        'py' => 'python',
        'java' => 'java',
        'kt' || 'kts' => 'kotlin',
        'go' => 'go',
        'rs' => 'rust',
        'c' || 'h' => 'c',
        'cpp' || 'cc' || 'cxx' || 'hpp' => 'cpp',
        'cs' => 'csharp',
        'php' => 'php',
        'rb' => 'ruby',
        'swift' => 'swift',
        'sh' || 'bash' || 'zsh' => 'bash',
        'ini' || 'conf' || 'toml' || 'properties' => 'ini',
        'lua' => 'lua',
        'gradle' || 'groovy' => 'groovy',
        _ => null,
      };

  /// 把一行的 token 段拼成 span（底色已经剥掉了，不会盖住 diff 的绿/红）。
  TextSpan _tokenSpan(List<HighlightStyledSegment> segments, TextStyle base) {
    if (segments.isEmpty) return TextSpan(text: '', style: base);
    return TextSpan(style: base, children: [
      for (final seg in segments)
        TextSpan(
          text: seg.text,
          style: seg.style == null
              ? null
              : base.merge(seg.style).copyWith(backgroundColor: null),
        ),
    ]);
  }

  /// 配对行的字符级差异（相对**原始行文本**的偏移）。
  ///
  /// 并排视图以前只有整行底色：一眼看得出「这行改了」，但看不出「改的是哪几个词」。
  /// WinMerge / Beyond Compare / VS Code 都会在配对行里标出具体改动，这里补上。
  /// 单行 LCS 是 O(m·n)，超过 3000 字符直接放弃（整行底色仍在）。
  /// 缓存 key 直接就是这两行本身（record 相等 = 逐行内容相等）。
  ///
  /// 以前用 `'${l.hashCode}:${r.hashCode}:${l.length}:${r.length}'` 拼字符串：
  /// 只有哈希和长度，撞上（不同内容、同哈希同长度）就会把 A 行的字符级差异画到 B 行上。
  /// record 的比较先走「同一对象」快路径，`hashCode` 也是缓存的，比拼字符串还便宜。
  final Map<(String, String), CharDiff> _charDiffCache = {};

  CharDiff? _charDiffOf(String l, String r) {
    if (l == r) return null;
    if (l.length > 3000 || r.length > 3000) return null;
    final key = (l, r);
    final hit = _charDiffCache[key];
    if (hit != null) return hit;
    final cd = diffChars(l, r);
    if (_charDiffCache.length > 800) _charDiffCache.clear();
    _charDiffCache[key] = cd;
    return cd;
  }

  /// 纯文本行：把差异区间涂上底色。
  TextSpan _spansWithBg(String text, TextStyle style,
      List<({int start, int end})> ranges, Color? bg) {
    if (ranges.isEmpty || bg == null) return TextSpan(text: text, style: style);
    final children = <TextSpan>[];
    var cursor = 0;
    for (final r in ranges) {
      final s = r.start.clamp(0, text.length);
      final e = r.end.clamp(0, text.length);
      if (e <= s) continue;
      if (s > cursor) {
        children.add(TextSpan(text: text.substring(cursor, s), style: style));
      }
      children.add(TextSpan(
          text: text.substring(s, e),
          style: style.copyWith(backgroundColor: bg)));
      cursor = e;
    }
    if (cursor < text.length) {
      children.add(TextSpan(text: text.substring(cursor), style: style));
    }
    return TextSpan(style: style, children: children);
  }

  /// 语法高亮行：在 token 前景色之上再叠字符差异底色。
  ///
  /// 实现是把每个 token 按差异区间切开——差异通常是「几个词」，切开后段数很少；
  /// 没有差异时直接走原来的 [_tokenSpan]，不产生额外开销。
  TextSpan _tokenSpanWithDiff(List<HighlightStyledSegment> segments, TextStyle base,
      List<({int start, int end})> ranges, Color? bg) {
    if (ranges.isEmpty || bg == null) return _tokenSpan(segments, base);
    if (segments.isEmpty) return TextSpan(text: '', style: base);
    final children = <TextSpan>[];
    var pos = 0;
    for (final seg in segments) {
      final len = seg.text.length;
      if (len == 0) continue;
      final segStart = pos;
      final segEnd = pos + len;
      pos = segEnd;
      final style = seg.style == null
          ? null
          : base.merge(seg.style).copyWith(backgroundColor: null);
      var cursor = segStart;
      for (final r in ranges) {
        if (r.end <= segStart) continue;
        if (r.start >= segEnd) break;
        final a = r.start.clamp(segStart, segEnd);
        final b = r.end.clamp(segStart, segEnd);
        if (a > cursor) {
          children.add(TextSpan(
              text: seg.text.substring(cursor - segStart, a - segStart), style: style));
        }
        if (b > a) {
          children.add(TextSpan(
              text: seg.text.substring(a - segStart, b - segStart),
              style: (style ?? base).copyWith(backgroundColor: bg)));
        }
        cursor = b;
      }
      if (cursor < segEnd) {
        children.add(TextSpan(text: seg.text.substring(cursor - segStart), style: style));
      }
    }
    return TextSpan(style: base, children: children);
  }

  /// 命中缓存：文本 / 开关 / 显示范围任何一项变了才重算。
  void _refreshFindHits() {
    // 没在查找时直接返回：`_visibleRows` 每次都会新建一张列表，放在 build 里
    // 无脑调用的话，几万行的对比每帧都要多走一遍（滚动也跟着变卡）。
    if (_findQuery.isEmpty) {
      if (_findHitsKey.isNotEmpty) {
        _findHitsKey = '';
        _findHitsCache = const <({bool left, int row})>[];
        _findCurrentRow = null;
        _findCursor = 0;
      }
      return;
    }
    final rows = _visibleRows(_alignedRows());
    final key = '$_findQuery|$_findCase|$_alignedRowsKey|${rows.length}'
        '|$_onlyDiff|$_focusBlock|$_typeFilter|$_wrap';
    if (key == _findHitsKey) return;
    _findHitsKey = key;
    final hits = <({bool left, int row})>[];
    final needle = _findCase ? _findQuery : _findQuery.toLowerCase();
    for (var i = 0; i < rows.length; i++) {
      final l = rows[i].leftText;
      if (l != null && l.isNotEmpty) {
        final hay = _findCase ? l : l.toLowerCase();
        if (hay.contains(needle)) {
          hits.add((left: true, row: i));
        }
      }
      final r = rows[i].rightText;
      if (r != null && r.isNotEmpty) {
        final hay = _findCase ? r : r.toLowerCase();
        if (hay.contains(needle)) {
          hits.add((left: false, row: i));
        }
      }
    }
    _findHitsCache = hits;
    if (_findCursor >= hits.length) _findCursor = hits.isEmpty ? 0 : hits.length - 1;
    _findCurrentRow = hits.isEmpty ? null : hits[_findCursor].row;
  }

  /// 上一处 / 下一处。
  void _findGo(int delta) {
    final hits = _findHitsCache;
    if (hits.isEmpty) {
      _toastText(localizations.diffFindNoMatch);
      return;
    }
    var next = _findCursor + delta;
    if (next < 0) next = hits.length - 1;
    if (next >= hits.length) next = 0;
    setState(() {
      _findCursor = next;
      _findCurrentRow = hits[next].row;
    });
    _scrollToRowIndex(hits[next].row);
  }

  void _closeFind() {
    setState(() {
      _findOpen = false;
      _findQuery = '';
      _findInput.clear();
      _findCurrentRow = null;
      _findHitsCache = const <({bool left, int row})>[];
      _findHitsKey = '';
    });
  }

  /// 对齐视图的查找条（编辑视图仍然用内核的 FindPanelView）。
  Widget _findBar() {
    final theme = Theme.of(context);
    final total = _findHitsCache.length;
    final pos = total == 0 ? 0 : _findCursor.clamp(0, total - 1) + 1;
    return Container(
      height: 42,
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        border: Border(
            top: BorderSide(color: theme.dividerColor.withValues(alpha: 0.4))),
      ),
      child: Row(children: [
        const SizedBox(width: 8),
        Expanded(
          child: TextField(
            controller: _findInput,
            autofocus: true,
            style: const TextStyle(fontSize: 13),
            decoration: InputDecoration(
              isDense: true,
              border: InputBorder.none,
              hintText: localizations.diffFindInDiff,
              hintStyle: const TextStyle(fontSize: 13),
            ),
            onChanged: (v) {
              setState(() {
                _findQuery = v;
                _findCursor = 0;
                _findHitsKey = '';
              });
              _refreshFindHits();
              if (_findHitsCache.isNotEmpty) {
                _scrollToRowIndex(_findHitsCache.first.row);
              }
            },
            onSubmitted: (_) => _findGo(1),
          ),
        ),
        Text(total == 0 ? (localizations.diffFindNoMatch) : '$pos/$total',
            style: TextStyle(
                fontSize: 11,
                color: total == 0
                    ? theme.colorScheme.error
                    : theme.colorScheme.primary)),
        IconButton(
          tooltip: localizations.diffMatchCase,
          visualDensity: VisualDensity.compact,
          icon: Icon(Icons.text_fields,
              size: 16,
              color: _findCase ? theme.colorScheme.primary : null),
          onPressed: () {
            setState(() {
              _findCase = !_findCase;
              _findCursor = 0;
              _findHitsKey = '';
            });
            _refreshFindHits();
          },
        ),
        IconButton(
          tooltip: localizations.diffPrev,
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.keyboard_arrow_up, size: 18),
          onPressed: total == 0 ? null : () => _findGo(-1),
        ),
        IconButton(
          tooltip: localizations.diffNext,
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.keyboard_arrow_down, size: 18),
          onPressed: total == 0 ? null : () => _findGo(1),
        ),
        IconButton(
          tooltip: localizations.cancel,
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.close, size: 17),
          onPressed: _closeFind,
        ),
      ]),
    );
  }

  /// 工具栏的搜索按钮：对齐视图走自建查找条，编辑视图走内核的查找面板。
  void _onSearchButton() {
    final showingAligned =
        _aligned || !(_left.text.isEmpty && _right.text.isEmpty);
    if (!showingAligned) {
      _toggleFind(_leftActive ? _findLeft : _findRight);
      return;
    }
    setState(() => _findOpen = !_findOpen);
    if (!_findOpen) _closeFind();
  }

  /// 对齐视图 ↔ 编辑视图，并把选择记住。
  void _toggleAligned() {
    final next = !_aligned;
    setState(() => _aligned = next);
    unawaited(SharedPreferencesAsync().setBool(_alignedKey, next));
  }

  void _setTabWidth(int width) {
    setState(() {
      _tabWidth = width;
      _findHitsKey = '';
    });
    unawaited(SharedPreferencesAsync().setInt(_tabWidthKey, width));
  }

  void _changeFontSize(double delta) {
    final next = (_fontSize + delta).clamp(11.0, 22.0);
    if (next == _fontSize) return;
    setState(() => _fontSize = next);
    unawaited(SharedPreferencesAsync().setDouble(_fontKey, next));
  }

  /// 交换左右（工具栏的 ↔）。文本、快照、标注一起换。
  void _swapSides() {
    _resetSelectionToolbar();
    _applyStack.clear();
    final l = _left.text;
    final r = _right.text;
    // 先更新快照再赋值：否则第一次赋值就会触发 _onLeftChanged → 排一个 1.2s 后的重复比较
    _leftSnapshot = r;
    _rightSnapshot = l;
    _left.text = r;
    _right.text = l;
    // 文件名跟着内容走，否则「原文件 · a.txt」会指向交换后的另一份内容。
    final ln = _leftName;
    _leftName = _rightName;
    _rightName = ln;
    final lp = _leftPath;
    _leftPath = _rightPath;
    _rightPath = lp;
    final lm = _leftMtime;
    _leftMtime = _rightMtime;
    _rightMtime = lm;
    _navIndex = -1;
    _compare();
    // 交换后两栏内容宽度可能完全变了，横向偏移要归零，否则可能停在空白处。
    for (final c in [_leftH, _rightH]) {
      if (c.hasClients) c.jumpTo(0);
    }
    setState(() {});
    _toastText(localizations.diffSwapped);
  }

  void _toastText(String msg) {
    if (!mounted) return;
    FlutterToastr.show(msg, context, duration: 2);
  }

  /// 顶部「更多」菜单：把不常用的开关收进来，主栏只留最常用的几个。
  /// 比较选项的持久化（忽略大小写/空白/注释、只显示差异、字号…）。
  ///
  /// 每次进对比页都要重新勾一遍忽略选项，是这块最烦的地方 ——
  /// Beyond Compare 记住"会话默认值"，我们也记。
  static const String _optionsKey = 'text_diff_options_v1';

  /// 「哪些未变区被展开了」的记忆。带内容指纹，换文本/换选项就自动失效。
  static const String _foldsKey = 'text_diff_folds_v1';

  /// 比较预设：一套「忽略项 + 显示项」的组合，Beyond Compare 里叫 session。
  /// 日志对比、配置对比、代码 review 的规则完全不同，每次重勾十来个开关太烦。
  static const String _presetsKey = 'text_diff_presets_v1';
  List<Map<String, Object?>> _presets = const [];

  Timer? _optionsTimer;
  Timer? _foldsTimer;

  /// 超大文本只自动紧凑一次（不反复覆盖用户后来的选择）。
  bool _autoCompact = false;

  /// 「只显示差异」时每块保留多少行上下文（0 只看改动行，5 看一整段）。
  /// Beyond Compare 的 context lines，大文件 review 时特别有用。
  int _diffContext = 1;

  /// 恢复会话时读到的折叠状态，等 [_applyDiffResult] 落地后再套上去。
  /// 大文件走 isolate 时结果比存档读得晚，直接 setState 会被那次 clear 抹掉。
  ({int fp, Set<int> folds})? _pendingFoldRestore;

  /// 当前全部比较选项的快照（持久化与「预设」共用同一份结构）。
  Map<String, Object?> _currentOptions() => {
        'ignoreCase': _ignoreCase,
        'ignoreWhitespace': _ignoreWhitespace,
        'ignoreTrailing': _ignoreTrailing,
        'ignoreBlank': _ignoreBlank,
        'ignoreComments': _ignoreComments,
        'ignoreNumbers': _ignoreNumbers,
        'wordDiff': _wordDiff,
        'showSpace': _showSpace,
        'syncH': _syncH,
        'syncV': _syncV,
        'autoAdvance': _autoAdvance,
        'detectMoved': _detectMoved,
        'foldUnchanged': _foldUnchanged,
        'syntax': _syntax,
        'alignByLine': _alignByLine,
        'onlyDiff': _onlyDiff,
        'unified': _unified,
        'threePaneMode': _threePaneMode,
        'typeFilter': _typeFilter,
        'pairSimilarity': _pairSimilarityPct,
        'diffContext': _diffContext,
        'regionBegin': _regionBeginText,
        'regionEnd': _regionEndText,
        'ignoreLineText': _ignoreLineText,
        'ignoreRules': _ignoreRules,
      };

  /// 把一份选项套到当前状态上（不 setState，调用方负责）。
  void _applyOptionsMap(Map d) {
    bool b(String k, bool cur) => d[k] is bool ? d[k] as bool : cur;
    _ignoreCase = b('ignoreCase', _ignoreCase);
    _ignoreWhitespace = b('ignoreWhitespace', _ignoreWhitespace);
    _ignoreTrailing = b('ignoreTrailing', _ignoreTrailing);
    _ignoreBlank = b('ignoreBlank', _ignoreBlank);
    _ignoreComments = b('ignoreComments', _ignoreComments);
    _ignoreNumbers = b('ignoreNumbers', _ignoreNumbers);
    _wordDiff = b('wordDiff', _wordDiff);
    _showSpace = b('showSpace', _showSpace);
    _syncH = b('syncH', _syncH);
    _syncV = b('syncV', _syncV);
    _autoAdvance = b('autoAdvance', _autoAdvance);
    _detectMoved = b('detectMoved', _detectMoved);
    _foldUnchanged = b('foldUnchanged', _foldUnchanged);
    _syntax = b('syntax', _syntax);
    _alignByLine = b('alignByLine', _alignByLine);
    _onlyDiff = b('onlyDiff', _onlyDiff);
    _unified = b('unified', _unified);
    final tpm = d['threePaneMode'];
    if (tpm is String && const ['auto', 'on', 'off'].contains(tpm)) {
      _threePaneMode = tpm;
    } else if (d['threePane'] is bool) {
      // 旧版只存了 bool，迁移成三态
      _threePaneMode = (d['threePane'] as bool) ? 'on' : 'auto';
    }
    final tf = d['typeFilter'];
    _typeFilter = tf is String ? tf : _typeFilter;
    final ps = d['pairSimilarity'];
    if (ps is int) _pairSimilarityPct = ps.clamp(10, 100);
    final dc = d['diffContext'];
    if (dc is int) _diffContext = dc < 0 ? 0 : (dc > 20 ? 20 : dc);
    final rb = d['regionBegin'];
    if (rb is String) {
      final re = d['regionEnd'];
      if (rb.isEmpty) {
        _regionBeginRe = null;
        _regionBeginText = '';
        _regionEndRe = null;
        _regionEndText = '';
      } else {
        try {
          _regionBeginRe = RegExp(rb);
          _regionBeginText = rb;
          if (re is String && re.isNotEmpty) {
            _regionEndRe = RegExp(re);
            _regionEndText = re;
          }
        } catch (_) {
          // 存下来的正则不合法（旧版本/手改）：忽略，保持默认
        }
      }
    }
    final il = d['ignoreLineText'];
    if (il is String) {
      _ignoreLineText = il;
    }
    final rules = d['ignoreRules'];
    if (rules is List) {
      _ignoreRules
        ..clear()
        ..addAll([for (final r in rules) if (r is String && r.isNotEmpty) r]);
    }
    _rebuildIgnoreRulesRe();
  }

  void _saveOptions() {
    _optionsTimer?.cancel();
    _optionsTimer = Timer(const Duration(milliseconds: 500), () {
      unawaited(SharedPreferencesAsync()
          .setString(_optionsKey, jsonEncode(_currentOptions()))
          .catchError((_) => null));
    });
  }

  void _loadOptions() {
    unawaited(SharedPreferencesAsync().getString(_optionsKey).then((raw) {
      if (!mounted || raw == null || raw.isEmpty) return;
      final dynamic d = jsonDecode(raw);
      if (d is! Map) return;
      setState(() => _applyOptionsMap(d));
      _compare();
    }).catchError((_) => null));
  }

  Future<void> _loadPresets() async {
    try {
      final raw = await SharedPreferencesAsync().getString(_presetsKey);
      if (raw == null || raw.isEmpty) return;
      final dynamic d = jsonDecode(raw);
      if (d is! List) return;
      final list = [
        for (final e in d)
          if (e is Map) Map<String, Object?>.from(e),
      ];
      if (!mounted) return;
      setState(() => _presets = list);
    } catch (_) {
      // 存坏了就当没有：预设是锦上添花，不该让对比页打不开。
    }
  }

  Future<void> _persistPresets() async {
    try {
      await SharedPreferencesAsync().setString(_presetsKey, jsonEncode(_presets));
    } catch (_) {}
  }

  /// 导出全部预设到剪贴板（换设备时用聊天工具传过去即可）。
  Future<void> _exportPresets() async {
    await Clipboard.setData(ClipboardData(text: jsonEncode(_presets)));
    if (!mounted) return;
    _toast(localizations.copied);
  }

  /// 从剪贴板导入预设：同名覆盖、新名字追加。返回是否成功。
  Future<bool> _importPresets() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final raw = data?.text;
      if (raw == null || raw.trim().isEmpty) return false;
      final dynamic d = jsonDecode(raw);
      if (d is! List) return false;
      final incoming = [
        for (final e in d)
          if (e is Map) Map<String, Object?>.from(e),
      ].where((p) => '${p['name'] ?? ''}'.trim().isNotEmpty).toList();
      if (incoming.isEmpty) return false;
      final merged = <String, Map<String, Object?>>{
        for (final p in _presets) '${p['name']}': p,
      };
      for (final p in incoming) {
        merged['${p['name']}'] = p;
      }
      _presets = merged.values.toList();
      await _persistPresets();
      if (!mounted) return false;
      _toast(localizations.diffPresetImportOk);
      return true;
    } catch (_) {
      if (mounted) _toast(localizations.diffPresetImportFail);
      return false;
    }
  }

  /// 一行字说清这个预设忽略/显示了什么，扫一眼就知道该选哪个。
  String _presetSummary(Map d) {
    final parts = <String>[];
    bool on(String k) => d[k] == true;
    if (on('ignoreCase')) parts.add(localizations.diffIgnoreCase);
    if (on('ignoreWhitespace')) parts.add(localizations.diffIgnoreWhitespace);
    if (on('ignoreTrailing')) parts.add(localizations.diffIgnoreTrailing);
    if (on('ignoreBlank')) parts.add(localizations.diffIgnoreBlankLines);
    if (on('ignoreComments')) parts.add(localizations.diffIgnoreComments);
    if (on('ignoreNumbers')) parts.add(localizations.diffIgnoreNumbers);
    final il = d['ignoreLineText'];
    if (il is String && il.isNotEmpty) {
      parts.add(localizations.diffIgnoreLinePattern(il));
    }
    if (on('alignByLine')) parts.add(localizations.diffAlignByLine);
    if (on('onlyDiff')) parts.add(localizations.diffOnlyChanges);
    if (parts.isEmpty) return localizations.diffPresetNoOptions;
    return parts.join('、');
  }

  Future<void> _showPresets() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          Future<void> apply(Map<String, Object?> p) async {
            Navigator.of(ctx).pop();
            setState(() => _applyOptionsMap(p));
            _compare();
            _saveOptions();
            _toast(localizations.diffPresetApplied);
          }

          Future<void> removeAt(int i) async {
            final name = _presets[i]['name'];
            setSheet(() => _presets = [..._presets]..removeAt(i));
            await _persistPresets();
            if (mounted) _toast('${localizations.delete}: $name');
          }

          return ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.8),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 8, 6),
                child: Row(children: [
                  Expanded(
                    child: Text(localizations.diffPresets,
                        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                  ),
                  IconButton(
                    tooltip: localizations.diffPresetImport,
                    icon: const Icon(Icons.download_outlined, size: 20),
                    onPressed: () async {
                      if (await _importPresets()) setSheet(() {});
                    },
                  ),
                  IconButton(
                    tooltip: localizations.diffPresetExport,
                    icon: const Icon(Icons.upload_outlined, size: 20),
                    onPressed: _exportPresets,
                  ),
                  TextButton.icon(
                    icon: const Icon(Icons.add, size: 18),
                    label: Text(localizations.diffPresetSaveCurrent),
                    onPressed: () async {
                      final name = await _askPresetName();
                      if (name == null || name.isEmpty || !ctx.mounted) return;
                      setSheet(() => _presets = [
                            ..._presets,
                            {..._currentOptions(), 'name': name},
                          ]);
                      await _persistPresets();
                    },
                  ),
                ]),
              ),
              const Divider(height: 1, thickness: 0.3),
              Flexible(
                child: _presets.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.all(28),
                        child: Text(localizations.diffPresetEmpty,
                            style: const TextStyle(fontSize: 12.5),
                            textAlign: TextAlign.center),
                      )
                    : ListView.builder(
                        shrinkWrap: true,
                        itemCount: _presets.length,
                        itemBuilder: (_, i) {
                          final p = _presets[i];
                          final name = '${p['name'] ?? ''}';
                          return ListTile(
                            dense: true,
                            leading: const Icon(Icons.bookmark_outline, size: 18),
                            title: Text(name, style: const TextStyle(fontSize: 13.5)),
                            subtitle: Text(_presetSummary(p),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 11)),
                            trailing: IconButton(
                              icon: const Icon(Icons.delete_outline, size: 18),
                              tooltip: localizations.delete,
                              onPressed: () => removeAt(i),
                            ),
                            onTap: () => apply(p),
                          );
                        },
                      ),
              ),
            ]),
          );
        },
      ),
    );
  }

  Future<String?> _askPresetName() async {
    final ctrl = TextEditingController(text: '${localizations.diffPresets} ${_presets.length + 1}');
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(localizations.diffPresetSaveCurrent),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: InputDecoration(hintText: localizations.diffPresetNameHint),
          onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(), child: Text(localizations.cancel)),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
            child: Text(localizations.confirm),
          ),
        ],
      ),
    );
    // dialog 关闭动画期间 builder 还会重建一次，controller 不能立刻释放。
    unawaited(Future<void>.delayed(const Duration(milliseconds: 400), ctrl.dispose));
    return name;
  }

  /// 「更多」菜单的分段标题：不可点、小号、主题色。
  ///
  /// 这个菜单有 48 项，一屏放不下，平铺下来找一项得滚半天 ——
  /// 分组之后至少知道该往哪个方向滚。
  PopupMenuItem<String> _menuHeader(String text) => PopupMenuItem<String>(
        enabled: false,
        height: 28,
        child: Text(text,
            style: TextStyle(fontSize: 11, color: Theme.of(context).colorScheme.primary)),
      );

  /// 「更多操作」二级面板：导出 / 文件 / 工具。
  ///
  /// 主菜单只留高频的「忽略 / 视图 / 导航 / 过滤」，这三组一天碰不到一次的东西
  /// 收进来。选中后走 [_onMenuSelected]，和主菜单是同一套实现，不会出现
  /// 「面板里点了没反应」这种两套逻辑的毛病。
  Future<void> _showToolsSheet() async {
    final loc = localizations;
    final groups = <(String, List<(IconData, String, String)>)>[
      (loc.diffMenuExport, [
        (Icons.description, loc.diffExportMarkdown, 'exportMarkdown'),
        (Icons.subject, loc.diffExportReport, 'exportReport'),
        (Icons.code, loc.diffExportHtmlReport, 'exportHtml'),
        (Icons.compare_arrows, loc.diffExportPatch, 'exportPatch'),
        (Icons.copy, loc.diffCopyPatch, 'copyPatch'),
        (Icons.table_chart, loc.diffExportCsv, 'exportCsv'),
        (Icons.grid_on, loc.exportExcel, 'exportXlsx'),
        (Icons.share, loc.diffShare, 'shareDiff'),
      ]),
      (loc.diffMenuFile, [
        (Icons.save, loc.diffSaveLeft, 'saveLeft'),
        (Icons.save_as, loc.diffSaveRight, 'saveRight'),
        (Icons.content_copy, loc.diffCopyLeft, 'copyLeft'),
        (Icons.file_copy, loc.diffCopyRight, 'copyRight'),
        (Icons.refresh, loc.diffReloadFiles, 'reloadFiles'),
        (Icons.edit, loc.diffOpenInEditorLeft, 'editInEditorLeft'),
        (Icons.open_in_new, loc.diffOpenInEditorRight, 'editInEditorRight'),
        (Icons.list, loc.diffList, 'diffList'),
      ]),
      (loc.diffMenuTools, [
        (Icons.merge_type, loc.diffMerge, 'merge'),
        (Icons.call_split, loc.diffThreeWay, 'threeWay'),
        (Icons.folder_open, loc.dirDiff, 'dirDiff'),
        (Icons.view_list, loc.tableDiffOpen, 'tableCompare'),
        (Icons.memory, loc.hexDiffTitle, 'hexDiff'),
        (Icons.image_outlined, loc.imageDiffTitle, 'imageDiff'),
        (Icons.brush, loc.diffNormalize, 'normalize'),
        (Icons.input, loc.diffApplyPatch, 'applyPatch'),
        (Icons.add_circle_outline, loc.diffBaselineSave, 'baselineSave'),
        (Icons.compare, loc.diffBaselineCompare, 'baselineCompare'),
        (Icons.remove_circle_outline, loc.diffBaselineClear, 'baselineClear'),
        (Icons.history, loc.diffHistory, 'history'),
      ]),
    ];
    final picked = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) {
        final theme = Theme.of(ctx);
        return ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.75),
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 18),
            children: [
              for (final g in groups) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(2, 12, 2, 8),
                  child: Text(g.$1,
                      style: theme.textTheme.labelMedium?.copyWith(color: theme.colorScheme.primary)),
                ),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final item in g.$2)
                      ActionChip(
                        avatar: Icon(item.$1, size: 16),
                        label: Text(item.$2, style: const TextStyle(fontSize: 12.5)),
                        visualDensity: VisualDensity.compact,
                        onPressed: () => Navigator.pop(ctx, item.$3),
                      ),
                  ],
                ),
              ],
            ],
          ),
        );
      },
    );
    if (picked == null || !mounted) return;
    _onMenuSelected(picked);
  }

  /// 菜单动作的唯一入口：⋮ 菜单与「更多操作」面板共用一份实现。
  ///
  /// 原来这段 switch 内联在 `onSelected` 里，二级面板要复用就没法调用；
  /// 抽出来后两个入口行为完全一致，不会出现「面板里点了没反应」。
  void _onMenuSelected(String v) {
        switch (v) {
          case 'ignoreCase':
            setState(() => _ignoreCase = !_ignoreCase);
            _compare();
          case 'ignoreSpace':
            setState(() => _ignoreWhitespace = !_ignoreWhitespace);
            _compare();
          case 'ignoreTrailing':
            setState(() => _ignoreTrailing = !_ignoreTrailing);
            _compare();
          case 'ignoreBlank':
            setState(() => _ignoreBlank = !_ignoreBlank);
            _compare();
          case 'tabKeep':
            _setTabWidth(0);
          case 'tab2':
            _setTabWidth(2);
          case 'tab4':
            _setTabWidth(4);
          case 'tab8':
            _setTabWidth(8);
          case 'ignoreComment':
            setState(() => _ignoreComments = !_ignoreComments);
            _compare();
          case 'ignoreNumbers':
            setState(() => _ignoreNumbers = !_ignoreNumbers);
            _compare();
          case 'undoApply':
            _undoApply();
          case 'presets':
            unawaited(_showPresets());
          case 'ignoreLines':
            unawaited(_showIgnoreLineDialog());
          case 'ignoreRegion':
            unawaited(_showIgnoreRegionDialog());
          case 'preset':
            unawaited(_showPresetPicker());
          case 'focusContext':
            unawaited(_showFocusContextPicker());
          case 'syntax':
            setState(() => _syntax = !_syntax);
          case 'wrap':
            final next = !_wrap;
            setState(() => _wrap = next);
            unawaited(SharedPreferencesAsync().setBool(_wrapKey, next));
          case 'onlyDiff':
            setState(() => _onlyDiff = !_onlyDiff);
          case 'syncV':
            setState(() => _syncV = !_syncV);
            if (_syncV) _syncVertical(_leftV, _rightV);
          case 'syncH':
            setState(() => _syncH = !_syncH);
            if (_syncH) _syncHorizontal(_leftH, _rightH);
          case 'focus':
            setState(() {
              if (_focusBlock != null) {
                _focusBlock = null;
              } else if (_blocks.isNotEmpty) {
                _focusBlock = _navIndex >= 0 ? _navIndex : 0;
              }
            });
          case 'allFromLeft':
            _applyAll(fromLeft: true);
          case 'allFromRight':
            _applyAll(fromLeft: false);
          case 'exportReport':
            unawaited(_exportReport());
          case 'zoomIn':
            _changeFontSize(1);
          case 'zoomOut':
            _changeFontSize(-1);
          case 'stats':
            unawaited(_showDiffStats());
          case 'filterType':
            setState(() {
              if (!_onlyDiff && _typeFilter == null) {
                _onlyDiff = true;
              } else if (_onlyDiff) {
                _onlyDiff = false;
                _typeFilter = 'added';
              } else if (_typeFilter == 'added') {
                _typeFilter = 'deleted';
              } else if (_typeFilter == 'deleted') {
                _typeFilter = 'modified';
              } else if (_typeFilter == 'modified') {
                _typeFilter = 'format';
              } else {
                _typeFilter = null;
              }
            });
          case 'filterAdd':
            setState(() => _typeFilter = _typeFilter == 'added' ? null : 'added');
          case 'filterDel':
            setState(() => _typeFilter = _typeFilter == 'deleted' ? null : 'deleted');
          case 'filterMod':
            setState(() => _typeFilter = _typeFilter == 'modified' ? null : 'modified');
          case 'filterFormat':
            setState(() => _typeFilter = _typeFilter == 'format' ? null : 'format');
          case 'exportHtml':
            unawaited(_exportHtmlReport());
          case 'exportPatch':
            unawaited(_exportPatch());
          case 'copyPatch':
            unawaited(_copyUnifiedDiff());
          case 'applyPatch':
            unawaited(_applyPatchDialog());
          case 'normalize':
            unawaited(_normalizeBoth());
          case 'editInEditorLeft':
            _openInEditor(true);
          case 'editInEditorRight':
            _openInEditor(false);
          case 'shareDiff':
            unawaited(_shareDiff());
          case 'reloadFiles':
            unawaited(_reloadFromDisk());
          case 'exportCsv':
            unawaited(_exportCsv());
          case 'exportXlsx':
            unawaited(_exportXlsx());
          case 'newTab':
            _newTab();
          case 'closeTab':
            _closeTab(_tabIndex);
          case 'history':
            unawaited(_showDiffHistory());
          case 'diffList':
            _showDiffList();
          case 'orderAgnostic':
            _showOrderAgnostic();
          case 'hexDiff':
            unawaited(Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const HexDiffPage())));
          case 'imageDiff':
            unawaited(ImageDiffPage.show(context));
          case 'baselineSave':
            unawaited(_saveBaseline());
          case 'baselineCompare':
            unawaited(_compareWithBaseline());
          case 'baselineClear':
            unawaited(_clearBaseline());
          case 'tableCompare':
            unawaited(TableDiffPage.show(
              context,
              left: _left.text,
              right: _right.text,
              leftName: _leftName,
              rightName: _rightName,
            ));
          case 'alignByLine':
            setState(() {
              _alignByLine = !_alignByLine;
              _expandedFolds.clear();
            });
            _saveFolds();
            _compare();
          case 'foldUnchanged':
            setState(() {
              _foldUnchanged = !_foldUnchanged;
              _expandedFolds.clear();
            });
            _saveFolds();
          case 'expandAll':
            _expandAllFolds();
          case 'collapseAll':
            _collapseAllFolds();
          case 'diffContext':
            // 0 → 1 → 3 → 5 → 0：看改动行 / 看上下文 / 看整段
            setState(() {
              _diffContext = _diffContext == 0
                  ? 1
                  : _diffContext == 1
                      ? 3
                      : _diffContext == 3
                          ? 5
                          : 0;
            });
          case 'saveLeft':
            unawaited(_saveSide(left: true));
          case 'saveRight':
            unawaited(_saveSide(left: false));
          case 'copyLeft':
            unawaited(_copySide(left: true));
          case 'copyRight':
            unawaited(_copySide(left: false));
          case 'merge':
            unawaited(_showMergeResult());
          case 'dirDiff':
            unawaited(DirDiffPage.show(context, windowId: widget.windowId));
          case 'threeWay':
            unawaited(_openThreeWayMerge());
          // 注意：上面已经有一个 'syntax'（语法高亮开关），同一个 value 只能命中第一个 case，
          // 所以「检查两侧语法」以前永远走不到，点它只是把高亮开关切了一下。
          case 'checkSyntax':
            unawaited(_checkSyntax());
          case 'swapLayout':
            final next = !_sideBySide;
            setState(() => _sideBySide = next);
            unawaited(SharedPreferencesAsync().setBool(_sideKey, next));
          case 'clear':
            _clearAll();
          case 'showSpace':
            setState(() => _showSpace = !_showSpace);
          case 'wordDiff':
            setState(() => _wordDiff = !_wordDiff);
            _compare();
          case 'autoAdvance':
            setState(() => _autoAdvance = !_autoAdvance);
          case 'detectMoved':
            setState(() => _detectMoved = !_detectMoved);
            _compare();
          case 'gotoLine':
            unawaited(_gotoLineDialog());
          case 'gotoBlock':
            unawaited(_gotoBlockDialog());
          case 'markBlock':
            _toggleMark();
          case 'charPrev':
            _navigateChar(-1);
          case 'charNext':
            _navigateChar(1);
          case 'oneSidedPrev':
            _navigateOneSided(-1);
          case 'oneSidedNext':
            _navigateOneSided(1);
          case 'prevMark':
            _gotoMark(-1);
          case 'nextMark':
            _gotoMark(1);
          case 'clearMarks':
            setState(_marks.clear);
          case 'exportMarkdown':
            unawaited(_exportMarkdown());
          case 'compareSelection':
            unawaited(_compareSelection());
          case 'pairSimilarity':
            setState(() {
              _pairSimilarityPct = _pairSimilarityPct >= 80
                  ? 25
                  : (_pairSimilarityPct >= 50 ? 80 : 50);
            });
            _compare();
          case 'unifiedView':
            setState(() => _unified = !_unified);
          case 'threePane':
            setState(() {
              _threePaneMode = switch (_threePaneMode) {
                'auto' => 'on',
                'on' => 'off',
                _ => 'auto',
              };
            });
          case 'clearIgnoredLines':
            _clearIgnoredLines();
          case 'ignoreRules':
            unawaited(_showIgnoreRulesDialog());
          case 'tools':
            unawaited(_showToolsSheet());
        }
        _saveOptions();
  }

  Widget _moreMenu() {
    return PopupMenuButton<String>(
      tooltip: localizations.more,
      icon: const Icon(Icons.more_vert, size: 20),
      onSelected: _onMenuSelected,
      itemBuilder: (_) => [
        _menuHeader(localizations.diffMenuIgnore),
        CheckedPopupMenuItem(value: 'ignoreCase', checked: _ignoreCase, child: Text(localizations.diffIgnoreCase)),
        CheckedPopupMenuItem(
            value: 'ignoreSpace', checked: _ignoreWhitespace, child: Text(localizations.diffIgnoreWhitespace)),
        CheckedPopupMenuItem(
            value: 'ignoreTrailing',
            checked: _ignoreTrailing,
            child: Text(localizations.diffIgnoreTrailing)),
        CheckedPopupMenuItem(
            value: 'ignoreBlank',
            checked: _ignoreBlank,
            child: Text(localizations.diffIgnoreBlankLines)),
        CheckedPopupMenuItem(
            value: 'ignoreComment',
            checked: _ignoreComments,
            child: Text(localizations.diffIgnoreComments)),
        CheckedPopupMenuItem(
            value: 'ignoreNumbers',
            checked: _ignoreNumbers,
            child: Text(localizations.diffIgnoreNumbers)),
        PopupMenuItem(
            value: 'undoApply',
            // 带上剩余步数：让人知道这个菜单项现在点了是有用的。
            child: Text(_applyStack.isEmpty
                ? localizations.diffUndoApply
                : '${localizations.diffUndoApply} (${_applyStack.length})')),
        CheckedPopupMenuItem(
            value: 'alignByLine',
            checked: _alignByLine,
            child: Text(localizations.diffAlignByLine)),
        PopupMenuItem(
            value: 'ignoreLines',
            child: Text(_ignoreLineText.isEmpty
                ? localizations.diffIgnoreLines
                : localizations.diffIgnoreLinePattern(_ignoreLineText))),
        PopupMenuItem(
            value: 'ignoreRules',
            child: Text(_ignoreRules.isEmpty
                ? localizations.diffIgnoreRules
                : localizations.diffIgnoreRulesCount(_ignoreRules.length))),
        PopupMenuItem(
            value: 'ignoreRegion',
            child: Text(_regionBeginText.isEmpty
                ? localizations.diffIgnoreRegion
                : localizations.diffIgnoreRegionOn(_regionBeginText, _regionEndText))),
        PopupMenuItem(value: 'preset', child: Text(localizations.diffPreset)),
        _menuHeader(localizations.diffMenuView),
        PopupMenuItem(
            value: 'focusContext',
            child: Text(localizations.diffFocusContext(_focusContext))),
        CheckedPopupMenuItem(value: 'wrap', checked: _wrap, child: Text(localizations.wordWrap)),
        CheckedPopupMenuItem(
            value: 'syncH', checked: _syncH, child: Text(localizations.diffSyncHScroll)),
        CheckedPopupMenuItem(
            value: 'syncV', checked: _syncV, child: Text(localizations.diffSyncVScroll)),
        CheckedPopupMenuItem(
            value: 'foldUnchanged',
            checked: _foldUnchanged,
            child: Text(localizations.diffFoldUnchanged)),
        if (_foldUnchanged) ...[
          PopupMenuItem(value: 'expandAll', child: Text(localizations.diffExpandAllFolds)),
          PopupMenuItem(value: 'collapseAll', child: Text(localizations.diffCollapseAllFolds)),
        ],
        PopupMenuItem(
            value: 'diffContext', child: Text(localizations.diffContextLines(_diffContext))),
        CheckedPopupMenuItem(
            value: 'showSpace',
            checked: _showSpace,
            child: Text(localizations.diffShowWhitespace)),
        CheckedPopupMenuItem(
            value: 'syntax',
            checked: _syntax,
            child: Text(localizations.diffSyntaxHighlight)),
        CheckedPopupMenuItem(
            value: 'wordDiff',
            checked: _wordDiff,
            child: Text(localizations.diffWordDiff)),
        PopupMenuItem(
            value: 'pairSimilarity',
            child: Text(localizations.diffPairSimilarity(_pairSimilarityPct))),
        CheckedPopupMenuItem(
            value: 'autoAdvance',
            checked: _autoAdvance,
            child: Text(localizations.diffAutoAdvance)),
        CheckedPopupMenuItem(
            value: 'detectMoved',
            checked: _detectMoved,
            child: Text(localizations.diffDetectMoved)),
        const PopupMenuDivider(),
        PopupMenuItem<String>(
            enabled: false,
            height: 28,
            child: Text(localizations.diffTabWidth,
                style: TextStyle(
                    fontSize: 11,
                    color: Theme.of(context).colorScheme.primary))),
        CheckedPopupMenuItem(
            value: 'tabKeep',
            checked: _tabWidth == 0,
            child: Text(localizations.diffTabWidthNone)),
        CheckedPopupMenuItem(
            value: 'tab2', checked: _tabWidth == 2, child: const Text('Tab = 2')),
        CheckedPopupMenuItem(
            value: 'tab4', checked: _tabWidth == 4, child: const Text('Tab = 4')),
        CheckedPopupMenuItem(
            value: 'tab8', checked: _tabWidth == 8, child: const Text('Tab = 8')),
        const PopupMenuDivider(),
        _menuHeader(localizations.diffMenuNav),
        PopupMenuItem(value: 'gotoLine', child: Text(localizations.diffGotoLine)),
        PopupMenuItem(
            value: 'gotoBlock', child: Text(localizations.diffGotoBlock)),
        PopupMenuItem(
            value: 'compareSelection',
            child: Text(localizations.diffCompareSelection)),
        CheckedPopupMenuItem(
            value: 'markBlock',
            checked: _navIndex >= 0 && _marks.contains(_navIndex),
            child: Text(_marks.isEmpty
                ? localizations.diffMarkBlock
                : localizations.diffMarkBlockCount(_marks.length))),
        PopupMenuItem(
            value: 'charPrev',
            child: Text(localizations.diffCharPrev)),
        PopupMenuItem(
            value: 'charNext',
            child: Text(localizations.diffCharNext)),
        PopupMenuItem(
            value: 'oneSidedPrev',
            child: Text(localizations.diffOneSidedPrev)),
        PopupMenuItem(
            value: 'oneSidedNext',
            child: Text(localizations.diffOneSidedNext)),
        PopupMenuItem(value: 'prevMark', child: Text(localizations.diffPrevMark)),
        if (_marks.isNotEmpty) ...[
          PopupMenuItem(value: 'nextMark', child: Text(localizations.diffNextMark)),
          PopupMenuItem(value: 'clearMarks', child: Text(localizations.diffClearMarks)),
        ],
        CheckedPopupMenuItem(
            value: 'unifiedView',
            checked: _unified,
            child: Text(localizations.diffUnifiedView)),
        CheckedPopupMenuItem(
            value: 'threePane',
            checked: _threePaneActive,
            child: Text('${localizations.diffThreePane} · '
                '${_threePaneLabel(localizations)}'
                '${_threePaneHint(localizations)}')),
        if (_ignoredLines.isNotEmpty)
          PopupMenuItem(
              value: 'clearIgnoredLines',
              child: Text(localizations.diffClearIgnoredLines(_ignoredLines.length))),
        PopupMenuItem(value: 'zoomIn', child: Text(localizations.editorZoomIn)),
        PopupMenuItem(value: 'zoomOut', child: Text(localizations.editorZoomOut)),
        PopupMenuItem(value: 'stats', child: Text(localizations.editorStats)),
        PopupMenuItem(value: 'presets', child: Text(localizations.diffPresets)),
        _menuHeader(localizations.diffMenuFilter),
        // 五项过滤合并成一行循环切换（全部 → 仅差异 → 新增 → 删除 → 修改 → 格式），
        // 主菜单因此少四行，和「简洁」的取向一致，功能一点没少。
        PopupMenuItem(
            value: 'filterType',
            child: Text('${localizations.diffMenuFilter}: ${_typeFilterLabel(localizations)}')),
        PopupMenuItem(value: 'orderAgnostic', child: Text(localizations.diffOrderAgnostic)),
        const PopupMenuDivider(),
        // 导出 / 文件 / 工具三组低频动作收进二级面板：主菜单从 50+ 项降到 30 项以内，
        // 一屏能看完，找开关不用滚。
        PopupMenuItem(
            value: 'tools',
            child: Row(children: [
              const Icon(Icons.tune, size: 17),
              const SizedBox(width: 10),
              Expanded(child: Text(localizations.diffMoreActions)),
              const Icon(Icons.chevron_right, size: 17),
            ])),
        PopupMenuItem(
            value: 'newTab',
            child: Row(children: [
              const Icon(Icons.add, size: 17),
              const SizedBox(width: 10),
              Expanded(child: Text(localizations.diffNewSession)),
            ])),
        if (_tabs.length > 1)
          PopupMenuItem(
              value: 'closeTab',
              child: Row(children: [
                const Icon(Icons.close, size: 17),
                const SizedBox(width: 10),
                Expanded(child: Text(localizations.diffCloseSession)),
              ])),
        const PopupMenuDivider(),
        CheckedPopupMenuItem(
            value: 'focus', checked: _focusBlock != null, child: Text(localizations.diffFocus)),
        PopupMenuItem(
          value: 'allFromLeft',
          enabled: _blocks.isNotEmpty,
          child: Text(localizations.diffApplyAllLeft),
        ),
        PopupMenuItem(
          value: 'allFromRight',
          enabled: _blocks.isNotEmpty,
          child: Text(localizations.diffApplyAllRight),
        ),
        PopupMenuItem(value: 'swapLayout', child: Text(
            _sideBySide ? localizations.diffStacked : localizations.diffSideBySide)),
        PopupMenuItem(value: 'checkSyntax', child: Text(localizations.diffSyntaxCheck)),
        PopupMenuItem(value: 'clear', child: Text(localizations.clear)),
      ],
    );
  }

  /// 底部只剩「聚焦单块」时的操作条。
  ///
  /// 原来这里还有一行 `<` `→` `+` `-` `*` `=` `/` 的符号按钮，除了字号 / 统计 /
  /// 查找之外全部与工具栏重复，和上面的快捷输入行叠在一起像「两个符号栏」。这些
  /// 动作已分别挪到工具栏（查找）与「更多」菜单（放大 / 缩小 / 统计）。
  Widget _bottomBar() {
    if (_focusBlock != null && _focusBlock! < _blocks.length) return _focusBar();
    // 导航到某处差异时也给一条「就地应用」的快捷条：
    // 以前「用左侧 / 用右侧」只藏在差异列表和聚焦模式里，逐块合并要反复开关面板。
    final i = _navIndex;
    if (i >= 0 && i < _blocks.length) return _navApplyBar(i);
    return const SizedBox.shrink();
  }

  /// 从对齐视图某一行反查它属于哪一处差异块（-1 = 不在任何差异块里）。
  int _blockIndexAtRow(DiffRow row) {
    final l = row.leftLine == null ? -1 : row.leftLine! - 1;
    final r = row.rightLine == null ? -1 : row.rightLine! - 1;
    for (var i = 0; i < _blocks.length; i++) {
      final b = _blocks[i];
      final leftSpan = b.leftLines.isEmpty ? 1 : b.leftLines.length;
      final rightSpan = b.rightLines.isEmpty ? 1 : b.rightLines.length;
      if (l >= b.leftStart && l < b.leftStart + leftSpan) return i;
      if (r >= b.rightStart && r < b.rightStart + rightSpan) return i;
    }
    return -1;
  }

  /// 当前「只看」状态的显示名
  String _typeFilterLabel(AppLocalizations loc) {
    if (_onlyDiff) return loc.diffOnlyChanges;
    switch (_typeFilter) {
      case 'added':
        return loc.diffOnlyAdded;
      case 'deleted':
        return loc.diffOnlyDeleted;
      case 'modified':
        return loc.diffOnlyModified;
      case 'format':
        return loc.diffFormatOnlyFilter;
      default:
        return loc.all;
    }
  }

  /// 长按对齐视图的某一行 → 这一处差异的快捷操作。
  ///
  /// 对齐视图本身是只读的（双击才切回编辑视图），但「看到了差异想立刻采用某一侧」
  /// 是最常见的动作 —— 每次都要先跳到那一块、再回底部条上点按钮，路太绕。
  void _showRowBlockMenu(DiffRow row) {
    final idx = _blockIndexAtRow(row);
    if (idx < 0) {
      _toastText(localizations.diffMarkNeedBlock);
      return;
    }
    final b = _blocks[idx];
    final marked = _marks.contains(idx);
    final theme = Theme.of(context);
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Row(children: <Widget>[
                Text('${idx + 1}/${_blocks.length}',
                    style: TextStyle(fontSize: 12, color: theme.colorScheme.primary)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(_blockSummary(b, index: idx),
                      style: TextStyle(fontSize: 12, color: theme.colorScheme.onSurfaceVariant)),
                ),
              ]),
            ),
            const Divider(height: 1),
            ListTile(
              dense: true,
              leading: const Icon(Icons.visibility_off_outlined, size: 19),
              title: Text(localizations.diffIgnoreThisLine,
                  style: const TextStyle(fontSize: 13)),
              subtitle: Text(localizations.diffIgnoreThisLineHint,
                  style: const TextStyle(fontSize: 11)),
              onTap: () {
                Navigator.of(ctx).pop();
                _ignoreLine(row);
              },
            ),
            ListTile(
              dense: true,
              leading: const Icon(Icons.visibility_off, size: 19),
              title: Text(localizations.diffIgnoreThisBlock,
                  style: const TextStyle(fontSize: 13)),
              subtitle: Text(localizations.diffIgnoreThisBlockHint,
                  style: TextStyle(fontSize: 11, color: theme.colorScheme.onSurfaceVariant)),
              onTap: () {
                Navigator.of(ctx).pop();
                _ignoreBlock(b);
              },
            ),
            const Divider(height: 1),
            ListTile(
              dense: true,
              leading: const Icon(Icons.arrow_back, size: 19),
              title: Text('← ${localizations.diffUseRight}', style: const TextStyle(fontSize: 13)),
              onTap: () {
                Navigator.of(ctx).pop();
                _applyBlock(b, fromLeft: false);
              },
            ),
            ListTile(
              dense: true,
              leading: const Icon(Icons.arrow_forward, size: 19),
              title: Text('${localizations.diffUseLeft} →', style: const TextStyle(fontSize: 13)),
              onTap: () {
                Navigator.of(ctx).pop();
                _applyBlock(b, fromLeft: true);
              },
            ),
            ListTile(
              dense: true,
              leading: const Icon(Icons.copy_all, size: 19),
              title: Text(localizations.diffCopyBlock, style: const TextStyle(fontSize: 13)),
              onTap: () {
                Navigator.of(ctx).pop();
                _copyBlock(b);
              },
            ),
            ListTile(
              dense: true,
              leading: Icon(marked ? Icons.bookmark : Icons.bookmark_border, size: 19),
              title: Text(localizations.diffMarkBlock, style: const TextStyle(fontSize: 13)),
              onTap: () {
                Navigator.of(ctx).pop();
                setState(() {
                  if (marked) {
                    _marks.remove(idx);
                  } else {
                    _marks.add(idx);
                  }
                });
              },
            ),
            ListTile(
              dense: true,
              leading: const Icon(Icons.center_focus_strong, size: 19),
              title: Text(localizations.diffFocus, style: const TextStyle(fontSize: 13)),
              onTap: () {
                Navigator.of(ctx).pop();
                setState(() {
                  _navIndex = idx;
                  _focusBlock = idx;
                });
                _scrollToCurrentRow();
              },
            ),
          ],
        ),
      ),
    );
  }

  /// 块的一行摘要：`修改 2 · 新增 1 · 删除 1`（和差异列表里的口径一致）。
  /// 按当前筛选条件挑出的块下标（「全部」时就是 0..n-1）。
  /// 块里有没有哪一行包含 [needle]（已经是小写）。
  ///
  /// 大块最多看 120 行就收手：搜的是「大概在哪块」，没必要把整块扫完。
  bool _blockMatchesQuery(DiffBlock b, String needle) {
    var checked = 0;
    for (final i in b.leftLines) {
      if (checked++ > 60) break;
      if (i < 0 || i >= _left.lineCount) continue;
      if (_lineText(_left, i).toLowerCase().contains(needle)) return true;
    }
    for (final i in b.rightLines) {
      if (checked++ > 120) break;
      if (i < 0 || i >= _right.lineCount) continue;
      if (_lineText(_right, i).toLowerCase().contains(needle)) return true;
    }
    return false;
  }

  List<int> _filteredBlockIndexes() {
    final q = _listQuery.trim().toLowerCase();
    if (_listFilter.isEmpty && q.isEmpty) {
      return List<int>.generate(_blocks.length, (i) => i);
    }
    final out = <int>[];
    for (var i = 0; i < _blocks.length; i++) {
      final b = _blocks[i];
      if (q.isNotEmpty && !_blockMatchesQuery(b, q)) continue;
      var keep = false;
      if (_listFilter == 'unseen') {
        keep = !_reviewed.contains(i);
      } else if (_listFilter == 'added') {
        keep = b.leftLines.isEmpty && b.rightLines.isNotEmpty;
      } else if (_listFilter == 'deleted') {
        keep = b.rightLines.isEmpty && b.leftLines.isNotEmpty;
      } else if (_listFilter == 'modified') {
        keep = b.isModify;
      } else if (_listFilter == 'moved') {
        keep = _movedEnds.contains(i);
      }
      if (keep) out.add(i);
    }
    return out;
  }

  String _blockSummary(DiffBlock b, {int? index}) {
    final parts = <String>[];
    if (b.pairs.isNotEmpty) parts.add('${localizations.diffModified} ${b.pairs.length}');
    final added = b.rightLines.length - b.pairs.length;
    final deleted = b.leftLines.length - b.pairs.length;
    if (added > 0) parts.add('${localizations.diffAdded} $added');
    if (deleted > 0) parts.add('${localizations.diffDeleted} $deleted');
    // 搬家标记：让人一眼看出「这块不是新增、是从别处挪过来的」。
    if (index != null && _movedEnds.contains(index)) {
      parts.add('↕ ${localizations.diffMoved}');
    }
    // 整块都只是空白/大小写差异：和「改了逻辑」不是一回事，单独标出来。
    if (index != null && _formatOnlyBlocksOf().contains(index)) {
      parts.add('≡ ${localizations.diffFormatOnlyFilter}');
    }
    return parts.isEmpty ? '${b.leftLines.length}/${b.rightLines.length}' : parts.join(' · ');
  }

  /// 「整块都只是空白/大小写差异」的块下标集合（按 blocks 缓存）。
  ///
  /// 单遍扫描 + 游标推进：rows 和 blocks 都是按位置升序的，不用每个块都把
  /// 全表扫一遍。
  /// 缓存对应的 blocks 对象（`_compare()` 重建 blocks 后自动失效）
  List<DiffBlock>? _formatOnlyFor;
  Set<int> _formatOnlyBlocks = const <int>{};

  Set<int> _formatOnlyBlocksOf() {
    if (identical(_formatOnlyFor, _blocks)) return _formatOnlyBlocks;
    final ok = <int>{};
    final bad = <int>{};
    final rows = _alignedRows();
    var bi = 0;
    for (final r in rows) {
      if (r.type != DiffRowType.modified) continue;
      final ln = r.leftLine;
      if (ln == null) continue;
      // 游标：跳过已经结束的块（1 起行号 vs 块内 0 起下标，边界要 +1）
      while (bi < _blocks.length && ln > _blocks[bi].leftStart + _blocks[bi].leftLines.length) {
        bi++;
      }
      if (bi >= _blocks.length) break;
      final b = _blocks[bi];
      if (ln < b.leftStart + 1) continue;
      if (!b.isModify) continue;
      if (_isFormatOnlyCached(r)) {
        ok.add(bi);
      } else {
        bad.add(bi);
      }
    }
    _formatOnlyFor = _blocks;
    _formatOnlyBlocks = ok.difference(bad);
    return _formatOnlyBlocks;
  }

  /// 复制「当前差异块」的原文/新文（`-` / `+` 前缀），贴到聊天或工单里能直接看。
  void _copyBlock(DiffBlock b) {
    final leftLines = _linesOfLeft();
    final rightLines = _linesOfRight();
    final buf = StringBuffer();
    for (final i in b.leftLines) {
      if (i >= 0 && i < leftLines.length) buf.writeln('- ${leftLines[i]}');
    }
    for (final i in b.rightLines) {
      if (i >= 0 && i < rightLines.length) buf.writeln('+ ${rightLines[i]}');
    }
    Clipboard.setData(ClipboardData(text: buf.toString()));
    _toastText(localizations.copied);
  }

  /// 当前差异块的「上一个 / 下一个 / 用左侧 / 用右侧」快捷条。
  /// 「用左侧 / 用右侧」两个按钮。
  ///
  /// 窄屏（<400dp）换成图标：带文字时这两个按钮合起来 160dp，加上前后的翻页 / 复制 /
  /// 关闭几个 48dp 的 IconButton，360dp 屏的底部条会直接 RenderFlex overflow。
  /// 图标版带 tooltip，长按能看到原文。
  List<Widget> _useSideButtons(int idx) {
    if (MediaQuery.sizeOf(context).width < 400) {
      return <Widget>[
        IconButton(
          tooltip: '← ${localizations.diffUseRight}',
          icon: const Icon(Icons.arrow_back, size: 18),
          onPressed: () => _applyBlock(_blocks[idx], fromLeft: false),
        ),
        IconButton(
          tooltip: '${localizations.diffUseLeft} →',
          icon: const Icon(Icons.arrow_forward, size: 18),
          onPressed: () => _applyBlock(_blocks[idx], fromLeft: true),
        ),
      ];
    }
    return <Widget>[
      TextButton(
        onPressed: () => _applyBlock(_blocks[idx], fromLeft: false),
        child: Text('← ${localizations.diffUseRight}',
            style: const TextStyle(fontSize: 12, fontFamily: 'monospace')),
      ),
      TextButton(
        onPressed: () => _applyBlock(_blocks[idx], fromLeft: true),
        child: Text('${localizations.diffUseLeft} →',
            style: const TextStyle(fontSize: 12, fontFamily: 'monospace')),
      ),
    ];
  }

  Widget _navApplyBar(int idx) {
    final theme = Theme.of(context);
    return Container(
      height: 38,
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: theme.dividerColor.withValues(alpha: 0.4))),
        color: theme.colorScheme.primary.withValues(alpha: 0.04),
      ),
      child: Row(children: <Widget>[
        IconButton(
          tooltip: localizations.diffPrev,
          icon: const Icon(Icons.keyboard_arrow_up, size: 19),
          onPressed: () => _navigate(-1),
        ),
        Text('${idx + 1}/${_blocks.length}',
            style: TextStyle(fontSize: 12, color: theme.colorScheme.primary)),
        // 宽屏（>=420dp）才显示这一块的摘要：窄屏连按钮都快放不下了。
        if (MediaQuery.sizeOf(context).width >= 420) ...[
          const SizedBox(width: 6),
          Flexible(
            child: Text(_blockSummary(_blocks[idx], index: idx),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: theme.hintColor)),
          ),
          const SizedBox(width: 6),
        ],
        IconButton(
          tooltip: localizations.diffNext,
          icon: const Icon(Icons.keyboard_arrow_down, size: 19),
          onPressed: () => _navigate(1),
        ),
        // 窄屏塞不下这两颗（7 个按钮 + 计数会在 360dp 上溢出），宽屏才给。
        if (MediaQuery.sizeOf(context).width >= 420) ...[
          IconButton(
            tooltip: localizations.diffCharPrev,
            icon: const Icon(Icons.arrow_left, size: 19),
            onPressed: () => _navigateChar(-1),
          ),
          IconButton(
            tooltip: localizations.diffCharNext,
            icon: const Icon(Icons.arrow_right, size: 19),
            onPressed: () => _navigateChar(1),
          ),
        ],
        const Spacer(),
        ..._useSideButtons(idx),
        IconButton(
          tooltip: localizations.diffCopyBlock,
          icon: const Icon(Icons.copy_all, size: 16),
          onPressed: () => _copyBlock(_blocks[idx]),
        ),
        IconButton(
          tooltip: localizations.cancel,
          icon: const Icon(Icons.close, size: 16),
          onPressed: () => setState(() => _navIndex = -1),
        ),
      ]),
    );
  }

  /// 聚焦模式的底部条：当前第几处 + 「用右侧 / 用左侧」+ 退出。
  Widget _focusBar() {
    final idx = _focusBlock ?? 0;
    final theme = Theme.of(context);
    return Container(
      height: 40,
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: theme.dividerColor.withValues(alpha: 0.4))),
        color: theme.colorScheme.primary.withValues(alpha: 0.04),
      ),
      child: Row(children: [
        const SizedBox(width: 10),
        Text('${localizations.diffFocus} ${idx + 1}/${_blocks.length}',
            style: TextStyle(fontSize: 12, color: theme.colorScheme.primary)),
        const Spacer(),
        ..._useSideButtons(idx),
        IconButton(
          tooltip: localizations.diffCopyBlock,
          icon: const Icon(Icons.copy_all, size: 17),
          onPressed: () => _copyBlock(_blocks[idx]),
        ),
        IconButton(
          tooltip: localizations.cancel,
          icon: const Icon(Icons.close, size: 17),
          onPressed: () => setState(() => _focusBlock = null),
        ),
        const SizedBox(width: 2),
      ]),
    );
  }

  /// 只比较两侧各自选中的段落：单独开一个临时对比页（不覆盖「上次对比」）。
  static const _baselineKey = 'text_diff_baseline_v1';

  /// 把左栏存成基线。
  ///
  /// 用途：改配置、改模板这类工作，「上次提交时的样子」比「上一次保存的样子」
  /// 更有意义（后者每一版都在变，看不出累计漂移）。存一次基线，之后每次都是
  /// 基线 vs 现在，看的就是相对起点的总变化。
  Future<void> _saveBaseline() async {
    final text = _left.text;
    if (text.trim().isEmpty) {
      _toastText(localizations.diffSelectFirst);
      return;
    }
    try {
      final name = _leftName.isNotEmpty ? _leftName : localizations.diffBaseline;
      await KvFileStore.write(
        _baselineKey,
        jsonEncode(<String, dynamic>{
          'name': name,
          'time': DateTime.now().toIso8601String(),
          'text': text,
        }),
      );
      if (!mounted) return;
      _toastText(localizations.diffBaselineSaved);
    } catch (e) {
      if (!mounted) return;
      _toastText('${localizations.fail}: $e');
    }
  }

  /// 基线塞进左栏，「现在」留在右栏。
  Future<void> _compareWithBaseline() async {
    String? raw;
    try {
      raw = await KvFileStore.read(_baselineKey);
    } catch (_) {
      raw = null;
    }
    if (raw == null || raw.isEmpty) {
      if (!mounted) return;
      _toastText(localizations.diffBaselineNone);
      return;
    }
    var text = '';
    var name = '';
    try {
      final m = jsonDecode(raw) as Map<String, dynamic>;
      text = (m['text'] as String?) ?? '';
      name = (m['name'] as String?) ?? '';
    } catch (_) {
      if (!mounted) return;
      _toastText(localizations.diffBaselineNone);
      return;
    }
    if (text.isEmpty) {
      if (!mounted) return;
      _toastText(localizations.diffBaselineNone);
      return;
    }
    if (!mounted) return;
    setState(() {
      _left.text = text;
      _leftName = name.isEmpty ? localizations.diffBaseline : name;
      // 基线不是磁盘上的文件，别让它参与「文件被外部修改」的提示。
      _leftPath = '';
    });
    _markDiskBaseline();
    _compare();
    if (!mounted) return;
    _toastText('${localizations.diffBaseline}: $_leftName');
  }

  Future<void> _clearBaseline() async {
    try {
      await KvFileStore.remove(_baselineKey);
      if (!mounted) return;
      _toastText(localizations.clear);
    } catch (e) {
      if (!mounted) return;
      _toastText('${localizations.fail}: $e');
    }
  }

  Future<void> _compareSelection() async {
    String selOf(CodeForgeController c) {
      final sel = c.selection;
      if (!sel.isValid || sel.isCollapsed) return '';
      final len = c.text.length;
      final a = sel.start.clamp(0, len);
      final b = sel.end.clamp(0, len);
      return a <= b ? c.text.substring(a, b) : c.text.substring(b, a);
    }

    final l = selOf(_left);
    final r = selOf(_right);
    if (l.isEmpty && r.isEmpty) {
      _toastText(localizations.diffSelectFirst);
      return;
    }
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => TextDiffPage(initialLeft: l, initialRight: r, persist: false),
    ));
  }

  /// 跳到第 N 处差异：几十处差异时，一直点「下一处」翻到手酸。
  Future<void> _gotoBlockDialog() async {
    if (_blocks.isEmpty) {
      _toastText(localizations.diffNoDifference);
      return;
    }
    final ctrl = TextEditingController(
        text: '${(_navIndex >= 0 ? _navIndex : 0) + 1}');
    final n = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(localizations.diffGotoBlock),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(hintText: '1 - ${_blocks.length}'),
          onSubmitted: (v) => Navigator.pop(ctx, int.tryParse(v.trim())),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(localizations.cancel)),
          FilledButton(
              onPressed: () =>
                  Navigator.pop(ctx, int.tryParse(ctrl.text.trim())),
              child: Text(localizations.confirm)),
        ],
      ),
    );
    ctrl.dispose();
    if (!mounted || n == null) return;
    if (n < 1 || n > _blocks.length) {
      _toastText(localizations.diffGotoBlockInvalid('${_blocks.length}'));
      return;
    }
    _jumpToBlock(n - 1);
  }

  /// 跳转到指定行（两侧同步，按各自行数 clamp）。
  Future<void> _gotoLineDialog() async {
    final loc = localizations;
    final c = TextEditingController();
    final n = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(loc.diffGotoLine),
        content: TextField(
          controller: c,
          autofocus: true,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(
            hintText: loc.diffGotoLineHint,
            border: const OutlineInputBorder(),
            isDense: true,
          ),
          onSubmitted: (v) => Navigator.of(ctx).pop(int.tryParse(v.trim())),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(loc.cancel)),
          FilledButton(
              onPressed: () =>
                  Navigator.of(ctx).pop(int.tryParse(c.text.trim())),
              child: Text(loc.confirm)),
        ],
      ),
    );
    c.dispose();
    if (n == null || n <= 0) return;
    _gotoLine(_left, n - 1);
    _gotoLine(_right, n - 1);
  }

  /// 差异统计 + 两侧文件信息（对标 WinMerge 的「比较结果」页）。
  ///
  /// 以前只弹一句 toast，看不到「左边多少个字符、右边多大、改的是哪个时间点的文件」——
  /// 而这些恰恰是「我改的到底是不是这一版」的判断依据。
  Future<void> _showDiffStats() async {
    final stats = diffStats(_blocks);
    final summary = localizations.diffStatsSummary(
        '${stats.added}', '${stats.deleted}', '${stats.modified}');
    final li = _sideInfo(_leftPath, _left.text);
    final ri = _sideInfo(_rightPath, _right.text);
    // 只差空白/大小写的修改行：单独统计出来，否则「重新格式化过一遍」
    // 会被当成几十处逻辑改动。
    final formatOnlyCount = _blocks.isEmpty ? 0 : _alignedRows().where(_isFormatOnly).length;
    await showModalBottomSheet(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) {
        final color = Theme.of(ctx).colorScheme;
        Widget row(String k, String v) => Padding(
              padding: const EdgeInsets.only(bottom: 3),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                SizedBox(
                  width: 62,
                  child: Text(k,
                      style: TextStyle(fontSize: 11.5, color: color.onSurfaceVariant)),
                ),
                Expanded(
                  child: Text(v,
                      style: const TextStyle(fontSize: 11.5, height: 1.3)),
                ),
              ]),
            );
        Widget card(String title, ({_SideInfo info, String name, String path}) side) {
          final i = side.info;
          return Expanded(
            child: Container(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
              decoration: BoxDecoration(
                color: color.surfaceContainerHighest.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(
                  side.name.isEmpty ? title : side.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 6),
                row(localizations.diffStatLines, '${i.lines}'),
                row(localizations.diffStatChars, '${i.chars}'),
                row(localizations.diffStatSize, i.sizeText),
                row(localizations.diffStatNewline, i.newline),
                if (i.modified != null)
                  row(localizations.diffStatModified, i.modified!),
                if (side.path.isNotEmpty)
                  row(localizations.diffStatPath, side.path),
              ]),
            ),
          );
        }

        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(localizations.diffStatsTitle,
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                const SizedBox(height: 4),
                Text(summary,
                    style: TextStyle(
                        fontSize: 12.5, fontFamily: 'monospace', color: color.primary)),
                if (_newlineHint().isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(_newlineHint().trim(),
                      style: TextStyle(fontSize: 11, color: Colors.orange.shade800)),
                ],
                if (_ignoreSummary().isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(localizations.diffIgnoredList(_ignoreSummary()),
                      style: TextStyle(fontSize: 11, color: color.onSurfaceVariant)),
                ],
                if (formatOnlyCount > 0) ...[
                  const SizedBox(height: 3),
                  Text(localizations.diffFormatOnly('$formatOnlyCount'),
                      style: TextStyle(fontSize: 11, color: Colors.blueGrey.shade400)),
                ],
                if (_lastDiffMs != null) ...[
                  const SizedBox(height: 3),
                  Text(localizations.diffElapsed(_lastDiffMs!),
                      style: TextStyle(fontSize: 11, color: color.onSurfaceVariant)),
                ],
                const SizedBox(height: 10),
                Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  card(localizations.diffOriginal,
                      (info: li, name: _leftName, path: _leftPath)),
                  const SizedBox(width: 8),
                  card(localizations.diffChanged,
                      (info: ri, name: _rightName, path: _rightPath)),
                ]),
                const SizedBox(height: 10),
                Row(children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () async {
                        final text = [
                          summary,
                          if (_lastDiffMs != null) localizations.diffElapsed(_lastDiffMs!),
                          if (_newlineHint().isNotEmpty) _newlineHint().trim(),
                          '${localizations.diffOriginal}: '
                              '${_leftName.isEmpty ? '-' : _leftName} · '
                              '${li.lines}L / ${li.sizeText} / ${li.newline}',
                          '${localizations.diffChanged}: '
                              '${_rightName.isEmpty ? '-' : _rightName} · '
                              '${ri.lines}L / ${ri.sizeText} / ${ri.newline}',
                        ].join('\n');
                        await Clipboard.setData(ClipboardData(text: text));
                        if (!ctx.mounted) return;
                        Navigator.of(ctx).pop();
                        _toastText(localizations.copied);
                      },
                      icon: const Icon(Icons.copy, size: 16),
                      label: Text(localizations.diffCopyStats,
                          style: const TextStyle(fontSize: 12)),
                    ),
                  ),
                  const SizedBox(width: 8),
                  TextButton(
                    onPressed: () => Navigator.of(ctx).pop(),
                    child: Text(localizations.guideGotIt),
                  ),
                ]),
              ],
            ),
          ),
        );
      },
    );
  }

  /// 一侧的字符/行/体积/换行符信息。文件存在时用磁盘上的真实大小与修改时间。
  _SideInfo _sideInfo(String path, String text) {
    // 一次扫描同时算行数与换行风格（旧实现 split + new RegExp + 两次 allMatches = 4 遍全量）
    var lines = 0;
    var crlf = 0;
    var lf = 0;
    if (text.isNotEmpty) {
      lines = 1;
      var prevCr = false;
      for (var i = 0; i < text.length; i++) {
        final c = text.codeUnitAt(i);
        if (c == 0x0A) {
          lf++;
          lines++;
          if (prevCr) crlf++;
        }
        prevCr = c == 0x0D;
      }
    }
    final lfOnly = lf - crlf;
    final newline = crlf > 0 && lfOnly > 0
        ? localizations.diffNewlineMixed
        : (crlf > 0 ? 'CRLF' : 'LF');
    int? bytes;
    String? modified;
    if (path.isNotEmpty) {
      try {
        final st = File(path).statSync();
        if (st.type == FileSystemEntityType.file) {
          bytes = st.size;
          final t = st.modified;
          String p2(int n) => n.toString().padLeft(2, '0');
          modified = '${t.year}-${p2(t.month)}-${p2(t.day)} ${p2(t.hour)}:${p2(t.minute)}';
        }
      } catch (_) {
        // 盘上读不到（SAF 路径 / 权限）就用内存里的估算值，不拦着看统计
      }
    }
    bytes ??= utf8.encode(text).length;
    return _SideInfo(
      lines: lines,
      chars: text.length,
      bytes: bytes,
      newline: newline,
      modified: modified,
    );
  }

  static String _fmtSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  /// 「忽略匹配某正则的行」的输入框。
  ///
  /// 日志、抓包、时间戳这类对比里，真正要看的内容一样，但每行都夹着不同的
  /// 时间/请求 id —— 不忽略就满屏红。正则在这里比「忽略空白」实用得多。
  /// 「忽略区域」对话框：两个正则框（起、止），清空即取消。
  Future<void> _showIgnoreRegionDialog() async {
    final beginCtl = TextEditingController(text: _regionBeginText);
    final endCtl = TextEditingController(text: _regionEndText);
    String? error;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: Text(localizations.diffIgnoreRegionTitle),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: beginCtl,
                autofocus: true,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                decoration: InputDecoration(
                  labelText: localizations.diffIgnoreRegionBegin,
                  hintText: localizations.diffIgnoreRegionBeginHint,
                  errorText: error,
                  isDense: true,
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: endCtl,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                decoration: InputDecoration(
                  labelText: localizations.diffIgnoreRegionEnd,
                  hintText: localizations.diffIgnoreRegionEndHint,
                  isDense: true,
                ),
              ),
              const SizedBox(height: 8),
              Text(localizations.diffIgnoreRegionHint,
                  style: TextStyle(
                      fontSize: 11, color: Theme.of(ctx).colorScheme.onSurfaceVariant)),
            ],
          ),
          actions: [
            if (_regionBeginText.isNotEmpty)
              TextButton(
                onPressed: () {
                  beginCtl.text = '';
                  endCtl.text = '';
                  setDlg(() => error = null);
                },
                child: Text(localizations.clear),
              ),
            TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: Text(localizations.cancel)),
            FilledButton(
              onPressed: () {
                final b = beginCtl.text.trim();
                final e = endCtl.text.trim();
                if (b.isNotEmpty) {
                  try {
                    RegExp(b);
                    if (e.isNotEmpty) RegExp(e);
                  } catch (err) {
                    setDlg(() => error = '$err');
                    return;
                  }
                }
                Navigator.of(ctx).pop(true);
              },
              child: Text(localizations.confirm),
            ),
          ],
        ),
      ),
    );
    final b = beginCtl.text.trim();
    final e = endCtl.text.trim();
    // 关闭动画期间 builder 可能还会重建一次，立刻 dispose 会 used-after-dispose。
    final b0 = beginCtl;
    final e0 = endCtl;
    unawaited(Future.delayed(const Duration(milliseconds: 400), () {
      b0.dispose();
      e0.dispose();
    }));
    if (!mounted || ok != true) return;
    setState(() {
      _regionBeginText = b;
      _regionEndText = e;
      _regionBeginRe = b.isEmpty ? null : RegExp(b);
      _regionEndRe = e.isEmpty ? null : RegExp(e);
    });
    _compare();
  }

  Future<void> _showIgnoreLineDialog() async {
    final ctl = TextEditingController(text: _ignoreLineText);
    String? error;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: Text(localizations.diffIgnoreLineTitle),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: ctl,
                autofocus: true,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                decoration: InputDecoration(
                  hintText: localizations.diffIgnoreLineHintText,
                  errorText: error,
                  isDense: true,
                ),
              ),
              const SizedBox(height: 8),
              Text(localizations.diffIgnoreLineHint,
                  style: TextStyle(
                      fontSize: 11, color: Theme.of(ctx).colorScheme.onSurfaceVariant)),
            ],
          ),
          actions: [
            if (_ignoreLineText.isNotEmpty)
              TextButton(
                onPressed: () {
                  ctl.text = '';
                  setDlg(() => error = null);
                },
                child: Text(localizations.clear),
              ),
            TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: Text(localizations.cancel)),
            FilledButton(
              onPressed: () {
                final t = ctl.text.trim();
                if (t.isNotEmpty) {
                  try {
                    RegExp(t);
                  } catch (e) {
                    setDlg(() => error = '$e');
                    return;
                  }
                }
                Navigator.of(ctx).pop(true);
              },
              child: Text(localizations.confirm),
            ),
          ],
        ),
      ),
    );
    final value = ctl.text.trim();
    final ctl0 = ctl;
    // 对话框退场动画期间 builder 还可能重建，延后释放避免 used after dispose
    Future<void>.delayed(const Duration(milliseconds: 400), ctl0.dispose);
    if (ok != true || !mounted) return;
    _ignoreLineText = value;
    _rebuildIgnoreRulesRe();
    _compare();
  }

  /// 「忽略规则」：多条可持久化的正则。
  ///
  /// 和单条「忽略匹配正则的行」的区别：那一项是临时用一次的，这里是
  /// 「这套日志以后都这么比」——存进选项里，下次打开还在。
  Future<void> _showIgnoreRulesDialog() async {
    final ctl = TextEditingController();
    String? error;
    // 试运行要逐行跑正则：行数组在对话框生命周期内只切一次，
    // 200ms 防抖后交给 isolate 统计，避免每按键阻塞 UI 线程。
    final leftLines = _linesOfLeft();
    final rightLines = _linesOfRight();
    _ruleTrialTimer?.cancel();
    _ruleTrialHits = null;
    _ruleTrialPattern = null;
    ctl.addListener(() {
      _ruleTrialTimer?.cancel();
      final t = ctl.text.trim();
      _ruleTrialHits = null;
      _ruleTrialPattern = t;
      if (t.isEmpty) {
        if (mounted) setState(() {});
        return;
      }
      try {
        RegExp(t);
      } catch (_) {
        if (mounted) setState(() {});
        return;
      }
      _ruleTrialTimer = Timer(const Duration(milliseconds: 200), () async {
        final captured = t;
        final hits = await compute(_countIgnoreHits, [t, leftLines, rightLines]);
        if (!mounted || captured != _ruleTrialPattern) return;
        setState(() => _ruleTrialHits = hits);
      });
    });
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) {
          void add() {
            final t = ctl.text.trim();
            if (t.isEmpty) return;
            try {
              RegExp(t);
            } catch (e) {
              setDlg(() => error = '$e');
              return;
            }
            setState(() {
              if (!_ignoreRules.contains(t)) _ignoreRules.add(t);
            });
            setDlg(() {
              error = null;
              ctl.clear();
            });
            _rebuildIgnoreRulesRe();
            // 增删规则后立即重新对比（旧实现要关掉对话框才生效）
            _compare();
          }

          return AlertDialog(
            title: Text(localizations.diffIgnoreRules),
            content: SizedBox(
              width: 360,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (_ignoreRules.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Text(
                        localizations.diffIgnoreRulesEmpty,
                        style: TextStyle(
                            fontSize: 12,
                            color: Theme.of(ctx).colorScheme.onSurfaceVariant),
                      ),
                    )
                  else
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 220),
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (final r in List<String>.from(_ignoreRules))
                              ListTile(
                                dense: true,
                                contentPadding: EdgeInsets.zero,
                                title: Text(r,
                                    style: const TextStyle(
                                        fontFamily: 'monospace', fontSize: 12)),
                                trailing: IconButton(
                                  icon: const Icon(Icons.close, size: 16),
                                  tooltip: localizations.delete,
                                  onPressed: () {
                                    setState(() => _ignoreRules.remove(r));
                                    _rebuildIgnoreRulesRe();
                                    _compare();
                                    setDlg(() {});
                                  },
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  const SizedBox(height: 6),
                  // 手动忽略过的行：一键反推成规则（取公共前缀/后缀）。
                  if (_ignoredLines.isNotEmpty)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        icon: const Icon(Icons.auto_fix_high, size: 16),
                        label: Text(
                          localizations.diffIgnoreRulesFromIgnored(
                              _ignoredLines.length),
                          style: const TextStyle(fontSize: 12),
                        ),
                        onPressed: () {
                          final rule = suggestIgnoreRuleFromLines(
                              _ignoredSamples.values.toList());
                          if (rule == null) {
                            setDlg(() => error =
                                localizations.diffIgnoreRulesNoCommon);
                            return;
                          }
                          setDlg(() {
                            ctl.text = rule;
                            error = null;
                          });
                        },
                      ),
                    ),
                  TextField(
                    controller: ctl,
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                    decoration: InputDecoration(
                      hintText: localizations.diffIgnoreLineHintText,
                      errorText: error,
                      isDense: true,
                      suffixIcon: IconButton(
                        icon: const Icon(Icons.add, size: 18),
                        tooltip: localizations.diffIgnoreRulesAdd,
                        onPressed: add,
                      ),
                    ),
                    onSubmitted: (_) => add(),
                  ),
                  // 实时试运行：写完规则先看到「会忽略多少行」，再决定要不要加。
                  // 否则只能点确定、回看结果、发现忽略多了、再进来删 —— 三轮才收敛。
                  Builder(
                    builder: (ctx) {
                      final t = ctl.text.trim();
                      final hits = _ruleTrialHits;
                      if (t.isEmpty || hits == null) return const SizedBox.shrink();
                      final hit = hits;
                      final cs = Theme.of(ctx).colorScheme;
                      return Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Row(
                          children: [
                            Icon(
                              hit > 0
                                  ? Icons.visibility_off_outlined
                                  : Icons.visibility_outlined,
                              size: 14,
                              color: hit > 0 ? cs.primary : cs.onSurfaceVariant,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                localizations.diffIgnoreRulesTrial(hit),
                                style: TextStyle(
                                  fontSize: 11,
                                  color: hit > 0
                                      ? cs.primary
                                      : cs.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                  const SizedBox(height: 6),
                  Text(
                    localizations.diffIgnoreRulesHint,
                    style: TextStyle(
                        fontSize: 11,
                        color: Theme.of(ctx).colorScheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: Text(localizations.confirm)),
            ],
          );
        },
      ),
    );
    _ruleTrialTimer?.cancel();
    // 关闭动画期间 builder 还会重建一次：立刻 dispose 会 used after disposed。
    Future<void>.delayed(const Duration(milliseconds: 400), ctl.dispose);
    if (!mounted) return;
    _compare();
    _saveOptions();
    if (mounted) setState(() {});
  }

  /// 当前生效的「忽略」项（统计面板里显示）。
  ///
  /// 用户开了「忽略大小写」之后再看结果，很可能忘了自己开过 —— 结果是
  /// 「明明有差别却说完全一致」，很容易怀疑工具坏了。
  String _ignoreSummary() {
    final parts = <String>[
      if (_ignoreCase) localizations.diffIgnoreCase,
      if (_ignoreWhitespace) localizations.diffIgnoreWhitespace,
      if (_ignoreTrailing) localizations.diffIgnoreTrailing,
      if (_ignoreBlank) localizations.diffIgnoreBlankLines,
      if (_ignoreComments) localizations.diffIgnoreComments,
      if (_ignoreNumbers) localizations.diffIgnoreNumbers,
      if (_ignoreLineText.isNotEmpty) localizations.diffIgnoreLinePattern(_ignoreLineText),
      if (_ignoreRules.isNotEmpty)
        localizations.diffIgnoreRulesCount(_ignoreRules.length),
      if (_ignoredLines.isNotEmpty)
        localizations.diffIgnoredLinesCount(_ignoredLines.length),
      if (_regionBeginText.isNotEmpty)
        localizations.diffIgnoreRegionOn(_regionBeginText, _regionEndText),
    ];
    return parts.join('、');
  }

  /// 两侧换行符风格不同时补一句提示：这是「看着一样却全标红」的第二大原因
  /// （第一大是行尾空格）。比较本身已经忽略行尾 \r，这里只是解释现象。
  String _newlineHint() {
    final l = _left.text.contains('\r\n');
    final r = _right.text.contains('\r\n');
    if (l == r) return '';
    return '\n${localizations.diffNewlineMismatch(l ? 'CRLF' : 'LF', r ? 'CRLF' : 'LF')}';
  }

  /// 左上角图例：三行「颜色 + 文本」的小号示例，固定显示（不横向滑动）。
  Widget _legend() {
    Widget item(Color c, String label) {
      return Row(mainAxisSize: MainAxisSize.min, children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(color: c.withValues(alpha: 0.75), borderRadius: BorderRadius.circular(1.5)),
          ),
          const SizedBox(width: 4),
          Text(label, style: const TextStyle(fontSize: 9.5, height: 1.05)),
        ]);
    }

    // 单行排（窄屏自动换行）：三行竖排要 36dp，把上面的工具栏一起顶高，
    // 在手机上等于白占一行代码的位置。
    return Padding(
      padding: const EdgeInsets.only(left: 8, top: 2, bottom: 2),
      child: Wrap(
        spacing: 10,
        runSpacing: 1,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          item(Colors.green, localizations.diffAdded),
          item(Colors.orange, localizations.diffModified),
          item(Colors.red, localizations.diffDeleted),
        ],
      ),
    );
  }

  Widget _toolbar() {
    final color = Theme.of(context).colorScheme.primary;
    final hasDiff = _blocks.isNotEmpty;
    return Container(
      padding: const EdgeInsets.only(right: 4),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        _iconBtn(Icons.swap_horiz, localizations.diffSwapSides, _swapSides),
        _iconBtn(Icons.keyboard_arrow_up, localizations.diffPrev, hasDiff ? () => _navigate(-1) : null),
        _iconBtn(Icons.keyboard_arrow_down, localizations.diffNext, hasDiff ? () => _navigate(1) : null),
        _iconBtn(Icons.search, localizations.search, _onSearchButton),
        _iconBtn(Icons.save_outlined, localizations.diffSaveRight, _saveResult),
        // 对齐（并排对比）↔ 编辑：图标跟着当前状态换，点一下切过去。
        _iconBtn(
            _aligned ? Icons.edit_outlined : Icons.difference_outlined,
            _aligned ? localizations.diffEditMode : localizations.compare,
            _toggleAligned,
            tint: _aligned ? color : null),
        _moreMenu(),
      ]),
    );
  }

  /// 保存某一侧的文本到文件（工具栏 💾 存右侧，菜单里可以存左侧）。
  Future<void> _saveSide({required bool left}) async {
    final text = left ? _left.text : _right.text;
    if (text.isEmpty) {
      _toastText(localizations.cannotBeEmpty);
      return;
    }
    try {
      await FilePicker.saveFile(
          fileName: left ? 'diff-left.txt' : 'diff-right.txt',
          bytes: Uint8List.fromList(utf8.encode(text)));
      if (mounted) _toastText(localizations.diffReportSaved);
    } catch (e) {
      _toastText('${localizations.fail}: $e');
    }
  }

  Future<void> _saveResult() => _saveSide(left: false);

  /// 复制某一侧全文（手机上想「把改好的版本发出去」比保存文件快）
  Future<void> _copySide({required bool left}) async {
    final text = left ? _left.text : _right.text;
    if (text.isEmpty) {
      _toastText(localizations.cannotBeEmpty);
      return;
    }
    try {
      await Clipboard.setData(ClipboardData(text: text));
      _toastText(localizations.copied);
    } catch (e) {
      _toastText('${localizations.fail}: $e');
    }
  }

  /// 文件名行：左「原文件」、中间差异计数、右「新文件」。
  ///
  /// 打开过文件时标签后面带上文件名（「原文件 · a.txt」），不用猜哪边是哪份。
  /// 整行限制字体放大倍数：系统字体调到 1.3 倍以上时，这一行会被挤到只剩半个
  /// 字（用户反馈过「新文件」显示不全）。
  /// 会话标签条：两个以上才显示（一个会话时它只是白占 32dp）。
  ///
  /// 对标 Beyond Compare 的 session tabs：同时开着「配置 A ↔ 配置 B」「旧版 ↔ 新版」
  /// 几组对比来回切，比每次重选两个文件快得多。
  Widget _tabBar() {
    if (_tabs.length < 2) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    return Container(
      height: 34,
      color: cs.surfaceContainerHighest.withValues(alpha: 0.25),
      child: MediaQuery.withClampedTextScaling(
        maxScaleFactor: 1.1,
        child: ListView.builder(
          scrollDirection: Axis.horizontal,
          itemCount: _tabs.length + 1,
          itemBuilder: (_, i) {
            if (i == _tabs.length) {
              return IconButton(
                tooltip: localizations.diffNewSession,
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.add, size: 17),
                onPressed: _newTab,
              );
            }
            final active = i == _tabIndex;
            final t = _tabs[i];
            return InkWell(
              onTap: () => _switchTab(i),
              child: Container(
                padding: const EdgeInsets.only(left: 10, right: 2),
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(
                        color: active ? cs.primary : Colors.transparent, width: 2),
                  ),
                ),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 150),
                    child: Text(
                      t.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: active ? cs.primary : cs.onSurfaceVariant,
                        fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: localizations.diffCloseSession,
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                    padding: EdgeInsets.zero,
                    icon: const Icon(Icons.close, size: 13),
                    onPressed: () => _closeTab(i),
                  ),
                ]),
              ),
            );
          },
        ),
      ),
    );
  }

  /// 中间省略：保留开头 + 扩展名。`a_very_long_component_name.dart`
  /// → `a_very_long_comp…name.dart`。纯字符数判断（不测像素），
  /// 外层还有 ellipsis 兜底，所以这里只要「尽量保留两头」即可。
  static String _midEllipsis(String name, {int max = 30}) {
    if (name.length <= max) return name;
    final dot = name.lastIndexOf('.');
    // 扩展名超过 8 个字符的一般不是扩展名（而是文件名里的点），不特殊保留。
    final ext = (dot > 0 && name.length - dot <= 9) ? name.substring(dot) : '';
    final head = max - ext.length - 1;
    if (head < 6) return name;
    return '${name.substring(0, head)}…$ext';
  }

  Widget _fileBar() {
    final total = _blocks.length;
    final pos = total == 0 ? 0 : (_navIndex < 0 ? 1 : _navIndex + 1);
    final color = Theme.of(context).colorScheme;

    // 左栏（原文件）用中性色、右栏（新文件）用主题色：两条文件名并排时，
    // 「哪边是新」不靠猜（尤其交换过左右、或从编辑器进来时两边内容很像）。
    Widget label(String base, String name,
        {TextAlign align = TextAlign.left, Color? tint, String? path}) {
      // 文件名太长时中间省略：只留前缀会被截成「很长的组件名…」连扩展名都看不到，
      // 而扩展名恰好是最能区分两个文件的那一截（.dart / .json / .log）。完整名在 tooltip 里。
      final shown = name.isEmpty ? '' : _midEllipsis(name);
      final text = shown.isEmpty ? base : '$base · $shown';
      // 这条栏一行要塞两个文件名 + 统计，长名字必然被 ellipsis 截掉 ——
      // 挂个 tooltip，长按（桌面悬停）能看到完整名字和磁盘路径。
      final full = (path == null || path.isEmpty) ? text : '$text\n$path';
      return Expanded(
        child: Tooltip(
          message: full,
          waitDuration: const Duration(milliseconds: 600),
          child: Text(
            text,
            textAlign: align,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
                fontSize: 11.5,
                color: tint ?? color.onSurfaceVariant,
                fontWeight: tint == null ? FontWeight.w400 : FontWeight.w600),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.fromLTRB(10, 3, 10, 3),
      color: color.surfaceContainerHighest.withValues(alpha: 0.4),
      child: MediaQuery.withClampedTextScaling(
        maxScaleFactor: 1.15,
        // 两行：第一行放两个文件名 + 位置胶囊，第二行单独放统计。
        // 以前全挤一行，窄屏上统计必然被 ellipsis 吃掉（用户反馈「修改后面看不全」）。
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Row(children: [
          label(localizations.diffOriginal, _leftName, path: _leftPath),
          const SizedBox(width: 6),
          Tooltip(
            // 耗时不好直接放进这条窄栏（一行要塞两个文件名 + 统计），挂在胶囊上：
            // 长按看得见，平时不占地方。
            message: _lastDiffMs == null
                ? ''
                : '${localizations.diffElapsed(_lastDiffMs!)} · '
                    '${_left.lineCount + _right.lineCount} lines',
            // 位置胶囊只做展示：统计入口统一收敛到下方「统计行」一处，避免同一区域两个重复热区。
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
              decoration: BoxDecoration(
                color: color.primary.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(9),
              ),
              // 没有任何差异块时不要显示 0/0（看起来像"没算完"），用一个破折号。
              child: Text(total == 0 ? '—' : '$pos/$total',
                  style: TextStyle(
                      fontSize: 11,
                      fontFamily: 'monospace',
                      color: color.primary,
                      fontWeight: FontWeight.w600)),
            ),
          ),
          const SizedBox(width: 6),
          label(localizations.diffChanged, _rightName,
              align: TextAlign.right, tint: color.primary, path: _rightPath),
          ]),
          // 统计单独一行：整行宽度可用，不会再被 ellipsis 吃掉。
          if (_blocks.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Align(
                alignment: Alignment.centerRight,
                // 统计本身就是「想了解更多」的入口：点一下直接打开统计面板，
                // 而不是让人去 ``⋮ → 统计`` 里翻（那里还藏着相似度和两侧文件信息）。
                child: InkWell(
                  onTap: () => unawaited(_showDiffStats()),
                  borderRadius: BorderRadius.circular(4),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
                    child: Text(
                      _statsText(),
                      maxLines: 1,
                      softWrap: false,
                      // 「仅格式差异 N 处」这类附加项会让这行变长，窄屏不许它溢出裁字。
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10,
                        color: color.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ]),
      ),
    );
  }

  /// 导出 HTML 报告（对标 Beyond Compare / WinMerge 的 HTML 报告）。
  ///
  /// 并排表格 + 底色 + 行号，双击就能在浏览器里看，也能直接发给别人 ——
  /// Markdown 报告适合贴 issue，HTML 适合「让人一眼看出改了哪」。
  Future<void> _exportHtmlReport() async {
    final rows = _alignedRows();
    if (rows.isEmpty) {
      _toastText(localizations.cannotBeEmpty);
      return;
    }
    const maxRows = 8000;
    final shown = rows.length > maxRows ? rows.sublist(0, maxRows) : rows;
    final changed = rows.where((r) => r.type != DiffRowType.equal).length;
    final esc = const HtmlEscape().convert;

    final sb = StringBuffer()
      ..writeln('<!DOCTYPE html>')
      ..writeln('<html lang="en"><head><meta charset="utf-8">')
      ..writeln('<meta name="viewport" content="width=device-width, initial-scale=1">')
      ..writeln('<title>Diff report</title>')
      ..writeln([
        '<style>',
        'body{margin:0;padding:16px;font:13px/1.5 -apple-system,Segoe UI,Helvetica,Arial,sans-serif;color:#1b1b1b;background:#fff}',
        'h1{font-size:17px;margin:0 0 2px}',
        '.meta{color:#6b6b6b;font-size:12px;margin-bottom:12px}',
        'table{border-collapse:collapse;width:100%;table-layout:fixed}',
        'td{font:12px/1.45 ui-monospace,Menlo,Consolas,monospace;white-space:pre-wrap;word-break:break-word;vertical-align:top;padding:1px 6px;border-bottom:1px solid #f0f0f0}',
        'td.ln{width:54px;text-align:right;color:#9a9a9a;background:#fafafa}',
        'tr.eq td{background:#fff}',
        'tr.del td{background:#ffecec}',
        'tr.add td{background:#eaffea}',
        'tr.mod td{background:#fff8e1}',
        '.hint{color:#9a9a9a;font-size:11px;margin-top:10px}',
        '</style></head><body>'
      ].join('\n'))
      ..writeln('<h1>Diff report</h1>')
      ..writeln('<div class="meta">${rows.length} rows &middot; $changed changed'
          '${_ignoreCase ? ' &middot; ignore case' : ''}'
          '${_ignoreWhitespace ? ' &middot; ignore whitespace' : ''}</div>')
      ..writeln('<table>');

    for (final r in shown) {
      final cls = switch (r.type) {
        DiffRowType.equal => 'eq',
        DiffRowType.added => 'add',
        DiffRowType.deleted => 'del',
        DiffRowType.modified => 'mod',
      };
      final left = r.leftText == null ? '' : esc(r.leftText!);
      final right = r.rightText == null ? '' : esc(r.rightText!);
      sb.writeln('<tr class="$cls">'
          '<td class="ln">${r.leftLine ?? ''}</td><td>${left.isEmpty ? '&nbsp;' : left}</td>'
          '<td class="ln">${r.rightLine ?? ''}</td><td>${right.isEmpty ? '&nbsp;' : right}</td>'
          '</tr>');
    }
    sb.writeln('</table>');
    if (rows.length > maxRows) {
      sb.writeln('<div class="hint">Only the first $maxRows rows are included '
          '(${rows.length} total).</div>');
    }
    sb.writeln('</body></html>');

    try {
      await FilePicker.saveFile(
          fileName: 'diff-report.html',
          bytes: Uint8List.fromList(utf8.encode(sb.toString())));
      if (mounted) _toast(localizations.copied);
    } catch (e) {
      _toast('${localizations.fail}: $e');
    }
  }

  /// 对两侧文本做静态语法检查。
  ///
  /// 为什么不做行染色：diff 自己已经用 LineDecoration 标了增删改，
  /// 再往上叠一层会互相盖掉。所以结果是列成清单弹出来，点一条跳到原位置。
  Future<void> _checkSyntax() async {
    final chinese = Localizations.localeOf(context).languageCode.startsWith('zh');
    final left = _lintFor(_left.text, chinese);
    final right = _lintFor(_right.text, chinese);
    if (left == null && right == null) {
      FlutterToastr.show(localizations.diffSyntaxUnsupported, context, duration: 2);
      return;
    }
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => DefaultTabController(
        length: 2,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          TabBar(
            labelStyle: const TextStyle(fontSize: 13),
            tabs: [
              Tab(text: '${localizations.diffOriginal} ${left?.diagnostics.length ?? 0}'),
              Tab(text: '${localizations.diffChanged} ${right?.diagnostics.length ?? 0}'),
            ],
          ),
          SizedBox(
            height: 320,
            child: TabBarView(children: [
              _lintList(ctx, left, (d) => _jumpSide(true, d)),
              _lintList(ctx, right, (d) => _jumpSide(false, d)),
            ]),
          ),
        ]),
      ),
    );
  }

  LintReport? _lintFor(String text, bool chinese) {
    final trimmed = text.trimLeft();
    String? key;
    String label = 'Plain Text';
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
      key = 'json';
      label = 'JSON';
    } else if (trimmed.startsWith('<')) {
      key = 'xml';
      label = 'XML';
    }
    if (key == null) return null;
    return CodeLint.check(text, langLabel: label, langKey: key, chinese: chinese);
  }

  void _jumpSide(bool isLeft, LintDiagnostic d) {
    final controller = isLeft ? _left : _right;
    final length = controller.text.length;
    final start = d.start.clamp(0, length);
    final end = (d.start + d.length).clamp(start, length);
    controller.selection = TextSelection(baseOffset: start, extentOffset: end);
    controller.scrollToLine(d.line - 1);
    Navigator.pop(context);
  }

  Widget _lintList(BuildContext ctx, LintReport? report, void Function(LintDiagnostic) onTap) {
    if (report == null) {
      return Center(child: Text(localizations.diffSyntaxUnsupported, style: const TextStyle(fontSize: 12)));
    }
    if (report.diagnostics.isEmpty) {
      return Center(
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          const Icon(Icons.check_circle_outline, size: 15, color: Colors.green),
          const SizedBox(width: 6),
          Text(localizations.editorLintClean, style: const TextStyle(fontSize: 12)),
        ]),
      );
    }
    return ListView.builder(
      itemCount: report.diagnostics.length,
      itemBuilder: (context, i) {
        final d = report.diagnostics[i];
        final color = switch (d.severity) {
          LintSeverity.error => Colors.red,
          LintSeverity.warning => Colors.orange,
          LintSeverity.info => Colors.blueGrey,
        };
        return ListTile(
          dense: true,
          leading: Icon(Icons.circle, size: 10, color: color),
          title: Text('${d.line}:${d.column}  ${d.message}', style: const TextStyle(fontSize: 12)),
          subtitle: d.suggestion == null ? null : Text(d.suggestion!, style: const TextStyle(fontSize: 11)),
          onTap: () => onTap(d),
        );
      },
    );
  }

  Widget _iconBtn(IconData icon, String tooltip, VoidCallback? onTap, {Color? tint}) {
    return ToolActionButton(icon: icon, tooltip: tooltip, onPressed: onTap, selected: tint != null);
  }

  /// 可滑动 / 可展开的快捷输入行（插入到最近触摸的一侧）。
  /// 打开搜索时默认收起（不展开替换行）。
  void _toggleFind(FindController f) {
    if (!f.isActive) f.isReplaceMode = false;
    f.toggleActive();
  }

  Widget _snippetBar() {
    return SnippetBar(
      scope: 'diff',
      defaults: ToolSnippetDefaults.editor,
      onInsert: _insertSnippet,
    );
  }

  void _insertSnippet(String insert) {
    final c = _leftActive ? _left : _right;
    final text = c.text;
    final sel = c.selection;
    if (sel.isValid && !sel.isCollapsed) {
      c.text = text.replaceRange(sel.start, sel.end, insert);
      c.selection = TextSelection.collapsed(offset: sel.start + insert.length);
    } else {
      final offset = sel.isValid ? sel.start : text.length;
      c.text = text.replaceRange(offset, offset, insert);
      c.selection = TextSelection.collapsed(offset: offset + insert.length);
    }
    _onTextChange();
  }

  Widget _wideLayout() {
    return LayoutBuilder(builder: (ctx, c) {
      final w = c.maxWidth;
      // flex 用整数：0.5 → 500/500。夹住是为了不让某一侧被拖到看不见。
      final leftFlex = (_splitRatio * 1000).round().clamp(150, 850);
      return Row(children: [
        Expanded(flex: leftFlex, child: _editor(_left, localizations.diffOriginal, isLeft: true)),
        // 拖动条：视觉 1px，触摸区 9px（手指能按到，又不像分栏手柄那么笨重）。
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onHorizontalDragUpdate: (d) {
            if (w <= 0) return;
            setState(() => _splitRatio = (_splitRatio + d.delta.dx / w).clamp(0.15, 0.85));
          },
          // setDouble 返回 Future<void>，catchError 的 handler 不能返回 null
          // （那样会抛「error handler must return a value of the future's type」）。
          onHorizontalDragEnd: (_) => unawaited(
              SharedPreferencesAsync().setDouble(_splitKey, _splitRatio).catchError((Object _) {})),
          child: MouseRegion(
            cursor: SystemMouseCursors.resizeColumn,
            child: SizedBox(
              width: 9,
              child: Center(
                child: Container(
                  width: 1,
                  color: Theme.of(ctx).dividerColor.withValues(alpha: 0.6),
                ),
              ),
            ),
          ),
        ),
        Expanded(flex: 1000 - leftFlex, child: _editor(_right, localizations.diffChanged, isLeft: false)),
      ]);
    });
  }

  Widget _narrowLayout() {
    return Column(children: [
      Expanded(child: _editor(_left, localizations.diffOriginal, isLeft: true)),
      const Divider(height: 1, thickness: 0.3),
      Expanded(child: _editor(_right, localizations.diffChanged, isLeft: false)),
    ]);
  }

  Widget _editor(CodeForgeController controller, String title, {required bool isLeft}) {
    // 背景/默认文字色跟着配色方案（editorThemeOf 统一处理），语法 token 色仍是 atom-one。
    final editorTheme = editorThemeOf(context);

    // 字符级差异：左边删除（红底白字加粗），右边新增（绿底白字加粗），更醒目。
    final charStyle = isLeft
        ? const TextStyle(backgroundColor: Color(0xF2C62828), color: Colors.white, fontWeight: FontWeight.w600)
        : const TextStyle(backgroundColor: Color(0xF22E7D32), color: Colors.white, fontWeight: FontWeight.w600);
    final matchStyle = MatchHighlightStyle(currentMatchStyle: charStyle, otherMatchStyle: charStyle);

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        child: Row(children: [
          Text(title, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500)),
          const Spacer(),
          IconButton(
            tooltip: localizations.selectFile,
            iconSize: 14,
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
            icon: const Icon(Icons.folder_open),
            onPressed: () => _openFileInto(controller),
          ),
          IconButton(
            tooltip: localizations.paste,
            iconSize: 14,
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
            icon: const Icon(Icons.content_paste),
            onPressed: () => _pasteInto(controller),
          ),
        ]),
      ),
      Expanded(
        child: Container(
          margin: const EdgeInsets.fromLTRB(4, 0, 4, 4),
          decoration: BoxDecoration(border: Border.all(color: Colors.black12)),
          child: Listener(
            onPointerDown: (e) => _onPointerDown(isLeft, e),
            child: CodeForge(
              // CodeForge 的 lineWrap 是 late final，切换得新 key 重建；
              // controller / undoController 在 State 持有，重建不丢文本与撤销栈。
              key: ValueKey('diff-$title-$_wrap-${SmartCompletion.enabled.value}'),
              controller: controller,
              undoController: isLeft ? _leftUndo : _rightUndo,
              lineWrap: _wrap,
              enableGuideLines: false,
              enableLocalSuggestions: SmartCompletion.enabled.value,
              editorTheme: editorTheme,
              textStyle: const TextStyle(fontSize: 14.5),
              matchHighlightStyle: matchStyle,
              findController: isLeft ? _findLeft : _findRight,
              // 长按选词 + 拖把手跨行选择用内核能力；内置的浮动工具条关掉，
              // 改由页面底部 _selectionToolbar() 统一提供（与参考应用的 6 键样式一致）。
              enableMobileContextMenu: false,
              selectionStyle: CodeSelectionStyle(
                cursorColor: Theme.of(context).colorScheme.primary,
                selectionColor: Theme.of(context).colorScheme.primary.withValues(alpha: 0.38),
              ),
              enableMinimap: false,),
          ),
        ),
      ),
    ]);
  }

  /// 对齐视图的行（带缓存）：文本或忽略选项变了才重算。
  /// 对齐行缓存的指纹：内容 + 所有影响比较结果的开关。
  String? _rowsCacheOpts;
  String? _rowsCacheVal;

  /// 上次算指纹时用的两侧文本（对象引用，用来判断「文本有没有变」）。
  ///
  /// 以前这里只在 **选项** 变了时重算指纹，于是「改了文本、开关没动」时
  /// `_rowsCacheKey()` 会返回同一个旧指纹：对齐行缓存、查找命中、可视行缓存
  /// 全都据这个指纹判定「没变」，编辑后的对齐视图就一直显示上一次的内容。
  /// 这里把两侧文本也当成指纹的一部分。
  String? _rowsKeyLeft;
  String? _rowsKeyRight;

  String _rowsCacheKey() {
    final l = _left.text;
    final r = _right.text;
    final opts = '$_ignoreCase|$_ignoreWhitespace|$_ignoreTrailing|$_ignoreBlank|'
        '$_ignoreComments|$_ignoreNumbers|$_ignoreLineText|$_alignByLine|'
        '$_regionBeginText|$_regionEndText|$_pairSimilarityPct|$_ignoredSig|$_ignoreRulesSig';
    // 文本没变时 `==` 命中「同一对象」的快路径（O(1)），所以这里的比较不会变成
    // 每帧一次全文本扫描。
    if (opts == _rowsCacheOpts &&
        _rowsCacheVal != null &&
        l == _rowsKeyLeft &&
        r == _rowsKeyRight) {
      return _rowsCacheVal!;
    }
    _rowsCacheOpts = opts;
    _rowsKeyLeft = l;
    _rowsKeyRight = r;
    _rowsCacheVal = '${identityHashCode(_left)}|${l.length}|${l.hashCode}|'
        '${identityHashCode(_right)}|${r.length}|${r.hashCode}|$opts';
    return _rowsCacheVal!;
  }

  /// 「忽略此行」用的比较键：与当前忽略开关保持一致，
  /// 否则「忽略大小写」开着时忽略 a 行、A 行不生效，很费解。

  String _ignoreKeyOf(String text) {
    var t = text.trimRight();
    if (_ignoreCase) t = t.toLowerCase();
    // 用常量正则：每行都 `RegExp(r'\s+')` 会重新编译一遍模式。
    if (_ignoreWhitespace) t = t.replaceAll(_wsRunRe, '');
    return t;
  }

  /// 把命中忽略集合的差异行按「相等」处理（不参与标红，也不进「仅差异」筛选）。
  DiffRow _applyIgnored(DiffRow r) {
    if (r.type == DiffRowType.equal || r.isFold) return r;
    final l = r.leftText;
    final rt = r.rightText;
    final hit = (l != null && l.trim().isNotEmpty && _ignoredLines.contains(_ignoreKeyOf(l))) ||
        (rt != null && rt.trim().isNotEmpty && _ignoredLines.contains(_ignoreKeyOf(rt)));
    if (!hit) return r;
    return DiffRow(DiffRowType.equal, r.leftLine, l, r.rightLine, rt);
  }

  /// 忽略某一行（按内容）；[row] 这一行本身立即变成「相等」。
  void _ignoreLine(DiffRow row) {
    final keys = <String>{};
    for (final t in <String?>[row.leftText, row.rightText]) {
      if (t != null && t.trim().isNotEmpty) {
        final k = _ignoreKeyOf(t);
        keys.add(k);
        _ignoredSamples[k] = t;
      }
    }
    if (keys.isEmpty) return;
    setState(() {
      _ignoredLines.addAll(keys);
      _ignoredSig = _ignoredLines.join('\u0001');
    });
    _compare();
    _toastText(localizations.diffIgnoredLinesCount(_ignoredLines.length));
  }

  /// 忽略整块（块内所有行的内容一次加进去）。
  ///
  /// 逐行忽略在「一大段日志整体变了」的场景下要长按几十上百次，
  /// 实际想要的就是「这一整块不重要」。
  void _ignoreBlock(DiffBlock b) {
    final keys = <String>{};
    void addLine(String t) {
      if (t.trim().isEmpty) return;
      final k = _ignoreKeyOf(t);
      keys.add(k);
      _ignoredSamples[k] = t;
    }

    for (final ln in b.leftLines) {
      addLine(_left.getLineText(ln));
    }
    for (final ln in b.rightLines) {
      addLine(_right.getLineText(ln));
    }
    if (keys.isEmpty) return;
    setState(() {
      _ignoredLines.addAll(keys);
      _ignoredSig = _ignoredLines.join('\u0001');
    });
    _compare();
    _toastText(localizations.diffIgnoredLinesCount(_ignoredLines.length));
  }

  void _clearIgnoredLines() {
    if (_ignoredLines.isEmpty) return;
    setState(() {
      _ignoredLines.clear();
      _ignoredSamples.clear();
      _ignoredSig = '';
    });
    _compare();
  }

  List<DiffRow> _alignedRows() {
    final key = _rowsCacheKey();
    if (key == _alignedRowsKey) return _alignedRowsCache;
    _alignedRowsKey = key;
    final reuse = _lastDiffs;
    final List<DiffRow> raw;
    if (reuse != null && key == _lastDiffsKey) {
      // 本轮的 diffs 已经算过（装饰用），直接拼行，省一次 LCS。
      raw = alignedRowsFromDiffs(reuse,
          ignoreCase: _ignoreCase,
          ignoreWhitespace: _ignoreWhitespace,
          ignoreTrailingWhitespace: _ignoreTrailing,
          pairSimilarity: _pairSimilarityPct * 10,
          ignoreNumbers: _ignoreNumbers);
    } else {
      raw = alignedDiffRows(_left.text, _right.text,
          ignoreCase: _ignoreCase,
          ignoreWhitespace: _ignoreWhitespace,
          ignoreTrailingWhitespace: _ignoreTrailing,
          ignoreBlankLines: _ignoreBlank,
          ignoreComments: _ignoreComments,
          ignoreLinePattern: _ignoreRulesRe,
          ignoreRegionBegin: _regionBeginRe,
          ignoreRegionEnd: _regionEndRe,
          pairSimilarity: _pairSimilarityPct * 10,
          alignByLine: _alignByLine,
          ignoreNumbers: _ignoreNumbers);
    }
    // 「忽略此行」：命中的差异行按相等渲染（只影响展示，不动引擎结果）。
    _alignedRowsCache = _ignoredLines.isEmpty ? raw : raw.map(_applyIgnored).toList();
    return _alignedRowsCache;
  }

  /// 当前差异块在「对齐行列表」里的行号（找不到返回 -1）。
  int _currentRowIndex(List<DiffRow> rows) {
    if (_navIndex < 0 || _navIndex >= _blocks.length) return -1;
    final b = _blocks[_navIndex];
    final wantLeft = b.leftStart + 1;
    final wantRight = b.rightStart + 1;
    for (var i = 0; i < rows.length; i++) {
      if (rows[i].leftLine == wantLeft || rows[i].rightLine == wantRight) return i;
    }
    return -1;
  }

  double get _rowHeight => (_fontSize * 1.65).clamp(19.0, 40.0);

  /// 对齐并排视图：左右各一栏（行号 + 文本），两栏纵向滚动联动、
  /// 横向各自滚动、双指缩放统一字号。
  /// 首次出现多处差异时提示一句「左右滑可切换」。
  ///
  /// 手势这种东西不写出来没人会去试 —— 而「跳到下一处」是对比页里最常用的动作，
  /// 最省手的那个入口（滑）恰好是最不容易被发现的。只提示一次。
  Future<void> _maybeShowSwipeHint(int blockCount) async {
    if (_swipeHintDone) return;
    _swipeHintDone = true;
    if (blockCount < 2) return;
    final sp = SharedPreferencesAsync();
    try {
      if (await sp.getBool(_swipeHintKey) == true) return;
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(localizations.diffSwipeHint),
        duration: const Duration(seconds: 5),
      ));
      await sp.setBool(_swipeHintKey, true);
    } catch (_) {
      // 读不到偏好就算了，提示不是核心功能。
    }
  }

  /// 左右滑切换差异块。
  ///
  /// 手机上「上一处 / 下一处」只有顶部按钮和右下角那对悬浮箭头，单手举着手机时
  /// 拇指够不太到；左右滑是这类 app 的通用手势（上下滚正文、左右翻差异）。
  /// 只认「快速滑动」（primaryVelocity 过阈值）：慢速拖动交给中缝 / 手势缩放，
  /// 长按选词也不会被误判成翻页。
  Widget _swipeNav(Widget child) {
    if (_blocks.length < 2) return child;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragEnd: (d) {
        final v = d.primaryVelocity ?? 0;
        if (v < -250) {
          _navigate(1); // 左滑 → 下一处
        } else if (v > 250) {
          _navigate(-1); // 右滑 → 上一处
        }
      },
      child: child,
    );
  }

  Widget _alignedView() {
    final rows = _visibleRows(_alignedRows());
    if (rows.isEmpty) {
      // 两种「空」语义完全不同：真的没差异 vs 有差异但被筛选掉了。
      // 后者若也显示「没有差异」，用户会以为两份文件一样 —— 这是会误导判断的。
      final filtered = _blocks.isNotEmpty;
      if (!filtered) {
        // 「两边一样」时也要让用户看得出内容已经加载了 —— 只给一句
        // 「No differences」会让人怀疑是不是没读到文件。
        final lines = _left.lineCount > _right.lineCount ? _left.lineCount : _right.lineCount;
        return Center(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(localizations.diffNoDifference, style: TextStyle(color: Colors.grey[600])),
            if (lines > 0)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  localizations.diffIdenticalHint(lines),
                  style: TextStyle(color: Colors.grey[500], fontSize: 12),
                ),
              ),
          ]),
        );
      }
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(localizations.diffFilteredEmpty,
                textAlign: TextAlign.center, style: TextStyle(color: Colors.grey[700], height: 1.4)),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              icon: const Icon(Icons.filter_alt_off, size: 18),
              label: Text(localizations.clear),
              onPressed: () => setState(() {
                _onlyDiff = false;
                _typeFilter = null;
                _focusBlock = null;
                _expandedFolds.clear();
              }),
            ),
          ]),
        ),
      );
    }
    if (_unified) return _unifiedView(rows);
    _ensureWidths(rows);
    final current = _currentRowIndex(rows);
    final divider = Theme.of(context).dividerColor.withValues(alpha: 0.35);
    // 左右两栏宽度可拖（对标 WinMerge / Beyond Compare 的中缝拖动）：
    // 手机竖屏各占一半最省地方，但横屏、平板上常常是「一边只看行号、另一边看长行」，
    // 固定 50/50 会浪费；中缝双击复位。
    // 对齐视图也支持拖中缝：和源码视图共用同一个比例（都是「左栏占多少」），
    // 用户拖过一次，两个视图都记住。
    final leftFlex = (_splitRatio * 1000).round().clamp(150, 850);
    final body = _swipeNav(Row(children: [
      Expanded(flex: leftFlex, child: _alignedPane(rows, current, left: true)),
      _splitHandle(divider),
      Expanded(
          flex: 1000 - leftFlex, child: _alignedPane(rows, current, left: false)),
      _densityBar(rows),
      // 三栏：只有大屏（≥1080dp）且用户在视图菜单里开了才出现 —— 手机上塞
      // 第三栏等于把两栏各挤掉三分之一，长行都没法读了。
      if (_threePaneActive) _threePaneSide(),
    ]));
    // 悬浮的「上一处 / 下一处」：滚下去之后顶部工具栏看不见了，
    // 手机上想跳到下一处还得先滚回顶部，很别扭（对标 VS Code diff 的右上角那对箭头）。
    if (_blocks.length < 2) return body;
    return Stack(children: [
      Positioned.fill(child: body),
      Positioned(
        right: 10,
        bottom: 10,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          _navFab(Icons.keyboard_arrow_up, () => _navigate(-1), localizations.editorLintPrev,
              onLongPress: () {
            if (_blocks.isEmpty) return;
            _navIndex = _blocks.length;
            _navigate(-1);
          }),
          const SizedBox(height: 6),
          _navFab(Icons.keyboard_arrow_down, () => _navigate(1), localizations.editorLintNext,
              onLongPress: () {
            if (_blocks.isEmpty) return;
            _navIndex = -1;
            _navigate(1);
          }),
        ]),
      ),
    ]);
  }

  /// 对齐视图两栏之间的可拖动中缝（视觉 1px、触摸区 9px，和源码视图手感一致）。
  Widget _splitHandle(Color divider) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onHorizontalDragUpdate: (d) {
        final w = MediaQuery.sizeOf(context).width;
        if (w <= 0) return;
        setState(() =>
            _splitRatio = (_splitRatio + d.delta.dx / w).clamp(0.15, 0.85));
      },
      onHorizontalDragEnd: (_) => unawaited(
          SharedPreferencesAsync().setDouble(_splitKey, _splitRatio).catchError((Object _) {})),
      // 双击复位：拖歪了不用一点点拖回来。
      onDoubleTap: () {
        setState(() => _splitRatio = 0.5);
        unawaited(SharedPreferencesAsync()
            .setDouble(_splitKey, 0.5)
            .catchError((Object _) {}));
      },
      child: Container(
        width: 9,
        color: Colors.transparent,
        alignment: Alignment.center,
        child: Container(width: 1, color: divider),
      ),
    );
  }

  /// 差异导航悬浮按钮。
  ///
  /// 长按直接跳到首处 / 末处 —— 几百处差异时一处处点太慢。
  Widget _navFab(IconData icon, VoidCallback onTap, String tooltip,
      {VoidCallback? onLongPress}) {
    final color = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: color.primary.withValues(alpha: 0.9),
        shape: const CircleBorder(),
        elevation: 3,
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          onLongPress: onLongPress,
          child: Padding(
            padding: const EdgeInsets.all(6),
            child: Icon(icon, size: 20, color: color.onPrimary),
          ),
        ),
      ),
    );
  }

  /// 把剪贴板内容贴进某一侧（手机上「复制一段 → 直接比」比选文件快得多）。
  Future<void> _pasteInto(CodeForgeController target) async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text ?? '';
      if (text.isEmpty) {
        _toastText(localizations.editorClipboardEmpty);
        return;
      }
      target.text = text;
      if (!mounted) return;
      setState(() {
        // 粘贴进来的内容不再对应原来那个文件名。
        if (identical(target, _left)) {
          _leftName = '';
          _leftPath = '';
        } else {
          _rightName = '';
          _rightPath = '';
        }
        _navIndex = -1;
      });
      _compare();
    } catch (e) {
      _toastText('${localizations.fail}: $e');
    }
  }

  /// 统一视图：单栏上下排，删除行标 -、新增行标 +，修改拆成「- 旧 / + 新」两行。
  ///
  /// 手机竖屏上两栏各占一半宽度，长行基本读不了；git 那种单栏反而更清楚。
  Widget _unifiedView(List<DiffRow> rows) {
    final lines = <_UnifiedLine>[];
    for (var i = 0; i < rows.length; i++) {
      final r = rows[i];
      switch (r.type) {
        case DiffRowType.equal:
          lines.add(_UnifiedLine('  ', r.leftLine, r.rightLine,
              r.leftText ?? '', r.type, i,
              foldFrom: r.isFold ? r.foldFrom : null));
        case DiffRowType.deleted:
          lines.add(_UnifiedLine(
              '- ', r.leftLine, null, r.leftText ?? '', r.type, i));
        case DiffRowType.added:
          lines.add(_UnifiedLine(
              '+ ', null, r.rightLine, r.rightText ?? '', r.type, i));
        case DiffRowType.modified:
          // 不在 build 里为整表逐行算字符级 diff（大文件首帧会卡）；
          // 只记下配对行原文，等可见行真正渲染时再懒算（结果走 _charDiffCache）。
          lines.add(_UnifiedLine('- ', r.leftLine, null, r.leftText ?? '',
              DiffRowType.deleted, i,
              pairText: r.rightText ?? ''));
          lines.add(_UnifiedLine('+ ', null, r.rightLine, r.rightText ?? '',
              DiffRowType.added, i,
              pairText: r.leftText ?? ''));
      }
    }
    final list = ListView.builder(
      // 复用左栏的滚动控制器：两种视图互斥，同一时刻只有一个挂在树上，
      // 这样「跳到某处差异 / 跳到命中」在统一视图里也能滚到位。
      controller: _leftV,
      itemExtent: _wrap ? null : _rowHeight,
      itemCount: lines.length,
      itemBuilder: (context, i) => _unifiedLine(lines[i]),
      padding: EdgeInsets.zero,
    );
    // 不换行时给横向滚动：代码里长行很常见（base64、压缩过的一行 JSON），
    // 以前统一视图遇到长行只能省略号截断，想看后半段得切回并排视图。
    final Widget pane;
    if (_wrap) {
      pane = list;
    } else {
      final screen = MediaQuery.sizeOf(context).width;
      final content = _unifiedContentWidth();
      pane = SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        controller: _unifiedH,
        child: SizedBox(width: content > screen ? content : screen, child: list),
      );
    }
    // 统一视图也挂上右侧密度条与悬浮上下箭头：大文件里靠滚动条找不到差异，
    // 之前只有并排视图有，切到统一视图就「导航能力突然没了」。
    final body = _swipeNav(Row(children: [
      Expanded(child: pane),
      _densityBar(rows),
    ]));
    if (_blocks.length < 2) return body;
    return Stack(children: [
      Positioned.fill(child: body),
      Positioned(
        right: 10,
        bottom: 10,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          _navFab(Icons.keyboard_arrow_up, () => _navigate(-1), localizations.editorLintPrev,
              onLongPress: () {
            if (_blocks.isEmpty) return;
            _navIndex = _blocks.length;
            _navigate(-1);
          }),
          const SizedBox(height: 6),
          _navFab(Icons.keyboard_arrow_down, () => _navigate(1), localizations.editorLintNext,
              onLongPress: () {
            if (_blocks.isEmpty) return;
            _navIndex = -1;
            _navigate(1);
          }),
        ]),
      ),
    ]);
  }

  /// 统一视图的行号格：窄屏收窄，底色比代码区稍暗一点，形成「行号列」的视觉分隔。
  Widget _unifiedGutter(int? n) {
    final narrow = MediaQuery.sizeOf(context).width < 420;
    final w = narrow ? 26.0 : 34.0;
    final isDark = Theme.brightnessOf(context) == Brightness.dark;
    return Container(
      width: w,
      color: (isDark ? Colors.white : Colors.black)
          .withValues(alpha: isDark ? 0.035 : 0.028),
      alignment: Alignment.centerRight,
      padding: const EdgeInsets.only(right: 5),
      child: Text(
        n?.toString() ?? '',
        maxLines: 1,
        style: TextStyle(
          fontSize: _fontSize - 2.5,
          color: Colors.grey[600],
          height: 1.0,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
  }

  String? _unifiedWKey;
  double _unifiedW = 0;

  /// 统一视图的内容宽度（不换行时才用）。按**全量**对齐行估算而不是当前可见行 ——
  /// 筛选/折叠会让可见集反复变化，跟着它算等于每次切换都重扫一遍全文；
  /// 算宽了只是多出一截可滚区域，没有任何副作用。
  double _unifiedContentWidth() {
    final key = '$_alignedRowsKey|${_fontSize.toStringAsFixed(2)}|$_tabWidth'
        '|$_showSpace|$_syntax|${_diffLang ?? ''}';
    if (key == _unifiedWKey) return _unifiedW;
    final rows = _alignedRows();
    final syntax = _syntaxActive;
    var maxUnits = 0;
    for (final r in rows) {
      final a = _displayUnits(
          syntax ? (r.leftText ?? '') : _renderText(r.leftText ?? ''));
      final b = _displayUnits(
          syntax ? (r.rightText ?? '') : _renderText(r.rightText ?? ''));
      if (a > maxUnits) maxUnits = a;
      if (b > maxUnits) maxUnits = b;
    }
    final narrow = MediaQuery.sizeOf(context).width < 420;
    final gutter = narrow ? 52.0 : 68.0;
    _unifiedW = gutter + 14 + maxUnits * _fontSize * 0.62 + 20;
    _unifiedWKey = key;
    return _unifiedW;
  }

  Widget _unifiedLine(_UnifiedLine l) {
    final isDark = Theme.brightnessOf(context) == Brightness.dark;
    Color? bg;
    switch (l.type) {
      case DiffRowType.added:
        bg = Colors.green.withValues(alpha: isDark ? 0.20 : 0.14);
      case DiffRowType.deleted:
        bg = Colors.red.withValues(alpha: isDark ? 0.22 : 0.13);
      case DiffRowType.modified:
      case DiffRowType.equal:
        bg = null;
    }
    final signColor = switch (l.type) {
      DiffRowType.added => Colors.green.shade600,
      DiffRowType.deleted => Colors.red.shade600,
      _ => Colors.grey,
    };
    final raw = l.text;
    final text = _renderText(raw);
    // 懒算字符级差异：只有真正要渲染的行才计算（并进缓存），build 不再做全表计算
    List<({int start, int end})>? ranges = l.ranges;
    if (ranges == null && _wordDiff && l.pairText != null) {
      final cd = l.type == DiffRowType.deleted
          ? _charDiffOf(raw, l.pairText!)
          : _charDiffOf(l.pairText!, raw);
      ranges = l.type == DiffRowType.deleted ? cd?.leftRanges : cd?.rightRanges;
    }
    final foldFrom = l.foldFrom;
    final body = Container(
      color: bg,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // 双行号（左旧 / 右新）：只有一边有号，另一侧留空 —— 和 GitHub 的
          // unified diff 一致，扫一眼就知道这行是「原来有」「现在才有」还是都没变。
          _unifiedGutter(l.leftNum),
          _unifiedGutter(l.rightNum),
          SizedBox(
            width: 14,
            child: Text(l.sign,
                maxLines: 1,
                style: TextStyle(
                    fontSize: _fontSize, color: signColor, fontFamily: 'monospace', height: 1.0)),
          ),
          Expanded(
            child: _findQuery.isEmpty
                ? (ranges != null && ranges.isNotEmpty && _tabWidth == 0
                    ? Text.rich(
                        _spansWithBg(
                            text,
                            TextStyle(
                                fontSize: _fontSize,
                                fontFamily: 'monospace',
                                height: 1.0),
                            ranges,
                            l.type == DiffRowType.added
                                ? Colors.green.withValues(alpha: isDark ? 0.30 : 0.22)
                                : Colors.red.withValues(alpha: isDark ? 0.34 : 0.26)),
                        maxLines: _wrap ? null : 1,
                        softWrap: _wrap,
                        overflow:
                            _wrap ? TextOverflow.clip : TextOverflow.ellipsis)
                    : Text(text,
                        maxLines: _wrap ? null : 1,
                        softWrap: _wrap,
                        overflow:
                            _wrap ? TextOverflow.clip : TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: _fontSize,
                            fontFamily: 'monospace',
                            height: 1.0)))
                : Text.rich(
                    _highlightSpan(text,
                        TextStyle(
                            fontSize: _fontSize,
                            fontFamily: 'monospace',
                            height: 1.0),
                        l.srcRow),
                    maxLines: _wrap ? null : 1,
                    // 不换行时不省略：外层已经可以横向滚动，省略反而看不到后半段
                    softWrap: _wrap,
                    overflow: TextOverflow.clip),
          ),
        ],
      ),
    );
    if (foldFrom != null) {
      // 「⋯ N 行未变」的占位行：点一下展开这一段（对齐视图能点，统一视图以前不能）。
      return InkWell(
        onTap: () => _toggleFold(foldFrom),
        child: body,
      );
    }
    if (l.type == DiffRowType.equal) return body;
    // 统一视图的差异行长按：与并排视图同一套操作（忽略此行 / 用左 / 用右 / 复制块）。
    // 以前只有并排视图能长按，切到统一视图这些操作就「消失」了。
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onLongPress: () {
        final rows = _visibleRows(_alignedRows());
        if (l.srcRow < 0 || l.srcRow >= rows.length) return;
        _showRowBlockMenu(rows[l.srcRow]);
      },
      child: body,
    );
  }

  /// 同步横向滚动：把 src 的偏移镜像到 dst（`_syncingH` 防回路）。
  void _syncHorizontal(ScrollController src, ScrollController dst) {
    if (!_syncH || _syncingH || !src.hasClients || !dst.hasClients) return;
    final max = dst.position.maxScrollExtent;
    if (max <= 0) return;
    final target = src.offset.clamp(0.0, max);
    if ((dst.offset - target).abs() < 0.5) return;
    _syncingH = true;
    try {
      dst.jumpTo(target);
    } catch (_) {
      // 目标栏正在重新布局（maxScrollExtent 还在变），跳过这一帧即可。
    } finally {
      _syncingH = false;
    }
  }

  /// 打开三方合并：预填当前左右内容（左=基线、右=我的），返回的合并结果
  /// 可以选择直接替换右栏，省掉「保存到文件再打开」。
  /// 读存档里的基线文本（没有就返回 null）。三路合并与「与基线对比」共用。
  Future<String?> _baselineText() async {
    try {
      final raw = await KvFileStore.read(_baselineKey);
      if (raw == null || raw.isEmpty) return null;
      final m = jsonDecode(raw) as Map<String, dynamic>;
      final t = (m['text'] as String?) ?? '';
      return t.isEmpty ? null : t;
    } catch (_) {
      return null;
    }
  }

  Future<void> _openThreeWayMerge() async {
    // 存过基线时用基线当「共同祖先」：这才是三路合并的语义
    // （基线 = 原始版本，左/右 = 两份各自改动）。没有基线才退回「左 = 基线」。
    final baseline = await _baselineText();
    if (!mounted) return;
    final merged = await Navigator.of(context).push<String>(MaterialPageRoute(
      builder: (_) => ThreeWayMergePage(
        initialBase: baseline ?? _left.text,
        initialMine: _right.text,
      ),
    ));
    if (!mounted || merged == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        content: Text(localizations.mergeReplaceRight),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(localizations.cancel)),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(localizations.confirm)),
        ],
      ),
    );
    if (!mounted || ok != true) return;
    _right.text = merged;
    _compare();
    _toast(localizations.diffApplied);
  }

  /// 差异列表（WinMerge 的 diff 列表 / Meld 的侧栏）：全部差异一次列出来，
  /// 点一条就直接跳到那块并把光标放过去。
  /// 合并结果（2-way merge）：逐块决定用左还是用右，拼出**第三份**文本。
  ///
  /// 之前只有「全部接受」「单块应用」，那是把一侧改写成另一侧；这里给一个输出口：
  /// 生成后可以写回右栏、复制、或导出成文件——改代码时通常要的就是「合并后的那份」。
  String _buildMergedText(Map<int, bool> choice, int strategy) {
    // 空文本拆出来是 ['']（一个空行），会让合并结果凭空多一个换行
    List<String> lines(String t) =>
        t.isEmpty ? const <String>[] : t.split('\n');
    return mergeTwoWay(
      leftLines: lines(_left.text),
      rightLines: lines(_right.text),
      blocks: _blocks,
      useRight: (bi) =>
          strategy == 0 ? true : (strategy == 1 ? false : (choice[bi] ?? true)),
    );
  }

  /// 把合并结果直接写回**右侧那个文件的路径**（不是编辑器缓冲区）。
  ///
  /// 「另存为」是给新文件用的；这里省掉选路径那一步 —— 三个版本合并完，
  /// 想让磁盘上那份也跟上，是最自然的收尾动作。
  Future<void> _writeToRightFile(String text) async {
    final path = _rightPath;
    if (path.isEmpty) return;
    final name = _rightName.isEmpty
        ? path.split(_kPathSepRe).last
        : _rightName;
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text(localizations.diffMergeSaveToFile),
        content: Text(localizations.diffMergeSaveToFileAsk(name)),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: Text(localizations.cancel)),
          FilledButton(
              onPressed: () => Navigator.pop(d, true),
              child: Text(localizations.confirm)),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await File(path).writeAsString(text);
      if (!mounted) return;
      _toastText(localizations.diffMergedSaved(name));
    } catch (e) {
      if (!mounted) return;
      _toastText('${localizations.fail}: $e');
    }
  }

  Future<void> _showMergeResult() async {
    if (_blocks.isEmpty) {
      _toastText(localizations.diffNoDifference);
      return;
    }
    if (_left.text.length + _right.text.length > 4000000) {
      _toastText(localizations.diffMergeTooLarge);
      return;
    }
    if (_mergeChoice.length != _blocks.length) {
      // 块数量变了（重新比较过）：旧的选择已经没有对应关系
      _mergeChoice.clear();
    }
    var strategy = _mergeStrategy;
    var merged = _buildMergedText(_mergeChoice, strategy);

    String rebuild(int s) {
      strategy = s;
      return _buildMergedText(_mergeChoice, s);
    }

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          final theme = Theme.of(ctx);
          Widget chip(String label, int value) => Padding(
                padding: const EdgeInsets.only(right: 6),
                child: ChoiceChip(
                  label: Text(label, style: const TextStyle(fontSize: 12)),
                  selected: strategy == value,
                  onSelected: (_) => setSheet(() => merged = rebuild(value)),
                ),
              );
          return SizedBox(
            height: MediaQuery.of(ctx).size.height * 0.88,
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 0, 14, 4),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(localizations.diffMerge,
                            style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: theme.colorScheme.onSurface)),
                      ),
                      Text('${_blocks.length}',
                          style: TextStyle(
                              fontSize: 11,
                              color: theme.colorScheme.onSurfaceVariant)),
                      // 右侧是从文件打开的：给一个「直接覆盖那个文件」的快捷入口。
                      if (_rightPath.isNotEmpty)
                        IconButton(
                          tooltip: localizations.diffMergeSaveToFile,
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(),
                          icon: const Icon(Icons.save, size: 18),
                          onPressed: () => _writeToRightFile(merged),
                        ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  child: Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      chip(localizations.diffMergeAllRight, 0),
                      chip(localizations.diffMergeAllLeft, 1),
                      chip(localizations.diffMergeCustom, 2),
                    ],
                  ),
                ),
                if (strategy == 2)
                  SizedBox(
                    height: 132,
                    child: ListView.builder(
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      itemCount: _blocks.length,
                      itemBuilder: (_, i) {
                        final b = _blocks[i];
                        final useRight = _mergeChoice[i] ?? true;
                        return InkWell(
                          onTap: () => setSheet(() {
                            _mergeChoice[i] = !useRight;
                            merged = rebuild(2);
                          }),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 5),
                            child: Row(
                              children: [
                                Text('#${i + 1}',
                                    style: TextStyle(
                                        fontSize: 11,
                                        color: theme.colorScheme.onSurfaceVariant)),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    'L${b.leftStart + 1} ↔ R${b.rightStart + 1}',
                                    style: const TextStyle(
                                        fontSize: 11.5,
                                        fontFamily: 'monospace'),
                                  ),
                                ),
                                _sidePill(
                                    theme,
                                    localizations.diffMergeUseLeftShort,
                                    !useRight),
                                const SizedBox(width: 4),
                                _sidePill(
                                    theme,
                                    localizations.diffMergeUseRightShort,
                                    useRight),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                const Divider(height: 8),
                Expanded(
                  child: Container(
                    width: double.infinity,
                    margin: const EdgeInsets.symmetric(horizontal: 12),
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainerHighest
                          .withValues(alpha: 0.4),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: SingleChildScrollView(
                      child: SelectableText(
                        merged.length > 20000
                            ? '${merged.substring(0, 20000)}\n…'
                            : merged,
                        style: TextStyle(
                            fontSize: _fontSize - 1, fontFamily: 'monospace'),
                        contextMenuBuilder: ui_cm.contextMenu,
                        ),
                    ),
                  ),
                ),
                SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                    child: Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () async {
                              await Clipboard.setData(
                                  ClipboardData(text: merged));
                              if (!mounted) return;
                              _toastText(localizations.copied);
                            },
                            icon: const Icon(Icons.copy, size: 16),
                            label: Text(localizations.copy,
                                style: const TextStyle(fontSize: 12)),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () async {
                              try {
                                await FilePicker.saveFile(
                                    fileName: 'merged.txt',
                                    bytes: utf8.encode(merged));
                                if (!mounted) return;
                                _toastText(localizations.diffReportSaved);
                              } catch (e) {
                                _toastText('$e');
                              }
                            },
                            icon: const Icon(Icons.save_alt, size: 16),
                            label: Text(localizations.save,
                                style: const TextStyle(fontSize: 12)),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: FilledButton.icon(
                            onPressed: () {
                              _right.text = merged;
                              _mergeStrategy = strategy;
                              Navigator.pop(ctx);
                              _compare();
                              _toastText(localizations.diffMergeApplied);
                            },
                            icon: const Icon(Icons.arrow_forward, size: 16),
                            label: Text(localizations.diffMergeToRight,
                                style: const TextStyle(fontSize: 12)),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
    _mergeStrategy = strategy;
  }

  Widget _sidePill(ThemeData theme, String label, bool active) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: active
            ? theme.colorScheme.primary.withValues(alpha: 0.16)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
            color: active ? theme.colorScheme.primary : theme.dividerColor,
            width: 0.8),
      ),
      child: Text(label,
          style: TextStyle(
              fontSize: 10.5,
              color: active
                  ? theme.colorScheme.primary
                  : theme.colorScheme.onSurfaceVariant)),
    );
  }

  /// 「忽略行顺序」：只看两侧各自多出哪几行，不关心它们排在第几位。
  ///
  /// 比词表、白名单、忽略域名、依赖列表时最有用 —— 有人重排了一下顺序，
  /// 常规 diff 会从第一个移动处开始整段标红，看不出真正多了什么。
  void _showOrderAgnostic() {
    final leftLines = _linesOfLeft();
    final rightLines = _linesOfRight();
    if (leftLines.isEmpty && rightLines.isEmpty) {
      _toastText(localizations.diffSelectFirst);
      return;
    }
    final r = diffAsMultiset(leftLines, rightLines,
        ignoreCase: _ignoreCase, ignoreWhitespace: _ignoreWhitespace);
    final loc = localizations;
    final theme = Theme.of(context);

    String buildText() {
      final buf = StringBuffer();
      for (final h in r.onlyLeft) {
        buf.writeln('- ${h.text}');
      }
      for (final h in r.onlyRight) {
        buf.writeln('+ ${h.text}');
      }
      return buf.toString();
    }

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.7,
        maxChildSize: 0.95,
        builder: (ctx, scroll) {
          final items = <Widget>[];
          void section(
              String title, List<({int line, String text})> rows, Color color, String sign) {
            if (rows.isEmpty) return;
            items.add(Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
              child: Text('$title (${rows.length})',
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: color)),
            ));
            for (final h in rows) {
              items.add(Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    SizedBox(
                      width: 50,
                      child: Text('${h.line + 1}',
                          style: TextStyle(
                              fontSize: 11,
                              fontFamily: 'monospace',
                              color: theme.colorScheme.onSurfaceVariant)),
                    ),
                    Text(sign,
                        style: TextStyle(
                            fontSize: 12, fontFamily: 'monospace', color: color, fontWeight: FontWeight.bold)),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        h.text.trim().isEmpty ? '(blank)' : h.text,
                        style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ));
            }
          }

          // 两段列表：先「只在左侧」（删除），再「只在右侧」（新增）。
          // section 早就写好了却一直没人调用 —— 结果这个弹窗除标题外整片空白，
          // 用户以为「没差异」，其实差异都在 items 里没渲染出来。
          section(loc.diffOnlyLeft, r.onlyLeft, Colors.red, '-');
          section(loc.diffOnlyRight, r.onlyRight, Colors.green, '+');

          return Column(children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 8, 0),
              child: Row(children: <Widget>[
                Expanded(
                  child: Text(loc.diffOrderAgnostic,
                      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                ),
                IconButton(
                  tooltip: loc.copied,
                  icon: const Icon(Icons.copy_all, size: 19),
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: buildText()));
                    _toastText(loc.copied);
                  },
                ),
                IconButton(
                  tooltip: loc.cancel,
                  icon: const Icon(Icons.close, size: 19),
                  onPressed: () => Navigator.of(ctx).pop(),
                ),
              ]),
            ),
            if (r.isEmpty)
              Padding(
                padding: const EdgeInsets.all(24),
                child: Text(loc.diffOrderIdentical, style: const TextStyle(fontSize: 13)),
              )
            else
              Expanded(
                child: ListView.builder(
                  controller: scroll,
                  itemCount: items.length,
                  itemBuilder: (c, i) => items[i],
                ),
              ),
          ]);
        },
      ),
    );
  }

  void _showDiffList() {
    if (_blocks.isEmpty) {
      _toastText(localizations.diffNoDifference);
      return;
    }
    final queryCtrl = TextEditingController(text: _listQuery);
    queryCtrl.selection = TextSelection.collapsed(offset: _listQuery.length);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) {
        return StatefulBuilder(builder: (ctx, setSheet) {
        final theme = Theme.of(ctx);
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.55,
          minChildSize: 0.25,
          maxChildSize: 0.9,
          builder: (ctx, scroll) => Column(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 8, 6),
              child: Row(children: [
                Text('${localizations.diffList}  (${_blocks.length})',
                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                const SizedBox(width: 8),
                // 两侧各多少行：一路翻差异时，能顺便看出「这份文件到底改了多大的量」。
                Text(
                    localizations.diffLineCounts(
                        '${_left.lineCount}', '${_right.lineCount}'),
                    style: TextStyle(
                        fontSize: 11,
                        color: theme.colorScheme.onSurfaceVariant)),
                if (_reviewed.isNotEmpty)
                  Text(
                      localizations.diffReviewedCount(
                          '${_reviewed.length}', '${_blocks.length}'),
                      style: TextStyle(
                          fontSize: 11, color: theme.colorScheme.primary)),
                const Spacer(),
                IconButton(
                  tooltip: localizations.diffNextUnreviewed,
                  icon: const Icon(Icons.skip_next, size: 18),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                  onPressed: () {
                    final next = _firstUnreviewed();
                    if (next < 0) {
                      _toastText(localizations.diffAllReviewed);
                      return;
                    }
                    Navigator.of(ctx).pop();
                    _jumpToBlock(next);
                  },
                ),
                if (_reviewed.isNotEmpty)
                  IconButton(
                    tooltip: localizations.diffReviewedReset,
                    icon: const Icon(Icons.restart_alt, size: 18),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                    onPressed: () => setSheet(() => _reviewed.clear()),
                  ),
                IconButton(
                  icon: const Icon(Icons.close, size: 18),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                  onPressed: () => Navigator.of(ctx).pop(),
                ),
              ]),
            ),
            // 类型筛选：几十处差异混在一起时，「只看新增 / 只看搬家」比一行行读快得多。
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 0, 10, 6),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(children: <Widget>[
                  for (final (id, label) in <(String, String)>[
                    ('', localizations.diffFilterAll),
                    ('added', localizations.diffAdded),
                    ('deleted', localizations.diffDeleted),
                    ('modified', localizations.diffModified),
                    ('moved', localizations.diffMoved),
                    ('unseen', localizations.diffFilterUnseen),
                  ])
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: FilterChip(
                        label: Text(label, style: const TextStyle(fontSize: 11)),
                        selected: _listFilter == id,
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        onSelected: (_) => setSheet(() => _listFilter = id),
                      ),
                    ),
                ]),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 0, 10, 6),
              child: TextField(
                controller: queryCtrl,
                style: const TextStyle(fontSize: 12.5),
                decoration: InputDecoration(
                  isDense: true,
                  prefixIcon: const Icon(Icons.search, size: 17),
                  hintText: localizations.diffListSearchHint,
                  hintStyle: const TextStyle(fontSize: 12),
                  contentPadding: const EdgeInsets.symmetric(vertical: 8),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                ),
                onChanged: (v) => setSheet(() => _listQuery = v),
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: Builder(builder: (ctx) {
                final order = _filteredBlockIndexes();
                if (order.isEmpty) {
                  return Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(localizations.diffFilterEmpty,
                        style: const TextStyle(fontSize: 13)),
                  );
                }
                return ListView.separated(
                controller: scroll,
                itemCount: order.length,
                separatorBuilder: (_, __) => const Divider(height: 1),
                itemBuilder: (_, pos) {
                  final i = order[pos];
                  final b = _blocks[i];
                  // 与长按菜单同一套口径（含「↕ 搬家」标记），别在这里再写一份。
                  final parts = _blockSummary(b, index: i);
                  final seen = _reviewed.contains(i);
                  return ListTile(
                    dense: true,
                    visualDensity: VisualDensity.compact,
                    minLeadingWidth: 52,
                    leading: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text('${i + 1}',
                            style: TextStyle(
                                fontSize: 11,
                                color: theme.colorScheme.onSurfaceVariant)),
                        const SizedBox(width: 6),
                        // 勾一下表示「这块看过了」：大 diff 分几次看的时候，
                        // 回来能知道看到哪儿了。只存内存，换内容就清空。
                        InkWell(
                          borderRadius: BorderRadius.circular(12),
                          onTap: () => setSheet(() {
                            if (!_reviewed.remove(i)) _reviewed.add(i);
                          }),
                          child: Icon(
                            seen
                                ? Icons.check_circle
                                : Icons.radio_button_unchecked,
                            size: 17,
                            color: seen
                                ? theme.colorScheme.primary
                                : theme.colorScheme.outline,
                          ),
                        ),
                      ],
                    ),
                    title: Text(
                      'L${b.leftStart + 1} ↔ R${b.rightStart + 1}   $parts'
                      '${_blockCharDelta(b)}',
                      style: const TextStyle(fontSize: 12.5, fontFamily: 'monospace'),
                    ),
                    subtitle: _blockPreview(b),
                    onTap: () {
                      Navigator.of(ctx).pop();
                      _jumpToBlock(i);
                    },
                  );
                },
                );
              }),
            ),
          ]),
        );
        });
      },
      // 关闭动画期间 builder 还会重建一次，不能立刻 dispose。
    ).whenComplete(() => Future<void>.delayed(
          const Duration(milliseconds: 400),
          queryCtrl.dispose,
        ));
  }

  /// 这块大概改了多少字符（`+12/-8`）。
  ///
  /// 行数一样的块（比如改了一个词）在列表里只显示「修改 1」，看不出改动规模；
  /// 加个字符数量级，扫列表时能一眼分出「改了个变量名」和「重写了一个函数」。
  final Map<DiffBlock, String> _blockDeltaCache = {};
  List<DiffBlock>? _blockDeltaFor;

  String _blockCharDelta(DiffBlock b) {
    if (identical(_blockDeltaFor, _blocks)) {
      final hit = _blockDeltaCache[b];
      if (hit != null) return hit;
    } else {
      _blockDeltaCache.clear();
      _blockDeltaFor = _blocks;
    }
    final v = _blockCharDeltaImpl(b);
    _blockDeltaCache[b] = v;
    return v;
  }

  String _blockCharDeltaImpl(DiffBlock b) {
    if (b.leftLines.isEmpty && b.rightLines.isEmpty) return '';
    if (b.leftLines.length + b.rightLines.length > 200) return '';
    final l = b.leftLines
        .map((i) => (i >= 0 && i < _left.lineCount) ? _lineText(_left, i) : '')
        .join('\n');
    final r = b.rightLines
        .map((i) => (i >= 0 && i < _right.lineCount) ? _lineText(_right, i) : '')
        .join('\n');
    if (l.length + r.length > 40000) return '';
    final cd = diffChars(l, r);
    var add = 0;
    var del = 0;
    for (final p in cd.rightRanges) {
      add += p.end - p.start;
    }
    for (final p in cd.leftRanges) {
      del += p.end - p.start;
    }
    if (add == 0 && del == 0) return '';
    return '   +$add/−$del';
  }

  /// 差异列表里每条的一行摘要：优先显示「右侧新内容」，没有就显示左侧被删内容。
  Widget? _blockPreview(DiffBlock b) {
    String? text;
    if (b.rightLines.isNotEmpty) {
      final idx = b.rightLines.first;
      if (idx >= 0 && idx < _right.lineCount) text = _lineText(_right, idx);
    }
    if (text == null && b.leftLines.isNotEmpty) {
      final idx = b.leftLines.first;
      if (idx >= 0 && idx < _left.lineCount) text = _lineText(_left, idx);
    }
    if (text == null) return null;
    return Text(text.trim(),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 11, fontFamily: 'monospace'));
  }

  /// 取某行的文本（不带换行符）。
  String _lineText(CodeForgeController controller, int line) {
    try {
      final start = controller.getLineStartOffset(line);
      final end = line + 1 < controller.lineCount ? controller.getLineStartOffset(line + 1) : controller.text.length;
      var raw = controller.text.substring(
          start.clamp(0, controller.text.length), end.clamp(0, controller.text.length));
      if (raw.endsWith('\n')) raw = raw.substring(0, raw.length - 1);
      // 行尾 \r 在并排视图里不可见，但会让复制出来的文本带脏字符。
      return raw.endsWith('\r') ? raw.substring(0, raw.length - 1) : raw;
    } catch (_) {
      return '';
    }
  }

  /// 导出差异报告（Markdown，unified diff 风格）：存档 / 贴 issue 都能用。
  /// 导出标准 unified diff（`--- a/x +++ b/x @@ ... @@`），可直接 `git apply` /
  /// `patch -p1`。桌面工具（Beyond Compare / Meld）都有这个出口，用来把差异交给
  /// CI 或同事的机器。
  /// 导出差异清单 CSV：给「要贴到工单/Excel 里逐条确认」的场景。
  ///
  /// 只导差异行（含上下文？不带 —— 清单只列改动本身最有用）。
  /// 带 UTF-8 BOM + 防公式注入，Excel 直接双击打开不乱码。
  /// 导出差异为 Markdown 表格。
  ///
  /// CSV 适合再加工，但「发给同事看一眼」「贴进 issue / 周报」时还得再排版一次；
  /// Markdown 表格是这些地方都能直接渲染的最小公约数。
  Future<void> _exportMarkdown() async {
    final rows = _alignedRows();
    final changed = rows.where((r) => r.type != DiffRowType.equal).toList();
    if (changed.isEmpty) {
      _toastText(localizations.diffNoChange);
      return;
    }
    final loc = localizations;
    // 表格里 `|` 必须转义，换行在单元格里不合法，压成空格。
    String cell(String? v) =>
        (v ?? '').replaceAll('|', '\\|').replaceAll('\r', '').replaceAll('\n', ' ');
    final buf = StringBuffer()
      ..writeln('| ${loc.diffCsvType} | L | R | ${loc.diffCsvLeftText} | ${loc.diffCsvRightText} |')
      ..writeln('| --- | --- | --- | --- | --- |');
    for (final r in changed) {
      final kind = switch (r.type) {
        DiffRowType.added => loc.diffOnlyAdded,
        DiffRowType.deleted => loc.diffOnlyDeleted,
        DiffRowType.modified => loc.diffOnlyModified,
        DiffRowType.equal => '',
      };
      buf.writeln('| $kind | ${r.leftLine ?? ''} | ${r.rightLine ?? ''} | '
          '${cell(r.leftText)} | ${cell(r.rightText)} |');
    }
    try {
      final bytes = Uint8List.fromList(utf8.encode(buf.toString()));
      final saved = await FilePicker.saveFile(fileName: 'diff-changes.md', bytes: bytes);
      if (!mounted) return;
      if (saved != null) _toastText(localizations.diffReportSaved);
    } catch (e) {
      _toastText('${localizations.fail}: $e');
    }
  }

  Future<void> _exportCsv() async {
    final rows = _alignedRows();
    final changed = rows.where((r) => r.type != DiffRowType.equal).toList();
    if (changed.isEmpty) {
      _toastText(localizations.diffNoChange);
      return;
    }
    final loc = localizations;
    final buf = StringBuffer()
      ..writeln('${_csv(loc.diffCsvType)},${_csv(loc.diffCsvLeft)},'
          '${_csv(loc.diffCsvRight)},${_csv(loc.diffCsvLeftText)},'
          '${_csv(loc.diffCsvRightText)}');
    for (final r in changed) {
      buf.writeln([
        _csv(switch (r.type) {
          DiffRowType.added => loc.diffOnlyAdded,
          DiffRowType.deleted => loc.diffOnlyDeleted,
          DiffRowType.modified => loc.diffOnlyModified,
          DiffRowType.equal => '',
        }),
        _csv(r.leftLine?.toString() ?? ''),
        _csv(r.rightLine?.toString() ?? ''),
        _csv(r.leftText ?? ''),
        _csv(r.rightText ?? ''),
      ].join(','));
    }
    try {
      // BOM：Windows Excel 打开无 BOM 的 UTF-8 CSV 会按 GBK 解码，中文全乱。
      final bytes = Uint8List.fromList([0xEF, 0xBB, 0xBF, ...utf8.encode(buf.toString())]);
      final saved = await FilePicker.saveFile(fileName: 'diff-changes.csv', bytes: bytes);
      if (!mounted) return;
      if (saved != null) _toastText(localizations.diffReportSaved);
    } catch (e) {
      _toastText('${localizations.fail}: $e');
    }
  }

  /// 导出差异清单为 xlsx：和 CSV 同一份数据（类型/左行号/右行号/原文/新文），
  /// Excel 打开即分列，省掉 CSV 的「分列/编码」两步。
  Future<void> _exportXlsx() async {
    final rows = _alignedRows();
    final changed = rows.where((r) => r.type != DiffRowType.equal).toList();
    if (changed.isEmpty) {
      _toastText(localizations.diffNoChange);
      return;
    }
    final loc = localizations;
    final data = <List<Object?>>[
      <Object?>[
        loc.diffCsvType,
        loc.diffCsvLeft,
        loc.diffCsvRight,
        loc.diffCsvLeftText,
        loc.diffCsvRightText,
      ],
    ];
    for (final r in changed) {
      data.add(<Object?>[
        switch (r.type) {
          DiffRowType.added => loc.diffOnlyAdded,
          DiffRowType.deleted => loc.diffOnlyDeleted,
          DiffRowType.modified => loc.diffOnlyModified,
          DiffRowType.equal => '',
        },
        r.leftLine,
        r.rightLine,
        r.leftText ?? '',
        r.rightText ?? '',
      ]);
    }
    try {
      final bytes = ExcelExport.buildWorkbook(data, sheetName: 'Diff');
      final saved = await FilePicker.saveFile(fileName: 'diff-changes.xlsx', bytes: bytes);
      if (!mounted) return;
      if (saved != null) _toastText(localizations.diffReportSaved);
    } catch (e) {
      _toastText('${localizations.fail}: $e');
    }
  }

  /// CSV 单元格：转义引号 + 以 = + - @ 开头的加单引号（防 Excel 公式注入）。
  static String _csv(String s) {
    var v = s.replaceAll('\r', '').replaceAll('\n', ' ');
    if (v.startsWith('=') || v.startsWith('+') || v.startsWith('-') || v.startsWith('@')) {
      v = "'$v";
    }
    if (v.contains(',') || v.contains('"') || v.contains(' ')) {
      return '"${v.replaceAll('"', '""')}"';
    }
    return v;
  }

  // 两侧「按行切分」的结果缓存。
  //
  // `split('\n')` 在几 MB 文本上要几十毫秒，而字符级导航、忽略规则试运行、
  // 导出报告这些操作会**反复**对同一份文本切行。用文本对象身份判断是否重切
  // （CodeForgeController.text 内部按版本缓存，同一版本返回同一实例）。
  String? _splitTextL;
  List<String> _splitLinesL = const <String>[];
  String? _splitTextR;
  List<String> _splitLinesR = const <String>[];

  List<String> _linesOfLeft() {
    final t = _left.text;
    if (!identical(_splitTextL, t)) {
      _splitTextL = t;
      _splitLinesL = t.isEmpty ? const <String>[] : t.split('\n');
    }
    return _splitLinesL;
  }

  List<String> _linesOfRight() {
    final t = _right.text;
    if (!identical(_splitTextR, t)) {
      _splitTextR = t;
      _splitLinesR = t.isEmpty ? const <String>[] : t.split('\n');
    }
    return _splitLinesR;
  }

  /// 增 / 删 / 改的行数，常显在顶部（`+3 −2 ~1`）。按 blocks 缓存，别每次 build 重算。
  List<DiffBlock>? _statsFor;
  /// 语言也要进缓存 key：只按块缓存的话，切语言后统计文案还是旧语言的。
  String? _statsLang;
  String? _statsIgnoreSig;
  String _statsLabel = '';

  String _statsText() {
    final lang = Localizations.localeOf(context).toString();
    // 「忽略」也会改变这里显示的数字，所以它必须进缓存 key，
    // 否则开了忽略之后顶部还是旧数字（看起来像没生效）。
    final sig = '${_ignoredLines.length}|${_ignoreRules.length}|$_ignoreCase|'
        '$_ignoreWhitespace|$_ignoreTrailing|$_ignoreBlank|'
        '$_ignoreComments|$_ignoreNumbers';
    if (!identical(_statsFor, _blocks) ||
        _statsLang != lang ||
        _statsIgnoreSig != sig) {
      _statsFor = _blocks;
      _statsLang = lang;
      _statsIgnoreSig = sig;
      final st = diffStats(_blocks);
      // 以前是 `+3 −2 ~1`：全角减号在窄栏里读起来就是「负数」，
      // 换成明确的中文/本地化文案，数字本身也夹到非负。
      int nn(int v) => v < 0 ? 0 : v;
      var label = localizations.diffStatsShort(nn(st.added), nn(st.deleted), nn(st.modified));
      // 相似度 = 相同行 / 较多一侧的行数。两段文本是同一份文件的两个版本时，
      // 这个数字比「+3 −2 ~1」更直观（Beyond Compare 也把它放在摘要里）。
      final total = _left.lineCount > _right.lineCount
          ? _left.lineCount
          : _right.lineCount;
      if (total > 0) {
        final same = total - st.added - st.deleted - st.modified;
        final pct = (same * 100 / total).clamp(0, 100).round();
        label = '$label · $pct%';
      }
      // 有行被「忽略」时明确标出来 —— 否则用户看到「92% 相同」却记得明明有差别，
      // 只会怀疑工具坏了，而不是想起自己开过忽略。
      if (_ignoredLines.isNotEmpty) {
        label = '$label · ${localizations.diffStatsIgnored(_ignoredLines.length)}';
      }
      _statsLabel = label;
    }
    return _statsLabel;
  }

  /// 把两侧都按格式规整一遍（JSON 缩进 2 / XML pretty）。
  ///
  /// 抓到的两个响应经常一个压成一行、一个带缩进，直接对比就是「全行都变了」，
  /// 真正改了哪几处根本看不出来。规整之后差异只剩语义层面的。
  /// 只对**两侧都是同一格式**的文本动手，格式不同就提示不做。
  Future<void> _normalizeBoth() async {
    final kinds = <String>[];
    final results = <String>[];
    for (final side in [_left, _right]) {
      final t = side.text;
      if (t.trim().isEmpty) {
        results.add(t);
        kinds.add('');
        continue;
      }
      final pretty = _prettyOf(t);
      if (pretty == null) {
        results.add(t);
        kinds.add('');
      } else {
        results.add(pretty.text);
        kinds.add(pretty.kind);
      }
    }
    final usable = kinds.where((k) => k.isNotEmpty).toList();
    if (usable.isEmpty) {
      _toastText(localizations.diffNormalizeFailed);
      return;
    }
    if (usable.length == 2 && usable[0] != usable[1]) {
      _toastText(localizations.diffNormalizeMismatch(usable[0], usable[1]));
      return;
    }
    setState(() {
      if (results[0] != _left.text) _left.text = results[0];
      if (results[1] != _right.text) _right.text = results[1];
    });
    _compare();
    _toastText(localizations.diffNormalized(usable.first));
  }

  /// 能规整就返回格式化后的文本与格式名（json/xml），否则 null。
  static ({String text, String kind})? _prettyOf(String src) {
    final t = src.trim();
    if (t.length > 4000000) return null;
    if (t.startsWith('{') || t.startsWith('[')) {
      try {
        final obj = jsonDecode(t);
        return (text: const JsonEncoder.withIndent('  ').convert(obj), kind: 'JSON');
      } catch (_) {}
    }
    if (t.startsWith('<')) {
      try {
        final doc = xml.XmlDocument.parse(t);
        return (text: doc.toXmlString(pretty: true, indent: '  '), kind: 'XML');
      } catch (_) {}
    }
    return null;
  }

  /// 把某一侧的内容送进文本编辑器改。
  ///
  /// 对比完发现要改，以前只能记住文件名再自己开编辑器找一遍；
  /// 差一块就能直接接着改（内容进新文档，不覆盖磁盘文件）。
  void _openInEditor(bool isLeft) {
    final text = isLeft ? _left.text : _right.text;
    if (text.isEmpty) {
      _toastText(localizations.cannotBeEmpty);
      return;
    }
    // 带着「当前差异块」的行号进去：比到第 120 行想看完整上下文，
    // 打开编辑器还得自己再滚一遍，很打断节奏。
    int? line;
    if (_navIndex >= 0 && _navIndex < _blocks.length) {
      final b = _blocks[_navIndex];
      final l = isLeft ? b.leftStart + 1 : b.rightStart + 1;
      if (l > 0) line = l;
    }
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => TextEditorPage(initialText: text, initialLine: line),
    ));
  }

  /// 分享 unified diff（走系统分享面板：微信/邮件/文件传输）。
  ///
  /// 复制到剪贴板再手动粘到聊天窗口那两步，手机上经常被别的 App 挤掉。
  Future<void> _shareDiff() async {
    final text = _unifiedDiff();
    if (text.trim().isEmpty) {
      _toastText(localizations.cannotBeEmpty);
      return;
    }
    try {
      await SharePlus.instance.share(ShareParams(text: text));
    } catch (e) {
      if (!mounted) return;
      _toastText('${localizations.fail}: $e');
    }
  }

  /// 把 unified diff 复制到剪贴板：手机上「发给别人看我改了什么」最常用的路径。
  Future<void> _copyUnifiedDiff() async {
    final text = _unifiedDiff();
    if (text.trim().isEmpty) {
      _toastText(localizations.cannotBeEmpty);
      return;
    }
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    _toastText(localizations.copied);
  }

  /// 把一段 unified diff 贴回来应用到某一侧。
  ///
  /// 导出的补丁能打回去，才算真的「可回放」：把改动还原、或者拿别人的补丁
  /// 试一下能不能对上（Beyond Compare 的「反向同步」就是这个）。
  Future<void> _applyPatchDialog() async {
    final loc = localizations;
    final ctrl = TextEditingController(text: '');
    // 先看剪贴板里是不是补丁，是的话直接填进去（手机上很少愿意手打）
    try {
      final clip = await Clipboard.getData(Clipboard.kTextPlain);
      final t = clip?.text ?? '';
      if (t.contains('@@ -') || t.startsWith('--- ')) ctrl.text = t;
    } catch (_) {
      // 读不到剪贴板就算了，让用户自己粘
    }
    if (!mounted) return;
    final choice = await showModalBottomSheet<int>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) {
        final insets = MediaQuery.of(ctx).viewInsets.bottom;
        return Padding(
          padding: EdgeInsets.only(bottom: insets),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(loc.diffApplyPatch,
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                const SizedBox(height: 4),
                Text(loc.diffApplyPatchHint,
                    style: TextStyle(fontSize: 11.5, color: Theme.of(ctx).colorScheme.onSurfaceVariant)),
                const SizedBox(height: 8),
                TextField(
                  controller: ctrl,
                  minLines: 6,
                  maxLines: 12,
                  style: const TextStyle(fontSize: 11, fontFamily: 'monospace'),
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
                Row(children: <Widget>[
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Navigator.pop(ctx, 0),
                      child: Text(loc.diffApplyPatchToLeft, style: const TextStyle(fontSize: 12)),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton(
                      onPressed: () => Navigator.pop(ctx, 1),
                      child: Text(loc.diffApplyPatchToRight, style: const TextStyle(fontSize: 12)),
                    ),
                  ),
                ]),
              ],
            ),
          ),
        );
      },
    );
    final text = ctrl.text;
    // sheet 关闭动画期间 builder 还会重建一次，延后释放
    Future<void>.delayed(const Duration(milliseconds: 400), ctrl.dispose);
    if (choice == null || !mounted) return;
    if (text.trim().isEmpty) {
      _toastText(loc.cannotBeEmpty);
      return;
    }
    final toLeft = choice == 0;
    final target = toLeft ? _left.text : _right.text;
    final r = applyUnifiedPatch(target, text);
    if (r.error != null) {
      _toastText(r.error!);
      return;
    }
    if (r.applied == 0) {
      _toastText(loc.diffApplyPatchFailed('${r.failed.join(",")}'));
      return;
    }
    // 改之前先让人看一眼「会变成什么样」：补丁是批量改文本的操作，
    // 打错方向（该打右侧打到左侧）或者只打上一半，事后很难还原。
    final preview = buildUnifiedPatch(target, r.text);
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(loc.diffApplyPatchPreview, style: const TextStyle(fontSize: 15)),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  r.ok
                      ? loc.diffApplyPatchOk('${r.applied}')
                      : loc.diffApplyPatchPartial('${r.applied}', '${r.failed.join(",")}'),
                  style: TextStyle(
                    fontSize: 12,
                    color: r.ok ? null : Colors.orange.shade800,
                  ),
                ),
                const SizedBox(height: 6),
                if (preview.isNotEmpty)
                  Container(
                    constraints: const BoxConstraints(maxHeight: 300),
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: Theme.of(ctx).colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: SingleChildScrollView(
                      child: Text(
                        // 预览最多 40 行：再多也读不进去，确认按钮点得更犹豫
                        preview.split('\n').take(40).join('\n'),
                        style: const TextStyle(fontSize: 10.5, fontFamily: 'monospace'),
                      ),
                    ),
                  )
                else
                  Text(loc.diffNoChange, style: const TextStyle(fontSize: 12)),
              ],
            ),
          ),
        ),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(loc.cancel)),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(loc.confirm)),
        ],
      ),
    );
    if (go != true || !mounted) return;
    setState(() {
      if (toLeft) {
        _left.text = r.text;
      } else {
        _right.text = r.text;
      }
    });
    _compare();
    _persistNow();
    _toastText(r.ok
        ? loc.diffApplyPatchOk('${r.applied}')
        : loc.diffApplyPatchPartial('${r.applied}', '${r.failed.join(",")}'));
  }

  Future<void> _exportPatch() async {
    final text = _unifiedDiff();
    if (text.trim().isEmpty) {
      _toastText(localizations.diffNoChange);
      return;
    }
    try {
      final saved = await FilePicker.saveFile(
          fileName: 'changes.patch', bytes: Uint8List.fromList(utf8.encode(text)));
      if (!mounted) return;
      if (saved != null) _toastText(localizations.diffReportSaved);
    } catch (e) {
      _toastText('${localizations.fail}: $e');
    }
  }

  /// 标准 unified diff（.patch）。
  ///
  /// **刻意不看忽略开关**：开了「忽略大小写 / 空白 / 注释 / 行序」时，
  /// 这些差异在界面里不显示，但补丁里必须照原样出现 —— 少了行，
  /// `git apply` / `patch -p1` 找不到对应上下文，整个补丁打不上。
  /// 内容完全相同时返回空串。
  String _unifiedDiff() {
    final lName = _leftName.isEmpty ? 'left.txt' : _leftName;
    final rName = _rightName.isEmpty ? 'right.txt' : _rightName;
    return buildUnifiedPatch(_left.text, _right.text,
        leftName: 'a/$lName', rightName: 'b/$rName');
  }

  Future<void> _exportReport() async {
    final rows = _alignedRows();
    if (rows.isEmpty) {
      _toastText(localizations.cannotBeEmpty);
      return;
    }
    final buf = StringBuffer();
    final changed = rows.where((r) => r.type != DiffRowType.equal).length;
    buf.writeln('# ${localizations.diffReport}');
    buf.writeln('# ${DateTime.now()} · ${rows.length} rows · $changed changed');
    if (_ignoreCase || _ignoreWhitespace) {
      buf.writeln('# ignore: '
          '${_ignoreCase ? 'case ' : ''}${_ignoreWhitespace ? 'whitespace' : ''}');
    }
    buf.writeln();
    var inBlock = false;
    for (final r in rows) {
      if (r.type == DiffRowType.equal) {
        inBlock = false;
        continue;
      }
      if (!inBlock) {
        inBlock = true;
        buf.writeln('@@ L${r.leftLine ?? '-'} / R${r.rightLine ?? '-'} @@');
      }
      switch (r.type) {
        case DiffRowType.deleted:
          buf.writeln('- ${r.leftText ?? ''}');
        case DiffRowType.added:
          buf.writeln('+ ${r.rightText ?? ''}');
        case DiffRowType.modified:
          buf.writeln('- ${r.leftText ?? ''}');
          buf.writeln('+ ${r.rightText ?? ''}');
        case DiffRowType.equal:
          break;
      }
    }
    try {
      final saved = await FilePicker.saveFile(
          fileName: 'diff-report.md',
          bytes: Uint8List.fromList(utf8.encode(buf.toString())));
      if (!mounted) return;
      if (saved != null) _toastText(localizations.diffReportSaved);
    } catch (e) {
      _toastText('${localizations.fail}: $e');
    }
  }

  /// 聚焦模式的上下文行数：Beyond Compare 里这是可配的（「上下文行」），
  /// 改一个常量字段只看 ±1~2 行，审一整段逻辑要 ±10 行——固定 3 行总要来回切。
  Future<void> _showFocusContextPicker() async {
    const options = <int>[0, 1, 3, 5, 10, 20];
    final picked = await showDialog<int>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(localizations.diffFocusContext(_focusContext)),
        children: <Widget>[
          for (final n in options)
            SimpleDialogOption(
              onPressed: () => Navigator.of(ctx).pop(n),
              child: Row(
                children: <Widget>[
                  Icon(
                    n == _focusContext ? Icons.radio_button_checked : Icons.radio_button_unchecked,
                    size: 18,
                  ),
                  const SizedBox(width: 10),
                  Text(n == 0 ? localizations.diffFocusContextNone : '$n'),
                ],
              ),
            ),
        ],
      ),
    );
    if (picked == null || !mounted || picked == _focusContext) return;
    setState(() => _focusContext = picked);
    unawaited(SharedPreferencesAsync().setInt(_focusContextKey, picked).catchError((_) {}));
  }

  /// 对比预设：把一堆忽略开关按「你在比什么」成套切好。
  /// 逐个勾选容易漏（比如比 JSON 时忘了忽略空白，就会满地差异），预设一步到位。
  Future<void> _showPresetPicker() async {
    final picked = await showDialog<String>(
      context: context,
      builder: (ctx) {
        Widget row(String id, String label, String hint) => SimpleDialogOption(
              onPressed: () => Navigator.of(ctx).pop(id),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(label),
                  Text(
                    hint,
                    style: TextStyle(fontSize: 11, color: Theme.of(ctx).colorScheme.onSurfaceVariant),
                  ),
                ],
              ),
            );
        return SimpleDialog(
          title: Text(localizations.diffPreset),
          children: <Widget>[
            row('strict', localizations.diffPresetStrict, localizations.diffPresetStrictHint),
            row('code', localizations.diffPresetCode, localizations.diffPresetCodeHint),
            row('config', localizations.diffPresetConfig, localizations.diffPresetConfigHint),
            row('doc', localizations.diffPresetDoc, localizations.diffPresetDocHint),
          ],
        );
      },
    );
    if (picked == null || !mounted) return;
    setState(() {
      switch (picked) {
        case 'strict':
          _ignoreCase = false;
          _ignoreWhitespace = false;
          _ignoreTrailing = false;
          _ignoreBlank = false;
          _ignoreComments = false;
          break;
        case 'code':
          _ignoreCase = false;
          _ignoreWhitespace = false;
          _ignoreTrailing = true;
          _ignoreBlank = false;
          _ignoreComments = false;
          break;
        case 'config':
          _ignoreCase = false;
          _ignoreWhitespace = true;
          _ignoreTrailing = true;
          _ignoreBlank = true;
          _ignoreComments = true;
          break;
        case 'doc':
          _ignoreCase = true;
          _ignoreWhitespace = true;
          _ignoreTrailing = true;
          _ignoreBlank = true;
          _ignoreComments = false;
          break;
      }
      _alignedRowsCache = const <DiffRow>[];
      _alignedRowsKey = '';
    });
    _compare();
    _toastText(localizations.diffPresetApplied);
  }

  /// 聚焦模式下的一屏：这一处差异 + 前后各 [_focusContext] 行上下文。
  List<DiffRow> _focusRows(List<DiffRow> rows, DiffBlock b) {
    final wantLeft = b.leftStart + 1;
    final wantRight = b.rightStart + 1;
    var start = -1;
    for (var i = 0; i < rows.length; i++) {
      if (rows[i].leftLine == wantLeft || rows[i].rightLine == wantRight) {
        start = i;
        break;
      }
    }
    if (start < 0) return rows;
    var count = b.leftLines.length + b.rightLines.length;
    if (count < 1) count = 1;
    final from = (start - _focusContext).clamp(0, rows.length);
    final to = (start + count + _focusContext).clamp(0, rows.length);
    if (to <= from) return rows;
    return rows.sublist(from, to);
  }

  /// 全部接受：把一侧的每一处差异一次性搬到另一侧（Beyond Compare 的 All Left / All Right）。
  ///
  /// 逐块改写会因为 `_compare()` 重建块表而错位，所以这里先按**目标侧偏移**
  /// 算出所有替换，再从后往前一次性拼出新文本。
  void _applyAll({required bool fromLeft}) {
    if (_blocks.isEmpty) return;
    if (!mounted) return;
    final src = fromLeft ? _left : _right;
    final dst = fromLeft ? _right : _left;
    final ops = <({int start, int end, String text})>[];
    for (final b in _blocks) {
      final srcStart = fromLeft ? b.leftStart : b.rightStart;
      final srcCount = fromLeft ? b.leftLines.length : b.rightLines.length;
      final dstStart = fromLeft ? b.rightStart : b.leftStart;
      final dstCount = fromLeft ? b.rightLines.length : b.leftLines.length;
      try {
        final sSpan = _lineSpan(src, srcStart, srcCount);
        final sOff = sSpan.start;
        final sEnd = sSpan.end;
        final dSpan = _lineSpan(dst, dstStart, dstCount);
        final dOff = dSpan.start;
        final dEnd = dSpan.end;
        ops.add((start: dOff, end: dEnd, text: src.text.substring(sOff, sEnd)));
      } catch (_) {
        continue;
      }
    }
    if (ops.isEmpty) return;
    ops.sort((a, b) => b.start.compareTo(a.start));
    var text = dst.text;
    var lastStart = text.length + 1;
    var applied = 0;
    for (final op in ops) {
      // 与前一个已应用区间重叠就跳过（正常不会发生，纯防御）。
      if (op.end > lastStart || op.start > op.end) continue;
      text = text.replaceRange(op.start, op.end, op.text);
      lastStart = op.start;
      applied++;
    }
    if (applied == 0) return;
    final before = dst.text;
    dst.text = text;
    _rememberApply(toLeft: !fromLeft, before: before, after: text);
    setState(() => _focusBlock = null);
    _compare();
    _toast(localizations.diffApplied);
  }

  /// 只显示差异时：保留每个差异块前后各一行上下文，其余折成一行占位。
  List<DiffRow> _visibleRows(List<DiffRow> rows) {
    final key = '${_rowsCacheKey()}|${identityHashCode(rows)}|$_focusBlock|$_onlyDiff|'
        '$_typeFilter|$_foldUnchanged|$_diffContext|${_expandedFolds.join(',')}|'
        '${localizations.diffUnchangedLines}';
    if (_visCache != null && _visKey == key) return _visCache!;
    final out = _computeVisibleRows(rows);
    _visKey = key;
    _visCache = out;
    // 可见行集合变了（切了仅差异/类型过滤/聚焦/折叠）：旧选区的行下标已错位，清掉。
    _clearAlignedSelection();
    return out;
  }

  List<DiffRow> _computeVisibleRows(List<DiffRow> rows) {
    final fb = _focusBlock;
    if (fb != null && fb >= 0 && fb < _blocks.length) {
      return _focusRows(rows, _blocks[fb]);
    }
    if (!_onlyDiff && _typeFilter == null) {
      return _foldUnchanged ? _foldRuns(rows) : rows;
    }
    final keep = <int>{};
    for (var i = 0; i < rows.length; i++) {
      final type = rows[i].type;
      if (type == DiffRowType.equal) continue;
      if (_typeFilter != null) {
        // 'format' 不是 DiffRowType 的名字，而是「只差空白/大小写」这一类
        if (_typeFilter == 'format') {
          if (!_isFormatOnlyCached(rows[i])) continue;
        } else if (type.name != _typeFilter) {
          continue;
        }
      }
      for (var d = -_diffContext; d <= _diffContext; d++) {
        final j = i + d;
        if (j >= 0 && j < rows.length) keep.add(j);
      }
    }
    if (keep.isEmpty) return const <DiffRow>[];
    final out = <DiffRow>[];
    var i = 0;
    while (i < rows.length) {
      if (keep.contains(i)) {
        out.add(rows[i]);
        i++;
      } else {
        final start = i;
        while (i < rows.length && !keep.contains(i)) {
          i++;
        }
        out.add(DiffRow(DiffRowType.equal, null,
            '⋯  ${i - start} ${localizations.diffUnchangedLines}', null, null));
      }
    }
    return out;
  }

  /// 折叠连续未变的段落（引擎侧 [foldUnchangedRuns]，这里只提供文案）。
  List<DiffRow> _foldRuns(List<DiffRow> rows) => foldUnchangedRuns(
        rows,
        expanded: _expandedFolds,
        label: (n) => '⋯  $n ${localizations.diffUnchangedLines}',
      );

  /// 双击对齐视图的某一行 → 切到编辑视图并把光标放到对应行。
  void _editAtRow(DiffRow row, {required bool left}) {
    final line = left ? row.leftLine : row.rightLine;
    if (line == null || line <= 0) return;
    if (_aligned) {
      setState(() => _aligned = false);
      unawaited(SharedPreferencesAsync().setBool(_alignedKey, false));
    }
    // 编辑视图是另一套 widget 树（CodeForge 重建），等这一帧画完再定位。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _gotoLine(left ? _left : _right, line - 1);
    });
  }

  /// 展开 / 收起一个折叠段。
  /// 一次性展开所有折叠段。
  ///
  /// 逐段点开太麻烦：几十处未变区就是几十次点击，而且点完还得重新找位置。
  void _expandAllFolds() {
    if (!_foldUnchanged) return;
    final rows = _visibleRows(_alignedRows());
    final starts = <int>{};
    for (final row in rows) {
      final from = row.foldFrom;
      if (from != null) starts.add(from);
    }
    if (starts.isEmpty) {
      _toastText(localizations.diffNoFolds);
      return;
    }
    setState(() => _expandedFolds.addAll(starts));
    _saveFolds();
  }

  void _toggleFold(int from) {
    if (!mounted) return;
    setState(() {
      if (!_expandedFolds.add(from)) _expandedFolds.remove(from);
    });
    _saveFolds();
  }

  /// 一键把所有未变区折起来（与 [_expandAllFolds] 成对）。
  void _collapseAllFolds() {
    if (!_foldUnchanged || _expandedFolds.isEmpty) return;
    setState(_expandedFolds.clear);
    _saveFolds();
  }

  /// 消费一次「待恢复的折叠」。
  ///
  /// [_applyDiffResult] 和 [_restoreFolds] 都会调：前者负责大文件走 isolate、
  /// 结果晚到的情况，后者负责同步算完的情况。消费一次就清空，不会重复套用。
  void _applyPendingFolds() {
    final pending = _pendingFoldRestore;
    if (pending == null) return;
    _pendingFoldRestore = null;
    // 结果晚到期间用户可能已经换了文本 / 改了选项，指纹对不上就别套旧下标。
    if (pending.fp != _foldFingerprint()) return;
    _expandedFolds.addAll(pending.folds);
  }

  /// 折叠段起点是「未折叠行列表里的下标」，换一份正文或换一组忽略开关就全错位。
  /// 所以存档带一份指纹：只有左右正文与比较选项都一致时才恢复。
  int _foldFingerprint() {
    final opts = jsonEncode(_currentOptions());
    final fp = '${_left.text.length}:${_right.text.length}:'
        '${_left.text.hashCode}:${_right.text.hashCode}:$opts';
    return fp.hashCode;
  }

  void _saveFolds() {
    if (!widget.persist) return;
    _foldsTimer?.cancel();
    _foldsTimer = Timer(const Duration(milliseconds: 500), () {
      unawaited(SharedPreferencesAsync()
          .setString(
              _foldsKey,
              jsonEncode({
                'fp': _foldFingerprint(),
                'expanded': _expandedFolds.toList(),
              }))
          .catchError((_) => null));
    });
  }

  Future<void> _restoreFolds() async {
    if (!widget.persist) return;
    try {
      final raw = await SharedPreferencesAsync().getString(_foldsKey);
      if (raw == null || raw.isEmpty || !mounted) return;
      final dynamic d = jsonDecode(raw);
      if (d is! Map || d['fp'] != _foldFingerprint()) return;
      final list = d['expanded'];
      if (list is! List) return;
      final restored = <int>{for (final e in list) if (e is int && e >= 0) e};
      if (restored.isEmpty) return;
      _pendingFoldRestore = (fp: _foldFingerprint(), folds: restored);
      // 大文件还在 isolate 里算：这会儿 setState 会被结果落地时的 clear 抹掉，
      // 留给 [_applyDiffResult] 消费；同步路径则立刻套上。
      if (mounted && !_computing) setState(_applyPendingFolds);
    } catch (_) {
      // 存档坏了就当没有：折叠状态是锦上添花，不该让对比页打不开
    }
  }

  /// 右侧「差异密度条」：把每一行的类型按比例画成色块，点哪里滚到哪里（VS 的 overview ruler）。
  Widget _densityBar(List<DiffRow> rows) {
    final isDark = Theme.brightnessOf(context) == Brightness.dark;
    // 已标记的块在密度条上的位置：块 → 它在当前（可能已折叠/已过滤）行列表里的下标。
    final marks = <double>[];
    if (_marks.isNotEmpty && rows.isNotEmpty) {
      for (final i in _marks) {
        if (i < 0 || i >= _blocks.length) continue;
        final wantLeft = _blocks[i].leftStart + 1;
        final wantRight = _blocks[i].rightStart + 1;
        for (var k = 0; k < rows.length; k++) {
          if (rows[k].leftLine == wantLeft || rows[k].rightLine == wantRight) {
            marks.add(k / rows.length);
            break;
          }
        }
      }
    }
    // 平时隐藏（用户反馈它常驻在右边像条滚动条），滚动时淡入、停 1.1 秒淡出。
    // 占位宽度保留 9dp，避免显隐时整页横向跳动。
    final bar = LayoutBuilder(builder: (context, c) {
      // 监听滚动控制器画「当前视口」的滑块（滚动时不需要整页 setState）。
      return ListenableBuilder(
        listenable: _leftV,
        builder: (context, _) {
          var vpStart = 0.0;
          var vpEnd = 1.0;
          if (_leftV.hasClients) {
            final pos = _leftV.position;
            final total = pos.maxScrollExtent + pos.viewportDimension;
            if (total > 0) {
              vpStart = (pos.pixels / total).clamp(0.0, 1.0);
              vpEnd = ((pos.pixels + pos.viewportDimension) / total).clamp(vpStart, 1.0);
            }
          }
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (d) {
              if (c.maxHeight <= 0) return;
              final i = (d.localPosition.dy / c.maxHeight * rows.length)
                  .floor()
                  .clamp(0, rows.length - 1);
              _scrollToRowIndex(i);
            },
            child: SizedBox(
              width: 9,
              height: double.infinity,
              child: CustomPaint(
                painter: _DensityPainter(rows, isDark, vpStart, vpEnd, marks),
              ),
            ),
          );
        },
      );
    });
    return ValueListenableBuilder<bool>(
      valueListenable: _densityVisible,
      builder: (context, visible, child) => AnimatedOpacity(
        opacity: visible ? 1 : 0,
        duration: const Duration(milliseconds: 180),
        child: IgnorePointer(ignoring: !visible, child: child),
      ),
      child: bar,
    );
  }

  void _scrollToRowIndex(int i) {
    if (!_leftV.hasClients) return;
    // 点密度条 = 跳到这一行：顺手把「当前第几处差异」也切过去，
    // 否则点完不知道自己在第几块，接着按「下一处」会从旧位置重新算。
    final rows = _visibleRows(_alignedRows());
    if (i >= 0 && i < rows.length && rows[i].type != DiffRowType.equal) {
      final line = rows[i].leftLine ?? rows[i].rightLine;
      if (line != null) {
        final b = _blockAtLine(rows[i].leftLine != null, line - 1);
        final idx = b == null ? -1 : _blocks.indexOf(b);
        if (idx >= 0) {
          setState(() {
            _navIndex = idx;
            if (_focusBlock != null) _focusBlock = idx;
          });
        }
      }
    }
    // 统一视图把 modified 拆成「-」「+」两行，行号要跟着重算。
    var index = i;
    if (_unified && i > 0) {
      index = 0;
      for (var k = 0; k < i && k < rows.length; k++) {
        index += rows[k].type == DiffRowType.modified ? 2 : 1;
      }
    }
    if (!_leftV.hasClients) return;
    final target =
        (index * _rowHeight).clamp(0.0, _leftV.position.maxScrollExtent);
    _leftV.animateTo(target,
        duration: const Duration(milliseconds: 120), curve: Curves.easeOut);
  }

  /// 大屏三栏：右侧常驻的差异块列表。
  ///
  /// 宽屏上左右两栏各能到 500dp 以上，此时真正的痛点不是「看不清」，而是
  /// 「17 处差异要一处一处点上下箭头」。给一个能一眼扫完、点哪跳哪的列表，
  /// 这也是 Beyond Compare / WinMerge 都在旁边挂差异面板的原因。
  Widget _threePaneSide() {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.brightnessOf(context) == Brightness.dark;
    final blocks = _blocks;
    return Container(
      width: 236,
      decoration: BoxDecoration(
        color: isDark
            ? Color.alphaBlend(Colors.white.withValues(alpha: 0.03), cs.surface)
            : cs.surfaceContainerLowest,
        border: Border(
            left: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.7))),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 9, 10, 7),
            child: Row(children: [
              Expanded(
                child: Text(localizations.diffBlockList,
                    style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: cs.primary)),
              ),
              Text('${blocks.length}',
                  style: TextStyle(fontSize: 11, color: Colors.grey[600])),
            ]),
          ),
          const Divider(height: 1),
          Expanded(
            child: blocks.isEmpty
                ? Center(
                    child: Text(localizations.diffNoDifference,
                        style: TextStyle(fontSize: 12, color: Colors.grey)))
                : ListView.builder(
                    itemCount: blocks.length,
                    itemBuilder: (_, i) {
                      final b = blocks[i];
                      final active = i == _navIndex;
                      final Color color = b.isModify
                          ? Colors.orange
                          : (b.leftLines.isEmpty
                              ? Colors.green
                              : (b.rightLines.isEmpty
                                  ? Colors.red
                                  : Colors.orange));
                      return InkWell(
                        onTap: () => _jumpToBlock(i),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 6),
                          color: active
                              ? cs.primary.withValues(alpha: 0.10)
                              : null,
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Container(
                                width: 3,
                                height: 26,
                                margin: const EdgeInsets.only(top: 1, right: 8),
                                color: color,
                              ),
                              SizedBox(
                                width: 24,
                                child: Text('${i + 1}',
                                    textAlign: TextAlign.right,
                                    style: TextStyle(
                                        fontSize: 11,
                                        color: active
                                            ? cs.primary
                                            : Colors.grey[600])),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  _blockSummary(b, index: i),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      fontSize: 11, height: 1.35),
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  /// 一栏：横向可滚（看长行），纵向 ListView（行高固定，便于精确跳转）。
  Widget _alignedPane(List<DiffRow> rows, int current, {required bool left}) {
    final vCtrl = left ? _leftV : _rightV;
    final hCtrl = left ? _leftH : _rightH;
    final width = left ? _leftWidth : _rightWidth;
    return Listener(
      // 用 Listener 而不是 GestureDetector：后者会和滚动手势抢竞技场，
      // 单指拖动会被当成 scale（pointerCount==1）而滚不动。
      onPointerDown: _onPinchDown,
      onPointerMove: _onPinchMove,
      onPointerUp: _onPinchUp,
      onPointerCancel: _onPinchUp,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final w = width > constraints.maxWidth ? width : constraints.maxWidth;
          return SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            controller: hCtrl,
            child: SizedBox(
              key: left ? _leftPaneKey : _rightPaneKey,
              width: w,
              child: ListView.builder(
                controller: vCtrl,
                itemExtent: _wrap ? null : _rowHeight,
                itemCount: rows.length,
                itemBuilder: (_, i) {
                  final row = rows[i];
                  final cell = _alignedRow(row,
                      left: left, isCurrent: i == current, rowIndex: i);
                  // 差异段的边界线：只在这一段的第一行上沿 / 最后一行下沿各画 1px。
                  // 连续几段差异挨着时，否则根本分不清「哪里到哪算一块」。
                  // 用 foreground 装饰：不占布局空间，行高与跳转位置都不漂。
                  final bool diffRow =
                      !row.isFold && row.type != DiffRowType.equal;
                  final bool blockTop = diffRow &&
                      (i == 0 ||
                          rows[i - 1].type == DiffRowType.equal ||
                          rows[i - 1].isFold);
                  final bool blockBottom = diffRow &&
                      (i == rows.length - 1 ||
                          rows[i + 1].type == DiffRowType.equal ||
                          rows[i + 1].isFold);
                  final Widget bordered = (blockTop || blockBottom)
                      ? DecoratedBox(
                          position: DecorationPosition.foreground,
                          decoration: BoxDecoration(
                            border: Border(
                              top: blockTop
                                  ? BorderSide(
                                      color: Theme.of(context)
                                          .colorScheme
                                          .outlineVariant
                                          .withValues(alpha: 0.9),
                                      width: 1)
                                  : BorderSide.none,
                              bottom: blockBottom
                                  ? BorderSide(
                                      color: Theme.of(context)
                                          .colorScheme
                                          .outlineVariant
                                          .withValues(alpha: 0.9),
                                      width: 1)
                                  : BorderSide.none,
                            ),
                          ),
                          child: cell,
                        )
                      : cell;
                  if (!row.isFold) {
                    // 双击任意一行 → 切回编辑视图并跳到这一行（对齐视图是只读的，
                    // 看到差异想改的时候不用先切模式再自己找位置）。
                    return GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () {
                        if (!_hasAlignedSel) return;
                        final inSel = _alignedSelLeft == left &&
                            i >= _alignedSelStart &&
                            i <= _alignedSelEnd;
                        if (inSel) {
                          // 点已选中的文本 → 菜单重新出现，选区不动。
                          _selState.onTapSelected();
                        } else {
                          // 点空白处 → 取消长按选中。
                          setState(_clearAlignedSelection);
                        }
                      },
                      onDoubleTap: () => _editAtRow(row, left: left),
                      // 长按 → 选中该行并弹出顶部快捷菜单；按住拖动扩展多行时
                      // 只隐藏菜单、保持选区（再长按或点已选区可重显）。
                      onLongPressStart: (_) => _beginAlignedSelection(left, i),
                      onLongPressMoveUpdate: (d) =>
                          _updateAlignedSelection(d.globalPosition.dy),
                      child: bordered,
                    );
                  }
                  // 折叠摘要行：点一下就展开这一段（两侧都能点）。
                  return GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => _toggleFold(row.foldFrom!),
                    child: Tooltip(
                      message: localizations.diffFoldExpandHint,
                      child: bordered,
                    ),
                  );
                },
              ),
            ),
          );
        },
      ),
    );
  }

  /// 两个文本是否「只差空白和大小写」。
  ///
  /// 这一类在代码里通常是重新格式化、对齐缩进、补删尾随空格造成的 ——
  /// 值得知道，但不该跟「逻辑变了」一个醒目度。
  /// 「只差空白/大小写」判定的缓存：对齐视图每帧对每个可见行都要判一次，
  /// 大文件滚动时是纯重复劳动（两次 trim + regex）。
  ///
  /// key 用 `(left, right)` 这对文本本身而不是 `Object.hash(...)`：30 位哈希撞上
  /// 就会把「真改了逻辑」的行按「只差空白」降级成灰蓝，肉眼很难发现；
  /// record 的比较先走「同一对象」快路径，开销和算一次哈希差不多。
  final Map<(String?, String?), bool> _formatOnlyCache = <(String?, String?), bool>{};

  bool _isFormatOnlyCached(DiffRow r) {
    if (r.type != DiffRowType.modified) return false;
    final key = (r.leftText, r.rightText);
    final hit = _formatOnlyCache[key];
    if (hit != null) return hit;
    final v = _isFormatOnly(r);
    if (_formatOnlyCache.length > 4000) _formatOnlyCache.clear();
    _formatOnlyCache[key] = v;
    return v;
  }

  /// 归一化用的空白正则：以前每行每次判定都新建一次（一行两个）。
  static final RegExp _wsRunRe = RegExp(r'\s+');

  static bool _isFormatOnly(DiffRow r) {
    if (r.type != DiffRowType.modified) return false;
    String norm(String? s) =>
        (s ?? '').trim().replaceAll(_wsRunRe, ' ').toLowerCase();
    final a = norm(r.leftText);
    final b = norm(r.rightText);
    return a.isNotEmpty && a == b;
  }

  Widget _alignedRow(DiffRow r,
      {required bool left, required bool isCurrent, int rowIndex = -1}) {
    final isDark = Theme.brightnessOf(context) == Brightness.dark;
    // 只差空白/大小写的「修改」（Beyond Compare 叫 Unimportant difference）：
    // 内容确实不一致，但改的不是逻辑。用灰蓝把这类降级，别把真正改逻辑的行淹掉。
    final formatOnly = _isFormatOnlyCached(r);
    Color? bg;
    switch (r.type) {
      case DiffRowType.added:
        bg = Colors.green.withValues(alpha: isDark ? 0.20 : 0.16);
      case DiffRowType.deleted:
        bg = Colors.red.withValues(alpha: isDark ? 0.22 : 0.14);
      case DiffRowType.modified:
        bg = formatOnly
            ? Colors.blueGrey.withValues(alpha: isDark ? 0.16 : 0.12)
            : Colors.orange.withValues(alpha: isDark ? 0.18 : 0.12);
      case DiffRowType.equal:
        bg = null;
    }
    final line = left ? r.leftLine : r.rightLine;
    final raw = (left ? r.leftText : r.rightText) ?? '';
    final text = _renderText(raw);
    // 缺失侧（这一侧本来就没有这一行）绝不能涂「新增绿 / 删除红」：
    // 否则「新增」会在**原文件**栏里凭空多出一条绿行、「删除」会在**新文件**栏里
    // 多出一条红行 —— 看上去就是「增删标反了」。缺失侧只给一层极淡的中性底，
    // 表示「这里空着」，颜色含义只挂在真正有内容的那一侧。
    final bool present = line != null;
    final bool nonRow = r.type == DiffRowType.equal && r.leftLine == null && r.rightLine == null;
    final Color? sideBg = nonRow
        ? null
        : present
            ? bg
            : Colors.grey.withValues(alpha: isDark ? 0.085 : 0.05);
    // 语法高亮：按行号取 token（tokens 是 0-based 行数组）。
    final tokens = _syntaxActive ? (left ? _leftTokens : _rightTokens) : null;
    final tokenLine =
        (tokens != null && line != null && line >= 1 && line <= tokens.length)
            ? tokens[line - 1]
            : null;
    // 窄屏两栏每栏只有 ~175dp：符号列 + 行号列要收窄，别把正文挤成一条缝。
    final tiny = MediaQuery.sizeOf(context).width < 420;
    final signW = tiny ? 7.0 : 9.0;
    final numW = tiny ? 28.0 : 34.0;
    final numStyle = TextStyle(fontSize: _fontSize - 2, color: Colors.grey[600], height: 1.0);
    final textStyle = TextStyle(fontSize: _fontSize, fontFamily: 'monospace', height: 1.0);

    // 行号左边的 +/-/~ 符号：和 git diff 一样，一眼看出「这一侧是什么变化」。
    // 缺失侧不画符号 —— 增删的颜色与符号只出现在真正有内容的那一栏。
    String sign = '';
    Color? signColor;
    if (present) {
      switch (r.type) {
        case DiffRowType.added:
          sign = '+';
          signColor = Colors.green;
        case DiffRowType.deleted:
          sign = '-';
          signColor = Colors.red;
        case DiffRowType.modified:
          sign = '~';
          signColor = formatOnly ? Colors.blueGrey : Colors.orange;
        case DiffRowType.equal:
          break;
      }
    }

    // 配对行里「具体改了哪几个词」：只有 modified 行有意义；且显示文本必须仍与原始行
    // 逐字符对齐（Tab 展开会改变长度，那时放弃逐字高亮，整行底色仍在）。
    List<({int start, int end})>? diffRanges;
    if (_wordDiff && r.type == DiffRowType.modified) {
      final canMap = tokenLine != null || _tabWidth == 0;
      if (canMap) {
        final cd = _charDiffOf(r.leftText ?? '', r.rightText ?? '');
        diffRanges = left ? cd?.leftRanges : cd?.rightRanges;
      }
    }
    final diffBg = left
        ? Colors.red.withValues(alpha: isDark ? 0.34 : 0.26)
        : Colors.green.withValues(alpha: isDark ? 0.30 : 0.22);
    final hasDiff = diffRanges != null && diffRanges.isNotEmpty;
    // 左边缘竖条：当前行用主题色，其余用它自己的类型色（新增绿 / 删除红 / 修改橙），
    // 缺失侧不画 —— 让「哪一侧真的变了」在扫视时一眼可见。
    final Color? typeEdge = switch (r.type) {
      DiffRowType.added => Colors.green,
      DiffRowType.deleted => Colors.red,
      DiffRowType.modified => formatOnly ? Colors.blueGrey : Colors.orange,
      DiffRowType.equal => null,
    };
    final Color edge = isCurrent
        ? Theme.of(context).colorScheme.primary
        : (present && typeEdge != null
            ? typeEdge.withValues(alpha: isDark ? 0.85 : 0.75)
            : Colors.transparent);
    // 对齐视图的长按选择：本行属于选区且在选中侧 → 文本区铺一层蓝色（像文本选择）。
    final bool selected = rowIndex >= 0 &&
        _hasAlignedSel &&
        _alignedSelLeft == left &&
        rowIndex >= _alignedSelStart &&
        rowIndex <= _alignedSelEnd &&
        present;
    final Color? selBg = selected ? Colors.blue.withValues(alpha: isDark ? 0.38 : 0.30) : null;
    return Container(
      decoration: BoxDecoration(
        color: sideBg,
        border: Border(left: BorderSide(color: edge, width: 2)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (sign.isNotEmpty)
            SizedBox(
              width: signW,
              child: Text(sign,
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  style: TextStyle(
                      fontSize: _fontSize - 3,
                      height: 1.0,
                      fontWeight: FontWeight.w700,
                      color: signColor)),
            )
          else
            SizedBox(width: signW),
          SizedBox(
            width: numW,
            child: Text(line?.toString() ?? '',
                textAlign: TextAlign.right, maxLines: 1, style: numStyle),
          ),
          const SizedBox(width: 5),
          // 不裁剪：横向滚动由外层负责，长行能一直往右看。
          Expanded(
            child: _withSelectionHandles(
              selBg: selBg,
              showStart: selected && rowIndex == _alignedSelStart,
              showEnd: selected && rowIndex == _alignedSelEnd,
              raw: raw,
              textStyle: textStyle,
              child: _alignedTextWidget(tokenLine, hasDiff, diffRanges, diffBg, text, textStyle, rowIndex),
            ),
          ),
        ],
      ),
    );
  }

  /// 对齐视图选区两端的「水滴」手柄（整块蓝色水滴 + 一根定位竖线，和
  /// 图片里的光标手柄同形）：贴着选区首行左端 / 末行右端，指明选区范围。
  Widget _withSelectionHandles({
    required Color? selBg,
    required bool showStart,
    required bool showEnd,
    required String raw,
    required TextStyle textStyle,
    required Widget child,
  }) {
    final body = selBg == null ? child : ColoredBox(color: selBg, child: child);
    if (!showStart && !showEnd) return body;
    final color = Theme.of(context).colorScheme.primary;
    return LayoutBuilder(builder: (context, constraints) {
      var endX = constraints.maxWidth - 14;
      if (showEnd) {
        final tp = TextPainter(
          text: TextSpan(text: raw.isEmpty ? ' ' : raw, style: textStyle),
          textDirection: TextDirection.ltr,
          maxLines: 1,
        )..layout();
        endX = tp.width;
        if (endX > constraints.maxWidth - 14) endX = constraints.maxWidth - 14;
        tp.dispose();
      }
      return Stack(clipBehavior: Clip.none, children: [
        body,
        if (showStart)
          Positioned(left: 0, bottom: 0, child: CustomPaint(size: const Size(12, 13), painter: _DropHandlePainter(color))),
        if (showEnd)
          Positioned(
              left: endX + 2,
              bottom: 0,
              child: CustomPaint(size: const Size(12, 13), painter: _DropHandlePainter(color))),
      ]);
    });
  }

  /// 对齐视图单元格里的文本渲染（语法高亮优先，其次差异逐字高亮 / 查找高亮 / 纯文本）。
  Widget _alignedTextWidget(
    List<HighlightStyledSegment>? tokenLine,
    bool hasDiff,
    List<({int start, int end})>? diffRanges,
    Color diffBg,
    String text,
    TextStyle textStyle,
    int rowIndex,
  ) {
    if (tokenLine != null) {
      return Text.rich(
          hasDiff
              ? _tokenSpanWithDiff(tokenLine, textStyle, diffRanges!, diffBg)
              : _tokenSpan(tokenLine, textStyle),
          maxLines: _wrap ? null : 1,
          softWrap: _wrap,
          overflow: TextOverflow.visible);
    }
    if (_findQuery.isEmpty) {
      if (hasDiff) {
        return Text.rich(_spansWithBg(text, textStyle, diffRanges!, diffBg),
            maxLines: _wrap ? null : 1, softWrap: _wrap, overflow: TextOverflow.visible);
      }
      return Text(text,
          maxLines: _wrap ? null : 1,
          softWrap: _wrap,
          overflow: TextOverflow.visible,
          style: textStyle);
    }
    return Text.rich(_highlightSpan(text, textStyle, rowIndex),
        maxLines: _wrap ? null : 1, softWrap: _wrap, overflow: TextOverflow.visible);
  }

  /// 把一行文本按查找词切成多段（命中处加底色）。
  TextSpan _highlightSpan(String text, TextStyle style, int rowIndex) {
    final q = _findQuery;
    if (q.isEmpty || text.isEmpty) return TextSpan(text: text, style: style);
    final base = _findCase ? text : text.toLowerCase();
    final needle = _findCase ? q : q.toLowerCase();
    if (needle.isEmpty) return TextSpan(text: text, style: style);
    final isCurrent = rowIndex >= 0 && rowIndex == _findCurrentRow;
    final bg = isCurrent
        ? const Color(0xFFFFA726).withValues(alpha: 0.65)
        : const Color(0xFFFFEB3B).withValues(alpha: 0.45);
    final spans = <TextSpan>[];
    var start = 0;
    var guard = 0;
    while (guard++ < 4000) {
      final i = base.indexOf(needle, start);
      if (i < 0) break;
      if (i > start) {
        spans.add(TextSpan(text: text.substring(start, i), style: style));
      }
      spans.add(TextSpan(
          text: text.substring(i, i + needle.length),
          style: style.copyWith(backgroundColor: bg)));
      start = i + needle.length;
    }
    if (spans.isEmpty) return TextSpan(text: text, style: style);
    if (start < text.length) {
      spans.add(TextSpan(text: text.substring(start), style: style));
    }
    return TextSpan(children: spans, style: style);
  }

  /// 这一行最终显示成什么文本（Tab 展开 + 空白可视化）。
  ///
  /// 渲染和「算宽度」必须用同一份结果，否则展开 Tab 之后两栏会一栏对齐一栏不对齐。
  String _renderText(String raw) {
    var t = raw;
    if (_tabWidth > 0 && t.contains('\t')) {
      t = t.replaceAll('\t', ' ' * _tabWidth);
    }
    if (_showSpace) t = _visualizeSpace(t);
    return t;
  }

  /// 估算两栏的内容宽度（等宽字体按 0.62 字宽，CJK 记 2 个字宽）。
  void _ensureWidths(List<DiffRow> rows) {
    final key = '$_alignedRowsKey|${_fontSize.toStringAsFixed(2)}|$_tabWidth'
        '|$_showSpace|$_syntax|${_diffLang ?? ''}';
    if (key == _widthKey) return;
    _widthKey = key;
    // 语法高亮生效时显示的是原文（Tab 不展开），宽度也要按同一份文本来算，
    // 否则两栏会一栏对齐、一栏差几列。
    final syntax = _syntaxActive;
    var maxLeft = 0;
    var maxRight = 0;
    for (final r in rows) {
      final l = _displayUnits(
          syntax ? (r.leftText ?? '') : _renderText(r.leftText ?? ''));
      final rt = _displayUnits(
          syntax ? (r.rightText ?? '') : _renderText(r.rightText ?? ''));
      if (l > maxLeft) maxLeft = l;
      if (rt > maxRight) maxRight = rt;
    }
    _leftWidth = 39 + maxLeft * _fontSize * 0.62 + 16;
    _rightWidth = 39 + maxRight * _fontSize * 0.62 + 16;
  }

  /// 空格的两种「看不见的差别」：尾随空格、Tab 与空格混用。
  /// 显示成 · 与 → 之后一眼能看出来，且不改变字符宽度（便于对齐）。
  static String _visualizeSpace(String text) {
    if (text.isEmpty) return text;
    final buf = StringBuffer();
    for (var i = 0; i < text.length; i++) {
      final c = text.codeUnitAt(i);
      if (c == 0x20) {
        buf.write('\u00b7'); // ·
      } else if (c == 0x09) {
        buf.write('\u2192'); // →
      } else if (c == 0x00a0) {
        buf.write('\u00b7'); // 不换行空格同样是「看不见的空白」
      } else {
        buf.writeCharCode(c);
      }
    }
    return buf.toString();
  }

  static int _displayUnits(String? text) {
    if (text == null || text.isEmpty) return 0;
    var units = 0;
    for (final c in text.codeUnits) {
      units += c > 0x1100 && (c <= 0x115f || (c >= 0x2e80 && c <= 0xa4cf) || c >= 0xac00) ? 2 : 1;
    }
    return units;
  }

  // ---------- 纵向联动 ----------

  static int _mtimeOf(String path) {
    if (path.isEmpty) return 0;
    try {
      return File(path).statSync().modified.millisecondsSinceEpoch;
    } catch (_) {
      return 0;
    }
  }

  void _markDiskBaseline() {
    _leftMtime = _mtimeOf(_leftPath);
    _rightMtime = _mtimeOf(_rightPath);
    if (_staleDisk) setState(() => _staleDisk = false);
  }

  void _checkDiskChanged() {
    if (!mounted) return;
    if (_leftPath.isEmpty && _rightPath.isEmpty) return;
    var changed = false;
    if (_leftMtime != 0 && _mtimeOf(_leftPath) != _leftMtime) changed = true;
    if (_rightMtime != 0 && _mtimeOf(_rightPath) != _rightMtime) changed = true;
    if (changed && !_staleDisk) setState(() => _staleDisk = true);
  }

  /// 顶部「文件已在磁盘上变化」提示条：不打断操作，只给一个按钮重读。
  Widget _staleBar() {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(10, 2, 6, 2),
      color: cs.tertiaryContainer.withValues(alpha: 0.55),
      child: MediaQuery.withClampedTextScaling(
        maxScaleFactor: 1.15,
        child: Row(children: [
          Icon(Icons.sync_problem, size: 15, color: cs.onTertiaryContainer),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              localizations.diffStaleDisk,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, color: cs.onTertiaryContainer),
            ),
          ),
          TextButton(
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: const Size(0, 30),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: () => unawaited(_reloadFromDisk()),
            child: Text(localizations.diffStaleReload, style: const TextStyle(fontSize: 12)),
          ),
          IconButton(
            tooltip: localizations.diffStaleIgnore,
            icon: const Icon(Icons.close, size: 15),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
            onPressed: () => _markDiskBaseline(),
          ),
        ]),
      ),
    );
  }

  void _syncFromLeft() {
    _bumpDensity();
    _syncVertical(_leftV, _rightV);
  }

  void _syncFromRight() {
    _bumpDensity();
    _syncVertical(_rightV, _leftV);
  }

  /// 两侧行数、行高完全一致，所以「同一像素位置」就是「同一对齐行」。
  void _syncVertical(ScrollController from, ScrollController to) {
    if (!_syncV) return;
    if (_syncingScroll || !from.hasClients || !to.hasClients) return;
    final max = to.position.maxScrollExtent;
    if (max <= 0) return;
    final target = from.offset.clamp(0.0, max);
    if ((to.offset - target).abs() < 0.5) return;
    _syncingScroll = true;
    to.jumpTo(target);
    _syncingScroll = false;
  }

  // ---------- 双指缩放（左右统一字号） ----------

  void _onPinchDown(PointerDownEvent e) {
    _pointers[e.pointer] = e.localPosition;
    if (_pointers.length == 2) {
      final pts = _pointers.values.toList();
      _pinchBase = (pts[0] - pts[1]).distance;
      _pinchStartFont = _fontSize;
    }
  }

  void _onPinchMove(PointerMoveEvent e) {
    if (!_pointers.containsKey(e.pointer)) return;
    _pointers[e.pointer] = e.localPosition;
    if (_pointers.length < 2) return;
    final base = _pinchBase;
    if (base == null || base < 1) return;
    final pts = _pointers.values.toList();
    final dist = (pts[0] - pts[1]).distance;
    final next = (_pinchStartFont * dist / base).clamp(9.0, 26.0);
    if ((next - _fontSize).abs() < 0.25) return;
    // 缩放时保持「顶部那一行」不动（行高变了，像素位置要跟着换算）。
    final anchorRow = _leftV.hasClients ? _leftV.offset / _rowHeight : 0.0;
    final anchorRightRow = _rightV.hasClients ? _rightV.offset / _rowHeight : 0.0;
    setState(() => _fontSize = next);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final h = _rowHeight;
      if (_leftV.hasClients) {
        _leftV.jumpTo((anchorRow * h).clamp(0.0, _leftV.position.maxScrollExtent));
      }
      if (_rightV.hasClients) {
        _rightV.jumpTo((anchorRightRow * h).clamp(0.0, _rightV.position.maxScrollExtent));
      }
    });
  }

  void _onPinchUp(PointerEvent e) {
    _pointers.remove(e.pointer);
    if (_pointers.length < 2) _pinchBase = null;
    if (_pointers.isEmpty) {
      unawaited(SharedPreferencesAsync().setDouble(_fontKey, _fontSize));
    }
  }


}

/// 差异密度条的绘制：行太多时按固定桶数聚合，避免每帧画几万个小矩形。
class _DensityPainter extends CustomPainter {
  _DensityPainter(this.rows, this.isDark, this.vpStart, this.vpEnd,
      [this.marks = const <double>[]]);

  final List<DiffRow> rows;
  final bool isDark;
  final double vpStart;
  final double vpEnd;

  /// 已标记（书签）的差异块在整篇里的相对位置（0~1），画成黄色小刻度。
  final List<double> marks;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = (isDark ? Colors.white10 : Colors.black12));
    if (rows.isEmpty || size.height <= 0) return;

    final buckets = rows.length > 400 ? 400 : rows.length;
    final bucketHeight = size.height / buckets;
    final paint = Paint();
    for (var b = 0; b < buckets; b++) {
      final start = (b * rows.length / buckets).floor();
      final end = (((b + 1) * rows.length / buckets).ceil()).clamp(start + 1, rows.length);
      DiffRowType? type;
      for (var i = start; i < end; i++) {
        final t = rows[i].type;
        if (t == DiffRowType.equal) continue;
        // 一个桶里混了多种时优先显示「新增」—— 绿最能引起注意。
        if (type == null || t == DiffRowType.added) type = t;
      }
      if (type == null) continue;
      paint.color = switch (type) {
        DiffRowType.added => Colors.green.withValues(alpha: 0.9),
        DiffRowType.deleted => Colors.red.withValues(alpha: 0.9),
        DiffRowType.modified => Colors.orange.withValues(alpha: 0.9),
        DiffRowType.equal => Colors.transparent,
      };
      canvas.drawRect(
          Rect.fromLTWH(0, b * bucketHeight, size.width, bucketHeight < 1 ? 1 : bucketHeight), paint);
    }

    // 当前视口的位置（拖动滚动时跟着走，方便知道自己在文件的哪一段）。
    if (vpEnd > vpStart) {
      final top = vpStart * size.height;
      final h = ((vpEnd - vpStart) * size.height).clamp(2.0, size.height);
      final rect = Rect.fromLTWH(0, top, size.width, h);
      canvas.drawRect(rect, Paint()..color = Colors.white.withValues(alpha: 0.16));
      canvas.drawRect(
          rect,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1
            ..color = Colors.white.withValues(alpha: 0.38));
    }

    // 书签刻度：不在视口里也要看得见，所以最后画、用不透明色。
    if (marks.isNotEmpty) {
      final mp = Paint()..color = Colors.amber;
      for (final m in marks) {
        final y = (m * size.height).clamp(0.0, size.height - 3);
        canvas.drawRect(Rect.fromLTWH(0, y, size.width, 3), mp);
      }
    }
  }

  /// 手写比较：这个文件没有（也不值得为它）引入 foundation 的 listEquals。
  static bool _sameMarks(List<double> a, List<double> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  bool shouldRepaint(covariant _DensityPainter oldDelegate) =>
      oldDelegate.rows != rows ||
      oldDelegate.isDark != isDark ||
      oldDelegate.vpStart != vpStart ||
      oldDelegate.vpEnd != vpEnd ||
      !_sameMarks(oldDelegate.marks, marks);
}

/// 统一视图里的一行：符号（'  ' / '- ' / '+ '）+ 行号 + 文本。
/// 一侧的字符 / 行 / 体积 / 换行符信息，供「统计」面板展示。
class _SideInfo {
  final int lines;
  final int chars;
  final int bytes;
  final String newline;
  final String? modified;

  const _SideInfo({
    required this.lines,
    required this.chars,
    required this.bytes,
    required this.newline,
    this.modified,
  });

  String get sizeText => _TextDiffPageState._fmtSize(bytes);
}

class _UnifiedLine {
  final String sign;
  /// 旧文件行号（新增行没有，留空）。
  final int? leftNum;
  /// 新文件行号（删除行没有，留空）。
  final int? rightNum;
  final String text;
  final DiffRowType type;

  /// 对应「对齐行表」里的下标 —— 统一视图是展平的（modified 拆成两行），
  /// 但查找高亮要知道它属于哪一行，所以把来源记下来。
  final int srcRow;

  /// 字符级差异区间（相对 [text]）。统一视图里 modified 被拆成 `-`/`+` 两行，
  /// 两边的差异区间分别来自左/右原文。
  final List<({int start, int end})>? ranges;

  /// 配对行的原文（modified 拆出的 `-` 行存右文本、`+` 行存左文本）。
  /// 仅用于按需懒算 [ranges]，避免 build 时对全表逐行跑字符级 diff。
  final String? pairText;

  /// 若这一行是「折叠了 N 行未变」的占位行，记下折叠段起点，用来点击展开。
  final int? foldFrom;

  const _UnifiedLine(
      this.sign, this.leftNum, this.rightNum, this.text, this.type, this.srcRow,
      {this.ranges, this.pairText, this.foldFrom});
}

/// 一个对比会话的内容快照。
class _DiffTab {
  _DiffTab({
    this.leftText = '',
    this.rightText = '',
    this.leftName = '',
    this.rightName = '',
    this.leftPath = '',
    this.rightPath = '',
  });

  String leftText;
  String rightText;
  String leftName;
  String rightName;
  String leftPath;
  String rightPath;

  String get label {
    final l = leftName.isEmpty ? '—' : leftName;
    final r = rightName.isEmpty ? '—' : rightName;
    return '$l ↔ $r';
  }
}

/// 选区手柄：上方一根定位竖线 + 下方一颗尖朝上的蓝色水滴（对齐视图选区两端）。
class _DropHandlePainter extends CustomPainter {
  final Color color;
  const _DropHandlePainter(this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..isAntiAlias = true;
    final cx = size.width / 2;
    // 定位竖线（对应光标的那根线）
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(cx - 1, 0, 2, size.height * 0.45), const Radius.circular(1)),
      paint,
    );
    // 水滴：尖朝上、圆朝下
    final r = size.width * 0.40;
    final cy = size.height - r - 0.5;
    final tipY = size.height * 0.30;
    final path = Path()
      ..moveTo(cx, tipY)
      ..quadraticBezierTo(cx + r * 0.9, cy - r * 0.7, cx + r, cy)
      ..arcToPoint(Offset(cx - r, cy), radius: Radius.circular(r), clockwise: true)
      ..quadraticBezierTo(cx - r * 0.9, cy - r * 0.7, cx, tipY)
      ..close();
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _DropHandlePainter oldDelegate) => oldDelegate.color != color;
}

/// 忽略规则试运行的 isolate 入口：在后台线程统计命中行数，避免每按键阻塞 UI。
int _countIgnoreHits(List<Object> payload) {
  final re = RegExp(payload[0] as String);
  var hit = 0;
  for (final l in payload[1] as List<String>) {
    if (re.hasMatch(l)) hit++;
  }
  for (final l in payload[2] as List<String>) {
    if (re.hasMatch(l)) hit++;
  }
  return hit;
}
