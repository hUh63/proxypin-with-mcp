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
      expect(src.contains('_resizeBaseW = clampVdFloatValue(_resizeBaseW + d.delta.dx'),
          isTrue,
          reason: '累加增量；夹取走 clampVdFloatValue（小屏 / 分屏下 num.clamp 的 lo > hi 会抛）');
      expect(src.contains('_resizeBaseH = clampVdFloatValue(_resizeBaseH + d.delta.dy'), isTrue);
    });

    test('悬浮小窗的几何夹取不能直接用 num.clamp（lo > hi 会抛 ArgumentError 红屏）', () {
      final src = _src(_vdFloat);
      // 只允许出现在 clampVdFloatValue 的实现里（那一处是「上界小于下界就按下界」）
      expect(src.contains('.clamp(140.0, screen.width - 16)'), isFalse,
          reason: '窄屏 / 分屏 / 折叠屏半屏时 screen.width - 16 可能小于 140');
      expect(src.contains('.clamp(160.0, screen.height - 120)'), isFalse,
          reason: '横屏 / 分屏时 screen.height - 120 可能小于 160');
      expect(src.contains('double clampVdFloatValue(double value, double min, double max)'), isTrue);
    });
  });

  group('VdHost 命令回执协议', () {
    test('每条命令只回一条 ok/err', () {
      final src = _src(_vdHost);
      expect(src.contains('boolean replied = false;'), isTrue,
          reason: '专门分支已回执时，结尾不能再补一条 ok <op>');
      expect(src.contains('if (!replied) reply(replyTo, seq, "ok " + op);'), isTrue);
    });

    test('回执带命令序号：客户端按序号配对，不靠 FIFO 占位', () {
      final host = _src(_vdHost);
      expect(host.contains('private static void reply(StreamClient c, int seq, String line)'), isTrue,
          reason: '回执必须能带 @<seq>，否则 Dart 侧只能靠 FIFO 猜对应关系');
      expect(host.contains('out = sp < 0 ? (line + " @" + seq) : (line.substring(0, sp) + " @" + seq + line.substring(sp));'),
          isTrue,
          reason: '序号插在 ok/err 之后（ok @12 tap），Dart 的 splitVdAckSeq 按这个格式解析');
      expect(host.contains('int cmdSeq = 0;'), isTrue,
          reason: 'socket 下行命令要拆出 `@<seq> ` 前缀');
      final stream = _src('lib/native/vd_stream.dart');
      expect(stream.contains("_writeLine('@\$seq \$line', s)"), isTrue,
          reason: 'Dart 侧下发命令必须带序号');
      expect(stream.contains('_ackWaiters.remove(seq)'), isTrue,
          reason: '超时/断开都必须把等待者条目删掉，不能像 FIFO 占位那样无限堆积');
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

  group('共享连接：帧订阅按消费者区分（页面退出不再停掉悬浮小窗的推流）', () {
    test('页面 / 小窗各自登记与摘除自己的订阅', () {
      final page = _src(_vdPage);
      expect(page.contains('attachFrames(_framesId'), isTrue,
          reason: '页面要登记自己的画面需求');
      expect(page.contains('detachFrames(_framesId'), isTrue,
          reason: '页面退出/暂停预览只能摘自己那份订阅');
      expect(page.contains('pauseFrames'), isFalse,
          reason: 'pauseFrames 发的是裸 stream stop，会把悬浮小窗的画面一起停掉');

      final float = _src(_vdFloat);
      expect(float.contains('attachFrames(kVdFloatFramesId'), isTrue);
      expect(float.contains('detachFrames(kVdFloatFramesId)'), isTrue,
          reason: '小窗 dispose 必须摘掉自己的订阅');
      expect(float.contains('if (!stream.hasFrameSubscribers) unawaited(stream.close());'), isTrue,
          reason: '还有别的消费者在看画面时不许断连接');
    });

    test('自动刷新开着但推流没连上时不能显示 LIVE', () {
      final page = _src(_vdPage);
      expect(page.contains('if (!_streaming) {'), isTrue,
          reason: '兜底定时截图期间挂 LIVE 是假状态');
    });
  });

  group('VdHost 启动顺序', () {
    test('state 一定要在 startStreamServer() 之后第一次写出', () {
      final host = _src(_vdHost);
      final startStream = host.indexOf('startStreamServer();');
      final firstStateWrite = host.indexOf('writeState(stateFile);');
      expect(startStream, greaterThanOrEqualTo(0));
      expect(firstStateWrite, greaterThan(startStream),
          reason: '先写 state 会把 port=0 写进文件，Dart start() 拿到后首屏连不上实时流');
    });

    test('畸形参数回执 err 而不是静默当 0', () {
      final host = _src(_vdHost);
      expect(host.contains('private static Integer parseIntStrict(String value)'), isTrue);
      expect(host.contains('argError = "err " + op + ": bad arguments";'), isTrue);
      expect(host.contains('if (argError != null) {'), isTrue);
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
