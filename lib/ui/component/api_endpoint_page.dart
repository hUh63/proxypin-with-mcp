/*
 * API 端点提取页面 - 自动识别和分组 API 端点
 */

import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/util/api_extractor.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/ui/component/utils.dart' as ui_cm;

/// API 端点页面
class ApiEndpointPage extends StatefulWidget {
  final List<HttpRequest> requests;
  final List<HttpResponse>? responses;

  const ApiEndpointPage({
    super.key,
    required this.requests,
    this.responses,
  });

  @override
  State<ApiEndpointPage> createState() => _ApiEndpointPageState();
}

class _ApiEndpointPageState extends State<ApiEndpointPage> {
  final ApiExtractor _extractor = ApiExtractor();
  List<ApiEndpoint> _endpoints = [];
  List<ApiEndpointGroup> _groups = [];
  /// REST 特征（每个资源组的 CRUD 档位 + 完整度）。以前只存不显示，白算了。
  List<Map<String, dynamic>> _restPatterns = [];
  bool _isLoading = true;
  String _viewMode = 'group'; // 'group', 'domain', 'method'
  String _searchQuery = '';

  @override
  void initState() {
    super.initState();
    _extractEndpoints();
  }

  void _extractEndpoints() {
    setState(() => _isLoading = true);
    
    Future.delayed(Duration.zero, () {
      // 这个回调在下一个事件循环才跑，期间页面可能已被 pop；
      // 回调里既读 context（取 localizations）又 setState，必须先判 mounted。
      if (!mounted) return;
      final endpoints = _extractor.extract(widget.requests, responses: widget.responses);
      final groups = _extractor.groupByResource(endpoints);
      final patterns = _extractor.identifyRestPatterns(endpoints, AppLocalizations.of(context)!);
      
      setState(() {
        _endpoints = endpoints;
        _groups = groups;
        _restPatterns = patterns;
        _isLoading = false;
      });
    });
  }

  List<ApiEndpoint> get _filteredEndpoints {
    if (_searchQuery.isEmpty) return _endpoints;
    return _endpoints.where((e) {
      return e.path.contains(_searchQuery) ||
             e.method.contains(_searchQuery) ||
             e.resourceName.contains(_searchQuery);
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(AppLocalizations.of(context)!.apiEpTitle(_endpoints.length)),
        actions: [
          IconButton(
            icon: const Icon(Icons.view_list),
            onPressed: () => _showViewModeSelector(),
          ),
          IconButton(
            icon: const Icon(Icons.file_download),
            onPressed: () => _showExportOptions(),
          ),
        ],
      ),
      body: Column(
        children: [
          // 搜索栏
          Padding(
            padding: const EdgeInsets.all(16),
            child: TextField(
              decoration: InputDecoration(
                hintText: AppLocalizations.of(context)!.apiEpSearchHint,
                prefixIcon: const Icon(Icons.search),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
                contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              ),
              onChanged: (value) => setState(() => _searchQuery = value),
            ),
          ),

          // 统计卡片
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                Expanded(
                  child: _buildStatCard(Icons.link_rounded,
                      AppLocalizations.of(context)!.apiEpTotalEndpoints,
                      _endpoints.length.toString(),
                      Theme.of(context).colorScheme.primary),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _buildStatCard(Icons.folder_copy_rounded,
                      AppLocalizations.of(context)!.apiEpResourceGroups,
                      _groups.length.toString(),
                      Theme.of(context).colorScheme.tertiary),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _buildStatCard(Icons.alt_route_rounded,
                      AppLocalizations.of(context)!.apiEpTotalRequests,
                      _endpoints.fold<int>(0, (s, e) => s + e.callCount).toString(),
                      Theme.of(context).colorScheme.secondary),
                ),
              ],
            ),
          ),

          const SizedBox(height: 16),

          // 内容区域
          Expanded(
            child: _isLoading
                ? const Center(child: CircularProgressIndicator())
                : _viewMode == 'group'
                    ? _buildGroupView()
                    : _buildListView(),
          ),
        ],
      ),
    );
  }

  Widget _buildStatCard(IconData icon, String label, String value, Color accent) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      elevation: 0,
      margin: EdgeInsets.zero,
      color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: accent.withValues(alpha: 0.18)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 12),
        child: Column(
          children: [
            // 图标徽标
            Container(
              width: 30,
              height: 30,
              decoration: BoxDecoration(
                color: accent.withValues(alpha: 0.13),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(icon, size: 17, color: accent),
            ),
            const SizedBox(height: 8),
            Text(
              value,
              style: Theme.of(context).textTheme.titleLarge?.copyWith(
                fontWeight: FontWeight.w700,
                color: cs.onSurface,
                height: 1.1,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              label,
              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  /// 取某个资源组的 REST 特征（按资源名匹配，取总调用量最大的那条）。
  Map<String, dynamic>? _patternOf(String name) {
    for (final p in _restPatterns) {
      if (p['resource'] == name) return p;
    }
    return null;
  }

  /// 分组视图
  Widget _buildGroupView() {
    return ListView.builder(
      padding: const EdgeInsets.all(16),
      itemCount: _groups.length,
      itemBuilder: (context, index) {
        final group = _groups[index];
        return Card(
          margin: const EdgeInsets.only(bottom: 12),
          child: ExpansionTile(
            leading: CircleAvatar(
              child: Text('${group.endpoints.length}'),
            ),
            title: Text(group.name),
            subtitle: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(AppLocalizations.of(context)!
                    .apiEpPathCalls(group.basePath, group.totalCalls)),
                ..._patternLine(group.name),
              ],
            ),
            trailing: Chip(
              label: Text('${group.avgResponseTime.toStringAsFixed(0)}ms'),
              padding: EdgeInsets.zero,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            children: group.endpoints.map((endpoint) {
              return ListTile(
                leading: _getMethodIcon(endpoint.method),
                title: Text(endpoint.path, style: const TextStyle(fontSize: 13)),
                subtitle: Text(AppLocalizations.of(context)!.apiEpCallsSuccess(
                    endpoint.callCount,
                    endpoint.successRate.toStringAsPercent(0))),
                trailing: Text('${endpoint.avgResponseTime.toStringAsFixed(0)}ms'),
                onTap: () => _showEndpointDetail(endpoint),
              );
            }).toList(),
          ),
        );
      },
    );
  }

  /// 这个组的 CRUD 档位 + 完整度（GET/POST/PUT/DELETE 覆盖了几个）。
  List<Widget> _patternLine(String groupName) {
    final p = _patternOf(groupName);
    if (p == null) return const <Widget>[];
    final completeness = p['completeness'];
    // toStringAsPercent 是挂在 double 上的扩展，num 调不到。
    final pct = completeness is num ? completeness.toDouble() : 0.0;
    return <Widget>[
      Padding(
        padding: const EdgeInsets.only(top: 2),
        child: Text(
          '${p['patternType']} · ${pct.toStringAsPercent(0)}',
          style: TextStyle(
            fontSize: 11,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    ];
  }

  /// 列表视图
  Widget _buildListView() {
    final endpoints = _filteredEndpoints;
    
    if (endpoints.isEmpty) {
      return Center(
        child: Text(AppLocalizations.of(context)!.apiEpNoMatch),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.all(16),
      itemCount: endpoints.length,
      itemBuilder: (context, index) {
        final endpoint = endpoints[index];
        return Card(
          margin: const EdgeInsets.only(bottom: 8),
          child: ListTile(
            leading: _getMethodIcon(endpoint.method),
            title: Text(endpoint.path),
            subtitle: Text(AppLocalizations.of(context)!
                .apiEpPathCalls(endpoint.domain, endpoint.callCount)),
            trailing: Text('${endpoint.avgResponseTime.toStringAsFixed(0)}ms'),
            onTap: () => _showEndpointDetail(endpoint),
          ),
        );
      },
    );
  }

  Widget _getMethodIcon(String method) {
    Color color;
    switch (method) {
      case 'GET': color = Colors.green; break;
      case 'POST': color = Colors.blue; break;
      case 'PUT': color = Colors.orange; break;
      case 'DELETE': color = Colors.red; break;
      case 'PATCH': color = Colors.purple; break;
      default: color = Colors.grey;
    }
    
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        method,
        style: TextStyle(
          color: color,
          fontWeight: FontWeight.bold,
          fontSize: 11,
        ),
      ),
    );
  }

  void _showViewModeSelector() {
    showModalBottomSheet(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.view_list),
              title: Text(AppLocalizations.of(context)!.apiEpGroupView),
              onTap: () {
                setState(() => _viewMode = 'group');
                Navigator.pop(context);
              },
            ),
            ListTile(
              leading: const Icon(Icons.list),
              title: Text(AppLocalizations.of(context)!.apiEpListView),
              onTap: () {
                setState(() => _viewMode = 'list');
                Navigator.pop(context);
              },
            ),
            ListTile(
              leading: const Icon(Icons.dns),
              title: Text(AppLocalizations.of(context)!.apiEpGroupByDomain),
              onTap: () {
                setState(() => _viewMode = 'domain');
                Navigator.pop(context);
              },
            ),
          ],
        ),
      ),
    );
  }

  void _showExportOptions() {
    showModalBottomSheet(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.description),
              title: Text(AppLocalizations.of(context)!.apiEpExportOpenApi),
              subtitle: Text(AppLocalizations.of(context)!.apiEpSwaggerFormat),
              onTap: () {
                _exportAsOpenApi();
                Navigator.pop(context);
              },
            ),
            ListTile(
              leading: const Icon(Icons.post_add),
              title: Text(AppLocalizations.of(context)!.apiEpExportPostman),
              subtitle: Text(AppLocalizations.of(context)!.apiEpCollectionFormat),
              onTap: () {
                _exportAsPostman();
                Navigator.pop(context);
              },
            ),
            ListTile(
              leading: const Icon(Icons.code),
              title: Text(AppLocalizations.of(context)!.apiEpExportJson),
              onTap: () {
                _exportAsJson();
                Navigator.pop(context);
              },
            ),
          ],
        ),
      ),
    );
  }

  void _exportAsOpenApi() {
    final openApi = _extractor.exportToOpenApi(_endpoints, AppLocalizations.of(context)!);
    _saveJsonFile('openapi.json', openApi, 'OpenAPI');
  }

  void _exportAsPostman() {
    final postman = _extractor.exportToPostman(_endpoints);
    _saveJsonFile('postman_collection.json', postman, 'Postman');
  }

  void _exportAsJson() {
    final json = _endpoints.map((e) => e.toJson()).toList();
    _saveJsonFile('api_endpoints.json', json, 'JSON');
  }

  /// 将数据保存为 JSON 文件（统一导出入口，带成功/失败反馈）
  Future<void> _saveJsonFile(String fileName, Object data, String label) async {
    try {
      final String content;
      if (data is String) {
        content = data;
      } else {
        content = const JsonEncoder.withIndent('  ').convert(data);
      }
      final Uri? path = await FilePicker.saveFile(fileName: fileName, bytes: utf8.encode(content));
      if (path == null) {
        // 用户取消，无需提示
        return;
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(AppLocalizations.of(context)!.apiEpExported(label))));
      }
    } catch (e) {
      logger.e('导出 $label 失败', error: e);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content:
                Text(AppLocalizations.of(context)!.apiEpExportFailed(label, '$e'))));
      }
    }
  }

  void _showEndpointDetail(ApiEndpoint endpoint) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('${endpoint.method} ${endpoint.path}'),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              _buildDetailRow(
                  AppLocalizations.of(context)!.apiEpFullUrl, endpoint.fullUrl),
              _buildDetailRow(AppLocalizations.of(context)!.apiEpCallCount,
                  '${endpoint.callCount}'),
              _buildDetailRow(AppLocalizations.of(context)!.successRate,
                  '${endpoint.successRate.toStringAsPercent(1)}'),
              _buildDetailRow(
                  AppLocalizations.of(context)!.apiEpAvgResponseTime,
                  '${endpoint.avgResponseTime.toStringAsFixed(0)}ms'),
              _buildDetailRow(AppLocalizations.of(context)!.apiEpFirstSeen,
                  endpoint.firstSeen.toString()),
              _buildDetailRow(AppLocalizations.of(context)!.apiEpLastSeen,
                  endpoint.lastSeen.toString()),
              if (endpoint.tags.isNotEmpty)
                _buildDetailRow(AppLocalizations.of(context)!.apiEpTags,
                    endpoint.tags.join(', ')),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(AppLocalizations.of(context)!.close),
          ),
        ],
      ),
    );
  }

  Widget _buildDetailRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 100,
            child: Text(
              label,
              style: TextStyle(color: Colors.grey[600]),
            ),
          ),
          Expanded(
            child: SelectableText(
              value,
              style: const TextStyle(fontFamily: 'monospace'),
              contextMenuBuilder: ui_cm.contextMenu,
              ),
          ),
        ],
      ),
    );
  }
}

/// API 端点工具函数
class ApiEndpointUtils {
  static void showEndpoints(BuildContext context, List<HttpRequest> requests, {List<HttpResponse>? responses}) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => ApiEndpointPage(
          requests: requests,
          responses: responses,
        ),
      ),
    );
  }
}

/// 扩展方法：百分比格式化
extension on double {
  String toStringAsPercent(int decimals) {
    return '${(this * 100).toStringAsFixed(decimals)}%';
  }
}
