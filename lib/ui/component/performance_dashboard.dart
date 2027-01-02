import 'package:flutter/material.dart';
import 'package:proxypin/network/bin/server.dart';
import 'package:proxypin/network/http/connection_pool.dart';
import 'package:proxypin/ui/component/multi_window_compat.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/ui/component/tool_action_bar.dart';
import 'package:proxypin/utils/platform.dart';

/// 性能监控仪表盘 - 显示连接池与请求性能统计
///
/// 桌面通过子窗口打开时为独立 isolate，`ConnectionPool` 单例与主窗口不共享，
/// 故通过 IPC `getPerformanceStats` 拉取主窗口真实统计；移动端直接读本地单例。
class PerformanceDashboard extends StatefulWidget {
  const PerformanceDashboard({super.key});

  @override
  State<PerformanceDashboard> createState() => _PerformanceDashboardState();
}

class _PerformanceDashboardState extends State<PerformanceDashboard> {
  bool _isRefreshing = false;
  DateTime _lastUpdateTime = DateTime.now();
  Map<String, dynamic>? _stats;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _loadStats();
    _startAutoRefresh();
  }

  void _startAutoRefresh() {
    Future.delayed(const Duration(seconds: 2), () {
      if (!mounted) return;
      // 页面被别的路由盖住（弹窗 / 新开的页面）时没必要每 2 秒拉一次统计：
      // 桌面上那是一次跨窗口 IPC。回到前台后最多 2 秒就会自动补一帧。
      final route = ModalRoute.of(context);
      if (route == null || route.isCurrent) _loadStats();
      _startAutoRefresh();
    });
  }

  Future<void> _loadStats() async {
    try {
      Map<String, dynamic> stats;
      if (Platforms.isDesktop()) {
        // 桌面子窗口：从主窗口拉取连接池统计 + 代理状态
        final res = await DesktopMultiWindow.invokeMainWindowMethod('getPerformanceStats');
        stats = res is Map ? Map<String, dynamic>.from(res) : <String, dynamic>{};
      } else {
        // 移动端：主进程内直接读单例
        stats = ConnectionPool.instance.getStats();
        stats['proxyRunning'] = ProxyServer.current?.isRunning == true;
        stats['proxyPort'] = ProxyServer.current?.port ?? 0;
      }
      if (!mounted) return;
      setState(() {
        _stats = stats;
        _errorMessage = null;
        _lastUpdateTime = DateTime.now();
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = AppLocalizations.of(context)!.perfLoadFailed(e.toString());
        _lastUpdateTime = DateTime.now();
      });
    }
  }

  Future<void> _refresh() async {
    if (_isRefreshing) return;
    setState(() => _isRefreshing = true);
    await _loadStats();
    await Future.delayed(const Duration(milliseconds: 300));
    if (mounted) setState(() => _isRefreshing = false);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context)!;
    return RefreshIndicator(
      onRefresh: _refresh,
      child: Scaffold(
        appBar: AppBar(title: Text(l10n.perfTitle)),
        body: _errorMessage != null
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.error_outline, size: 56, color: cs.error),
                      const SizedBox(height: 16),
                      Text(_errorMessage!,
                          style: TextStyle(color: cs.onSurfaceVariant), textAlign: TextAlign.center),
                      const SizedBox(height: 16),
                      FilledButton.icon(
                        onPressed: _refresh,
                        icon: const Icon(Icons.refresh, size: 18),
                        label: Text(l10n.perfRetry),
                      ),
                    ],
                  ),
                ),
              )
            : _stats == null
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const CircularProgressIndicator(),
                        const SizedBox(height: 16),
                        Text(l10n.perfLoading),
                      ],
                    ),
                  )
                : Column(
                    children: [
                      ToolActionBar(
                        leading: _buildLastUpdateTime(),
                        children: [
                          ToolActionButton(
                            icon: Icons.refresh_outlined,
                            tooltip: l10n.perfRetry,
                            onPressed: _isRefreshing ? null : _refresh,
                          ),
                        ],
                      ),
                      Expanded(
                        child: ListView(
                          padding: const EdgeInsets.only(bottom: 16),
                          children: [
                            _buildProxyStatus(),
                            _buildPerformanceOverview(),
                            _buildConnectionPoolStatus(),
                            _buildPerformanceMetrics(),
                            _buildRequestStats(),
                          ],
                        ),
                      ),
                    ],
                  ),
      ),
    );
  }

  Widget _buildLastUpdateTime() {
    final cs = Theme.of(context).colorScheme;
    final time = '${_lastUpdateTime.hour.toString().padLeft(2, '0')}:'
        '${_lastUpdateTime.minute.toString().padLeft(2, '0')}:'
        '${_lastUpdateTime.second.toString().padLeft(2, '0')}';
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 180),
      child: Text(
        AppLocalizations.of(context)!.perfLastUpdate(time),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12),
      ),
    );
  }

  /// 代理运行状态卡片
  Widget _buildProxyStatus() {
    final cs = Theme.of(context).colorScheme;
    final running = _stats?['proxyRunning'] == true;
    final port = _stats?['proxyPort'] ?? 0;
    final accent = running ? cs.primary : cs.onSurfaceVariant;
    return ToolSectionCard(
      title: AppLocalizations.of(context)!.perfProxyStatus,
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.circle, size: 10, color: accent),
        const SizedBox(width: 4),
        Text(
          running ? AppLocalizations.of(context)!.perfRunning : AppLocalizations.of(context)!.perfStopped,
          style: TextStyle(fontSize: 12, color: accent),
        ),
      ]),
      child: Row(children: [
        Icon(Icons.router_outlined, size: 20, color: accent),
        const SizedBox(width: 8),
        Expanded(child: _buildMetricRow(AppLocalizations.of(context)!.diagListeningPort, '$port')),
      ]),
    );
  }

  /// 性能概览卡片
  Widget _buildPerformanceOverview() {
    final cs = Theme.of(context).colorScheme;
    final stats = _stats ?? const <String, dynamic>{};
    return ToolSectionCard(
      title: AppLocalizations.of(context)!.perfOverview,
      trailing: Icon(Icons.speed_outlined, size: 18, color: cs.primary),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceAround,
        children: [
          _buildStatItem(AppLocalizations.of(context)!.perfTotalRequests, '${stats['totalRequests'] ?? 0}', cs.primary),
          _buildStatItem(AppLocalizations.of(context)!.success, '${stats['successfulRequests'] ?? 0}', cs.tertiary),
          _buildStatItem(AppLocalizations.of(context)!.fail, '${stats['failedRequests'] ?? 0}', cs.error),
          _buildStatItem(
              AppLocalizations.of(context)!.successRate,
              '${((stats['successRate'] ?? 0.0) as num).toStringAsFixed(1)}%',
              cs.secondary),
        ],
      ),
    );
  }

  /// 连接池状态卡片
  Widget _buildConnectionPoolStatus() {
    final cs = Theme.of(context).colorScheme;
    final stats = _stats ?? const <String, dynamic>{};
    return ToolSectionCard(
      title: AppLocalizations.of(context)!.perfConnectionPool,
      trailing: Icon(Icons.swap_horiz_outlined, size: 18, color: cs.primary),
      child: Column(children: [
        _buildMetricRow(AppLocalizations.of(context)!.perfActiveConnections, '${stats['activeConnections'] ?? 0}'),
        const SizedBox(height: 10),
        _buildMetricRow(AppLocalizations.of(context)!.perfIdleConnections, '${stats['idleConnections'] ?? 0}'),
        const SizedBox(height: 10),
        _buildMetricRow(AppLocalizations.of(context)!.retryCountLabel, '${stats['retryCount'] ?? 0}'),
      ]),
    );
  }

  /// 性能指标卡片
  Widget _buildPerformanceMetrics() {
    final cs = Theme.of(context).colorScheme;
    final stats = _stats ?? const <String, dynamic>{};
    final avgMs = (stats['avgResponseTimeMs'] as num?) ?? 0;
    final qps = (stats['qps'] as num?) ?? 0;
    return ToolSectionCard(
      title: AppLocalizations.of(context)!.perfMetrics,
      trailing: Icon(Icons.analytics_outlined, size: 18, color: cs.primary),
      child: Column(children: [
        _buildMetricRow(AppLocalizations.of(context)!.perfAvgResponseTime, '${avgMs.toStringAsFixed(0)}ms'),
        const SizedBox(height: 10),
        _buildMetricRow(AppLocalizations.of(context)!.perfQps, qps.toStringAsFixed(1)),
      ]),
    );
  }

  /// 请求统计卡片
  Widget _buildRequestStats() {
    final cs = Theme.of(context).colorScheme;
    final stats = _stats ?? const <String, dynamic>{};
    final breakdown = stats['requestBreakdown'] as Map<String, dynamic>? ?? {};
    return ToolSectionCard(
      title: AppLocalizations.of(context)!.perfRequestStats,
      trailing: Icon(Icons.list_alt_outlined, size: 18, color: cs.primary),
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      child: breakdown.isNotEmpty
          ? Column(
              children: [
                for (final entry in breakdown.entries) ...[
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Expanded(
                            child: Text(entry.key,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: cs.onSurfaceVariant))),
                        const SizedBox(width: 8),
                        Text('${entry.value}',
                            style: TextStyle(fontWeight: FontWeight.w600, color: cs.onSurface)),
                      ],
                    ),
                  ),
                ],
              ],
            )
          : Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(AppLocalizations.of(context)!.perfNoBreakdown,
                    style: TextStyle(color: cs.onSurfaceVariant)),
              ),
            ),
    );
  }

  Widget _buildStatItem(String label, String value, Color color) {
    final cs = Theme.of(context).colorScheme;
    return Flexible(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: color)),
          const SizedBox(height: 4),
          Text(label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant)),
        ],
      ),
    );
  }

  Widget _buildMetricRow(String label, String value) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Expanded(
            child: Text(label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant))),
        const SizedBox(width: 8),
        Text(value, style: TextStyle(fontWeight: FontWeight.w600, fontSize: 15, color: cs.onSurface)),
      ],
    );
  }
}
