/*
 * 虚拟屏实现 bug 修复的回归测试（连接一律要带宿主令牌：socket 握手是硬要求，没有免握手旁路）：
 *   1) VirtualDisplayStream.connect(autoReconnect: false) 独立调用不能被
 *      _wantConnected 误判为"已关闭"而丢掉刚建好的 socket；
 *   2) close() 期间并发 connect 的结果会被 _connSeq 正确丢弃，不泄漏 socket；
 *   3) VirtualDisplay.treeHasText 快路径不误判键名 / JSON 转义。
 *
 * 仅使用本地回环 ServerSocket，无 Android / 特权 shell 依赖。
 */

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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

  test('帧分片 / 粘包 / 与文本行混排：解析不丢帧、不串位', () async {
    // 载荷里故意塞满 0xFF 和 0x0A（换行）：按长度取载荷才不会把帧拆错
    List<int> payloadOf(int seed, int len) =>
        List<int>.generate(len, (i) => (i + seed) % 7 == 0 ? 0xFF : (i % 5 == 0 ? 0x0A : (seed + i) % 251));

    Uint8List frame(int w, int h, List<int> payload) {
      final hdr = ByteData(14);
      hdr.setUint8(0, 0xFF);
      hdr.setUint8(1, 1); // PNG
      hdr.setInt32(2, w);
      hdr.setInt32(6, h);
      hdr.setInt32(10, payload.length);
      final out = Uint8List(14 + payload.length);
      out.setRange(0, 14, hdr.buffer.asUint8List());
      out.setRange(14, 14 + payload.length, payload);
      return out;
    }

    final a = payloadOf(3, 1500);
    final b = payloadOf(11, 900);
    final frameA = frame(360, 640, a);
    final frameB = frame(360, 640, b);

    final server = await ServerSocket.bind('127.0.0.1', 0);
    addTearDown(() => server.close());
    server.listen((socket) {
      socket.done.catchError((Object _) {});
      socket.listen((chunk) {
        if (!utf8.decode(chunk).contains('hello ')) return;
        socket.add(utf8.encode('ack hello v2\n'));
        // 第一帧的帧头 + 半截载荷先到（模拟 TCP 分片）
        socket.add(frameA.sublist(0, 14 + 700));
        Future<void>.delayed(const Duration(milliseconds: 40), () {
          try {
            // 第一帧剩下的一半 + 第二帧整帧粘在一起发（模拟粘包）
            socket.add(frameA.sublist(14 + 700));
            socket.add(frameB);
            // 紧接着再来一条文本行（与二进制帧共用同一条流）
            socket.add(utf8.encode('size 1080 1920\n'));
          } catch (_) {}
        });
      });
    });

    final stream = VirtualDisplayStream.instance;
    final baseCount = stream.frameCount.value;
    final done = Completer<void>();
    void onCount() {
      if (!done.isCompleted && stream.frameCount.value >= baseCount + 2) done.complete();
    }

    // 监听必须在 connect 之前挂上：宿主收到 hello 会连着 ack 一起把帧推过来
    stream.frameCount.addListener(onCount);
    addTearDown(() => stream.frameCount.removeListener(onCount));

    expect(await stream.connect(server.port, token: 'tok', autoReconnect: false), isTrue);
    await done.future.timeout(const Duration(seconds: 3));
    // 给紧跟在帧后面的那条文本行一点处理时间
    await Future<void>.delayed(const Duration(milliseconds: 60));

    expect(stream.frameCount.value, baseCount + 2);
    expect(stream.frameWidth, 360);
    expect(stream.frameHeight, 640);
    expect(stream.frameFormat, 1);
    expect(stream.frame.value, b, reason: '最新一帧必须是第二帧的完整载荷（粘包不能串位）');
    expect(stream.displaySize.value, [1080, 1920],
        reason: '夹在帧后面的文本行也要被识别（不能被当成载荷吞掉）');
    await stream.close();
  });
}
