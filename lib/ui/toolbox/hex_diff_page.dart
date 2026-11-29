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

// 二进制 / 十六进制对比：并排显示两个文件的字节，逐行标出不同的字节。
//
// 对标 Beyond Compare 的 Hex Compare、WinMerge 的二进制模式、010 Editor 的对比视图。
// 文本对比页处理的是「行」，这里处理的是「字节」—— 改过的 so / dex / 序列化数据
// 用文本对比看只会是一堆乱码，hex 视图才能看出「第 0x1F40 处差了 4 个字节」。
//
// 设计取舍：
//   · 分块 16 字节一行（和 hexdump 一致，眼睛熟）；
//   · 按 [_windowBytes]（8MB）一个窗口分段比较，文件大小不设上限；
//   · 「只显示差异」默认开 —— 一个 5MB 的 so 通常只有几十行有差异，
//     全显示的话滚动条根本找不到东西；
//   · 差异行按「对齐后的块」标红具体字节，而不是整行标红，否则看不出改了哪一位。

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_toastr/flutter_toastr.dart';
import 'package:proxypin/l10n/app_localizations.dart';

class HexDiffPage extends StatefulWidget {
  const HexDiffPage({super.key});

  @override
  State<HexDiffPage> createState() => _HexDiffPageState();
}

class _HexDiffPageState extends State<HexDiffPage> {
  /// 一行显示多少字节。
  static const int _rowBytes = 16;

  /// 一次装进内存比较多少字节。
  ///
  /// 不再对文件大小设上限：超过一个窗口就分段比较，用「上一段 / 下一段」翻页。
  /// 8MB 在 isolate 里几十毫秒，两边各一份窗口也就 16MB 内存。
  static const int _windowBytes = 8 * 1024 * 1024;

  String _leftName = '';
  String _rightName = '';
  String _leftPath = '';
  String _rightPath = '';
  int _leftLen = 0;
  int _rightLen = 0;

  /// 当前窗口的字节（不是整份文件）。
  Uint8List? _left;
  Uint8List? _right;
  int _windowStart = 0;
  bool _onlyDiff = true;
  bool _busy = false;

  /// 差异行上限：16MB 全差时理论上有 100 万行，全建成对象会顶爆内存。
  static const int _maxRows = 200000;

  /// 连续切「只显示差异」/ 连续选文件时，旧任务的结果不能盖掉新结果。
  int _computeSeq = 0;
  bool _truncated = false;

  /// 差异行（对齐后的行号集合）与逐字节差异标记。
  List<_HexRow> _rows = const [];

  void _toast(String msg) {
    if (!mounted) return;
    FlutterToastr.show(msg, context, duration: 2);
  }

  /// 重入保护：连点「选择文件」会叠两个系统文件面板。
  bool _picking = false;

  Future<void> _pick({required bool left}) async {
    if (_picking) return;
    _picking = true;
    final loc = AppLocalizations.of(context)!;
    try {
      final f = await FilePicker.pickFile();
      if (f == null) return;
      final file = File(f.xFile.path);
      final len = await file.length();
      if (!mounted) return;
      // 只记路径与长度，内容按窗口读 —— 几 GB 的文件也不会一次进内存。
      setState(() {
        if (left) {
          _leftName = f.name;
          _leftPath = file.path;
          _leftLen = len;
        } else {
          _rightName = f.name;
          _rightPath = file.path;
          _rightLen = len;
        }
      });
      await _reloadWindow(0);
    } catch (e) {
      _toast('$e');
    } finally {
      _picking = false;
    }
  }

  /// 换一个窗口：读两个文件的同一段，然后重新比较。
  Future<void> _reloadWindow(int start) async {
    if (_leftPath.isEmpty || _rightPath.isEmpty) return;
    final seq = ++_computeSeq;
    if (mounted) {
      setState(() {
        _busy = true;
        _windowStart = start < 0 ? 0 : start;
        _rows = const [];
        _truncated = false;
      });
    }
    try {
      final a = await _readWindow(_leftPath, _windowStart, _leftLen);
      final b = await _readWindow(_rightPath, _windowStart, _rightLen);
      if (!mounted || seq != _computeSeq) return;
      setState(() {
        _left = a;
        _right = b;
      });
      await _compute();
    } catch (e) {
      if (!mounted || seq != _computeSeq) return;
      setState(() => _busy = false);
      _toast('$e');
    }
  }

  /// 从 [start] 读一个窗口（最多 [_windowBytes]），读不到就是空窗口。
  static Future<Uint8List> _readWindow(String path, int start, int len) async {
    var n = len - start;
    if (n <= 0) return Uint8List(0);
    if (n > _windowBytes) n = _windowBytes;
    final raf = await File(path).open();
    try {
      await raf.setPosition(start);
      return await raf.read(n);
    } finally {
      await raf.close();
    }
  }

  int get _totalLen => _leftLen > _rightLen ? _leftLen : _rightLen;

  bool get _paged => _totalLen > _windowBytes;

  /// 按 16 字节分块、逐字节比较，生成对齐后的行列表。
  ///
  /// 两个文件长度不同时，多出来的部分单独成行（另一侧留空）——
  /// 这比强行对齐更容易看出「尾部多了一段」。
  ///
  /// 扫描放在 isolate 里：原来这段在主线程同步跑，而 `setState(_busy = true)`
  /// 之后同一帧就把活干完，16MB 是 1600 万次比较 + 最多 100 万个行对象，
  /// 进度条根本来不及画，界面直接冻住。
  Future<void> _compute() async {
    final a = _left;
    final b = _right;
    if (a == null || b == null) {
      if (mounted) {
        setState(() {
          _rows = const [];
          _truncated = false;
        });
      }
      return;
    }
    final seq = ++_computeSeq;
    if (mounted) {
      setState(() {
        _busy = true;
        _truncated = false;
      });
    }
    try {
      final result = await compute(
          _hexDiffJob,
          _HexDiffArgs(
              left: a,
              right: b,
              onlyDiff: _onlyDiff,
              rowBytes: _rowBytes,
              maxRows: _maxRows));
      if (!mounted || seq != _computeSeq) return;
      setState(() {
        _rows = result.rows;
        _truncated = result.truncated;
        _busy = false;
      });
    } catch (e) {
      if (!mounted || seq != _computeSeq) return;
      setState(() => _busy = false);
      _toast('$e');
    }
  }

  void _clear() {
    _computeSeq++;
    setState(() {
      _left = null;
      _right = null;
      _leftName = '';
      _rightName = '';
      _leftPath = '';
      _rightPath = '';
      _leftLen = 0;
      _rightLen = 0;
      _windowStart = 0;
      _truncated = false;
      _busy = false;
      _rows = const [];
    });
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final mono = TextStyle(fontSize: 11.5, fontFamily: 'monospace', color: theme.colorScheme.onSurface);

    return Scaffold(
      appBar: AppBar(
        title: Text(loc.hexDiffTitle),
        actions: [
          PopupMenuButton<String>(
            tooltip: loc.more,
            icon: const Icon(Icons.more_vert, size: 20),
            onSelected: (v) {
              if (v == 'onlyDiff') {
                setState(() => _onlyDiff = !_onlyDiff);
                unawaited(_compute());
              } else if (v == 'clear') {
                _clear();
              }
            },
            itemBuilder: (_) => [
              CheckedPopupMenuItem(
                  value: 'onlyDiff', checked: _onlyDiff, child: Text(loc.diffOnlyChanges)),
              PopupMenuItem(value: 'clear', child: Text(loc.clear)),
            ],
          ),
        ],
      ),
      body: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
          child: Row(children: [
            Expanded(child: _pickButton(loc, theme, true)),
            const SizedBox(width: 8),
            Expanded(child: _pickButton(loc, theme, false)),
          ]),
        ),
        if (_left != null && _right != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Row(children: [
              Text('${_rows.length}${_truncated ? '+' : ''} ${loc.hexDiffRows}',
                  style: TextStyle(fontSize: 11, color: theme.colorScheme.onSurfaceVariant)),
              const SizedBox(width: 8),
              Text('$_leftLen B ↔ $_rightLen B',
                  style: TextStyle(fontSize: 11, color: theme.colorScheme.onSurfaceVariant)),
              const Spacer(),
              if (_paged) ...[
                TextButton(
                  onPressed: _busy || _windowStart <= 0
                      ? null
                      : () => unawaited(_reloadWindow(_windowStart - _windowBytes)),
                  style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      minimumSize: const Size(0, 26),
                      padding: const EdgeInsets.symmetric(horizontal: 6)),
                  child: Text(loc.hexWindowPrev, style: const TextStyle(fontSize: 11)),
                ),
                Text('${(_windowStart ~/ 1024)}K',
                    style: TextStyle(fontSize: 10.5, color: theme.colorScheme.onSurfaceVariant)),
                TextButton(
                  onPressed: _busy || _windowStart + _windowBytes >= _totalLen
                      ? null
                      : () => unawaited(_reloadWindow(_windowStart + _windowBytes)),
                  style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      minimumSize: const Size(0, 26),
                      padding: const EdgeInsets.symmetric(horizontal: 6)),
                  child: Text(loc.hexWindowNext, style: const TextStyle(fontSize: 11)),
                ),
              ],
            ]),
          ),
        const SizedBox(height: 4),
        if (_busy) const LinearProgressIndicator(minHeight: 2),
        Expanded(
          child: (_left == null || _right == null)
              ? Center(
                  child: Text(loc.hexDiffPickTwo,
                      style: TextStyle(fontSize: 12.5, color: theme.colorScheme.onSurfaceVariant)),
                )
              : _rows.isEmpty
                  ? Center(
                      child: Text(_busy ? '…' : loc.diffIdentical,
                          style: TextStyle(fontSize: 12.5, color: theme.colorScheme.onSurfaceVariant)),
                    )
                  : ListView.builder(
                      itemCount: _rows.length,
                      itemBuilder: (_, i) {
                        final r = _rows[i];
                        return Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            border: Border(
                                bottom: BorderSide(color: theme.dividerColor, width: 0.3)),
                          ),
                          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            SizedBox(
                              width: 66,
                              child: Text(_hexOffset(_windowStart + r.offset),
                                  style: mono.copyWith(
                                      color: theme.colorScheme.onSurfaceVariant, fontSize: 11)),
                            ),
                            Expanded(child: _hexCells(_left!, r.offset, r.leftLen, r.marks, mono, theme)),
                            const SizedBox(width: 6),
                            Expanded(child: _hexCells(_right!, r.offset, r.rightLen, r.marks, mono, theme)),
                          ]),
                        );
                      },
                    ),
        ),
      ]),
    );
  }

  Widget _pickButton(AppLocalizations loc, ThemeData theme, bool left) {
    final name = left ? _leftName : _rightName;
    return OutlinedButton(
      onPressed: () => _pick(left: left),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Text(left ? 'A' : 'B', style: const TextStyle(fontSize: 10)),
        Text(
          name.isEmpty ? loc.crcPickFile : name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
              fontSize: 11,
              fontFamily: 'monospace',
              color: name.isEmpty ? theme.colorScheme.onSurfaceVariant : null),
        ),
      ]),
    );
  }

  /// 一行 16 个字节格；[mask] 里的位置标红。
  ///
  /// 直接读原始 buffer 的 `[offset, offset + len)` 窗口，不复制切片 —— 大文件
  /// （几 MB 就是几十万行）下每行复制一次会觉得滚动发涩。
  Widget _hexCells(
      Uint8List bytes, int offset, int len, int mask, TextStyle mono, ThemeData theme) {
    return Wrap(spacing: 2, runSpacing: 1, children: [
      for (var i = 0; i < len; i++)
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 1),
          decoration: (mask >> i) & 1 == 1
              ? BoxDecoration(
                  color: theme.colorScheme.error.withValues(alpha: 0.22),
                  borderRadius: BorderRadius.circular(2),
                )
              : null,
          child: Text(bytes[offset + i].toRadixString(16).padLeft(2, '0').toUpperCase(),
              style: mono.copyWith(
                color: (mask >> i) & 1 == 1 ? theme.colorScheme.error : null,
                fontWeight: (mask >> i) & 1 == 1 ? FontWeight.w600 : FontWeight.w400,
              )),
        ),
    ]);
  }

  static String _hexOffset(int off) =>
      off.toRadixString(16).toUpperCase().padLeft(8, '0');
}

/// 给 [compute] 用的参数：Uint8List 可跨 isolate 传递（会复制一份），
/// 两份 16MB 的搬运远比让主线程冻住划算。
class _HexDiffArgs {
  final Uint8List left;
  final Uint8List right;
  final bool onlyDiff;
  final int rowBytes;
  final int maxRows;

  const _HexDiffArgs({
    required this.left,
    required this.right,
    required this.onlyDiff,
    required this.rowBytes,
    required this.maxRows,
  });
}

class _HexDiffResult {
  final List<_HexRow> rows;
  final bool truncated;

  const _HexDiffResult(this.rows, this.truncated);
}

/// 顶层函数：isolate 里逐字节比较，只回传「行位置 + 差异位掩码」，不回传字节副本。
_HexDiffResult _hexDiffJob(_HexDiffArgs args) {
  final a = args.left;
  final b = args.right;
  final rowBytes = args.rowBytes;
  final onlyDiff = args.onlyDiff;
  final maxRows = args.maxRows;
  final rows = <_HexRow>[];
  final maxLen = a.length > b.length ? a.length : b.length;
  for (var off = 0; off < maxLen; off += rowBytes) {
    final leftEnd = off + rowBytes > a.length ? a.length : off + rowBytes;
    final rightEnd = off + rowBytes > b.length ? b.length : off + rowBytes;
    final leftLen = leftEnd - off;
    final rightLen = rightEnd - off;
    var diff = leftLen != rightLen;
    var mask = 0;
    if (!diff) {
      for (var i = 0; i < leftLen; i++) {
        if (a[off + i] != b[off + i]) {
          mask |= 1 << i;
          diff = true;
        }
      }
    }
    if (diff || !onlyDiff) {
      rows.add(_HexRow(
          offset: off, leftLen: leftLen, rightLen: rightLen, marks: mask));
      if (rows.length >= maxRows) return _HexDiffResult(rows, true);
    }
  }
  return _HexDiffResult(rows, false);
}

/// 对齐后的一行（起始偏移 + 两侧长度 + 差异位掩码）。
///
/// 刻意**不持有字节副本**：原始内容在 State 的 `_left` / `_right` 里，
/// 行对象只记位置。一个 16MB 的文件会有 100 万行，每行存两份 16 字节数组
/// 等于凭空造出 200 万个对象 —— 这是之前滚动卡顿与内存压力的主因。
class _HexRow {
  final int offset;
  final int leftLen;
  final int rightLen;

  /// 位掩码：第 i 位为 1 表示第 i 个字节不同（i ∈ 0..15）。
  final int marks;

  const _HexRow({
    required this.offset,
    required this.leftLen,
    required this.rightLen,
    required this.marks,
  });
}
