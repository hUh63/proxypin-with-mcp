/*
 * 虚拟屏链路（第三批）修复的回归测试。
 *
 * 一部分是纯函数行为测试（可跑在任何环境），一部分是源码结构守卫
 * （沙箱没有 Android SDK / 特权 shell，宿主与悬浮窗的真实行为只能靠断言源码形状兜底）。
 *
 * 覆盖：
 *   1) displayId 探测单飞：并发调用不能再各自跑一趟 status() shell；
 *   2) 实时流重连退避 vdStreamRetryDelayMs：连续失败拉长间隔，封顶 6000ms；
 *   3) 页面 _refresh 代际：慢的旧刷新不许覆盖新状态；
 *   4) 截图在 displayId<=0 时不再白跑 screencap；
 *   5) VdHost：命令批上限（+stop 优先）、连接名额上限、releaseDisplay 清帧缓存；
 *   6) VdOverlayService：缩放手势夹到屏幕内、横竖屏 onConfigurationChanged 重新夹取、
 *      画面读取走 BufferedInputStream。
 */
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/ui/mobile/setting/virtual_display.dart' show vdStreamRetryDelayMs;

String _src(String path) => File(path).readAsStringSync();

const String _vdNative = 'lib/native/virtual_display.dart';
const String _vdPage = 'lib/ui/mobile/setting/virtual_display.dart';
const String _vdFloat = 'lib/ui/mobile/setting/vd_float_window.dart';
const String _vdHost = 'android/app/src/main/java/vd/VdHost.java';
const String _vdOverlay = 'android/app/src/main/kotlin/com/network/proxy/plugin/VdOverlayService.kt';

/// 截出 [from] 之后最多 [len] 个字符，用来在「某个函数体内」做断言。
String _slice(String src, String from, {int len = 1200}) {
  final i = src.indexOf(from);
  if (i < 0) return '';
  final end = i + len;
  return src.substring(i, end > src.length ? src.length : end);
}

void main() {
  group('displayId 探测单飞', () {
    test('_currentDisplayId 复用同一个在途探测（不再每次各跑一趟 status shell）', () {
      final src = _src(_vdNative);
      expect(src.contains('static Future<int?>? _idProbe;'), isTrue,
          reason: '需要一个在途探测字段，wait_text 轮询 + 预览 + MCP 同时问 displayId 时共用一趟 shell');
      final body = _slice(src, 'static Future<int?> _currentDisplayId()', len: 900);
      expect(body.contains('final inflight = _idProbe;'), isTrue);
      expect(body.contains('if (inflight != null) return inflight;'), isTrue,
          reason: '在途探测存在时必须直接返回它，否则并发调用会重复打 status()');
      expect(body.contains('identical(_idProbe, fut)'), isTrue,
          reason: '探测完成后必须清掉在途标记，且只清自己那一个（后发起的探测不能被旧的回调清掉）');
    });
  });

  group('实时流重连退避', () {
    test('连续失败线性退避并封顶', () {
      expect(vdStreamRetryDelayMs(0), 900);
      expect(vdStreamRetryDelayMs(-3), 900, reason: '负值按首次处理');
      expect(vdStreamRetryDelayMs(1), 1800);
      expect(vdStreamRetryDelayMs(2), 2700);
      expect(vdStreamRetryDelayMs(7), 6000, reason: '上限 6000ms，不能无限拉长');
      expect(vdStreamRetryDelayMs(99), 6000);
    });

    test('页面按退避重排重连，连上后清零', () {
      final src = _src(_vdPage);
      final body = _slice(src, 'void _onStreamState()', len: 1800);
      expect(body.contains('vdStreamRetryDelayMs(_streamRetryFails)'), isTrue,
          reason: '重连延迟必须走退避，固定 900ms 会在宿主已停机时一直烧 shell');
      expect(body.contains('if (connected) _streamRetryFails = 0;'), isTrue,
          reason: '连上了要清零，否则下次断线直接吃最长延迟');
      expect(body.contains('_streamRetryFails++;'), isTrue,
          reason: '每次失败都要累加');
      expect(_slice(src, 'void _markNotRunning()', len: 300).contains('_streamRetryFails = 0;'), isTrue,
          reason: '判定停机后计数要复位，下次启动重新从最短间隔开始');
    });
  });

  group('页面 _refresh 代际', () {
    test('force 刷新与在途刷新并发时只让最新一次落账', () {
      final src = _src(_vdPage);
      final body = _slice(src, 'Future<void> _refresh({bool force = false}) async {', len: 900);
      expect(body.contains('final seq = ++_refreshSeq;'), isTrue);
      expect(body.contains('if (seq != _refreshSeq) return;'), isTrue,
          reason: 'resize 后强制刷新与旧刷新并发：慢的那次（旧尺寸）回来后不能把新状态盖掉');
    });
  });

  group('截图：无效 displayId 不再白跑 screencap', () {
    test('screenshot 在宿主取帧失败且 displayId<=0 时直接返回', () {
      final src = _src(_vdNative);
      final body = _slice(src, 'static Future<Uint8List?> screenshot(', len: 900);
      expect(body.contains('if (displayId <= 0)'), isTrue,
          reason: 'displayId 无效时 screencap -d 必然失败，还可能卡到超时（预览每 1.2s 一拍）');
      final guard = body.indexOf('if (displayId <= 0)');
      final shot = body.indexOf('screencapDisplay');
      expect(guard >= 0 && shot > guard, isTrue, reason: '这道守卫必须拦在 screencap 之前');
    });
  });

  group('VdHost：命令批 / 连接名额 / resize 清帧', () {
    test('一个 tick 的命令批有上限，且 stop 优先于截断', () {
      final src = _src(_vdHost);
      expect(src.contains('MAX_CMD_BATCH = 64'), isTrue);
      expect(src.contains('CMD_BATCH_TRUNC'), isTrue, reason: '截断必须留日志，否则命令丢了无从查');
      final body = _slice(src, 'java.util.List<String> batch = readAndClear(cmd);', len: 1400);
      expect(body.contains('batch.size() > MAX_CMD_BATCH'), isTrue);
      expect(body.contains('if ("stop".equals(s.trim()))'), isTrue,
          reason: 'stop 不能被截断丢掉：命令文件无界堆积时，停在队尾的 stop 会让宿主永远不停');
      final stopIdx = body.indexOf('if (hasStop)');
      final truncIdx = body.indexOf('batch = batch.subList(0, MAX_CMD_BATCH);');
      expect(stopIdx >= 0 && truncIdx > stopIdx, isTrue, reason: 'stop 判定要在截断之前');
    });

    test('流连接总数有上限，读线程退出一定归还名额', () {
      final src = _src(_vdHost);
      expect(src.contains('liveStreamConns'), isTrue);
      final accept = _slice(src, 'final ServerSocket srv = streamServer;', len: 1200);
      expect(accept.contains('liveStreamConns.incrementAndGet() > MAX_STREAM_CLIENTS * 2'), isTrue,
          reason: '未握手的连接也要算名额，否则本机任意进程开几百条 socket 就能起几百个读线程');
      expect(accept.contains('VD_STREAM_BUSY'), isTrue);
      expect(accept.contains('client.close()'), isTrue, reason: '超限必须立刻关掉 socket');
      expect(src.contains('                } finally {\n                    // 读线程退出即释放一条连接名额'),
          isTrue, reason: '名额必须在读线程 finally 里归还（握手失败/超时也走这条路径）');
      expect('liveStreamConns.decrementAndGet();'.allMatches(src).length, greaterThanOrEqualTo(2),
          reason: '一处还名额（读线程退出），一处撤销刚加的自增（超限分支）');
    });

    test('releaseDisplay 清掉帧缓存（resize 后不会继续按旧尺寸发帧）', () {
      final src = _src(_vdHost);
      final body = _slice(src, 'private static void releaseDisplay()', len: 1800);
      expect(body.contains('publishedFrame = null;'), isTrue,
          reason: '旧尺寸画面留着会被推流按旧宽高发出去，客户端坐标映射全错');
      expect(body.contains('frameWidth = 0;'), isTrue);
      expect(body.contains('frameHeight = 0;'), isTrue);
      expect(body.contains('lastFrameW = 0;'), isTrue);
      expect(body.contains('lastFrameH = 0;'), isTrue);
      expect(body.contains('forceFramePublish = true;'), isTrue, reason: '新屏第一帧必须强制发布');
      expect(body.contains('freeFrames.clear();'), isTrue, reason: '空闲池里旧尺寸缓冲白占内存');
    });
  });

  group('VdOverlayService：缩放/旋转/读取', () {
    test('缩放手势夹到屏幕范围（不能再拖到比屏幕还大）', () {
      final src = _src(_vdOverlay);
      expect(src.contains('params.width = max(dp(120), baseW + (ev.rawX - downX).toInt())'), isFalse,
          reason: '只有下限没有上限：往右下拖能把窗口拉出屏幕外，关不掉也拖不回来');
      final body = _slice(src, 'private fun makeResizeListener()', len: 2200);
      expect(body.contains('.coerceIn(dp(120), max(dp(120), dm.widthPixels))'), isTrue);
      expect(body.contains('.coerceIn(dp(140), max(dp(140), dm.heightPixels))'), isTrue);
      expect(body.contains('params.x = params.x.coerceIn(0, max(0, dm.widthPixels - params.width))'), isTrue,
          reason: '变大后窗口左上角可能被顶出屏幕，要一起夹回来');
    });

    test('拖动手势不再用 showWindow 里捕获的过期屏幕尺寸', () {
      final src = _src(_vdOverlay);
      expect(src.contains('.coerceIn(0, max(0, screenW - params.width))'), isFalse,
          reason: 'screenW 是 showWindow 那一刻的快照，横竖屏切换后夹取按旧值算');
      expect(src.contains('.coerceIn(0, max(0, screenH - params.height))'), isFalse);
      final bar = _slice(src, 'bar.setOnTouchListener', len: 2600);
      expect(bar.contains('val dm = resources.displayMetrics'), isTrue, reason: '每个事件都取当前尺寸');
      expect(bar.contains('MotionEvent.ACTION_CANCEL'), isTrue,
          reason: '手势被打断时也要落盘位置（否则下次启动跳回旧位置）');
    });

    test('横竖屏 / 分屏切换时把窗口重新夹回新屏幕', () {
      final src = _src(_vdOverlay);
      expect(src.contains('import android.content.res.Configuration'), isTrue);
      expect(src.contains('override fun onConfigurationChanged(newConfig: Configuration)'), isTrue,
          reason: '以前完全不处理配置变化，竖→横之后窗口坐标还在竖屏范围里（跑出屏幕）');
      expect(src.contains('private fun clampWindowInto()'), isTrue);
      final body = _slice(src, 'private fun clampWindowInto()', len: 1200);
      expect(body.contains('params.x = params.x.coerceIn(0, max(0, sw - params.width))'), isTrue);
      expect(body.contains('params.y = params.y.coerceIn(0, max(0, sh - params.height))'), isTrue);
      expect(body.contains('saveGeom()'), isTrue, reason: '夹完要落盘，下次启动才在屏幕内');
      expect(src.contains('clampWindowInto()'), isTrue);
    });

    test('画面读取走缓冲流（每帧少几十次 read 系统调用）', () {
      final src = _src(_vdOverlay);
      expect(src.contains('DataInputStream(s.getInputStream())'), isFalse);
      expect(src.contains('DataInputStream(BufferedInputStream(s.getInputStream(), 64 * 1024))'), isTrue);
      expect(src.contains('import java.io.BufferedInputStream'), isTrue);
    });

    test('控制队列 streamQueue 也有上限（重连风暴不无限堆积）', () {
      final src = _src(_vdOverlay);
      final body = _slice(src, 'private fun sendCmd(line: String)', len: 900);
      expect(body.contains('if (streamQueue.size >= 8) streamQueue.removeFirst()'), isTrue);
    });
  });

  group('悬浮小窗：横竖屏切换后重新登记画面需求', () {
    test('didChangeDependencies 在屏幕尺寸变化时按新目标宽度重挂帧订阅', () {
      final src = _src(_vdFloat);
      expect(src.contains('Size? _lastScreen;'), isTrue);
      final body = _slice(src, 'void didChangeDependencies()', len: 700);
      expect(body.contains('if (_inited) {'), isTrue, reason: '首帧初始化与后续尺寸变化要走不同分支');
      expect(body.contains('if (size != _lastScreen) {'), isTrue);
      expect(body.contains('_sendFrames();'), isTrue,
          reason: '目标像素宽变了必须重新 attachFrames，否则流还按旧宽度推（放大后糊）');
      expect(src.contains('_lastScreen = screen;'), isTrue);
    });
  });
}
