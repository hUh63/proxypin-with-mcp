/*
 * 虚拟屏本轮修复的纯逻辑回归测试（不依赖 Android / Shizuku）：
 *  1) 脚本变量展开（set/$name）与新增步骤解析；
 *  2) expect_* 的「消费式」抓包游标（tap 触发的请求不会被后面的 expect_* 跳过）；
 *  3) 宿主文本行解析（ack hello v2 / ok / err / size W H）；
 *  4) 多包投屏（launchedPackages / requestCount / noteRequestFor）。
 */

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/vd_frame_protocol.dart';
import 'package:proxypin/native/vd_script.dart';
import 'package:proxypin/native/virtual_display.dart';

void main() {
  group('脚本变量与新增步骤', () {
    test('\$name 展开成变量值，未定义的引用原样保留', () {
      final vars = {'code': '123456', 'host': 'a.example.com'};
      expect(VdScriptRunner.expandVars(r'text $code', vars), 'text 123456');
      expect(VdScriptRunner.expandVars(r'open_url https://$host/v?c=$code', vars),
          'open_url https://a.example.com/v?c=123456');
      // 未知变量不替换（正则锚点 ^...$ 之类的美元符号也不会被误伤）
      expect(VdScriptRunner.expandVars(r'text $missing', vars), r'text $missing');
      expect(VdScriptRunner.expandVars(r'text_from_request /x (^\d+$)', vars),
          r'text_from_request /x (^\d+$)');
      expect(VdScriptRunner.expandVars(r'text $code', const {}), r'text $code');
    });

    test('解析 double_tap / set / assert_text，且都要求参数', () {
      final r = VdScript.parse('double_tap 360 812\nset code /sms/code (\\d{6})\nassert_text 首页');
      expect(r.ok, isTrue);
      expect(r.steps.map((e) => e.op).toList(), ['double_tap', 'set', 'assert_text']);
      expect(r.steps[1].arg, r'code /sms/code (\d{6})');
      expect(VdScript.parse('double_tap').ok, isFalse);
      expect(VdScript.parse('set').ok, isFalse);
      expect(VdScript.parse('assert_text').ok, isFalse);
    });

    test('新步骤进入 VdScript.ops 白名单（MCP/UI 的步骤枚举共用它）', () {
      expect(VdScript.ops.contains('set'), isTrue);
      expect(VdScript.ops.contains('assert_text'), isTrue);
      expect(VdScript.ops.contains('double_tap'), isTrue);
    });
  });

  group('expect 的消费式游标', () {
    test('起点固定在脚本起点：tap 触发的请求在 expect_request 时仍可见', () {
      final cursor = VdCaptureCursor(base: 10);
      expect(cursor.sinceIndex, 10);
      // 模拟「tap → wait_text → 期间请求落到抓包桥」：请求 index=10 在脚本起点之后
      cursor.debugSeed(10, {'method': 'GET', 'url': 'https://a.com/login'});
      expect(cursor.pending.map((h) => h.data['url']).toList(), ['https://a.com/login']);
      // 等待/其它步骤不会自动抬高起点（本轮修复的核心：不再每步 sinceIndex = current）
      expect(cursor.sinceIndex, 10);
    });

    test('起点之前的请求不算数（不误判）', () {
      final cursor = VdCaptureCursor(base: 5);
      cursor.debugSeed(4, {'method': 'GET', 'url': 'https://a.com/old'});
      cursor.debugSeed(5, {'method': 'GET', 'url': 'https://a.com/new'});
      expect(cursor.pending.map((h) => h.data['url']).toList(), ['https://a.com/new']);
    });

    test('命中后 consume 才推进，且推进到命中项之后', () {
      final cursor = VdCaptureCursor(base: 0);
      cursor.debugSeed(8, {'method': 'GET', 'url': 'https://a.com/second'});
      cursor.debugSeed(3, {'method': 'GET', 'url': 'https://a.com/first'});
      // 最新在前
      expect(cursor.pending.map((h) => h.index).toList(), [8, 3]);

      cursor.consume(3);
      expect(cursor.sinceIndex, 4);
      expect(cursor.pending.map((h) => h.index).toList(), [8]);

      cursor.consume(8);
      expect(cursor.sinceIndex, 9);
      expect(cursor.pending.isEmpty, isTrue);
      // 已经消费掉的不再回到待匹配集合里
      expect(cursor.items.map((e) => e['url']).toList(),
          ['https://a.com/second', 'https://a.com/first']);
    });

    test('consume 不回退起点', () {
      final cursor = VdCaptureCursor(base: 0);
      cursor.consume(10);
      expect(cursor.sinceIndex, 11);
      cursor.consume(2);
      expect(cursor.sinceIndex, 11);
    });

    test('poll 在没有抓包容器时安全返回空', () {
      final cursor = VdCaptureCursor(base: 0);
      expect(cursor.poll(), isEmpty);
      expect(cursor.items, isEmpty);
    });

    test('pending 只往下走（命中项按 index 降序，遇小即停）', () {
      final cursor = VdCaptureCursor(base: 4);
      cursor.debugSeed(9, {'method': 'GET', 'url': 'https://a.com/9'});
      cursor.debugSeed(6, {'method': 'GET', 'url': 'https://a.com/6'});
      cursor.debugSeed(1, {'method': 'GET', 'url': 'https://a.com/1'});
      expect(cursor.pending.map((h) => h.index).toList(), [9, 6]);

      cursor.consume(6); // 起点推到 7：更小的那几条不再参与断言
      expect(cursor.pending.map((h) => h.index).toList(), [9]);
      cursor.consume(9);
      expect(cursor.pending.isEmpty, isTrue);
      // 已消费的命中项仍然留在 captured 里（items 不受起点影响）
      expect(cursor.items.map((e) => e['url']).toList(),
          ['https://a.com/9', 'https://a.com/6', 'https://a.com/1']);
    });

    test('抓包列表被清空：resetTo 丢掉已经不存在的旧命中项（不假命中）', () {
      final cursor = VdCaptureCursor(base: 100);
      cursor.debugSeed(150, {'method': 'GET', 'url': 'https://a.com/old'});
      expect(cursor.pending.map((h) => h.index).toList(), [150]);

      // 列表被清空/缩短到 120：下标 150 的请求已经不存在了，不能再被当成待断言
      cursor.resetTo(120);
      expect(cursor.sinceIndex, 100, reason: '起点只能被夹回，不能被抬高');
      expect(cursor.pending.isEmpty, isTrue, reason: '不存在的命中项必须被丢掉，否则 expect_* 假成功');
      expect(cursor.items, isEmpty);
      // index < 新长度的命中项仍然算数
      cursor.debugSeed(110, {'method': 'GET', 'url': 'https://a.com/alive'});
      expect(cursor.pending.map((h) => h.index).toList(), [110]);
    });

    test('resetTo 把起点夹回当前长度，负数按 0 处理', () {
      final cursor = VdCaptureCursor(base: 100);
      cursor.resetTo(50);
      expect(cursor.sinceIndex, 50);
      cursor.resetTo(-5);
      expect(cursor.sinceIndex, 0);
      expect(cursor.pending.isEmpty, isTrue);
    });
  });

  group('宿主文本行解析', () {
    test('ack hello v2 是握手回执', () {
      final v2 = parseVdTextLine('ACK HELLO V2');
      expect(v2.helloAck, isTrue);
      expect(v2.commandOk, isFalse);
      expect(v2.commandError, isNull);
      // 只支持 v2 宿主（同一个 APK 打包），无版本后缀的 ack 仍按握手处理，但不再区分回执能力
      expect(parseVdTextLine('ack hello').helloAck, isTrue);
    });

    test('ok / err 回执', () {
      expect(parseVdTextLine('ok tap').commandOk, isTrue);
      expect(parseVdTextLine('ok tap').commandError, isNull);
      final err = parseVdTextLine('err tap: INJECT_SKIP invalid displayId=-1');
      expect(err.commandOk, isFalse);
      expect(err.commandError, 'tap: INJECT_SKIP invalid displayId=-1');
      expect(parseVdTextLine('err unknown double_tap').commandError, 'unknown double_tap');
      expect(parseVdTextLine('err').commandError, isNotNull);
    });

    test('size W H 解析（resize 后刷新触摸坐标映射）', () {
      final s = parseVdTextLine('size 1080 1920');
      expect(s.hasSize, isTrue);
      expect(s.sizeWidth, 1080);
      expect(s.sizeHeight, 1920);
      expect(parseVdTextLine('size 0 1920').hasSize, isFalse);
      expect(parseVdTextLine('size').hasSize, isFalse);
      expect(parseVdTextLine('VD_RESIZED 720x1280').hasSize, isFalse);
    });

    test('普通日志行不会是回执/尺寸', () {
      final log = parseVdTextLine('VD_STREAM_CLIENT');
      expect(log.helloAck, isFalse);
      expect(log.commandOk, isFalse);
      expect(log.commandError, isNull);
      expect(log.hasSize, isFalse);
    });
  });

  group('多包投屏', () {
    setUp(() => VirtualDisplay.clearTracking());
    tearDown(() => VirtualDisplay.clearTracking());

    test('连续 launch 多个包：集合保留全部，launchedPackage 是最后一个', () {
      VirtualDisplay.trackPackage('com.a');
      VirtualDisplay.trackPackage('com.b');
      expect(VirtualDisplay.launchedPackages, {'com.a', 'com.b'});
      expect(VirtualDisplay.launchedPackage, 'com.b');
    });

    test('请求数按包统计，总数是各自之和', () {
      VirtualDisplay.trackPackage('com.a');
      VirtualDisplay.trackPackage('com.b');
      VirtualDisplay.noteRequestFor('com.a');
      VirtualDisplay.noteRequestFor('com.b');
      VirtualDisplay.noteRequestFor('com.b');
      VirtualDisplay.noteRequestFor('com.c'); // 没投屏的包不计数
      expect(VirtualDisplay.requestCount, 3);
      expect(VirtualDisplay.requestCountOf('com.a'), 1);
      expect(VirtualDisplay.requestCountOf('com.b'), 2);
      expect(VirtualDisplay.requestCountOf('com.c'), 0);
    });

    test('takeover 一个包不影响另一个包，且总数跟着减', () {
      VirtualDisplay.trackPackage('com.a');
      VirtualDisplay.trackPackage('com.b');
      VirtualDisplay.noteRequestFor('com.a');
      VirtualDisplay.noteRequestFor('com.b');
      VirtualDisplay.untrackPackage('com.b');
      expect(VirtualDisplay.launchedPackages, {'com.a'});
      expect(VirtualDisplay.launchedPackage, 'com.a');
      expect(VirtualDisplay.requestCount, 1);
      VirtualDisplay.untrackPackage('com.a');
      expect(VirtualDisplay.launchedPackage, isNull);
      expect(VirtualDisplay.requestCount, 0);
    });

    test('clearTracking 清干净', () {
      VirtualDisplay.trackPackage('com.a');
      VirtualDisplay.noteRequestFor('com.a');
      VirtualDisplay.clearTracking();
      expect(VirtualDisplay.launchedPackages, isEmpty);
      expect(VirtualDisplay.launchedPackage, isNull);
      expect(VirtualDisplay.requestCount, 0);
    });
  });
}
