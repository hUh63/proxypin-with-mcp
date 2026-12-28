import 'package:flutter/material.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/util/request_action_runner.dart';
import 'package:proxypin/utils/request_actions.dart';
import 'package:proxypin/ui/component/utils.dart' as ui_cm;

bool _isUsableAction(RequestAction a) {
  if (!a.enabled) return false;
  switch (a.type) {
    case RequestActionType.script:
      return a.script.trim().isNotEmpty;
    case RequestActionType.webhook:
      return a.endpoint.trim().isNotEmpty;
    case RequestActionType.replayProxy:
      return a.endpoint.trim().contains(':');
  }
}

String _actionTypeLabel(AppLocalizations loc, RequestActionType type) {
  switch (type) {
    case RequestActionType.script:
      return loc.requestActionTypeScript;
    case RequestActionType.webhook:
      return loc.requestActionTypeWebhook;
    case RequestActionType.replayProxy:
      return loc.requestActionTypeReplayProxy;
  }
}

IconData _actionTypeIcon(RequestActionType type) {
  switch (type) {
    case RequestActionType.script:
      return Icons.code;
    case RequestActionType.webhook:
      return Icons.webhook_outlined;
    case RequestActionType.replayProxy:
      return Icons.swap_calls;
  }
}

/// 请求列表「自定义动作」：选一个用户配置的动作对这条请求执行（issue #1061）。
Future<void> showRequestActionPicker(BuildContext context, HttpRequest request) async {
  final actions = await RequestActionStore.load();
  if (!context.mounted) return;
  final selected = await showDialog<RequestAction>(
    context: context,
    builder: (dialogContext) {
      final loc = AppLocalizations.of(dialogContext)!;
      final usable = actions.where(_isUsableAction).toList();
      return SimpleDialog(
        title: Text(loc.requestAction),
        children: [
          if (usable.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 4, 24, 12),
              child: Text(loc.requestActionEmpty),
            ),
          ...usable.map((a) => SimpleDialogOption(
                onPressed: () => Navigator.pop(dialogContext, a),
                child: Row(children: [
                  Icon(_actionTypeIcon(a.type), size: 20),
                  const SizedBox(width: 8),
                  Expanded(child: Text(a.name.isEmpty ? a.id : a.name, overflow: TextOverflow.ellipsis)),
                ]),
              )),
          const Divider(height: 1),
          SimpleDialogOption(
            onPressed: () {
              Navigator.pop(dialogContext);
              showRequestActionsManager(context);
            },
            child: Row(children: [
              const Icon(Icons.tune, size: 20),
              const SizedBox(width: 8),
              Text(loc.requestActionManage),
            ]),
          ),
        ],
      );
    },
  );
  if (selected == null || !context.mounted) return;
  await runRequestAction(context, selected, request);
}

/// 执行一个自定义动作并弹出结果（console 日志 + 返回值）。
Future<void> runRequestAction(BuildContext context, RequestAction action, HttpRequest request) async {
  final rootNav = Navigator.of(context, rootNavigator: true);
  var loadingOpen = true;
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) {
      final loc = AppLocalizations.of(ctx)!;
      return AlertDialog(
        content: Row(children: [
          const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
          const SizedBox(width: 16),
          Expanded(child: Text('${loc.requestActionRunning}: ${action.name}')),
        ]),
      );
    },
  );
  final result = await RequestActionRunner.run(action, request);
  if (loadingOpen && rootNav.canPop()) {
    loadingOpen = false;
    rootNav.pop();
  }
  if (!context.mounted) return;
  await showRequestActionResultDialog(context, action, result);
}

Future<void> showRequestActionResultDialog(
    BuildContext context, RequestAction action, RequestActionResult result) {
  final loc = AppLocalizations.of(context)!;
  return showDialog<void>(
    context: context,
    builder: (ctx) {
      final theme = Theme.of(ctx);
      final hasOutput = result.output != null && result.output!.trim().isNotEmpty;
      return AlertDialog(
        title: Text('${loc.requestActionResult} · ${action.name}'),
        content: SizedBox(
          width: 460,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!result.ok)
                  Text(
                    '${loc.requestActionFailed}: ${result.error ?? ''}',
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                if (hasOutput) ...[
                  Text(loc.requestActionOutput, style: theme.textTheme.labelMedium),
                  const SizedBox(height: 4),
                  SelectableText(result.output!, style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5), contextMenuBuilder: ui_cm.contextMenu),
                  const SizedBox(height: 8),
                ],
                if (result.logs.isNotEmpty) ...[
                  Text('console', style: theme.textTheme.labelMedium),
                  const SizedBox(height: 4),
                  SelectableText(result.logs.join('\n'),
                      style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5), contextMenuBuilder: ui_cm.contextMenu),
                ],
                if (result.ok && !hasOutput && result.logs.isEmpty)
                  Text(loc.operationSuccess),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(loc.close)),
        ],
      );
    },
  );
}

/// 管理（新增 / 编辑 / 删除）自定义动作。
Future<void> showRequestActionsManager(BuildContext context) async {
  await showDialog<void>(context: context, builder: (_) => const _RequestActionsManagerDialog());
}

class _RequestActionsManagerDialog extends StatefulWidget {
  const _RequestActionsManagerDialog();

  @override
  State<_RequestActionsManagerDialog> createState() => _RequestActionsManagerDialogState();
}

class _RequestActionsManagerDialogState extends State<_RequestActionsManagerDialog> {
  List<RequestAction> _actions = <RequestAction>[];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final list = await RequestActionStore.load();
    if (!mounted) return;
    setState(() {
      _actions = list;
      _loading = false;
    });
  }

  Future<void> _persist() async {
    await RequestActionStore.save(_actions);
  }

  Future<void> _edit([RequestAction? action]) async {
    final draft = await showDialog<RequestAction>(
      context: context,
      builder: (_) => _RequestActionEditorDialog(action: action),
    );
    if (draft == null || !mounted) return;
    setState(() {
      if (action == null) {
        _actions.add(draft);
      } else {
        final idx = _actions.indexWhere((a) => a.id == action.id);
        if (idx >= 0) {
          _actions[idx] = draft;
        } else {
          _actions.add(draft);
        }
      }
    });
    await _persist();
  }

  Future<void> _remove(RequestAction action) async {
    setState(() => _actions.removeWhere((a) => a.id == action.id));
    await _persist();
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    return AlertDialog(
      title: Row(children: [
        Expanded(child: Text(loc.requestActionManage)),
        IconButton(
          tooltip: loc.add,
          icon: const Icon(Icons.add),
          onPressed: () => _edit(),
        ),
      ]),
      content: SizedBox(
        width: 480,
        height: 360,
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : _actions.isEmpty
                ? Center(child: Text(loc.requestActionEmpty, textAlign: TextAlign.center))
                : ListView.builder(
                    itemCount: _actions.length,
                    itemBuilder: (_, i) {
                      final a = _actions[i];
                      final preview = a.type == RequestActionType.script
                          ? a.script.trim().replaceAll(RegExp(r'\s+'), ' ')
                          : '${a.method} ${a.endpoint}'.trim();
                      return ListTile(
                        dense: true,
                        leading: Icon(_actionTypeIcon(a.type), size: 20),
                        title: Text(a.name.isEmpty ? a.id : a.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text('${_actionTypeLabel(loc, a.type)} · $preview',
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        onTap: () => _edit(a),
                        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                          Switch(
                            value: a.enabled,
                            onChanged: (v) async {
                              setState(() => a.enabled = v);
                              await _persist();
                            },
                          ),
                          IconButton(
                            tooltip: loc.delete,
                            icon: const Icon(Icons.delete_outline, size: 20),
                            onPressed: () => _remove(a),
                          ),
                        ]),
                      );
                    },
                  ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(loc.close)),
      ],
    );
  }
}

class _RequestActionEditorDialog extends StatefulWidget {
  final RequestAction? action;

  const _RequestActionEditorDialog({this.action});

  @override
  State<_RequestActionEditorDialog> createState() => _RequestActionEditorDialogState();
}

class _RequestActionEditorDialogState extends State<_RequestActionEditorDialog> {
  late final TextEditingController _name;
  late final TextEditingController _script;
  late final TextEditingController _endpoint;
  late final TextEditingController _headers;
  late final TextEditingController _body;
  late RequestActionType _type;
  late String _method;

  @override
  void initState() {
    super.initState();
    final a = widget.action;
    _name = TextEditingController(text: a?.name ?? '');
    _type = a?.type ?? RequestActionType.script;
    _script = TextEditingController(
        text: a != null && a.script.isNotEmpty ? a.script : RequestActionStore.defaultScript);
    _endpoint = TextEditingController(text: a?.endpoint ?? '');
    _headers = TextEditingController(text: a?.headersText ?? '');
    _body = TextEditingController(text: a?.bodyTemplate ?? '');
    _method = (a?.method ?? 'POST').trim().isEmpty ? 'POST' : a!.method.trim();
  }

  @override
  void dispose() {
    _name.dispose();
    _script.dispose();
    _endpoint.dispose();
    _headers.dispose();
    _body.dispose();
    super.dispose();
  }

  void _save() {
    final name = _name.text.trim();
    final draft = RequestAction(
      id: widget.action?.id,
      name: name.isEmpty ? (widget.action?.name.isNotEmpty == true ? widget.action!.name : 'Action') : name,
      type: _type,
      script: _script.text,
      endpoint: _endpoint.text.trim(),
      method: _method,
      headersText: _headers.text,
      bodyTemplate: _body.text,
      enabled: widget.action?.enabled ?? true,
    );
    Navigator.pop(context, draft);
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    final methods = ['POST', 'PUT', 'PATCH', 'GET', 'DELETE'];
    return AlertDialog(
      title: Text(widget.action == null ? loc.add : loc.edit),
      content: SizedBox(
        width: 560,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: _name,
                decoration: InputDecoration(labelText: loc.name, isDense: true),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<RequestActionType>(
                initialValue: _type,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: loc.requestActionType,
                  border: const OutlineInputBorder(),
                  isDense: true,
                ),
                items: [
                  for (final t in RequestActionType.values)
                    DropdownMenuItem(
                      value: t,
                      child: Row(children: [
                        Icon(_actionTypeIcon(t), size: 18),
                        const SizedBox(width: 8),
                        Expanded(child: Text(_actionTypeLabel(loc, t), overflow: TextOverflow.ellipsis)),
                      ]),
                    ),
                ],
                onChanged: (v) => setState(() => _type = v ?? _type),
              ),
              const SizedBox(height: 12),
              if (_type == RequestActionType.script) ...[
                Text(loc.requestActionScript, style: Theme.of(context).textTheme.labelMedium),
                const SizedBox(height: 6),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 340),
                  child: TextField(
                    controller: _script,
                    maxLines: null,
                    minLines: 12,
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
                    decoration: const InputDecoration(border: OutlineInputBorder(), isDense: true),
                  ),
                ),
              ],
              if (_type == RequestActionType.webhook) ...[
                TextField(
                  controller: _endpoint,
                  decoration: InputDecoration(
                    labelText: loc.requestActionWebhookUrl,
                    hintText: 'https://open.feishu.cn/open-apis/bot/v2/hook/...',
                    border: const OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<String>(
                  initialValue: methods.contains(_method) ? _method : 'POST',
                  isExpanded: true,
                  decoration: InputDecoration(
                    labelText: loc.requestActionMethod,
                    border: const OutlineInputBorder(),
                    isDense: true,
                  ),
                  items: [
                    for (final m in methods) DropdownMenuItem(value: m, child: Text(m)),
                  ],
                  onChanged: (v) => setState(() => _method = v ?? 'POST'),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _headers,
                  maxLines: 3,
                  minLines: 2,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                  decoration: InputDecoration(
                    labelText: loc.requestActionHeaders,
                    border: const OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _body,
                  maxLines: 5,
                  minLines: 3,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                  decoration: InputDecoration(
                    labelText: loc.requestActionBodyTemplate,
                    helperText: loc.requestActionTemplateHint,
                    helperMaxLines: 2,
                    border: const OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
              ],
              if (_type == RequestActionType.replayProxy) ...[
                TextField(
                  controller: _endpoint,
                  style: const TextStyle(fontFamily: 'monospace'),
                  decoration: InputDecoration(
                    labelText: loc.requestActionProxyAddr,
                    hintText: '127.0.0.1:7890',
                    border: const OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(loc.cancel)),
        FilledButton(onPressed: _save, child: Text(loc.save)),
      ],
    );
  }
}
