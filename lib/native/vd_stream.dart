import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:proxypin/network/util/logger.dart';

/// 虚拟屏实时画面流：直连 VdHost 在 127.0.0.1 上开的 TCP 端口（端口来自 state 的 `port=`）。
///
///  - 画面帧由宿主主动推送（0xFF + w(4B) + h(4B) + len(4B) + PNG），只在有新帧时推，
///    按请求的 fps 节流；帧缓存在 [frame] 里，页面只重建图片组件，不整页 setState。
///  - 连接存续期间，控制命令（tap/swipe/launch…）直接走这条 socket：省掉每次交互
///    一趟 Shizuku shell（echo 到命令文件）的 100ms+ 延迟。
///  - 旧宿主 / 连接断开时 [sendCommand] 返回 false，调用方自动回退原来的 shell 通道。
class VirtualDisplayStream {
  VirtualDisplayStream._();

  static final VirtualDisplayStream instance = VirtualDisplayStream._();

  Socket? _socket;
  StreamSubscription<Uint8List>? _sub;
  Uint8List _pending = Uint8List(0);
  int _port = 0;
  int _maxWidth = 360;
  int _fps = 30;

  /// 用户主动关闭时置 false，停止自动重连
  bool _wantConnected = false;
  bool _reconnecting = false;
  int _connSeq = 0;

  /// 最新一帧 PNG 字节
  final ValueNotifier<Uint8List?> frame = ValueNotifier<Uint8List?>(null);

  /// 已收到的帧数（可用来算 fps / 判断是否在推送）
  final ValueNotifier<int> frameCount = ValueNotifier<int>(0);

  /// 当前是否已连上宿主
  final ValueNotifier<bool> connected = ValueNotifier<bool>(false);

  /// 宿主推送的帧尺寸
  int frameWidth = 0;
  int frameHeight = 0;

  bool get isConnected => _socket != null && connected.value;

  /// 连上宿主并请求推流。已连同一端口时只更新推流参数。
  Future<bool> connect(int port, {int maxWidth = 360, int fps = 30}) async {
    if (port <= 0) return false;
    _maxWidth = maxWidth.clamp(120, 1080).toInt();
    _fps = fps.clamp(1, 60).toInt();
    if (_socket != null && _port == port && connected.value) {
      requestFrames();
      return true;
    }
    _wantConnected = true;
    final seq = ++_connSeq;
    await _closeSocket();
    _port = port;
    try {
      final socket = await Socket.connect('127.0.0.1', port, timeout: const Duration(seconds: 2));
      if (seq != _connSeq || !_wantConnected) {
        // 期间又换了连接/已关闭：丢弃这次结果
        try {
          socket.destroy();
        } catch (_) {}
        return false;
      }
      try {
        socket.setOption(SocketOption.tcpNoDelay, true);
      } catch (_) {}
      _socket = socket;
      _pending = Uint8List(0);
      connected.value = true;
      requestFrames();
      _sub = socket.listen(
        (chunk) => _onData(chunk),
        onDone: _onClosed,
        onError: (Object e) {
          logger.w('vd stream error: $e');
          _onClosed();
        },
        cancelOnError: true,
      );
      return true;
    } catch (e) {
      logger.w('vd stream connect failed: $e');
      if (seq == _connSeq) {
        _socket = null;
        connected.value = false;
        // 宿主可能刚启动还没开始监听：后台按退避重试，连上后 connected 变化会通知 UI
        if (_wantConnected && !_reconnecting) {
          _reconnecting = true;
          unawaited(_reconnectLoop());
        }
      }
      return false;
    }
  }

  /// 请求宿主按当前参数推流（START 后宿主会立刻推一帧）
  void requestFrames({int? maxWidth, int? fps}) {
    if (maxWidth != null) _maxWidth = maxWidth.clamp(120, 1080).toInt();
    if (fps != null) _fps = fps.clamp(1, 60).toInt();
    sendCommand('stream start $_maxWidth $_fps');
  }

  /// 暂停推流（连接保留，命令仍可走 socket）
  void pauseFrames() => sendCommand('stream stop');

  /// 通过 socket 发一条控制命令（一行）。未连接 / 写失败返回 false，调用方回退 shell。
  bool sendCommand(String line) {
    final s = _socket;
    if (s == null) return false;
    try {
      s.add(utf8.encode('$line\n'));
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 主动断开（停止自动重连）
  Future<void> close() async {
    _wantConnected = false;
    _connSeq++;
    await _closeSocket();
  }

  Future<void> _closeSocket() async {
    connected.value = false;
    final sub = _sub;
    _sub = null;
    try {
      await sub?.cancel();
    } catch (_) {}
    final s = _socket;
    _socket = null;
    try {
      s?.destroy();
    } catch (_) {}
    _pending = Uint8List(0);
  }

  void _onClosed() {
    if (connected.value == false && _socket == null) return;
    connected.value = false;
    _socket = null;
    final sub = _sub;
    _sub = null;
    try {
      sub?.cancel();
    } catch (_) {}
    _pending = Uint8List(0);
    if (_wantConnected && !_reconnecting) {
      _reconnecting = true;
      unawaited(_reconnectLoop());
    }
  }

  Future<void> _reconnectLoop() async {
    try {
      var delay = 600;
      while (_wantConnected) {
        await Future.delayed(Duration(milliseconds: delay));
        if (!_wantConnected) return;
        if (await connect(_port, maxWidth: _maxWidth, fps: _fps)) return;
        delay = delay >= 3000 ? 3000 : delay + 600;
      }
    } finally {
      _reconnecting = false;
    }
  }

  void _onData(Uint8List chunk) {
    if (chunk.isEmpty) return;
    Uint8List buf;
    if (_pending.isEmpty) {
      buf = chunk;
    } else {
      final b = BytesBuilder(copy: false)
        ..add(_pending)
        ..add(chunk);
      buf = b.takeBytes();
    }
    var offset = 0;
    final n = buf.length;
    while (offset < n) {
      if (buf[offset] == 0xFF) {
        // 二进制帧头：0xFF + w(4) + h(4) + len(4)
        if (n - offset < 13) break;
        final w = _readInt(buf, offset + 1);
        final h = _readInt(buf, offset + 5);
        final len = _readInt(buf, offset + 9);
        if (len <= 0 || len > 32 * 1024 * 1024) {
          // 数据错位：整段丢弃，等下一帧
          offset = n;
          break;
        }
        if (n - offset < 13 + len) break;
        final png = Uint8List.fromList(buf.sublist(offset + 13, offset + 13 + len));
        offset += 13 + len;
        frameWidth = w;
        frameHeight = h;
        frame.value = png;
        frameCount.value = frameCount.value + 1;
      } else {
        // 文本行（调试日志等）：读到换行为止
        final nl = buf.indexOf(10, offset);
        if (nl < 0) break;
        final line = String.fromCharCodes(buf.sublist(offset, nl)).trim();
        offset = nl + 1;
        if (line.isNotEmpty) logger.d('vd stream: $line');
      }
    }
    if (offset >= n) {
      _pending = Uint8List(0);
    } else if (offset > 0) {
      _pending = Uint8List.fromList(buf.sublist(offset));
    } else {
      _pending = buf;
    }
  }

  static int _readInt(Uint8List b, int o) => (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3];
}
