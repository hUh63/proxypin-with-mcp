import 'package:flutter/material.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/utils/reachability_probe_log.dart';

/// ICMP 探测历史。
///
/// 抓包里 ping 不通的时候，用户只能反问「是我们根本没探、还是探了不可达」。
/// 这个页把原生侧每次探测的结果摊开：哪个地址、通不通、耗时多少、什么时候探的。
class ReachabilityProbePage extends StatefulWidget {
  const ReachabilityProbePage({super.key});

  static Future<void> show(BuildContext context) {
    return Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const ReachabilityProbePage()),
    );
  }

  @override
  State<ReachabilityProbePage> createState() => _ReachabilityProbePageState();
}

class _ReachabilityProbePageState extends State<ReachabilityProbePage> {
  @override
  void initState() {
    super.initState();
    // iOS 的记录在 VPN 扩展进程里，进页面时读一次共享日志。
    ReachabilityProbeLog.loadShared();
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: Text(loc.reachabilityProbe, style: const TextStyle(fontSize: 16)),
        centerTitle: true,
        actions: [
          ValueListenableBuilder<int>(
            valueListenable: ReachabilityProbeLog.revision,
            builder: (context, _, __) {
              if (ReachabilityProbeLog.total == 0) {
                return const SizedBox.shrink();
              }
              return IconButton(
                tooltip: loc.clear,
                icon: const Icon(Icons.delete_sweep_outlined),
                onPressed: () => ReachabilityProbeLog.clear(),
              );
            },
          ),
        ],
      ),
      body: ValueListenableBuilder<int>(
        valueListenable: ReachabilityProbeLog.revision,
        builder: (context, _, __) {
          final items = ReachabilityProbeLog.items;
          return RefreshIndicator(
            onRefresh: ReachabilityProbeLog.loadShared,
            child: ListView(
            // 内容不满一屏也要能下拉刷新（iOS 的日志来自共享存储）
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.all(12),
            children: [
              _summary(context, loc, scheme),
              const SizedBox(height: 12),
              if (items.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 40),
                  child: Center(
                    child: Text(
                      loc.reachabilityProbeEmpty,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                )
              else
                Card(
                  color: Colors.transparent,
                  elevation: 0,
                  shape: RoundedRectangleBorder(
                    side: BorderSide(
                      color: Theme.of(context).dividerColor.withValues(alpha: 0.13),
                    ),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Column(
                    children: [
                      for (var i = 0; i < items.length; i++) ...[
                        if (i > 0)
                          Divider(
                            height: 0,
                            thickness: 0.3,
                            color: Theme.of(context).dividerColor.withValues(alpha: 0.22),
                          ),
                        _row(context, loc, items[i]),
                      ],
                    ],
                  ),
                ),
            ],
            ),
          );
        },
      ),
    );
  }

  Widget _summary(BuildContext context, AppLocalizations loc, ColorScheme scheme) {
    final total = ReachabilityProbeLog.total;
    final ok = ReachabilityProbeLog.reachable;
    final avg = ReachabilityProbeLog.avgLatencyMs;
    return Card(
      color: Colors.transparent,
      elevation: 0,
      shape: RoundedRectangleBorder(
        side: BorderSide(
          color: Theme.of(context).dividerColor.withValues(alpha: 0.13),
        ),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.wifi_tethering, size: 18, color: scheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    loc.reachabilityProbeStat('$total', '$ok'),
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
                  ),
                ),
                if (ok > 0)
                  Text(
                    loc.reachabilityProbeAvg('$avg'),
                    style: TextStyle(fontSize: 12, color: scheme.primary),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              loc.reachabilityProbeDesc,
              style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant, height: 1.4),
            ),
          ],
        ),
      ),
    );
  }

  Widget _row(BuildContext context, AppLocalizations loc, ProbeRecord r) {
    final scheme = Theme.of(context).colorScheme;
    final color = r.ok ? Colors.green : Colors.orange;
    return ListTile(
      dense: true,
      visualDensity: VisualDensity.compact,
      leading: Icon(
        r.ok ? Icons.check_circle_outline : Icons.error_outline,
        size: 18,
        color: color,
      ),
      title: Text(
        r.ip,
        style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
      ),
      subtitle: Text(
        r.ok ? '${r.latencyMs} ms' : loc.reachabilityProbeUnreachable,
        style: TextStyle(fontSize: 11.5, color: color),
      ),
      trailing: Text(
        _fmt(r.at),
        style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
      ),
    );
  }

  static String _fmt(DateTime t) {
    String two(int v) => v < 10 ? '0$v' : '$v';
    return '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }
}
