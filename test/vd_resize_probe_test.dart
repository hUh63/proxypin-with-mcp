/*
 * 虚拟屏 socket 协议层（v1.69.204 补的一轮）：宿主对「不会执行的命令」必须回执 err，
 * 以及 resize 校验的探测节奏。
 *
 *  - 宿主在停机过程中（stopped）把队列里剩下的命令静默 return 掉：Dart 侧
 *    sendCommandWithAck 只能等满 900ms 超时，而超时被按「已送达」处理
 *    （lost=true 但 error==null）→ 调用方以为 tap/launch 真的做了；
 *  - `@<seq>` 前缀解析必须是纯数字（`@12x` 以前被 parseInt 判成 0，整行当命令 →
 *    `err unknown @12x` 不带序号，客户端照样对不上）；
 *  - `@12` 后面空命令、以及带序号的 `stream` 命令也要有回执；
 *  - resize 校验以前每 200ms 打一次完整 status()（最坏 25 趟 Shizuku IPC）。
 */
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/vd_stream.dart';
import 'package:proxypin/native/virtual_display.dart';

String _src(String path) => File(path).readAsStringSync();

const String _vdHost = 'android/app/src/main/java/vd/VdHost.java';

/// 只回 ack hello + `ok @<seq> resize` 的假宿主（其余命令不理）。
Future<ServerSocket> _resizeHost(List<String> received) async {
  final server = await ServerSocket.bind('127.0.0.1', 0);
  server.listen((socket) {
    socket.done.catchError((Object _) {});
    socket.listen((chunk) {
      for (final raw in utf8.decode(chunk).split('\n')) {
        if (raw.isEmpty) continue;
        received.add(raw);
        if (raw.startsWith('hello ')) {
          socket.add(utf8.encode('ack hello v2\n'));
          continue;
        }
        var seq = 0;
        var line = raw;
        if (raw.startsWith('@')) {
          final sp = raw.indexOf(' ');
          if (sp > 0) {
            seq = int.tryParse(raw.substring(1, sp)) ?? 0;
            line = raw.substring(sp + 1);
          }
        }
        if (line.startsWith('resize ')) {
          final w = line.split(' ')[1];
          final h = line.split(' ')[2];
          final d = line.split(' ')[3];
          socket.add(utf8.encode('${seq > 0 ? 'ok @$seq ' : 'ok '}resize $w $h $d\n'));
        }
      }
    }, onError: (Object _) {}, cancelOnError: true);
  }, onError: (Object _) {});
  return server;
}

void main() {
  tearDown(() async {
    await VirtualDisplayStream.instance.close();
  });

  group('VdHost 回执协议（结构守卫）', () {
    test('停机中的命令必须回执 err，不能静默丢', () {
      final host = _src(_vdHost);
      expect(host.contains('if (stopped) {'), isTrue);
      expect(host.contains('err " + line.split("\\\\s+")[0] + ": host is stopping"'), isTrue,
          reason: '静默 return 会让客户端等满 900ms 超时，还把「已写进 socket」当成执行成功');
    });

    test('@<seq> 前缀必须是纯数字，畸形前缀要回执 err', () {
      final host = _src(_vdHost);
      expect(host.contains('int cmdSeq = 0;'), isTrue, reason: 'socket 下行命令仍要拆序号');
      expect(host.contains('seqErr = "err bad seq prefix @" + head;'), isTrue,
          reason: '`@12x tap` 以前被 parseInt 判成 0 → 整行当命令，回执不带序号');
      expect(host.contains('reply(sc, cmdSeq, "err empty command");'), isTrue,
          reason: '`@12` 后面没命令也要回执，否则客户端挂满超时');
    });

    test('带序号的 stream 命令也要回执', () {
      final host = _src(_vdHost);
      expect(host.contains('if (cmdSeq > 0) reply(sc, cmdSeq, "ok stream");'), isTrue);
    });

    test('跨线程共享的 width/height/dpi/displayId 是 volatile', () {
      final host = _src(_vdHost);
      for (final f in ['width', 'height', 'dpi', 'displayId']) {
        expect(host.contains('private static volatile int $f'), isTrue,
            reason: '$f 被 worker / 采集 / 推帧 / 主循环同时读写，注入路径直接靠 displayId 决定放不放行');
      }
    });
  });

  group('resize 校验探测节奏', () {
    test('有回执时短促重试，无回执时退避（都覆盖 ~5 秒左右）', () {
      final acked = VirtualDisplay.resizeProbeDelays(acked: true);
      final plain = VirtualDisplay.resizeProbeDelays(acked: false);
      expect(acked.first, 0, reason: '第一趟立刻探（宿主回执前就已经 writeState 了）');
      expect(acked.length, lessThan(plain.length));
      expect(plain.length, lessThanOrEqualTo(10),
          reason: '以前每 200ms 一趟 = 最多 25 趟 Shizuku IPC');
      expect(plain.reduce((a, b) => a + b), greaterThanOrEqualTo(5000),
          reason: '退避后总覆盖时长不能比原来短太多（宿主 resize 慢时需要等得住）');
      expect(plain.reduce((a, b) => a + b), lessThanOrEqualTo(8000));
      for (final d in [...acked, ...plain]) {
        expect(d, greaterThanOrEqualTo(0));
      }
    });
  });

  test('宿主明确回执 ok resize 后，校验只探两趟就收尾（不再 5 秒 / 25 趟轮询）', () async {
    final received = <String>[];
    final server = await _resizeHost(received);
    addTearDown(() => server.close());
    final stream = VirtualDisplayStream.instance;
    expect(await stream.connect(server.port, token: 'tok', autoReconnect: false), isTrue);

    final sw = Stopwatch()..start();
    // 非 Android 环境：status() 立刻返回 null（相当于宿主已停机），
    // 新实现连续两趟拿不到可用屏就收尾，旧实现会跑满 5 秒 / 25 趟。
    final ok = await VirtualDisplay.resize(1080, 1920, 420);
    sw.stop();

    expect(received.any((e) => e.contains('resize 1080 1920 420')), isTrue,
        reason: 'resize 命令必须带序号走 socket');
    expect(ok, isFalse);
    expect(VirtualDisplay.lastCommandError, contains('resize to 1080x1920@420 failed'));
    expect(sw.elapsedMilliseconds, lessThan(2000),
        reason: '不能像以前那样每 200ms 打一趟 status 直到 5 秒超时');
  });
}
