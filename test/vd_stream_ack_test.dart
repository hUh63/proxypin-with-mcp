/*
 * 虚拟屏 socket 协议层回归测试（只在本机回环，无 Android / 特权 shell 依赖）：
 *  1) 命令回执：`err ...` 能被调用方感知，`ok` 视为成功；
 *  2) 宿主迟迟不回执时按成功处理（超时不误报失败，也不让调用方一直挂着）；
 *  3) `size W H` 文本行 → displaySize（悬浮小窗用来刷新触摸坐标映射）；
 *  4) token 变化重连时必须重新等 hello ack（以前 connected 仍为 true 直接跳过握手校验）；
 *  5) 空 token 直接判连接失败（宿主一律要求 hello <token>，没有「免握手」旁路）；
 *  6) 回执按 `@<seq>` 序号配对：迟到的回执丢掉（不会把后面那条命令判成功），
 *     超时/断开的等待者条目都会删掉（不再无限堆积），连接断了在途命令如实报丢失；
 *  7) 帧订阅按消费者聚合：还有别人在看画面就不许发 `stream stop`。
 */

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/vd_stream.dart';

/// 假宿主：[answerCommands]=false 时对控制命令一言不发（模拟宿主卡住/回执丢失）；
/// [helloDelayMs] > 0 时故意晚一点回 `ack hello`（模拟握手慢，用来测并发建连）；
/// [ackDelayMs] > 0 时故意晚一点回命令回执（用来测「回执迟到但序号对不上」）；
/// [closeOn] 收到这条命令后立刻断掉 socket（模拟「命令发出去后连接就断了」）。
/// 回执格式与真宿主一致：`ok @<seq> <op>` / `err @<seq> <原因>`。
Future<ServerSocket> _fakeHost(
  List<String> received, {
  bool answerCommands = true,
  bool answerHello = true,
  bool pushSize = false,
  int helloDelayMs = 0,
  int ackDelayMs = 0,
  String? closeOn,
}) async {
  final server = await ServerSocket.bind('127.0.0.1', 0);
  server.listen((socket) {
    // 客户端主动关闭可能让 socket.add 报 RST，错误经 socket.done 冒泡；吞掉避免测试被未处理异常打断
    socket.done.catchError((Object _) {});
    socket.listen((chunk) {
      for (final raw in utf8.decode(chunk).split('\n')) {
        if (raw.isEmpty) continue;
        received.add(raw);
        // 客户端给命令加了 `@<seq> ` 前缀（宿主把序号原样回带：`ok @3 tap`）
        var seq = 0;
        var line = raw;
        if (raw.startsWith('@')) {
          final sp = raw.indexOf(' ');
          if (sp > 0) {
            seq = int.tryParse(raw.substring(1, sp)) ?? 0;
            line = raw.substring(sp + 1);
          }
        }
        String tagged(String body) {
          if (seq <= 0) return body;
          final sp = body.indexOf(' ');
          return sp < 0 ? '$body @$seq' : '${body.substring(0, sp)} @$seq${body.substring(sp)}';
        }

        if (line.startsWith('hello ')) {
          if (answerHello) {
            if (helloDelayMs > 0) {
              Future<void>.delayed(Duration(milliseconds: helloDelayMs), () {
                try {
                  socket.add(utf8.encode('ack hello v2\n'));
                } catch (_) {
                  // 客户端已经断开（被后来的 connect 顶掉）：这条 ack 没人要了
                }
              });
            } else {
              socket.add(utf8.encode('ack hello v2\n'));
            }
          }
          continue;
        }
        if (line == closeOn) {
          // 模拟「命令发出去后连接就断了」：回执永远不会来
          socket.destroy();
          return;
        }
        if (line.startsWith('stream ')) {
          // 宿主在 reader 线程里直接处理 stream 命令，不回执
        } else if (!answerCommands) {
          // 不回执：调用方只能靠超时兜底
        } else {
          final String payload;
          if (line.startsWith('tap ')) {
            payload = tagged('err tap: INJECT_SKIP invalid displayId=-1');
          } else {
            payload = tagged('ok ${line.split(' ').first}');
          }
          if (ackDelayMs > 0) {
            Future<void>.delayed(Duration(milliseconds: ackDelayMs), () {
              try {
                socket.add(utf8.encode('$payload\n'));
              } catch (_) {
                // 客户端已经断开：回执没人要了
              }
            });
          } else {
            socket.add(utf8.encode('$payload\n'));
          }
        }
        if (pushSize && line.startsWith('resize ')) {
          socket.add(utf8.encode('size 1080 1920\n'));
        }
      }
    }, onError: (Object _) {}, cancelOnError: true);
  }, onError: (Object _) {});
  return server;
}

void main() {
  tearDown(() async {
    // 帧订阅是单例上的登记表：每个用例结束都要清干净，否则下一个用例会带着别人的参数跑
    VirtualDisplayStream.instance.detachFrames('page');
    VirtualDisplayStream.instance.detachFrames('float');
    await VirtualDisplayStream.instance.close();
  });

  test('err 回执变成明确失败，ok 回执视为成功', () async {
    final received = <String>[];
    final server = await _fakeHost(received);
    addTearDown(() => server.close());
    final stream = VirtualDisplayStream.instance;

    expect(await stream.connect(server.port, token: 'tok', autoReconnect: false), isTrue);

    final bad = await stream.sendCommandWithAck('tap 10 20');
    expect(bad.sent, isTrue);
    expect(bad.error, contains('INJECT_SKIP'));

    final ok = await stream.sendCommandWithAck('launch com.a');
    expect(ok.sent, isTrue);
    expect(ok.error, isNull);
  });

  test('宿主不回执：超时按成功处理，不误报失败', () async {
    final received = <String>[];
    final server = await _fakeHost(received, answerCommands: false);
    addTearDown(() => server.close());
    final stream = VirtualDisplayStream.instance;

    expect(await stream.connect(server.port, token: 'tok', autoReconnect: false), isTrue);

    final sw = Stopwatch()..start();
    final r = await stream.sendCommandWithAck('launch com.a', timeoutMs: 300);
    expect(r.sent, isTrue);
    expect(r.error, isNull, reason: '没回执不能当成失败');
    expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(250), reason: '没有回执就该等到超时');
    expect(sw.elapsedMilliseconds, lessThan(2000));
  });

  test('空 token 直接判失败：宿主一律要求 hello <token>', () async {
    final received = <String>[];
    final server = await _fakeHost(received);
    addTearDown(() => server.close());
    final stream = VirtualDisplayStream.instance;

    // 显式传空 token（宿主 state 里 token 为空 = 流服务没起来）；不传（null）会沿用上次的令牌
    expect(await stream.connect(server.port, token: '', autoReconnect: false), isFalse);
    expect(stream.isConnected, isFalse);
    expect(received, isEmpty, reason: '没有令牌就不该连上去');
  });

  test('size W H 文本行刷新 displaySize（resize 后触摸映射要跟着换）', () async {
    final received = <String>[];
    final server = await _fakeHost(received, pushSize: true);
    addTearDown(() => server.close());
    final stream = VirtualDisplayStream.instance;
    expect(await stream.connect(server.port, token: 'tok', autoReconnect: false), isTrue);

    final done = Completer<void>();
    void onSize() {
      if (!done.isCompleted && stream.displaySize.value.first == 1080) done.complete();
    }

    stream.displaySize.addListener(onSize);
    addTearDown(() => stream.displaySize.removeListener(onSize));

    await stream.sendCommandWithAck('resize 1080 1920 480');
    await done.future.timeout(const Duration(seconds: 2));
    expect(stream.displaySize.value, [1080, 1920]);
  });

  test('token 变化重连时必须重新握手：宿主不回 ack 就判定失败', () async {
    final received = <String>[];
    final server = await _fakeHost(received, answerHello: false);
    addTearDown(() => server.close());
    final stream = VirtualDisplayStream.instance;

    // 第一次握手就没 ack（错 token / 宿主无响应）：必须返回 false，且不算已连接
    final ok = await stream.connect(server.port, token: 'tok1', autoReconnect: false);
    expect(ok, isFalse);
    expect(stream.isConnected, isFalse);
    expect(received.where((e) => e.startsWith('hello ')).toList(), ['hello tok1']);
  });

  test('同 token 已连接：不重连，直接复用', () async {
    final received = <String>[];
    final server = await _fakeHost(received);
    addTearDown(() => server.close());
    final stream = VirtualDisplayStream.instance;

    expect(await stream.connect(server.port, token: 'tok', autoReconnect: false), isTrue);
    expect(await stream.connect(server.port, token: 'tok', autoReconnect: false), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(received.where((e) => e.startsWith('hello ')).length, 1);
  });

  test('两次 connect 同时在途：先返回的那次不能把 isReconnecting 清成 false', () async {
    final received = <String>[];
    // 宿主握手慢（400ms）：第二个 connect 还在握手时，第一个已经被顶掉返回了
    final server = await _fakeHost(received, helloDelayMs: 400);
    addTearDown(() => server.close());
    final stream = VirtualDisplayStream.instance;

    final first = stream.connect(server.port, token: 'tok1', autoReconnect: false);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    final second = stream.connect(server.port, token: 'tok2', autoReconnect: false);

    expect(await first, isFalse, reason: '被后来的 connect 顶掉，必须如实返回失败');
    expect(stream.isReconnecting, isTrue,
        reason: '第二个 connect 还在握手，isReconnecting 提前变 false 会让 UI 再插一次建连');

    expect(await second, isTrue);
    expect(stream.isConnected, isTrue);
    expect(stream.isReconnecting, isFalse, reason: '两次建连都结束了');
    await stream.close();
    expect(stream.isReconnecting, isFalse);
  });

  test('超时的命令不留占位等待者（旧实现每 ~900ms 多一个，无限增长）', () async {
    final received = <String>[];
    final server = await _fakeHost(received, answerCommands: false);
    addTearDown(() => server.close());
    final stream = VirtualDisplayStream.instance;
    expect(await stream.connect(server.port, token: 'tok', autoReconnect: false), isTrue);

    for (var i = 0; i < 3; i++) {
      final r = await stream.sendCommandWithAck('launch com.a', timeoutMs: 80);
      expect(r.sent, isTrue);
      expect(r.error, isNull, reason: '没回执按成功处理，不误报失败');
      expect(r.lost, isTrue, reason: '没等到回执就要如实标成 lost');
      expect(stream.pendingAckCount, 0, reason: '超时后等待者条目必须删掉，不能像 FIFO 占位那样残留');
    }
    // 发出去的命令都带了序号前缀
    expect(received.where((e) => e.startsWith('@')).length, greaterThanOrEqualTo(3));
  });

  test('迟到的回执按序号丢掉：不会把后面那条命令判成功', () async {
    final received = <String>[];
    // 回执晚 300ms 才来：第一条命令等到超时，它的 ok 在第二条命令等待期间才到
    final server = await _fakeHost(received, ackDelayMs: 300);
    addTearDown(() => server.close());
    final stream = VirtualDisplayStream.instance;
    expect(await stream.connect(server.port, token: 'tok', autoReconnect: false), isTrue);

    final first = await stream.sendCommandWithAck('launch com.a', timeoutMs: 100);
    expect(first.lost, isTrue);
    expect(first.error, isNull);

    // 第二条命令必须拿到自己的 err 回执（FIFO 配对时会把迟到的 ok @1 当成它的成功）
    final second = await stream.sendCommandWithAck('tap 10 20', timeoutMs: 1500);
    expect(second.lost, isFalse);
    expect(second.error, contains('INJECT_SKIP'));
    expect(stream.pendingAckCount, 0);
  });

  test('连接在回执到达前断掉：在途命令报 lost，绝不谎报成功', () async {
    final received = <String>[];
    final server = await _fakeHost(received, closeOn: 'launch com.a');
    addTearDown(() => server.close());
    final stream = VirtualDisplayStream.instance;
    expect(await stream.connect(server.port, token: 'tok', autoReconnect: false), isTrue);

    final r = await stream.sendCommandWithAck('launch com.a', timeoutMs: 3000);
    expect(r.sent, isTrue, reason: '命令已经写进 socket 了');
    expect(r.error, VirtualDisplayStream.ackLostError,
        reason: '宿主根本没回执、连接又断了，不能报成功');
    expect(stream.pendingAckCount, 0);
  });

  test('帧订阅按消费者聚合：还有别人在看画面就不断流', () async {
    final received = <String>[];
    final server = await _fakeHost(received);
    addTearDown(() => server.close());
    final stream = VirtualDisplayStream.instance;
    expect(await stream.connect(server.port, token: 'tok', autoReconnect: false), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    received.clear();

    stream.attachFrames('page', maxWidth: 360, fps: 60);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(received.last, 'stream start 360 60 0');

    // 悬浮小窗加入：按「最宽 + 最高帧率」重新下发
    stream.attachFrames('float', maxWidth: 720, fps: 30);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(received.last, 'stream start 720 60 0');

    // 页面关了：小窗还在看，绝不能发 stream stop（以前会把小窗画面一起停掉）
    stream.detachFrames('page');
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(received.where((e) => e == 'stream stop'), isEmpty,
        reason: '还有消费者时不许停推');
    expect(received.last, 'stream start 720 30 0');

    // 最后一个消费者也走了：这才停推（连接保留，命令仍可走 socket）
    stream.detachFrames('float');
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(received.last, 'stream stop');
    expect(stream.hasFrameSubscribers, isFalse);
    expect(stream.isConnected, isTrue, reason: '停推不等于断开，控制命令还要能发');
  });
}
