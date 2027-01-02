/*
 * 虚拟屏链路（第四批·遗留点收尾）回归测试：坐标夹取、status 通道失败语义、
 * 宿主线程/竞态收尾、页面缓冲上限、无障碍树匹配热路径。
 *
 * 纯函数部分直接跑真实逻辑；宿主 / 页面里没有 Flutter 渲染或特权 shell 可用的部分
 * 用源码结构守卫（与 test/vd_bugfix_guard_test.dart 同一套路）。
 */
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/virtual_display.dart';

String _src(String path) => File(path).readAsStringSync();

/// 从 [from] 起截 [len] 个字符（在某个函数体内做断言用）。
String _slice(String src, String from, {int len = 1200}) {
  final i = src.indexOf(from);
  if (i < 0) return '';
  final end = i + len;
  return src.substring(i, end > src.length ? src.length : end);
}

const String _vdNative = 'lib/native/virtual_display.dart';
const String _vdPage = 'lib/ui/mobile/setting/virtual_display.dart';
const String _vdHost = 'android/app/src/main/java/vd/VdHost.java';

void main() {
  group('clampVdCoord：坐标夹取（纯函数）', () {
    test('屏内坐标原样通过', () {
      expect(clampVdCoord(0, 720), 0);
      expect(clampVdCoord(1, 720), 1);
      expect(clampVdCoord(359, 720), 359);
      expect(clampVdCoord(719, 720), 719, reason: '下界是 width-1');
    });

    test('负数 / 超大值夹到边界，而不是注入到屏外', () {
      expect(clampVdCoord(-1, 720), 0);
      expect(clampVdCoord(-99999, 1280), 0);
      expect(clampVdCoord(720, 720), 719, reason: 'x==width 已经出界了');
      expect(clampVdCoord(99999, 720), 719);
    });

    test('NaN / Infinity 不产生非法坐标字符串', () {
      expect(clampVdCoord(double.nan, 720), 0);
      expect(clampVdCoord(double.infinity, 720), 719);
      expect(clampVdCoord(double.negativeInfinity, 720), 0);
    });

    test('小数值四舍五入后再夹（手势换算会给出小数）', () {
      expect(clampVdCoord(12.6, 720), 13);
      expect(clampVdCoord(-0.4, 720), 0);
      expect(clampVdCoord(719.7, 720), 719);
    });

    test('还不知道屏尺寸（max<=0）时只保证非负，上界交给宿主', () {
      expect(clampVdCoord(-5, 0), 0);
      expect(clampVdCoord(5000, 0), 5000, reason: '没量到尺寸就不该凭空夹成 0（那会点到左上角）');
      expect(clampVdCoord(double.infinity, 0), 0);
    });

    test('tap/swipe 系列命令确实走了夹取', () {
      final src = _src(_vdNative);
      for (final call in ['tap ', 'longpress ', 'double_tap ', 'swipe ']) {
        expect(src.contains("'$call\${clampVdCoord("), isTrue,
            reason: '$call 命令必须夹取坐标，否则越界值原样进注入');
      }
      expect(src.contains('clampVdCoord(x1, _cachedWidth)'), isTrue);
      expect(src.contains('clampVdCoord(y2, _cachedHeight)'), isTrue);
    });
  });

  group('vdLabelMatchLength：无障碍树匹配（解析热路径）', () {
    test('text / contentDesc 命中都算，返回标签长度', () {
      final node = {'text': 'Settings', 'contentDesc': '', 'clickable': true};
      expect(vdLabelMatchLength(node, 'settings'), 8);
      final byDesc = {'text': '', 'contentDesc': 'Open settings'};
      expect(vdLabelMatchLength(byDesc, 'settings'), 'open settings'.length);
    });

    test('都不命中返回 null', () {
      final node = {'text': 'Settings', 'contentDesc': 'Open'};
      expect(vdLabelMatchLength(node, 'wifi'), isNull);
    });

    test('needle 跨 text/contentDesc 边界不再误命中', () {
      // 旧实现是 '${text} ${contentDesc}'.toLowerCase().contains(needle)，
      // 两个互不相关的字段被拼接后可能凑出一个 needle。
      final node = {'text': '设置', 'contentDesc': '打开'};
      expect(vdLabelMatchLength(node, '置 打'), isNull,
          reason: 'text 与 contentDesc 是两个字段，拼接后匹配是误命中');
      expect(vdLabelMatchLength(node, '设置'), isNotNull);
    });

    test('空 needle 返回 null（调用方已提前 return，不能变成「全都命中」）', () {
      final node = {'text': 'Settings'};
      expect(vdLabelMatchLength(node, ''), isNull);
    });

    test('字段缺失 / 非字符串不抛异常', () {
      expect(vdLabelMatchLength({}, 'x'), isNull);
      expect(vdLabelMatchLength({'text': null, 'contentDesc': null}, 'x'), isNull);
      expect(vdLabelMatchLength({'text': 123}, '12'), 3, reason: '数字字段按字符串处理');
    });

    test('treeHasText 命中判断保持原语义（含键名不误判）', () {
      const tree = '[{"text":"Settings","clickable":true,"centerX":10,"centerY":20}]';
      expect(VirtualDisplay.treeHasText(tree, 'text'), isFalse,
          reason: '快路径不能把 JSON 键名当成控件文本');
      expect(VirtualDisplay.treeHasText(tree, 'Settings'), isTrue);
      expect(VirtualDisplay.treeHasText(tree, ''), isTrue, reason: '空 needle 仍视为命中');
      expect(VirtualDisplay.treeHasText(null, 'x'), isNull);
      const split = '[{"text":"设置","contentDesc":"打开"}]';
      expect(VirtualDisplay.treeHasText(split, '置 打'), isFalse,
          reason: '跨字段拼接出来的 needle 不该算命中');
    });

    test('两张树解析路径都复用同一个匹配函数（不再各自拼串）', () {
      final src = _src(_vdNative);
      expect(src.contains('vdLabelMatchLength(raw, needle)'), isTrue);
      expect(src.contains('vdLabelMatchLength(raw, lowerNeedle) != null'), isTrue);
      expect(src.contains("'\${raw['text'] ?? ''} \${raw['contentDesc'] ?? ''}'.toLowerCase()"), isFalse,
          reason: '每个节点拼一次整串再小写是热路径上的多余分配');
    });
  });

  group('VirtualDisplay.status：sh 通道失败不再误清投屏包', () {
    test('shell 失败分支保留上次状态、不落到 clearTracking()', () {
      final src = _src(_vdNative);
      final body = _slice(src, 'static Future<VirtualDisplayState?> status(', len: 1600);
      expect(body.contains("if (result['success'] != true) {"), isTrue);
      expect(body.contains('return _lastState;'), isTrue,
          reason: '通道失败要把上一次可用状态还回去，不能当成「屏不可用」');
      expect(body.contains('} catch (e) {'), isTrue);
      final failIdx = body.indexOf("if (result['success'] != true) {");
      final clearIdx = body.indexOf('clearTracking();');
      expect(failIdx >= 0 && clearIdx > failIdx, isTrue,
          reason: 'clearTracking() 只能出现在「读到 state 但不可用」那条路径上');
      final usableIdx = body.indexOf('if (!isUsableState(state)) {');
      expect(usableIdx > failIdx && clearIdx > usableIdx, isTrue,
          reason: '清投屏包记录必须挂在 isUsableState 判定里面');
      expect(body.contains('result[\'success\'] != true && stdout.isEmpty'), isFalse,
          reason: '旧写法：stdout 非空就把错误文本当 state 解析，直接清掉了投屏包记录');
    });

    test('catch 分支同样返回上次状态（异常 = 通道失败）', () {
      final src = _src(_vdNative);
      final body = _slice(src, 'virtual display status failed', len: 220);
      expect(body.contains('return _lastState;'), isTrue);
      expect(body.contains('return null;'), isFalse);
    });

    test('成功路径会刷新尺寸缓存与上次状态；清空时一并作废', () {
      final src = _src(_vdNative);
      final body = _slice(src, 'static Future<VirtualDisplayState?> status(', len: 1600);
      expect(body.contains('_cachedWidth = state.width;'), isTrue);
      expect(body.contains('_cachedHeight = state.height;'), isTrue);
      expect(body.contains('_lastState = state;'), isTrue);
      final clear = _slice(src, 'static void clearTracking()', len: 400);
      expect(clear.contains('_cachedWidth = 0;'), isTrue);
      expect(clear.contains('_lastState = null;'), isTrue);
    });
  });

  group('VdHost：触摸坐标夹取 / 线程收尾 / accept 竞态', () {
    test('clampCoord 存在且 tap/double_tap/longpress/swipe 都用它', () {
      final src = _src(_vdHost);
      expect(src.contains('static int clampCoord(int v, int max)'), isTrue);
      expect(src.contains('int tx = clampCoord(parseInt(p[1], 0), width);'), isTrue);
      expect(src.contains('int ty = clampCoord(parseInt(p[2], 0), height);'), isTrue);
      expect(src.contains('int dx = clampCoord(parseInt(p[1], 0), width);'), isTrue);
      expect(src.contains('int ex = clampCoord(parseInt(p[3], 0), width);'), isTrue);
      expect(src.contains('int ey = clampCoord(parseInt(p[4], 0), height);'), isTrue);
      expect(src.contains('tapOnce(parseInt(p[1], 0), parseInt(p[2], 0), p[1], p[2]);'), isFalse,
          reason: '旧写法把原始串直接喂给 fallback 的 input -d，夹取形同虚设');
    });

    test('回退的 shell 那条路也用夹过的坐标，时长夹进 [30,5000]', () {
      final src = _src(_vdHost);
      final tap = _slice(src, '} else if ("tap".equals(op) && p.length >= 3) {', len: 700);
      expect(tap.contains('tapOnce(tx, ty, Integer.toString(tx), Integer.toString(ty));'), isTrue);
      final lp = _slice(src, '} else if ("longpress".equals(op) && p.length >= 3) {', len: 700);
      expect(lp.contains('String sx = Integer.toString(tx), sy = Integer.toString(ty);'), isTrue);
      final sw = _slice(src, '} else if ("swipe".equals(op) && p.length >= 5) {', len: 900);
      expect(sw.contains('int dur = clampInt(p.length >= 6 ? parseInt(p[5], 300) : 300, 30, 5000);'),
          isTrue);
      expect(sw.contains('+ " " + dur);'), isTrue, reason: '回退 shell 也要用夹过的时长');
    });

    test('宽高为 0 时直接回执错误而不是拿 0 去注入', () {
      final src = _src(_vdHost);
      final body = _slice(src, 'if (argError != null) {\n                reply(replyTo, seq, argError);',
          len: 900);
      expect(body.contains('if (width <= 0 || height <= 0) {'), isTrue);
      expect(body.contains('INJECT_SKIP invalid screen size'), isTrue);
      expect(body.contains('return;'), isTrue, reason: '尺寸非法必须 return，不能继续往下注入');
    });

    test('releaseDisplay 等旧采集线程退干净，但带 2 秒上限', () {
      final src = _src(_vdHost);
      final body = _slice(src, 'private static void releaseDisplay()', len: 2000);
      expect(body.contains('final HandlerThread oldImageThread = imageThread;'), isTrue);
      expect(body.contains('oldImageThread.quitSafely();'), isTrue);
      expect(body.contains('oldImageThread.join(2000);'), isTrue,
          reason: 'quitSafely 只是投递退出请求，不 join 的话快速连续 resize 会有两个 vd-img 线程同时跑回调');
      expect(body.contains('catch (InterruptedException ie) {'), isTrue);
      expect(body.contains('Thread.currentThread().interrupt();'), isTrue,
          reason: '被中断要还原中断标志，别把 worker 线程的中断状态吞掉');
      expect(body.contains('if (imageThread != null) imageThread.quitSafely();'), isFalse);
    });

    test('accept 循环用局部快照，不再直接读可能已被置空的 streamServer', () {
      final src = _src(_vdHost);
      expect(src.contains('final Socket client = streamServer.accept();'), isFalse,
          reason: 'closeStreamServer() 会把 streamServer 置 null，直接读字段会 NPE（日志噪声）');
      final body = _slice(src, 'vd-stream-accept', len: 200);
      expect(body.isNotEmpty, isTrue);
      final accept = _slice(src, 'final ServerSocket srv = streamServer;', len: 400);
      expect(accept.contains('if (srv == null) break;'), isTrue);
      expect(accept.contains('final Socket client = srv.accept();'), isTrue);
    });
  });

  group('页面：录制缓冲与过滤列表上限', () {
    test('录制步数上限到顶时停录 + 提示，不静默丢步骤', () {
      final src = _src(_vdPage);
      expect(src.contains('static const int _kMaxRecordedSteps = 200;'), isTrue);
      final record = _slice(src, 'void _record(String line) {', len: 800);
      expect(record.contains('if (_recorded.length >= _kMaxRecordedSteps) {'), isTrue);
      expect(record.contains('_stopRecordingAtLimit();'), isTrue);
      final stop = _slice(src, 'void _stopRecordingAtLimit() {', len: 700);
      expect(stop.contains('setState(() => _recording = false);'), isTrue);
      expect(stop.contains('_toast('), isTrue, reason: '到上限必须提示用户，不能悄悄停');
      expect(stop.contains('_recorded.clear()'), isFalse, reason: '已录的步骤不能丢，用户还得能保存/运行');
    });

    test('换行压空格复用同一个 RegExp（不再每步新建）', () {
      final src = _src(_vdPage);
      expect(src.contains("static final RegExp _recordNewlines = RegExp(r'[\\r\\n]+');"), isTrue);
      final record = _slice(src, 'void _record(String line) {', len: 400);
      expect(record.contains('line.replaceAll(_recordNewlines,'), isTrue);
      expect(record.contains('RegExp('), isFalse, reason: '_record 里不该每次新建正则');
    });

    test('过滤结果封顶 500，但数据源 _apps 不截断（否则搜索永远找不到被截掉的应用）', () {
      final src = _src(_vdPage);
      expect(src.contains('static const int _kMaxApps = 500;'), isTrue);
      final filter = _slice(src, 'void _applyFilter() {', len: 1100);
      expect(filter.contains('matched.length > _kMaxApps ? matched.sublist(0, _kMaxApps) : matched'),
          isTrue);
      final load = _slice(src, 'Future<void> _loadApps() async {', len: 1100);
      expect(load.contains('_apps = sorted;'), isTrue);
      expect(load.contains('sublist(0, _kMaxApps)'), isFalse,
          reason: '_apps 是搜索的数据源，截断会让超出的应用永远搜不到');
    });

    test('应用排序只对每个名字小写一次（不再每次比较都 toLowerCase）', () {
      final src = _src(_vdPage);
      final load = _slice(src, 'Future<void> _loadApps() async {', len: 1100);
      expect(load.contains('(app, (app.name ?? \'\').toLowerCase())'), isTrue);
      expect(load.contains('keyed.sort((a, b) => a.\$2.compareTo(b.\$2));'), isTrue);
      expect(
          load.contains("apps.sort((a, b) => (a.name ?? '').toLowerCase().compareTo((b.name ?? '').toLowerCase()));"),
          isFalse,
          reason: 'n log n 次比较各做两次小写化 = 海量临时字符串');
    });
  });
}
