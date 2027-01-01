/*
 * 虚拟屏一轮源码级 bug 修复的**结构守卫**测试（只读源码断言，不启动 Flutter 引擎、
 * 不需要 Android / 特权 shell，因此任何环境都能跑）：
 *   1) virtual_display 页面：自定义尺寸下 _start() 不能再按下标取 _kSizes（会 RangeError，
 *      且启动按钮会永久卡在 _busy 转圈）；两个尺寸下拉都必须包含「自定义尺寸」那一项。
 *   2) 悬浮小窗：缩放把手必须累加拖拽增量（以前每帧从基准重算，窗口几乎不动）。
 *   3) VdHost.handleCommand：同一条命令只回执一次（resize / launch 曾回两条 → Dart 侧
 *      FIFO 回执整体错位）；launch/takeover 必须把「投不出去」如实回执成 err。
 *   4) MCP virtual_display：schema 里暴露的每个 action 都必须有对应实现分支
 *      （double_tap 曾经只在 enum 里、handler 里没有 → unknown action）。
 */
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String _src(String path) => File(path).readAsStringSync();

const String _vdPage = 'lib/ui/mobile/setting/virtual_display.dart';
const String _vdFloat = 'lib/ui/mobile/setting/vd_float_window.dart';
const String _vdHost = 'android/app/src/main/java/vd/VdHost.java';
const String _mcpServer = 'lib/network/mcp/mcp_server.dart';
const String _mcpDefs = 'lib/network/mcp/mcp_tools_defs.dart';

void main() {
  group('virtual_display 页面：尺寸选择', () {
    test('_start() 走 _sizeAt，不按下标取 _kSizes', () {
      final src = _src(_vdPage);
      expect(src.contains('final size = _kSizes[_sizeIndex];'), isFalse,
          reason: '选了自定义尺寸时 _sizeIndex == _kSizes.length，直接下标会 RangeError');
      expect(src.contains('final size = _sizeAt(_sizeIndex);'), isTrue,
          reason: '_start() 必须用 _sizeAt（它同时覆盖自定义尺寸）');
    });

    test('两处尺寸下拉都带「自定义尺寸」项', () {
      final src = _src(_vdPage);
      // 运行中卡片 + 启动卡片：value 可能是 _kSizes.length，缺该项 DropdownButton 断言失败
      final count = 'DropdownMenuItem(value: _kSizes.length'.allMatches(src).length;
      expect(count, greaterThanOrEqualTo(2),
          reason: '启动卡片也要有自定义尺寸项，否则停掉自定义尺寸的虚拟屏后下拉 value 找不到 item');
    });
  });

  group('悬浮小窗：缩放把手', () {
    test('累加拖拽增量，而不是基准 + 单次 delta', () {
      final src = _src(_vdFloat);
      expect(src.contains('_w = (_resizeBaseW + d.delta.dx)'), isFalse,
          reason: 'd.delta 是单次事件增量，必须累加到基准上，否则拖多远都只动 1~2px');
      expect(src.contains('_resizeBaseW = (_resizeBaseW + d.delta.dx)'), isTrue);
      expect(src.contains('_resizeBaseH = (_resizeBaseH + d.delta.dy)'), isTrue);
    });
  });

  group('VdHost 命令回执协议', () {
    test('每条命令只回一条 ok/err', () {
      final src = _src(_vdHost);
      expect(src.contains('boolean replied = false;'), isTrue,
          reason: '专门分支已回执时，结尾不能再补一条 ok <op>');
      expect(src.contains('if (!replied) reply(replyTo, "ok " + op);'), isTrue);
    });

    test('launchToDisplay 返回是否真的投出去了', () {
      final src = _src(_vdHost);
      expect(
          src.contains(
              'private static boolean launchToDisplay(Context ctx, String pkg, String activity, int targetDisplay)'),
          isTrue,
          reason: '投不出去（无 launcher intent）必须回执 err，不能让 Dart 记成已投屏');
      expect(src.contains('err launch: cannot resolve a launch activity for '), isTrue);
    });
  });

  group('MCP virtual_display：schema 与实现一致', () {
    /// 从 mcp_tools_defs.dart 的 _vdActions 常量表里取出所有 action
    List<String> vdActions() {
      final defs = _src(_mcpDefs);
      final start = defs.indexOf('const List<String> _vdActions = [');
      expect(start, greaterThanOrEqualTo(0), reason: '找不到 _vdActions 常量表');
      final end = defs.indexOf('];', start);
      final block = defs.substring(start, end);
      return RegExp(r"'([a-z_]+)'")
          .allMatches(block)
          .map((m) => m.group(1)!)
          .toList();
    }

    test('schema 里暴露的每个 action 都有对应分支', () {
      final actions = vdActions();
      expect(actions.length, greaterThan(20));
      final src = _src(_mcpServer);
      final begin = src.indexOf("case 'virtual_display': {");
      expect(begin, greaterThanOrEqualTo(0));
      final end = src.indexOf('unknown action: \$action', begin);
      expect(end, greaterThan(begin));
      final handler = src.substring(begin, end);
      final missing = actions.where((a) => !handler.contains("action == '$a'")).toList();
      expect(missing, isEmpty, reason: '这些 action 在 schema 里有、handler 里没有：$missing');
    });
  });
}
