import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:proxypin/native/vd_frame_protocol.dart';
import 'package:proxypin/network/util/logger.dart';

/// 虚拟屏实时画面流：直连 VdHost 在 127.0.0.1 上开的 TCP 端口（端口来自 state 的 `port=`）。
///
///  - 画面帧由宿主主动推送（v2：0xFF + fmt + w(4B) + h(4B) + len(4B) + PNG/JPEG；兼容 v1），
///    只在有新帧时推，按请求的 fps 节流（宿主上限 240fps）；帧缓存在 [frame] 里，
///    页面只重建图片组件，不整页 setState。
///  - 连接存续期间，控制命令（tap/swipe/launch…）直接走这条 socket：省掉每次交互
///    一趟 Shizuku shell（echo 到命令文件）的 100ms+ 延迟。
///  - 旧宿主 / 连接断开时 [sendCommand] 返回 false，调用方自动回退原来的 shell 通道。
///  - 宿主支持多客户端（页面预览、小窗、原生悬浮窗可同时看画面）。
class VirtualDisplayStream {
  VirtualDisplayStream._();

  static final VirtualDisplayStream instance = VirtualDisplayStream._();

  /// 帧率上限与宿主一致（支持到 240fps：高刷屏 90/120/144 都能跑满甚至更高）
  static const int maxFps = 240;

  Socket? _socket;
  StreamSubscription<Uint8List>? _sub;
  Uint8List _pending = Uint8List(0);
  int _port = 0;
  int _maxWidth = 360;
  int _fps = 60;

  /// 宿主握手令牌（state 的 token=）：连上后第一条命令必须是 `hello <token>`，
  /// 否则宿主会断开。存下来给自动重连用。
  String _token = '';

  /// 0 = 自动（宿主用 JPEG，失败退回 PNG），1 = 强制 PNG，2 = 强制 JPEG
  int _format = 0;

  /// 用户主动关闭时置 false，停止自动重连
  bool _wantConnected = false;
  bool _reconnecting = false;
  bool _connecting = false;
  int _connSeq = 0;

  /// 握手 ack 等待者：只有宿主回 `ack hello` 才把连接标为 connected。
  Completer<bool>? _helloCompleter;

  /// 最新一帧字节（PNG 或 JPEG，Flutter 解码器都能直接解）
  final ValueNotifier<Uint8List?> frame = ValueNotifier<Uint8List?>(null);

  /// 已收到的帧数（可用来算 fps / 判断是否在推送）
  final ValueNotifier<int> frameCount = ValueNotifier<int>(0);

  /// 实际收到的帧率（每 0.5 秒窗口统计一次），断开时归零
  final ValueNotifier<int> fps = ValueNotifier<int>(0);

  /// 当前是否已连上宿主
  final ValueNotifier<bool> connected = ValueNotifier<bool>(false);

  /// 宿主推送的帧尺寸与格式（1=PNG，2=JPEG）
  int frameWidth = 0;
  int frameHeight = 0;
  int frameFormat = 0;

  int _fpsWinStart = 0;
  int _fpsWinCount = 0;

  bool get isConnected => _socket != null && connected.value;

  /// 正在主动建连 / 自动重连中：UI 的断线回调应跳过这个窗口，
  /// 否则主动 connect() 内的临时断开会触发重复 status()+connect() 竞态。
  bool get isReconnecting => _connecting || _reconnecting;

  /// 当前请求的目标帧率 / 宽度 / 格式
  int get targetFps => _fps;
  int get targetWidth => _maxWidth;
  int get targetFormat => _format;

  static int clampFps(int fps) => fps < 1 ? 1 : (fps > maxFps ? maxFps : fps);

  /// 连上宿主并完成 hello 握手后请求推流。已连同一端口且 token 未变时只更新推流参数；
  /// token 变化说明宿主换了实例，必须强制重连（哪怕端口恰好复用）。
  Future<bool> connect(int port,
      {int maxWidth = 360,
      int fps = 60,
      int format = 0,
      String? token,
      bool autoReconnect = true}) async {
    if (port <= 0) return false;
    _maxWidth = maxWidth.clamp(60, 2160).toInt();
    _fps = clampFps(fps);
    _format = format.clamp(0, 2).toInt();
    final tokenChanged = token != null && token.isNotEmpty && token != _token;
    if (token != null && token.isNotEmpty) _token = token;
    if (!tokenChanged && _socket != null && _port == port && connected.value && _helloCompleter == null) {
      requestFrames();
      return true;
    }
    // 重连循环里不能把用户刚 close() 掉的 _wantConnected 又置回 true
    if (autoReconnect) _wantConnected = true;
    _connecting = true;
    final seq = ++_connSeq;
    // 主动重连窗口内不把 connected 置 false，避免通知 UI 触发重复 status()+connect() 竞态
    await _closeSocket(keepConnected: true);
    _port = port;
    final helloDone = Completer<bool>();
    _helloCompleter = helloDone;
    try {
      final socket = await Socket.connect('127.0.0.1', port, timeout: const Duration(seconds: 2));
      // 期间又换了连接/已关闭：丢弃这次结果（close() 会递增 _connSeq，
      // 因此不能拿 _wantConnected 判断：autoReconnect=false 单独 connect 时它为 false）
      if (seq != _connSeq) {
        try {
          socket.destroy();
        } catch (_) {}
        if (!helloDone.isCompleted) helloDone.complete(false);
        _helloCompleter = null;
        return false;
      }
      try {
        socket.setOption(SocketOption.tcpNoDelay, true);
      } catch (_) {}
      _socket = socket;
      _pending = Uint8List(0);
      _resetFpsWindow();
      _sub = socket.listen(
        (chunk) => _onData(chunk, socket),
        onDone: () => _onClosed(socket),
        onError: (Object e) {
          logger.w('vd stream error: $e');
          _onClosed(socket);
        },
        cancelOnError: true,
      );
      // 先握手，再发 stream start（顺序不能反：未认证的连接宿主会直接断开）
      if (_token.isNotEmpty) {
        _writeLine('hello $_token', socket);
      } else {
        // 兼容没有令牌的旧宿主
        _helloCompleter = null;
        if (!connected.value) connected.value = true;
      }
      if (connected.value) {
        requestFrames();
        return true;
      }
      final authed = await helloDone.future
          .timeout(const Duration(milliseconds: 2500), onTimeout: () => false);
      if (seq != _connSeq) return false;
      if (!authed) {
        // 握手失败（错 token / 宿主无响应）：真正断线，通知 UI 并启动退避重连
        _helloCompleter = null;
        await _closeSocket(keepConnected: false);
        if (_wantConnected && !_reconnecting) {
          _reconnecting = true;
          unawaited(_reconnectLoop());
        }
        return false;
      }
      requestFrames();
      return true;
    } catch (e) {
      logger.w('vd stream connect failed: $e');
      _helloCompleter = null;
      if (seq == _connSeq) {
        await _closeSocket(keepConnected: false);
        // 宿主可能刚启动还没开始监听：后台按退避重试，连上后 connected 变化会通知 UI
        if (_wantConnected && !_reconnecting) {
          _reconnecting = true;
          unawaited(_reconnectLoop());
        }
      }
      return false;
    } finally {
      _connecting = false;
    }
  }

  /// 请求宿主按当前参数推流（START 后宿主会立刻推一帧）
  void requestFrames({int? maxWidth, int? fps, int? format}) {
    if (maxWidth != null) _maxWidth = maxWidth.clamp(60, 2160).toInt();
    if (fps != null) _fps = clampFps(fps);
    if (format != null) _format = format.clamp(0, 2).toInt();
    sendCommand('stream start $_maxWidth $_fps $_format');
  }

  /// 暂停推流（连接保留，命令仍可走 socket）
  void pauseFrames() => sendCommand('stream stop');

  /// 底层单行写入（仅用于握手；控制命令必须走 [sendCommand] 且等握手完成）。
  bool _writeLine(String line, [Socket? s]) {
    final socket = s ?? _socket;
    if (socket == null) return false;
    final clean = line.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();
    if (clean.isEmpty) return false;
    try {
      socket.add(utf8.encode('$clean\n'));
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 通过 socket 发一条控制命令（清洗为单行）。未连接 / 写失败返回 false，调用方回退 shell。
  bool sendCommand(String line) {
    final s = _socket;
    if (s == null || !connected.value) return false;
    return _writeLine(line, s);
  }

  /// 主动断开（停止自动重连）
  Future<void> close() async {
    _wantConnected = false;
    _connSeq++;
    await _closeSocket();
  }

  Future<void> _closeSocket({bool keepConnected = false}) async {
    final hello = _helloCompleter;
    _helloCompleter = null;
    if (hello != null && !hello.isCompleted) hello.complete(false);
    if (!keepConnected && connected.value) connected.value = false;
    fps.value = 0;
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
    _accLen = 0;
  }

  void _onClosed([Socket? which]) {
    // 旧连接的 onDone/onError 可能在重连后补发：只处理当前 socket 的事件，
    // 否则会把刚建好的新连接当旧连接拆掉，画面闪断/反复重连。
    if (which != null && !identical(_socket, which)) return;
    if (connected.value == false && _socket == null) return;
    final hello = _helloCompleter;
    _helloCompleter = null;
    if (hello != null && !hello.isCompleted) hello.complete(false);
    // 先置 _reconnecting 再通知 connected=false：
    // UI 的断线监听看到 isReconnecting=true 就不会再重复 status()+connect()
    if (_wantConnected && !_reconnecting) {
      _reconnecting = true;
      unawaited(_reconnectLoop());
    }
    if (connected.value) connected.value = false;
    fps.value = 0;
    final old = _socket;
    _socket = null;
    final sub = _sub;
    _sub = null;
    try {
      sub?.cancel();
    } catch (_) {}
    // cancelOnError 只会取消订阅，不会关 socket：不 destroy 会泄漏 fd
    try {
      old?.destroy();
    } catch (_) {}
    _pending = Uint8List(0);
    _accLen = 0;
  }

  Future<void> _reconnectLoop() async {
    try {
      var delay = 600;
      while (_wantConnected) {
        await Future.delayed(Duration(milliseconds: delay));
        if (!_wantConnected) return;
        // 别的入口（页面重新 connect / 切了端口）已经连上了：让位退出，别把它顶掉。
        if (isConnected) return;
        if (await connect(_port, maxWidth: _maxWidth, fps: _fps, format: _format, autoReconnect: false)) {
          return;
        }
        delay = delay >= 3000 ? 3000 : delay + 600;
      }
    } finally {
      _reconnecting = false;
    }
  }

  void _resetFpsWindow() {
    _fpsWinStart = DateTime.now().millisecondsSinceEpoch;
    _fpsWinCount = 0;
  }

  /// 累积缓冲（跨 TCP 分片的半帧）：几何扩容 + 用完前移，避免每来一块就把整个半帧复制一遍
  Uint8List _accum = Uint8List(0);
  int _accLen = 0;

  void _onData(Uint8List chunk, [Socket? which]) {
    if (which != null && !identical(_socket, which)) return;
    if (chunk.isEmpty) return;
    final Uint8List buf;
    final bool owned; // true = 用的是累积缓冲，载荷必须拷出来（缓冲会被后续数据覆盖）
    if (_accLen == 0) {
      // 快路径：没有半帧，直接解析本次到达的数据，载荷零拷贝
      buf = chunk;
      owned = false;
    } else {
      final need = _accLen + chunk.length;
      if (_accum.length < need) {
        var cap = _accum.length < 4096 ? 4096 : _accum.length;
        while (cap < need) {
          cap *= 2;
        }
        final nb = Uint8List(cap)..setRange(0, _accLen, _accum);
        _accum = nb;
      }
      _accum.setRange(_accLen, need, chunk);
      _accLen = need;
      buf = _accum;
      owned = true;
    }
    final n = _accLen > 0 ? _accLen : chunk.length;
    var offset = 0;
    while (offset < n) {
      if (buf[offset] == 0xFF) {
        final result = parseVdFrameHeader(buf, offset, end: n);
        if (result is VdHeaderNeedMore) break;
        if (result is VdHeaderInvalid) {
          // 错位：跳过这个 0xFF 继续找下一个帧头
          offset += 1;
          continue;
        }
        final h = (result as VdHeaderOk).header;
        final frameEnd = offset + h.headerLength + h.length;
        if (frameEnd > n) break;
        final view = Uint8List.sublistView(buf, offset + h.headerLength, frameEnd);
        // 零拷贝视图：帧载荷直接从接收缓冲切出来；累积缓冲会被复用，必须拷一份
        final payload = owned ? Uint8List.fromList(view) : view;
        offset = frameEnd;
        frameWidth = h.width;
        frameHeight = h.height;
        frameFormat = h.format;
        frame.value = payload;
        frameCount.value = frameCount.value + 1;
        _fpsWinCount++;
        final now = DateTime.now().millisecondsSinceEpoch;
        final elapsed = now - _fpsWinStart;
        if (elapsed >= 500) {
          fps.value = (_fpsWinCount * 1000 / elapsed).round();
          _fpsWinStart = now;
          _fpsWinCount = 0;
        }
      } else {
        // 文本行（调试日志等）：读到换行为止（按 UTF-8 解码，非 ASCII 不乱码）
        final rel = Uint8List.sublistView(buf, offset, n).indexOf(10);
        if (rel < 0) break;
        final nl = offset + rel;
        final line = utf8
            .decode(Uint8List.sublistView(buf, offset, nl), allowMalformed: true)
            .trim();
        offset = nl + 1;
        if (line.toLowerCase() == 'ack hello') {
          final hello = _helloCompleter;
          _helloCompleter = null;
          if (!connected.value) connected.value = true;
          if (hello != null && !hello.isCompleted) hello.complete(true);
          continue;
        }
        if (line.isNotEmpty) logger.d('vd stream: $line');
      }
    }
    final remain = n - offset;
    if (remain <= 0) {
      _accLen = 0;
      return;
    }
    // 异常保护：挂着的半帧不可能超过单帧上限
    if (remain > kVdMaxFrameBytes + 32) {
      _accLen = 0;
      return;
    }
    if (owned) {
      _accum.setRange(0, remain, _accum, offset);
      _accLen = remain;
    } else {
      if (_accum.length < remain) {
        _accum = Uint8List(remain < 4096 ? 4096 : remain);
      }
      _accum.setRange(0, remain, buf, offset);
      _accLen = remain;
    }
  }

}
