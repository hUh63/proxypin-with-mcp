/*
 * 开发者小工具集：JWT 解码 · UUID 生成 · SHA 哈希 · Cron 表达式
 * 统一浅排版、跟随主题，移动端/桌面端均可直接导航打开。
 *
 * 外壳统一：ToolPillTabs 切页 + 每页一条 ToolActionBar + 每块内容一张 ToolSectionCard。
 */
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:proxypin/network/util/cron_expression.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/ui/component/tool_action_bar.dart';
import 'package:proxypin/ui/component/utils.dart' as ui_cm;

/// 在工具箱展示的入口页：单页 Tab 形式，减少多页面跳转
class DevToolsPage extends StatefulWidget {
  final int initialIndex;

  const DevToolsPage({super.key, this.initialIndex = 0});

  @override
  State<StatefulWidget> createState() => _DevToolsPageState();
}

class _DevToolsPageState extends State<DevToolsPage> {
  late int _index;

  static const List<IconData> _icons = [
    Icons.schedule_outlined,
    Icons.key_outlined,
    Icons.fingerprint,
    Icons.tag_outlined
  ];

  @override
  void initState() {
    super.initState();
    _index = widget.initialIndex.clamp(0, 3);
  }

  /// 四个工具页的胶囊切换条：标签偏长时给有界宽度 + 横向滚动，
  /// 避免在窄屏上被 Flexible 挤成一格（ToolPillTabs 在无界宽度下会报错）。
  Widget _pillTabs(List<String> labels) {
    return LayoutBuilder(builder: (context, constraints) {
      const double minTabWidth = 128;
      final double need = labels.length * minTabWidth;
      if (need <= constraints.maxWidth) {
        return ToolPillTabs(labels: labels, icons: _icons, index: _index, dense: true, onChanged: _select);
      }
      return SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: SizedBox(
          width: need,
          child: ToolPillTabs(
            labels: labels,
            icons: _icons,
            index: _index,
            dense: true,
            expand: false,
            onChanged: _select,
          ),
        ),
      );
    });
  }

  void _select(int index) => setState(() => _index = index);

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(
        title: Text(loc.toolboxDevTools, style: const TextStyle(fontSize: 16)),
        centerTitle: true,
      ),
      body: Column(
        children: [
          _pillTabs([loc.devToolCron, loc.devToolJwt, 'UUID', loc.devToolSha]),
          Expanded(
            child: IndexedStack(
              index: _index,
              children: const [
                CronToolPage(),
                JwtDecodePage(),
                UuidToolPage(),
                ShaHashPage(),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ==================== Cron 表达式 ====================

/// Cron 表达式工具：字段说明 + 常用示例 + 未来执行时间预览
/// 支持「分 时 日 月 星期」，通配符 * , - /
class CronToolPage extends StatefulWidget {
  const CronToolPage({super.key});

  @override
  State<StatefulWidget> createState() => _CronToolPageState();
}

class _CronToolPageState extends State<CronToolPage> {
  final TextEditingController _controller = TextEditingController(text: '0 9 * * 1-5');
  List<DateTime> _nextTimes = [];
  bool _error = false;

  static List<(String, String)> _examples(AppLocalizations loc) => [
    ('0 9 * * 1-5', loc.devToolCronExampleWorkday),
    ('30 8 1 * *', loc.devToolCronExampleMonthly),
    ('0 0 * * *', loc.devToolCronExampleMidnight),
    ('*/15 * * * *', loc.devToolCronExampleEvery15Min),
    ('0 */2 * * *', loc.devToolCronExampleEvery2Hours),
    ('0 12 * * 1', loc.devToolCronExampleMondayNoon),
  ];

  @override
  void initState() {
    super.initState();
    _evaluate(_controller.text);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  String _format(DateTime t) => '${t.year}-'
      '${t.month.toString().padLeft(2, '0')}-'
      '${t.day.toString().padLeft(2, '0')} '
      '${t.hour.toString().padLeft(2, '0')}:'
      '${t.minute.toString().padLeft(2, '0')}';

  void _evaluate(String input) {
    final cron = CronExpression(input);
    final times = <DateTime>[];
    var t = DateTime.now();
    for (var i = 0; i < 6; i++) {
      final next = cron.next(t);
      if (next == null) {
        setState(() {
          _nextTimes = [];
          _error = true;
        });
        return;
      }
      times.add(next);
      t = next;
    }
    setState(() {
      _nextTimes = times;
      _error = false;
    });
  }

  void _copyNextRuns() {
    if (_nextTimes.isEmpty) return;
    final loc = AppLocalizations.of(context)!;
    Clipboard.setData(ClipboardData(text: _nextTimes.map(_format).join('\n')));
    FlutterToastr.show(loc.copied, context);
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final fields = [
      (loc.devToolCronFieldMinute, '0-59'),
      (loc.devToolCronFieldHour, '0-23'),
      (loc.devToolCronFieldDay, '1-31'),
      (loc.devToolCronFieldMonth, '1-12'),
      (loc.devToolCronFieldWeek, loc.devToolCronFieldWeekRange),
    ];
    final input = _controller.text.trim();
    final parts = input.isEmpty ? <String>[] : input.split(RegExp(r'\s+'));

    return Column(children: [
      ToolActionBar(children: [
        ToolActionButton(
          icon: Icons.play_arrow_rounded,
          tooltip: loc.devToolCronParse,
          onPressed: () => _evaluate(_controller.text),
        ),
        ToolActionButton(
          icon: ToolIcons.copy,
          tooltip: loc.copy,
          badge: _nextTimes.length,
          onPressed: _nextTimes.isEmpty ? null : _copyNextRuns,
        ),
      ]),
      Expanded(
        child: ListView(
          padding: const EdgeInsets.only(top: 4, bottom: 14),
          children: [
            ToolSectionCard(
              title: loc.devToolCron,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: _controller,
                    decoration: InputDecoration(
                      labelText: loc.devToolCron,
                      hintText: loc.devToolCronHint,
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                    onSubmitted: _evaluate,
                  ),
                  if (_error)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(loc.devToolCronParseError,
                          style: TextStyle(color: cs.error, fontSize: 13)),
                    ),
                ],
              ),
            ),
            ToolSectionCard(
              title: loc.devToolCronNextRuns,
              child: _nextTimes.isEmpty
                  ? Text(_error ? loc.devToolCronParseError : '—',
                      style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant))
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final t in _nextTimes)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 2),
                            child: Row(children: [
                              Icon(Icons.schedule, size: 15, color: cs.outline),
                              const SizedBox(width: 6),
                              Text(_format(t), style: const TextStyle(fontSize: 14, fontFamily: 'monospace')),
                            ]),
                          ),
                      ],
                    ),
            ),
            ToolSectionCard(
              title: loc.devToolCronFieldHelp,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Table(
                    columnWidths: const {
                      0: FlexColumnWidth(1.2),
                      1: FlexColumnWidth(1),
                      2: FlexColumnWidth(1.6)
                    },
                    border: TableBorder.all(color: cs.outlineVariant.withValues(alpha: 0.6), width: 0.5),
                    children: [
                      for (final (i, f) in fields.indexed)
                        TableRow(children: [
                          Padding(padding: const EdgeInsets.all(6), child: Text(f.$1, style: const TextStyle(fontSize: 13))),
                          Padding(
                              padding: const EdgeInsets.all(6),
                              child: Text(f.$2, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant))),
                          Padding(
                              padding: const EdgeInsets.all(6),
                              child: Text(parts.length > i ? parts[i] : '-',
                                  style: const TextStyle(fontSize: 12, fontFamily: 'monospace'))),
                        ]),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(loc.devToolCronWildcardHint, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                ],
              ),
            ),
            ToolSectionCard(
              title: loc.devToolCronExamples,
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final (expr, desc) in _examples(loc))
                    ActionChip(
                      label: Text(desc, style: const TextStyle(fontSize: 12)),
                      tooltip: expr,
                      onPressed: () {
                        _controller.text = expr;
                        _evaluate(expr);
                      },
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    ]);
  }
}

// ==================== JWT 解码 ====================

class JwtDecodePage extends StatefulWidget {
  const JwtDecodePage({super.key});

  @override
  State<StatefulWidget> createState() => _JwtDecodePageState();
}

class _JwtDecodePageState extends State<JwtDecodePage> {
  final TextEditingController _controller = TextEditingController();

  String? _header;
  String? _payload;
  String? _error;
  Map<String, dynamic>? _claims;

  void _decode(AppLocalizations loc) {
    setState(() {
      _header = null;
      _payload = null;
      _error = null;
      _claims = null;
    });
    final token = _controller.text.trim().replaceFirst(RegExp('^Bearer ', caseSensitive: false), '');
    final parts = token.split('.');
    if (parts.length < 2) {
      setState(() => _error = loc.devToolJwtInvalid);
      return;
    }
    try {
      final header = utf8.decode(_base64UrlDecode(parts[0]));
      final payload = utf8.decode(_base64UrlDecode(parts[1]));
      final headerMap = jsonDecode(header);
      // `alg=none` 的 JWT 允许空 payload（形如 `header..`）。原来这里无条件再
      // jsonDecode 一次 payload：payload 为空时 jsonDecode('') 直接抛，被外层
      // catch 兜成「解码失败」，header 明明已经解出来了却什么都不显示。
      final claims = payload.trim().isEmpty ? null : jsonDecode(payload);
      setState(() {
        _header = const JsonEncoder.withIndent('  ').convert(headerMap);
        _payload = claims == null ? null : const JsonEncoder.withIndent('  ').convert(claims);
        _claims = claims is Map<String, dynamic> ? claims : null;
      });
    } catch (e) {
      setState(() => _error = loc.devToolJwtDecodeFailed('$e'));
    }
  }

  /// 补齐 Base64Url padding
  List<int> _base64UrlDecode(String input) {
    var s = input.replaceAll('-', '+').replaceAll('_', '/');
    final pad = (4 - s.length % 4) % 4;
    s += '=' * pad;
    return base64.decode(s);
  }

  String? _expText() {
    final exp = _claims?['exp'];
    if (exp is! num) return null;
    final t = DateTime.fromMillisecondsSinceEpoch(exp.toInt() * 1000);
    final expired = t.isBefore(DateTime.now());
    final loc = AppLocalizations.of(context)!;
    return loc.devToolJwtExpiry('${t.toLocal()}', expired ? loc.devToolJwtExpired : loc.devToolJwtValid);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _copy(String? body) {
    if (body == null || body.isEmpty) return;
    Clipboard.setData(ClipboardData(text: body));
    FlutterToastr.show(AppLocalizations.of(context)!.aiCopied, context);
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final exp = _expText();
    return Column(children: [
      ToolActionBar(children: [
        ToolActionButton(icon: Icons.key_outlined, tooltip: loc.decode, onPressed: () => _decode(loc)),
        ToolActionButton(
          icon: ToolIcons.copy,
          tooltip: '${loc.copy} ${loc.jwtPayload}',
          onPressed: _payload == null ? null : () => _copy(_payload),
        ),
      ]),
      Expanded(
        child: ListView(
          padding: const EdgeInsets.only(top: 4, bottom: 14),
          children: [
            ToolSectionCard(
              title: loc.devToolJwtLabel,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: _controller,
                    maxLines: 5,
                    decoration: InputDecoration(
                      labelText: loc.devToolJwtLabel,
                      hintText: loc.devToolJwtHint,
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(_error!, style: TextStyle(color: cs.error, fontSize: 13)),
                    ),
                ],
              ),
            ),
            if (_header != null)
              ToolSectionCard(
                title: loc.jwtHeader,
                trailing: ToolActionButton(
                  icon: ToolIcons.copy,
                  tooltip: loc.copy,
                  onPressed: () => _copy(_header),
                ),
                child: _codeBox(context, _header!),
              ),
            if (_payload != null)
              ToolSectionCard(
                title: loc.jwtPayload,
                trailing: ToolActionButton(
                  icon: ToolIcons.copy,
                  tooltip: loc.copy,
                  onPressed: () => _copy(_payload),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _codeBox(context, _payload!),
                    if (exp != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(loc.devToolJwtExpLabel(exp), style: const TextStyle(fontSize: 13)),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    ]);
  }

  Widget _codeBox(BuildContext context, String body) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.outlineVariant, width: 1),
      ),
      child: SelectableText(body,
          style: TextStyle(fontSize: 13, fontFamily: 'monospace', color: cs.onSurface),
          contextMenuBuilder: ui_cm.contextMenu),
    );
  }
}

// ==================== UUID ====================

class UuidToolPage extends StatefulWidget {
  const UuidToolPage({super.key});

  @override
  State<StatefulWidget> createState() => _UuidToolPageState();
}

class _UuidToolPageState extends State<UuidToolPage> {
  final List<String> _uuids = [];
  final Random _random = Random();
  int _count = 5;
  bool _uppercase = false;

  String _gen() {
    String hex(int n) => List.generate(n, (_) => _random.nextInt(16).toRadixString(16)).join();
    var v = '${hex(8)}-${hex(4)}-4${hex(3)}-${hex(4)}-${hex(12)}';
    return _uppercase ? v.toUpperCase() : v;
  }

  void _generate() {
    setState(() => _uuids
      ..clear()
      ..addAll(List.generate(_count.clamp(1, 50), (_) => _gen())));
  }

  void _copyAll() {
    if (_uuids.isEmpty) return;
    final loc = AppLocalizations.of(context)!;
    Clipboard.setData(ClipboardData(text: _uuids.join('\n')));
    FlutterToastr.show(loc.devToolCopiedAll, context);
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return Column(children: [
      ToolActionBar(children: [
        ToolActionButton(
          icon: Icons.refresh,
          tooltip: loc.devToolUuidGenerate,
          onPressed: _generate,
          badge: _uuids.isEmpty ? null : _uuids.length,
        ),
        ToolActionButton(
          icon: ToolIcons.copy,
          tooltip: loc.devToolCopyAll,
          onPressed: _uuids.isEmpty ? null : _copyAll,
        ),
      ]),
      Expanded(
        child: ListView(
          padding: const EdgeInsets.only(top: 4, bottom: 14),
          children: [
            ToolSectionCard(
              title: 'UUID',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(children: [
                    Text(loc.devToolUuidCount, style: const TextStyle(fontSize: 13)),
                    Expanded(
                      child: Slider(
                        value: _count.toDouble(),
                        min: 1,
                        max: 20,
                        divisions: 19,
                        label: '$_count',
                        onChanged: (v) => setState(() => _count = v.round()),
                      ),
                    ),
                    SwitchWidgetLite(
                      value: _uppercase,
                      label: loc.devToolUuidUppercase,
                      onChanged: (v) => setState(() => _uppercase = v),
                    ),
                  ]),
                  if (_uuids.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 18),
                      child: Center(
                        child: Text(loc.devToolUuidEmpty,
                            style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
                      ),
                    )
                  else
                    for (final u in _uuids)
                      InkWell(
                        borderRadius: BorderRadius.circular(10),
                        onTap: () {
                          Clipboard.setData(ClipboardData(text: u));
                          FlutterToastr.show(loc.aiCopied, context);
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 2),
                          child: Row(children: [
                            Expanded(
                              child: SelectableText(u,
                                  style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
                                  contextMenuBuilder: ui_cm.contextMenu),
                            ),
                            Icon(Icons.copy, size: 15, color: cs.onSurfaceVariant),
                          ]),
                        ),
                      ),
                ],
              ),
            ),
          ],
        ),
      ),
    ]);
  }
}

/// 轻量开关（带文字标签）
class SwitchWidgetLite extends StatelessWidget {
  final bool value;
  final String label;
  final ValueChanged<bool> onChanged;

  const SwitchWidgetLite({super.key, required this.value, required this.label, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    return Row(children: [
      Text(label, style: const TextStyle(fontSize: 13)),
      Switch(value: value, onChanged: onChanged),
    ]);
  }
}

// ==================== SHA 哈希 ====================

class ShaHashPage extends StatefulWidget {
  const ShaHashPage({super.key});

  @override
  State<StatefulWidget> createState() => _ShaHashPageState();
}

class _ShaHashPageState extends State<ShaHashPage> {
  final TextEditingController _controller = TextEditingController();

  Map<String, String> get _hashes {
    final input = utf8.encode(_controller.text);
    return {
      'SHA-1': sha1.convert(input).toString(),
      'SHA-256': sha256.convert(input).toString(),
      'SHA-512': sha512.convert(input).toString(),
    };
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _copyAll() {
    final loc = AppLocalizations.of(context)!;
    final text = _hashes.entries.map((e) => '${e.key}: ${e.value}').join('\n');
    Clipboard.setData(ClipboardData(text: text));
    FlutterToastr.show(loc.copied, context);
  }

  void _copyOne(BuildContext context, String value) {
    Clipboard.setData(ClipboardData(text: value));
    FlutterToastr.show(AppLocalizations.of(context)!.aiCopied, context);
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return Column(children: [
      ToolActionBar(children: [
        ToolActionButton(icon: ToolIcons.copy, tooltip: loc.copy, onPressed: _copyAll),
        ToolActionButton(icon: ToolIcons.clear, tooltip: loc.clear, onPressed: () => _controller.clear()),
      ]),
      Expanded(
        child: ListView(
          padding: const EdgeInsets.only(top: 4, bottom: 14),
          children: [
            ToolSectionCard(
              title: loc.devToolShaInput,
              child: TextField(
                controller: _controller,
                maxLines: 4,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  labelText: loc.devToolShaInput,
                  isDense: true,
                  border: const OutlineInputBorder(),
                ),
              ),
            ),
            for (final entry in _hashes.entries)
              ToolSectionCard(
                title: entry.key,
                trailing: ToolActionButton(
                  icon: ToolIcons.copy,
                  tooltip: loc.copy,
                  onPressed: () => _copyOne(context, entry.value),
                ),
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: cs.outlineVariant, width: 1),
                  ),
                  child: SelectableText(entry.value,
                      style: TextStyle(fontSize: 12, fontFamily: 'monospace', color: cs.onSurface),
                      contextMenuBuilder: ui_cm.contextMenu),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
              child: Text(loc.devToolShaNote, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
            ),
          ],
        ),
      ),
    ]);
  }
}
