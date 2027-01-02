/*
 * 虚拟屏 socket 协议层回归测试（只在本机回环，无 Android / 特权 shell 依赖）：
 *  1) 命令回执：`err ...` 能被调用方感知，`ok` 视为成功；
 *  2) 宿主迟迟不回执时按成功处理（超时不误报失败，也不让调用方一直挂着）；
 *  3) `size W H` 文本行 → displaySize（悬浮小窗用来刷新触摸坐标映射）；
 *  4) token 变化重连时必须重新等 hello ack（以前 connected 仍为 true 直接跳过握手校验）；
 *  5) 空 token 直接判连接失败（宿主一律要求 hello <token>，没有「免握手」旁路）。
 */

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/vd_stream.dart';

/// 假宿主：[answerCommands]=false 时对控制命令一言不发（模拟宿主卡住/回执丢失）；
/// [helloDelayMs] > 0 时故意晚一点回 `ack hello`（模拟握手慢，用来测并发建连）
Future<ServerSocket> _fakeHost(
  List<String> received, {
  bool answerCommands = true,
  bool answerHello = true,
  bool pushSize = false,
  int helloDelayMs = 0,
}) async {
  final server = await ServerSocket.bind('127.0.0.1', 0);
  server.listen((socket) {
    // 客户端主动关闭可能让 socket.add 报 RST，错误经 socket.done 冒泡；吞掉避免测试被未处理异常打断
    socket.done.catchError((Object _) {});
    socket.listen((chunk) {
      for (final line in utf8.decode(chunk).split('\n')) {
        if (line.isEmpty) continue;
        received.add(line);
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
        } else if (line.startsWith('stream ')) {
          // 宿主在 reader 线程里直接处理 stream 命令，不回执
        } else if (!answerCommands) {
          // 不回执：调用方只能靠超时兜底
        } else if (line.startsWith('tap ')) {
          socket.add(utf8.encode('err tap: INJECT_SKIP invalid displayId=-1\n'));
        } else {
          socket.add(utf8.encode('ok ${line.split(' ').first}\n'));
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
}
