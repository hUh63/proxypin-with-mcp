import 'package:flutter/material.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/mcp/mcp_service.dart';
import 'package:proxypin/network/bin/configuration.dart';

/// 「上游协议栈端点」开关（[McpService]，实现见 `lib/mcp/mcp_service.dart`）。
///
/// 这是**上游原版**的 MCP 实现（MCP 2024-11-05 + Streamable HTTP，默认端口 9127）：
/// 工具集 = 官方只读流量工具 + McpActions 的规则写操作。和自研端点（`mcpPort`，默认 9010）
/// 是两个独立服务，可以同时开、也可以只用其中一个。
///
/// 默认关：多开一个端点就多一份抓包索引（各 1000 条）与内存。自研那套是它的功能超集，
/// 这个开关主要用于对照、以及迁就只认旧协议细节的客户端。
class McpLegacyStackTile extends StatefulWidget {
  const McpLegacyStackTile({super.key});

  @override
  State<McpLegacyStackTile> createState() => _McpLegacyStackTileState();
}

class _McpLegacyStackTileState extends State<McpLegacyStackTile> {
  bool _busy = false;

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  Future<void> _toggle(bool on) async {
    final conf = Configuration.loaded;
    if (conf == null) {
      // 配置还没加载完就点了：给个明确提示，别让人以为开关坏了。
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(localizations.mcpLegacyStackHint)));
      return;
    }
    setState(() => _busy = true);
    try {
      if (on) {
        await McpService.instance.start(conf);
      } else {
        await McpService.instance.stop();
      }
      conf.mcpLegacyStackEnabled = on;
      await conf.flushConfig();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 这套端点的 token 是它自己生成的，和内置端点不是同一个 —— 用的时候得知道。
  String _tokenSuffix() {
    final token = McpService.instance.token;
    if (token == null || token.isEmpty) return '';
    final shown = token.length <= 8 ? token : token.substring(0, 8);
    return ' · token $shown…';
  }

  @override
  Widget build(BuildContext context) {
    final conf = Configuration.loaded;
    final running = McpService.instance.isRunning;
    final port = McpService.instance.port ?? McpService.defaultPort;
    final scheme = Theme.of(context).colorScheme;
    return SwitchListTile(
      dense: true,
      secondary: Icon(Icons.hub_outlined, size: 20, color: scheme.primary),
      value: conf?.mcpLegacyStackEnabled ?? false,
      onChanged: _busy ? null : _toggle,
      title: Row(children: [
        Flexible(
          child: Text(localizations.mcpLegacyStack,
              style: const TextStyle(fontSize: 14), overflow: TextOverflow.ellipsis),
        ),
        if (running) ...[
          const SizedBox(width: 6),
          Container(width: 6, height: 6, decoration: BoxDecoration(color: Colors.green, shape: BoxShape.circle)),
          const SizedBox(width: 4),
          Text(':$port', style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant)),
        ],
      ]),
      subtitle: Text(
        running
            ? '${localizations.mcpLegacyStackRunning('127.0.0.1:$port')}'
                '${_tokenSuffix()}'
            : localizations.mcpLegacyStackHint,
        style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
      ),
    );
  }
}
