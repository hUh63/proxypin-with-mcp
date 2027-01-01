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

// 网络诊断：Ping / DNS / 端口扫描 / HTTP 检测 / 局域网扫描。
//
// 五个 Tab 对应「工具箱 1.0」Net 模块的五件事。差别在于这里不跑 shell：
// Android 上根本没有 ping/nc 这些二进制，用 dart:io 做反而更稳、还能跨平台。
//
// 交互上的共识：
//   · 每个操作都能中途停止（扫描动辄几十秒，不能要求用户等）；
//   · 结果边跑边出，不等到最后一次性刷出来；
//   · 每个操作都记录耗时并支持复制整段报告。
//
// UI 统一：ToolPillTabs 切页 + 每页一条 ToolActionBar（运行/停止/复制/清空，
// 命中数与耗时走角标）+ 结果落在一张 ToolSectionCard 里。

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/network/util/net_diagnostics.dart';
import 'package:proxypin/ui/component/tool_action_bar.dart';
import 'package:proxypin/ui/component/utils.dart' as ui_cm;

class NetToolsPage extends StatefulWidget {
  const NetToolsPage({super.key});

  @override
  State<NetToolsPage> createState() => _NetToolsPageState();
}

class _NetToolsPageState extends State<NetToolsPage> {
  int _index = 0;

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(title: Text(loc.netTools)),
      body: Column(
        children: [
          ToolPillTabs(
            labels: [loc.netPing, loc.netDns, loc.netPortScan, loc.netHttp, loc.netLanScan],
            index: _index,
            onChanged: (i) => setState(() => _index = i),
            dense: true,
          ),
          Expanded(
            child: IndexedStack(
              index: _index,
              children: const [
                _PingTab(),
                _DnsTab(),
                _PortScanTab(),
                _HttpTab(),
                _LanTab(),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 结果卡片：统一 ToolSectionCard + 圆角等宽滚动区。
class _ResultCard extends StatelessWidget {
  final String title;
  final List<String> lines;
  final bool busy;

  const _ResultCard({required this.title, required this.lines, this.busy = false});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final text = lines.join('\n');
    return ToolSectionCard(
      title: title,
      expand: true,
      trailing: busy
          ? const Padding(
              padding: EdgeInsets.only(right: 4),
              child: SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 2)),
            )
          : null,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.35),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: cs.outlineVariant, width: 1),
        ),
        child: SingleChildScrollView(
          child: SelectableText(
            text.isEmpty ? '—' : text,
            style: const TextStyle(fontSize: 12, fontFamily: 'monospace', height: 1.35),
            contextMenuBuilder: ui_cm.contextMenu,
          ),
        ),
      ),
    );
  }
}

/// 各 Tab 共用的输入行外壳。
Widget _inputRow(List<Widget> children) {
  return Padding(
    padding: const EdgeInsets.fromLTRB(14, 8, 14, 2),
    child: Row(children: children),
  );
}

// ---------------- Ping ----------------

class _PingTab extends StatefulWidget {
  const _PingTab();

  @override
  State<_PingTab> createState() => _PingTabState();
}

class _PingTabState extends State<_PingTab> {
  final _host = TextEditingController(text: 'www.baidu.com');
  final _port = TextEditingController(text: '443');
  final List<String> _lines = [];
  bool _busy = false;
  bool _cancel = false;
  int _hits = 0;
  int _ms = 0;

  @override
  void dispose() {
    _host.dispose();
    _port.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    final loc = AppLocalizations.of(context)!;
    final host = _host.text.trim();
    final port = int.tryParse(_port.text.trim()) ?? 443;
    if (host.isEmpty || _busy) return;
    _cancel = false;
    _hits = 0;
    setState(() {
      _busy = true;
      _lines
        ..clear()
        ..add('${loc.netPingTo} $host:$port');
    });
    final watch = Stopwatch()..start();
    var ok = 0;
    var total = 0;
    await NetDiagnostics.pingSeries(host, port: port, count: 4, isCancelled: () => _cancel, onResult: (r) {
      total++;
      if (r.ok) ok++;
      if (!mounted) return;
      setState(() {
        _hits = ok;
        _lines.add(r.ok ? '  ${r.ms} ms' : '  ${loc.netFail} · ${r.ms} ms · ${r.error ?? ''}');
      });
    });
    watch.stop();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _ms = watch.elapsedMilliseconds;
      _lines.add(_cancel ? loc.netStopped : '${loc.netPingDone} $ok/$total');
    });
  }

  void _copy() {
    if (_lines.isEmpty) return;
    final loc = AppLocalizations.of(context)!;
    Clipboard.setData(ClipboardData(text: _lines.join('\n')));
    FlutterToastr.show(loc.copied, context, duration: 1);
  }

  void _clear() {
    setState(() {
      _lines.clear();
      _hits = 0;
      _ms = 0;
    });
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    return Column(children: [
      ToolActionBar(children: [
        ToolActionButton(
          icon: Icons.play_arrow_rounded,
          tooltip: loc.netStart,
          onPressed: _busy ? null : _run,
          badge: _hits > 0 ? _hits : null,
        ),
        ToolActionButton(
          icon: Icons.stop_rounded,
          tooltip: loc.cancel,
          onPressed: _busy ? () => setState(() => _cancel = true) : null,
        ),
        ToolActionButton(icon: ToolIcons.copy, tooltip: loc.copy, onPressed: _lines.isEmpty ? null : _copy),
        ToolActionButton(icon: ToolIcons.clear, tooltip: loc.clear, onPressed: _busy ? null : _clear),
        ToolActionButton(icon: Icons.timer_outlined, tooltip: '${_ms}ms', onPressed: null, badge: _ms > 0 ? _ms : null),
      ]),
      _inputRow([
        Expanded(
          flex: 3,
          child: TextField(
            controller: _host,
            style: const TextStyle(fontSize: 13),
            decoration: InputDecoration(
              labelText: loc.netHost,
              isDense: true,
              border: const OutlineInputBorder(),
            ),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: TextField(
            controller: _port,
            keyboardType: TextInputType.number,
            style: const TextStyle(fontSize: 13),
            decoration: const InputDecoration(
              labelText: 'Port',
              isDense: true,
              border: OutlineInputBorder(),
            ),
          ),
        ),
      ]),
      Expanded(child: _ResultCard(title: '${_lines.length} ${loc.netLines}', lines: _lines, busy: _busy)),
    ]);
  }
}

// ---------------- DNS ----------------

class _DnsTab extends StatefulWidget {
  const _DnsTab();

  @override
  State<_DnsTab> createState() => _DnsTabState();
}

class _DnsTabState extends State<_DnsTab> {
  final _host = TextEditingController();
  final List<String> _lines = [];
  bool _busy = false;
  int _hits = 0;
  int _ms = 0;

  @override
  void dispose() {
    _host.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    final loc = AppLocalizations.of(context)!;
    final host = _host.text.trim();
    if (host.isEmpty || _busy) return;
    _hits = 0;
    setState(() {
      _busy = true;
      _lines.clear();
    });
    final watch = Stopwatch()..start();
    final r = await NetDiagnostics.dnsLookup(host);
    watch.stop();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _ms = watch.elapsedMilliseconds;
      _hits = r.addresses.length;
      _lines.add('$host  (${r.ms} ms)');
      if (r.error != null) {
        _lines.add('  ${loc.netFail}: ${r.error}');
      } else if (r.addresses.isEmpty) {
        _lines.add('  ${loc.netNoResult}');
      } else {
        for (final a in r.addresses) {
          _lines.add('  $a');
        }
      }
    });
  }

  void _copy() {
    if (_lines.isEmpty) return;
    final loc = AppLocalizations.of(context)!;
    Clipboard.setData(ClipboardData(text: _lines.join('\n')));
    FlutterToastr.show(loc.copied, context, duration: 1);
  }

  void _clear() {
    setState(() {
      _lines.clear();
      _hits = 0;
      _ms = 0;
    });
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    return Column(children: [
      ToolActionBar(children: [
        ToolActionButton(
          icon: Icons.play_arrow_rounded,
          tooltip: loc.netQuery,
          onPressed: _busy ? null : _run,
          badge: _hits > 0 ? _hits : null,
        ),
        ToolActionButton(icon: Icons.stop_rounded, tooltip: loc.cancel, onPressed: null),
        ToolActionButton(icon: ToolIcons.copy, tooltip: loc.copy, onPressed: _lines.isEmpty ? null : _copy),
        ToolActionButton(icon: ToolIcons.clear, tooltip: loc.clear, onPressed: _busy ? null : _clear),
        ToolActionButton(icon: Icons.timer_outlined, tooltip: '${_ms}ms', onPressed: null, badge: _ms > 0 ? _ms : null),
      ]),
      _inputRow([
        Expanded(
          child: TextField(
            controller: _host,
            style: const TextStyle(fontSize: 13),
            decoration: InputDecoration(
              labelText: loc.netHost,
              isDense: true,
              border: const OutlineInputBorder(),
            ),
          ),
        ),
      ]),
      Expanded(child: _ResultCard(title: '${_lines.length} ${loc.netLines}', lines: _lines, busy: _busy)),
    ]);
  }
}

// ---------------- 端口扫描 ----------------

class _PortScanTab extends StatefulWidget {
  const _PortScanTab();

  @override
  State<_PortScanTab> createState() => _PortScanTabState();
}

class _PortScanTabState extends State<_PortScanTab> {
  final _host = TextEditingController(text: '127.0.0.1');
  final _start = TextEditingController(text: '1');
  final _end = TextEditingController(text: '1024');
  final List<String> _lines = [];
  bool _busy = false;
  bool _cancel = false;
  int _done = 0;
  int _total = 1;
  int _hits = 0;
  int _ms = 0;

  @override
  void dispose() {
    _host.dispose();
    _start.dispose();
    _end.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    final loc = AppLocalizations.of(context)!;
    final host = _host.text.trim();
    var start = int.tryParse(_start.text.trim()) ?? 1;
    var end = int.tryParse(_end.text.trim()) ?? 1024;
    if (start < 1) start = 1;
    if (end > 65535) end = 65535;
    if (end < start) {
      final t = start;
      start = end;
      end = t;
    }
    if (host.isEmpty || _busy) return;
    _cancel = false;
    _done = 0;
    _hits = 0;
    _total = end - start + 1;
    setState(() {
      _busy = true;
      _lines
        ..clear()
        ..add('$host  $start-$end');
    });
    final watch = Stopwatch()..start();
    await NetDiagnostics.scanPorts(
      host,
      start: start,
      end: end,
      isCancelled: () => _cancel,
      onResult: (r) {
        _done++;
        if (!mounted || !r.open) return;
        setState(() {
          _hits++;
          _lines.add('  ${r.port}  open  ${r.ms} ms');
        });
      },
    );
    watch.stop();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _ms = watch.elapsedMilliseconds;
      _lines.add(_cancel ? '${loc.netStopped} $_done/$_total' : '${loc.netScanDone} $_done/$_total');
    });
  }

  void _copy() {
    if (_lines.isEmpty) return;
    final loc = AppLocalizations.of(context)!;
    Clipboard.setData(ClipboardData(text: _lines.join('\n')));
    FlutterToastr.show(loc.copied, context, duration: 1);
  }

  void _clear() {
    setState(() {
      _lines.clear();
      _hits = 0;
      _ms = 0;
    });
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    return Column(children: [
      ToolActionBar(children: [
        ToolActionButton(
          icon: Icons.play_arrow_rounded,
          tooltip: loc.netStart,
          onPressed: _busy ? null : _run,
          badge: _hits > 0 ? _hits : null,
        ),
        ToolActionButton(
          icon: Icons.stop_rounded,
          tooltip: loc.cancel,
          onPressed: _busy ? () => setState(() => _cancel = true) : null,
        ),
        ToolActionButton(icon: ToolIcons.copy, tooltip: loc.copy, onPressed: _lines.isEmpty ? null : _copy),
        ToolActionButton(icon: ToolIcons.clear, tooltip: loc.clear, onPressed: _busy ? null : _clear),
        ToolActionButton(icon: Icons.timer_outlined, tooltip: '${_ms}ms', onPressed: null, badge: _ms > 0 ? _ms : null),
      ]),
      _inputRow([
        Expanded(
          flex: 3,
          child: TextField(
            controller: _host,
            style: const TextStyle(fontSize: 13),
            decoration: InputDecoration(
              labelText: loc.netHost,
              isDense: true,
              border: const OutlineInputBorder(),
            ),
          ),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: TextField(
            controller: _start,
            keyboardType: TextInputType.number,
            style: const TextStyle(fontSize: 13),
            decoration: const InputDecoration(
              labelText: 'From',
              isDense: true,
              border: OutlineInputBorder(),
            ),
          ),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: TextField(
            controller: _end,
            keyboardType: TextInputType.number,
            style: const TextStyle(fontSize: 13),
            decoration: const InputDecoration(
              labelText: 'To',
              isDense: true,
              border: OutlineInputBorder(),
            ),
          ),
        ),
      ]),
      Expanded(child: _ResultCard(title: '${_lines.length} ${loc.netLines}', lines: _lines, busy: _busy)),
    ]);
  }
}

// ---------------- HTTP 检测 ----------------

class _HttpTab extends StatefulWidget {
  const _HttpTab();

  @override
  State<_HttpTab> createState() => _HttpTabState();
}

class _HttpTabState extends State<_HttpTab> {
  final _url = TextEditingController(text: 'https://www.baidu.com');
  final List<String> _lines = [];
  bool _busy = false;
  int _hits = 0;
  int _ms = 0;

  @override
  void dispose() {
    _url.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    final loc = AppLocalizations.of(context)!;
    final url = _url.text.trim();
    if (url.isEmpty || _busy) return;
    _hits = 0;
    setState(() {
      _busy = true;
      _lines.clear();
    });
    final watch = Stopwatch()..start();
    final r = await NetDiagnostics.probeHttp(url);
    watch.stop();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _ms = watch.elapsedMilliseconds;
      if (r.error != null) {
        _lines.add('${loc.netFail}: ${r.error}  (${r.ms} ms)');
        return;
      }
      _hits = 1;
      _lines.add('HTTP ${r.status}  ·  ${r.ms} ms');
      r.headers.forEach((k, v) => _lines.add('  $k: $v'));
    });
  }

  void _copy() {
    if (_lines.isEmpty) return;
    final loc = AppLocalizations.of(context)!;
    Clipboard.setData(ClipboardData(text: _lines.join('\n')));
    FlutterToastr.show(loc.copied, context, duration: 1);
  }

  void _clear() {
    setState(() {
      _lines.clear();
      _hits = 0;
      _ms = 0;
    });
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    return Column(children: [
      ToolActionBar(children: [
        ToolActionButton(
          icon: Icons.play_arrow_rounded,
          tooltip: loc.netCheck,
          onPressed: _busy ? null : _run,
          badge: _hits > 0 ? _hits : null,
        ),
        ToolActionButton(icon: Icons.stop_rounded, tooltip: loc.cancel, onPressed: null),
        ToolActionButton(icon: ToolIcons.copy, tooltip: loc.copy, onPressed: _lines.isEmpty ? null : _copy),
        ToolActionButton(icon: ToolIcons.clear, tooltip: loc.clear, onPressed: _busy ? null : _clear),
        ToolActionButton(icon: Icons.timer_outlined, tooltip: '${_ms}ms', onPressed: null, badge: _ms > 0 ? _ms : null),
      ]),
      _inputRow([
        Expanded(
          child: TextField(
            controller: _url,
            style: const TextStyle(fontSize: 13),
            decoration: const InputDecoration(
              labelText: 'URL',
              isDense: true,
              border: OutlineInputBorder(),
            ),
          ),
        ),
      ]),
      Expanded(child: _ResultCard(title: '${_lines.length} ${loc.netLines}', lines: _lines, busy: _busy)),
    ]);
  }
}

// ---------------- 局域网扫描 ----------------

class _LanTab extends StatefulWidget {
  const _LanTab();

  @override
  State<_LanTab> createState() => _LanTabState();
}

class _LanTabState extends State<_LanTab> {
  final _subnet = TextEditingController();
  final List<String> _lines = [];
  bool _busy = false;
  bool _cancel = false;
  int _hits = 0;
  int _ms = 0;

  @override
  void dispose() {
    _subnet.dispose();
    super.dispose();
  }

  Future<void> _detect() async {
    final subnet = await NetDiagnostics.localSubnet();
    if (!mounted) return;
    if (subnet == null) {
      final loc = AppLocalizations.of(context)!;
      FlutterToastr.show(loc.netNoSubnet, context, duration: 2);
      return;
    }
    setState(() => _subnet.text = subnet);
  }

  Future<void> _run() async {
    final loc = AppLocalizations.of(context)!;
    var subnet = _subnet.text.trim();
    // 允许用户直接粘 `192.168.1.5`：末尾那段数字当主机号去掉。
    if (subnet.split('.').length == 4) {
      subnet = subnet.split('.').sublist(0, 3).join('.');
    }
    if (subnet.split('.').length != 3 || _busy) return;
    _cancel = false;
    _hits = 0;
    setState(() {
      _busy = true;
      _lines
        ..clear()
        ..add('$subnet.1 - $subnet.254');
    });
    final watch = Stopwatch()..start();
    await NetDiagnostics.sweepLan(
      subnet,
      isCancelled: () => _cancel,
      onFound: (h) {
        if (!mounted) return;
        setState(() {
          _hits++;
          _lines.add('  ${h.ip}  ${h.openPorts.join(',')}  ${h.ms} ms');
        });
      },
    );
    watch.stop();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _ms = watch.elapsedMilliseconds;
      _lines.add(_cancel ? loc.netStopped : loc.netScanDone2('${_lines.length - 1}'));
    });
  }

  void _copy() {
    if (_lines.isEmpty) return;
    final loc = AppLocalizations.of(context)!;
    Clipboard.setData(ClipboardData(text: _lines.join('\n')));
    FlutterToastr.show(loc.copied, context, duration: 1);
  }

  void _clear() {
    setState(() {
      _lines.clear();
      _hits = 0;
      _ms = 0;
    });
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    return Column(children: [
      ToolActionBar(children: [
        ToolActionButton(
          icon: Icons.play_arrow_rounded,
          tooltip: loc.netScan,
          onPressed: _busy ? null : _run,
          badge: _hits > 0 ? _hits : null,
        ),
        ToolActionButton(
          icon: Icons.stop_rounded,
          tooltip: loc.cancel,
          onPressed: _busy ? () => setState(() => _cancel = true) : null,
        ),
        ToolActionButton(icon: ToolIcons.detect, tooltip: loc.netDetect, onPressed: _detect),
        ToolActionButton(icon: ToolIcons.copy, tooltip: loc.copy, onPressed: _lines.isEmpty ? null : _copy),
        ToolActionButton(icon: ToolIcons.clear, tooltip: loc.clear, onPressed: _busy ? null : _clear),
        ToolActionButton(icon: Icons.timer_outlined, tooltip: '${_ms}ms', onPressed: null, badge: _ms > 0 ? _ms : null),
      ]),
      _inputRow([
        Expanded(
          child: TextField(
            controller: _subnet,
            style: const TextStyle(fontSize: 13),
            decoration: InputDecoration(
              labelText: loc.netSubnet,
              hintText: '192.168.1',
              isDense: true,
              border: const OutlineInputBorder(),
            ),
          ),
        ),
      ]),
      Expanded(child: _ResultCard(title: '${_lines.length} ${loc.netLines}', lines: _lines, busy: _busy)),
    ]);
  }
}
