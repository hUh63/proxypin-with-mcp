/*
 * 虚拟屏实现 bug 修复的回归测试：
 *   1) VirtualDisplayStream.connect(autoReconnect: false) 独立调用不能被
 *      _wantConnected 误判为"已关闭"而丢掉刚建好的 socket；
 *   2) close() 期间并发 connect 的结果会被 _connSeq 正确丢弃，不泄漏 socket；
 *   3) VirtualDisplay.treeHasText 快路径不误判键名 / JSON 转义。
 *
 * 仅使用本地回环 ServerSocket，无 Android / 特权 shell 依赖。
 */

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
    addTearDown(() => server.close());
    final stream = VirtualDisplayStream.instance;
    expect(stream.isConnected, isFalse);

    final ok = await stream.connect(server.port, autoReconnect: false);
    expect(ok, isTrue, reason: 'autoReconnect=false 不应拒绝首次连接');
    expect(stream.isConnected, isTrue);

    await stream.close();
    expect(stream.isConnected, isFalse);
  });

  test('close() 后旧 connect 完成的结果被丢弃', () async {
    final server = await ServerSocket.bind('127.0.0.1', 0);
    addTearDown(() => server.close());
    final stream = VirtualDisplayStream.instance;
    final future = stream.connect(server.port, autoReconnect: false);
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

  test('clampFps 边界', () {
    expect(VirtualDisplayStream.clampFps(0), 1);
    expect(VirtualDisplayStream.clampFps(-5), 1);
    expect(VirtualDisplayStream.clampFps(60), 60);
    expect(VirtualDisplayStream.clampFps(999), VirtualDisplayStream.maxFps);
  });
}
