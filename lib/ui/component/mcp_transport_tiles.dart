import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/network/bin/configuration.dart';
import 'package:proxypin/network/mcp/mcp_server.dart';

/// MCP「传输增强」设置卡片：Unix domain socket + h2c（明文 HTTP/2）。
///
/// 这两项都是**默认关闭的额外监听**，不动原有 HTTP/1.1 端口：
///   - Unix socket：同机客户端跳过整条 TCP 栈，也不占 TCP 端口；
///   - h2c：支持 prior-knowledge HTTP/2 的客户端可以彻底去掉连接建立与头部开销。
/// 改了之后需要重启 MCP 服务才生效，组件里直接 restart 并提示。
class McpTransportTiles extends StatefulWidget {
  const McpTransportTiles({super.key, required this.configuration});

  final Configuration configuration;

  @override
  State<McpTransportTiles> createState() => _McpTransportTilesState();
}

class _McpTransportTilesState extends State<McpTransportTiles> {
  String? _socketPath;
  bool _h2c = false;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  void _reload() {
    _socketPath = widget.configuration.mcpUnixSocketPath;
    _h2c = widget.configuration.mcpH2cEnabled;
  }

  int get _h2Port {
    final configured = widget.configuration.mcpH2cPort;
    if (configured > 0) return configured;
    return widget.configuration.mcpPort + 1;
  }

  Future<void> _apply({String? path, bool? h2c}) async {
    final c = widget.configuration;
    if (path != null) {
      c.mcpUnixSocketPath = path.trim().isEmpty ? null : path.trim();
    }
    if (h2c != null) {
      c.mcpH2cEnabled = h2c;
    }
    ConfigAutoSave.markChanged();
    if (!mounted) return;
    setState(_reload);
    final loc = AppLocalizations.of(context)!;
    if (McpServer().isRunning) {
      await McpServer().restart();
      if (!mounted) return;
      FlutterToastr.show(loc.mcpTransportRestartHint, context);
    }
  }

  Future<void> _editSocketPath() async {
    final loc = AppLocalizations.of(context)!;
    final ctrl = TextEditingController(text: _socketPath ?? '');
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(loc.mcpUnixSocket),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: ctrl,
              decoration: const InputDecoration(hintText: '/tmp/proxypin-mcp.sock'),
            ),
            const SizedBox(height: 8),
            Text(loc.mcpUnixSocketDesc,
                style: const TextStyle(fontSize: 12, color: Colors.grey)),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, ''),
            child: Text(loc.clear),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(loc.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            child: Text(loc.confirm),
          ),
        ],
      ),
    );
    // 对话框关闭动画期间 builder 还会重建一次，延迟释放 controller
    unawaited(Future<void>.delayed(const Duration(milliseconds: 400), ctrl.dispose));
    if (result == null) return;
    await _apply(path: result);
  }

  /// 「实际是否在监听」的小圆点：配置是配置，运行是运行，两回事。
  /// 用户填了路径但服务没跑 / 端口被占，只看配置是看不出来的。
  Widget _liveDot(bool live) {
    return Tooltip(
      message: live
          ? AppLocalizations.of(context)!.mcpTransportListening
          : AppLocalizations.of(context)!.mcpTransportNotListening,
      child: Icon(Icons.circle,
          size: 8, color: live ? Colors.green : Colors.grey.shade400),
    );
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    final path = _socketPath;
    final hasPath = path != null && path.isNotEmpty;
    final server = McpServer();
    final liveSocket = server.unixSocketPath;
    final liveH2 = server.h2cPort;
    return Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Text(
              loc.mcpTransportTitle,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: Theme.of(context).colorScheme.primary,
              ),
            ),
          ),
          // Windows：Dart 的 dart:io 没有 AF_UNIX，也没有命名管道的 HTTP 服务实现
          // （HttpServer.bind 根本不接受 \\.\pipe\ 路径）。要支持只能 FFI 手写
          // CreateNamedPipe + 自己解析 HTTP，成本远超收益，所以这里直接置灰说明，
          // 而不是让用户填了路径却什么都没发生。
          ListTile(
            enabled: !Platform.isWindows,
            title: Text(loc.mcpUnixSocket),
            subtitle: Text(
              Platform.isWindows
                  ? loc.mcpUnixSocketWindowsUnsupported
                  : (hasPath ? path : loc.mcpUnixSocketDesc),
              style: const TextStyle(fontSize: 12),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: Row(mainAxisSize: MainAxisSize.min, children: [
              if (!Platform.isWindows) ...[
                _liveDot(liveSocket != null),
                const SizedBox(width: 8),
              ],
              Icon(Icons.edit_outlined,
                  size: 20,
                  color: Platform.isWindows ? Colors.grey.shade400 : null),
            ]),
            onTap: Platform.isWindows ? null : _editSocketPath,
          ),
          const Divider(height: 0),
          SwitchListTile(
            secondary: _liveDot(liveH2 != null),
            title: Text(loc.mcpH2c),
            subtitle: Text(
              liveH2 != null
                  ? '${loc.mcpH2cDesc('$_h2Port')} · ${loc.mcpTransportListening} :$liveH2'
                  : loc.mcpH2cDesc('$_h2Port'),
              style: const TextStyle(fontSize: 12),
            ),
            value: _h2c,
            onChanged: (v) => _apply(h2c: v),
          ),
        ],
      ),
    );
  }
}
