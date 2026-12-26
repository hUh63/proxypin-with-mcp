import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/ui/toolbox/text_editor_docs.dart';
import 'package:proxypin/utils/rename_template.dart';
import 'package:proxypin/ui/component/utils.dart' as ui_cm;

/// 单个文档重命名（文档列表里每行的「重命名」）。
///
/// 只改文档标题，不动磁盘文件——文档名和 path 是解耦的，改名后保存仍写原路径。
Future<bool> showRenameDocDialog(
  BuildContext context,
  EditorDocument doc, {
  Iterable<String> siblings = const [],
}) async {
  final localizations = AppLocalizations.of(context)!;
  final controller = TextEditingController(text: doc.name);
  controller.selection = TextSelection(baseOffset: 0, extentOffset: doc.name.length);
  String? error;

  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDialogState) {
        String? validate(String v) {
          final e = RenameTemplate.validate(v);
          if (e == 'empty') return localizations.editorNameRequired;
          if (e != null) return localizations.batchRenameInvalid;
          final name = v.trim();
          for (final other in siblings) {
            if (other == name) return localizations.batchRenameConflict;
          }
          return null;
        }

        void submit() {
          final e = validate(controller.text);
          if (e != null) {
            setDialogState(() => error = e);
            return;
          }
          Navigator.pop(ctx, true);
        }

        return AlertDialog(
          title: Text(localizations.docRename),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            TextField(
              controller: controller,
              autofocus: true,
              decoration: InputDecoration(
                isDense: true,
                errorText: error,
                border: const OutlineInputBorder(),
              ),
              onChanged: (_) {
                if (error != null) setDialogState(() => error = null);
              },
              onSubmitted: (_) => submit(),
            ),
            const SizedBox(height: 8),
            Text(
              localizations.docRenameHint,
              style: TextStyle(fontSize: 11.5, color: Theme.of(ctx).colorScheme.onSurfaceVariant),
            ),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(localizations.cancel)),
            FilledButton(onPressed: submit, child: Text(localizations.confirm)),
          ],
        );
      },
    ),
  );

  final newName = controller.text.trim();
  // 关闭动画期间 TextField 仍会重建一次，不能立刻 dispose。
  unawaited(Future<void>.delayed(const Duration(milliseconds: 400), controller.dispose));
  if (ok == true && newName.isNotEmpty && newName != doc.name) {
    doc.name = newName;
    unawaited(EditorDocuments.instance.persist());
    return true;
  }
  return false;
}

class _RenameItem {
  _RenameItem(this.doc, this.oldName);

  final EditorDocument doc;
  final String oldName;
  String newName = '';
  String? error;
}

/// 批量重命名面板。布局照 MT 管理器：
/// 命名模板 → 变量说明 → 查找/替换 → 正则开关 → 取消 / 预览。
Future<void> showBatchRenameSheet(
  BuildContext context,
  List<EditorDocument> docs, {
  VoidCallback? onDone,
}) async {
  if (docs.isEmpty) return;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Theme.of(context).colorScheme.surface,
    builder: (_) => _BatchRenameSheet(targets: List.of(docs), onDone: onDone),
  );
}

class _BatchRenameSheet extends StatefulWidget {
  const _BatchRenameSheet({required this.targets, this.onDone});

  final List<EditorDocument> targets;
  final VoidCallback? onDone;

  @override
  State<_BatchRenameSheet> createState() => _BatchRenameSheetState();
}

class _BatchRenameSheetState extends State<_BatchRenameSheet> {
  late final TextEditingController _pattern =
      TextEditingController(text: RenameTemplate.defaultPattern);
  late final TextEditingController _find = TextEditingController();
  late final TextEditingController _replace = TextEditingController();
  late final TextEditingController _timeFmt =
      TextEditingController(text: RenameTemplate.defaultTimePattern);
  bool _regex = false;

  /// 面板打开时的时间：模板里带 `{T}` 时，预览不能每帧都变一秒。
  final DateTime _sessionTime = DateTime.now();

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  @override
  void initState() {
    super.initState();
    for (final c in [_pattern, _find, _replace, _timeFmt]) {
      c.addListener(_onChanged);
    }
  }

  void _onChanged() => setState(() {});

  @override
  void dispose() {
    for (final c in [_pattern, _find, _replace, _timeFmt]) {
      c.removeListener(_onChanged);
      c.dispose();
    }
    super.dispose();
  }

  /// 算出每个文档的新名字；重名/非法名记在 error 上但不阻断预览。
  List<_RenameItem> _compute(DateTime now) {
    final items = <_RenameItem>[];
    final used = <String>{};
    // 未选中文档的名字先算一次集合：以前是每个 item 都把全表过滤一遍（O(n²)），
    // 而这里每敲一个字都会重算（实时预览）。
    final taken = EditorDocuments.instance.docs
        .where((d) => !widget.targets.any((t) => t.id == d.id))
        .map((d) => d.name)
        .toSet();
    for (var i = 0; i < widget.targets.length; i++) {
      final doc = widget.targets[i];
      final item = _RenameItem(doc, doc.name);
      var name = RenameTemplate.expand(
        _pattern.text,
        name: doc.name,
        index: i,
        time: now,
        timePattern: _timeFmt.text,
      );
      try {
        name = RenameTemplate.applyReplace(name, _find.text, _replace.text, regex: _regex);
      } on FormatException {
        item.error = localizations.batchRenameInvalid;
      }
      name = name.trim();
      item.newName = name;
      item.error ??= _errorOf(name, used, taken);
      used.add(name);
      items.add(item);
    }
    return items;
  }

  String? _errorOf(String name, Set<String> used, Set<String> taken) {
    switch (RenameTemplate.validate(name)) {
      case 'empty':
        return localizations.editorNameRequired;
      case 'illegal':
      case 'tooLong':
        return localizations.batchRenameInvalid;
    }
    if (used.contains(name)) return localizations.batchRenameConflict;
    if (taken.contains(name)) return localizations.batchRenameConflict;
    return null;
  }

  Future<void> _preview() async {
    // 校验正则与模板：正则非法就别往下走。
    if (_regex && _find.text.isNotEmpty) {
      try {
        RegExp(_find.text);
      } on FormatException catch (e) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('${e.message}')));
        return;
      }
    }
    final items = _compute(_sessionTime);
    if (items.every((i) => i.newName == i.oldName)) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(localizations.batchRenameNoChange)),
      );
      return;
    }
    final errors = items.where((i) => i.error != null).length;
    final confirmed = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => _PreviewSheet(items: items, errors: errors),
    );
    if (confirmed != true) return;
    final applied = items.where((i) => i.error == null && i.newName.isNotEmpty).toList();
    for (final i in applied) {
      i.doc.name = i.newName;
    }
    if (applied.isNotEmpty) unawaited(EditorDocuments.instance.persist());
    if (!mounted) return;
    widget.onDone?.call();
    // 先取好文字与 messenger 再 pop：pop 之后这个 State 的 element 会 deactivate，
    // 再去 `of(context)` 就是「查找已失效节点的祖先」。
    final done = localizations.batchRenameDone(applied.length);
    final messenger = ScaffoldMessenger.of(context);
    Navigator.pop(context);
    messenger.showSnackBar(SnackBar(content: Text(done)));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final sample = RenameTemplate.expand(
      _pattern.text,
      name: widget.targets.first.name,
      index: 0,
      timePattern: _timeFmt.text,
    );
    final showTime = _pattern.text.contains('{T}');

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.86),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          // 标题行
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 8, 6),
            child: Row(children: [
              Icon(Icons.drive_file_rename_outline, size: 20, color: scheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(localizations.batchRename,
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
              ),
              Text(localizations.batchRenameCount(widget.targets.length),
                  style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant)),
              IconButton(
                icon: const Icon(Icons.close, size: 20),
                onPressed: () => Navigator.pop(context),
              ),
            ]),
          ),
          Flexible(
            child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(16, 0, 16, 8), children: [
              // 命名模板
              TextField(
                controller: _pattern,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 14),
                decoration: InputDecoration(
                  labelText: localizations.batchRenamePattern,
                  hintText: RenameTemplate.defaultPattern,
                  isDense: true,
                  suffixText: sample,
                  suffixStyle: TextStyle(fontSize: 11.5, color: scheme.primary),
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              // 变量说明（图里的 pill + 说明）
              _varRow('{P}', localizations.batchRenameVarP),
              _varRow('{S}', localizations.batchRenameVarS),
              _varRow('{F}', localizations.batchRenameVarF),
              _varRow('{N}', localizations.batchRenameVarN),
              _varRow('{zN}', localizations.batchRenameVarZ),
              _varRow('{T}', localizations.batchRenameVarT),
              if (showTime) ...[
                const SizedBox(height: 8),
                TextField(
                  controller: _timeFmt,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                  decoration: InputDecoration(
                    labelText: localizations.batchRenameTimeFmt,
                    isDense: true,
                    // 格式说明单独一页（y/MM/dd/HH… 这些不查一下真的记不住）。
                    suffixIcon: IconButton(
                      icon: const Icon(Icons.help_outline, size: 18),
                      tooltip: localizations.timePatternHelp,
                      onPressed: _showTimePatternHelp,
                    ),
                    border: const OutlineInputBorder(),
                  ),
                ),
              ],
              const SizedBox(height: 14),
              // 查找 / 替换
              Row(children: [
                Expanded(
                  child: TextField(
                    controller: _find,
                    style: const TextStyle(fontSize: 13),
                    decoration: InputDecoration(
                      labelText: localizations.batchRenameFind,
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: TextField(
                    controller: _replace,
                    style: const TextStyle(fontSize: 13),
                    decoration: InputDecoration(
                      labelText: localizations.batchRenameReplace,
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ),
              ]),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                value: _regex,
                title: Text(localizations.batchRenameRegex, style: const TextStyle(fontSize: 13)),
                onChanged: (v) => setState(() => _regex = v),
              ),
              Text(
                localizations.batchRenameFindHint,
                style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
              ),
              const SizedBox(height: 12),
              _livePreview(scheme),
            ]),
          ),
          const Divider(height: 1, thickness: 0.3),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
            child: Row(children: [
              TextButton(onPressed: () => Navigator.pop(context), child: Text(localizations.cancel)),
              const Spacer(),
              FilledButton.icon(
                icon: const Icon(Icons.preview_outlined, size: 17),
                label: Text(localizations.batchRenamePreview),
                onPressed: _preview,
              ),
            ]),
          ),
        ]),
      ),
    );
  }

  void _showTimePatternHelp() {
    final sample = RenameTemplate.formatTime(_sessionTime, _timeFmt.text);
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(localizations.timePatternHelp),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            SelectableText(
              localizations.timePatternHelpBody,
              style: const TextStyle(fontSize: 12.5, height: 1.7, fontFamily: 'monospace'),
              contextMenuBuilder: ui_cm.contextMenu,
              ),
            const SizedBox(height: 12),
            Text(
              '${_timeFmt.text}  →  $sample',
              style: const TextStyle(fontSize: 12.5, fontFamily: 'monospace', fontWeight: FontWeight.w600),
            ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(localizations.confirm)),
        ],
      ),
    );
  }

  /// 模板下方的实时预览（前 3 条）：改一个字就看看对不对，
  /// 不用先点「预览」才知道模板写没写错。
  Widget _livePreview(ColorScheme scheme) {
    final items = _compute(_sessionTime);
    final show = items.take(3).toList();
    if (show.isEmpty) return const SizedBox.shrink();
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        for (final it in show)
          Padding(
            padding: const EdgeInsets.only(bottom: 2),
            child: Text(
              '${it.oldName}  →  ${it.newName.isEmpty ? '—' : it.newName}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 11.5,
                height: 1.5,
                color: it.error != null ? scheme.error : scheme.onSurfaceVariant,
              ),
            ),
          ),
        if (items.length > show.length)
          Text(
            '… ${localizations.batchRenameCount(items.length)}',
            style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
          ),
      ]),
    );
  }

  Widget _varRow(String token, String desc) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(4),
          ),
          child: Text(token,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12, height: 1.5)),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(desc,
              style: TextStyle(fontSize: 12, height: 1.5, color: scheme.onSurfaceVariant)),
        ),
      ]),
    );
  }
}

class _PreviewSheet extends StatelessWidget {
  const _PreviewSheet({required this.items, required this.errors});

  final List<_RenameItem> items;
  final int errors;

  @override
  Widget build(BuildContext context) {
    final localizations = AppLocalizations.of(context)!;
    final scheme = Theme.of(context).colorScheme;
    final changed = items.where((i) => i.newName != i.oldName).length;
    return SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 8, 4),
          child: Row(children: [
            Expanded(
              child: Text(
                '${localizations.batchRenamePreview} · ${localizations.batchRenameCount(changed)}',
                style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
              ),
            ),
            IconButton(icon: const Icon(Icons.close, size: 20), onPressed: () => Navigator.pop(context, false)),
          ]),
        ),
        Flexible(
          child: ListView.separated(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            itemCount: items.length,
            separatorBuilder: (_, __) => const SizedBox(height: 6),
            itemBuilder: (context, i) {
              final it = items[i];
              final err = it.error;
              final same = err == null && it.newName == it.oldName;
              return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(
                  flex: 3,
                  child: Text(it.oldName,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant)),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: Icon(Icons.arrow_right_alt, size: 16, color: scheme.onSurfaceVariant),
                ),
                Expanded(
                  flex: 4,
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(
                      it.newName.isEmpty ? '—' : it.newName,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontFamily: 'monospace',
                        color: err != null ? scheme.error : (same ? scheme.onSurfaceVariant : null),
                        fontWeight: err != null || !same ? FontWeight.w600 : null,
                      ),
                    ),
                    if (err != null)
                      Text(err, style: TextStyle(fontSize: 10.5, color: scheme.error)),
                  ]),
                ),
              ]);
            },
          ),
        ),
        if (errors > 0)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '${localizations.batchRenameConflict} · $errors',
                style: TextStyle(fontSize: 11.5, color: scheme.error),
              ),
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
          child: Row(children: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: Text(localizations.cancel)),
            const Spacer(),
            FilledButton(
              onPressed: changed == 0 ? null : () {
                HapticFeedback.lightImpact();
                Navigator.pop(context, true);
              },
              child: Text(localizations.batchRenameApply),
            ),
          ]),
        ),
      ]),
    );
  }
}
