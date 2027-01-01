/*
 * 虚拟屏实现 bug 修复的回归测试（连接一律要带宿主令牌：socket 握手是硬要求，没有免握手旁路）：
 *   1) VirtualDisplayStream.connect(autoReconnect: false) 独立调用不能被
 *      _wantConnected 误判为"已关闭"而丢掉刚建好的 socket；
 *   2) close() 期间并发 connect 的结果会被 _connSeq 正确丢弃，不泄漏 socket；
 *   3) VirtualDisplay.treeHasText 快路径不误判键名 / JSON 转义。
 *
 * 仅使用本地回环 ServerSocket，无 Android / 特权 shell 依赖。
 */

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/virtual_display.dart';
import 'package:proxypin/native/vd_stream.dart';

void main() {
  tearDown(() async {
    await VirtualDisplayStream.instance.close();
  });

  test('connect(autoReconnect: false) 在无历史连接时也能连上', () async {
    final server = await ServerSocket.bind('127.0.0.1', 0);
    server.listen((socket) {
      socket.listen((chunk) {
        if (utf8.decode(chunk).contains('hello ')) {
          socket.add(utf8.encode('ack hello v2\n'));
        }
      });
    });
    addTearDown(() => server.close());
    final stream = VirtualDisplayStream.instance;
    expect(stream.isConnected, isFalse);

    final ok = await stream.connect(server.port, token: 'tok', autoReconnect: false);
    expect(ok, isTrue, reason: 'autoReconnect=false 不应拒绝首次连接');
    expect(stream.isConnected, isTrue);

    await stream.close();
    expect(stream.isConnected, isFalse);
  });

  test('close() 后旧 connect 完成的结果被丢弃', () async {
    final server = await ServerSocket.bind('127.0.0.1', 0);
    addTearDown(() => server.close());
    final stream = VirtualDisplayStream.instance;
    final future = stream.connect(server.port, token: 'tok', autoReconnect: false);
    await stream.close();
    final ok = await future;
    expect(ok, isFalse);
    expect(stream.isConnected, isFalse);
  });

  test('treeHasText 快路径不会把 JSON 键名当作控件文本', () {
    const tree = '[{"text":"Settings","clickable":true,"centerX":10,"centerY":20}]';
    expect(VirtualDisplay.treeHasText(tree, 'text'), isFalse);
    expect(VirtualDisplay.treeHasText(tree, 'Settings'), isTrue);
    expect(VirtualDisplay.treeHasText(tree, 'settings'), isTrue);
    expect(VirtualDisplay.treeHasText(tree, 'missing'), isFalse);
    expect(VirtualDisplay.treeHasText(null, 'Settings'), isNull);
  });

  test('hello ack 后才 connected，同端口 token 变化强制重连且命令单行清洗', () async {
    final received = <String>[];
    final server = await ServerSocket.bind('127.0.0.1', 0);
    server.listen((socket) {
      socket.listen((chunk) {
        for (final line in utf8.decode(chunk).split('\n')) {
          if (line.isEmpty) continue;
          received.add(line);
          if (line.startsWith('hello ')) socket.add(utf8.encode('ack hello\n'));
        }
      });
    });
    addTearDown(() => server.close());
    final stream = VirtualDisplayStream.instance;

    expect(await stream.connect(server.port, token: 'tok1', autoReconnect: false), isTrue);
    expect(stream.isConnected, isTrue);
    expect(received.first, 'hello tok1');
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(received, contains('stream start 360 60 0'));

    // 端口没变但宿主换了 token：必须断开重握手，不能复用旧 socket
    expect(await stream.connect(server.port, token: 'tok2', autoReconnect: false), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(received.where((e) => e.startsWith('hello ')).toList(), ['hello tok1', 'hello tok2']);

    // 多行注入被压成单行
    expect(stream.sendCommand('text a\r\nb'), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(received.last, 'text a b');
    await stream.close();
  });

  test('握手无 ack 时不标 connected（调用方回退 shell）', () async {
    final server = await ServerSocket.bind('127.0.0.1', 0);
    server.listen((socket) {
      socket.listen((_) {});
    });
    addTearDown(() => server.close());
    final stream = VirtualDisplayStream.instance;
    final ok = await stream.connect(server.port, token: 'tok', autoReconnect: false);
    expect(ok, isFalse);
    expect(stream.isConnected, isFalse);
  });

  test('clampFps 边界', () {
    expect(VirtualDisplayStream.clampFps(0), 1);
    expect(VirtualDisplayStream.clampFps(-5), 1);
    expect(VirtualDisplayStream.clampFps(60), 60);
    expect(VirtualDisplayStream.clampFps(999), VirtualDisplayStream.maxFps);
  });
}
