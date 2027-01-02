import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:proxypin/native/vd_frame_protocol.dart';
import 'package:proxypin/network/util/logger.dart';

/// 虚拟屏实时画面流：直连 VdHost 在 127.0.0.1 上开的 TCP 端口（端口来自 state 的 `port=`）。
///
///  - 画面帧由宿主主动推送（0xFF + fmt + w(4B) + h(4B) + len(4B) + PNG/JPEG），
///    只在有新帧时推，按请求的 fps 节流（宿主上限 240fps）；帧缓存在 [frame] 里，
///    页面只重建图片组件，不整页 setState。
///  - 连接存续期间，控制命令（tap/swipe/launch…）直接走这条 socket：省掉每次交互
///    一趟 Shizuku shell（echo 到命令文件）的 100ms+ 延迟。
///  - 连接断开时 [sendCommand] 返回 false，调用方自动回退原来的 shell 通道。
///  - 宿主支持多客户端（页面预览、小窗、原生悬浮窗可同时看画面）。
class VirtualDisplayStream {
  VirtualDisplayStream._();

  static final VirtualDisplayStream instance = VirtualDisplayStream._();

  /// 帧率上限与宿主一致（支持到 240fps：高刷屏 90/120/144 都能跑满甚至更高）
  static const int maxFps = 240;

  Socket? _socket;
  StreamSubscription<Uint8List>? _sub;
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

  /// 在途的 connect() 数量（不是 bool：页面预览 + 悬浮小窗 + 自动重连可能同时在建连，
  /// 用 bool 的话先完成的那次会把标志清掉，isReconnecting 提前变 false，
  /// 断线监听就会在另一次建连还在握手时又插一次 status()+connect()）。
  int _connectInFlight = 0;
  int _connSeq = 0;

  /// 握手 ack 等待者：只有宿主回 `ack hello` 才把连接标为 connected。
  Completer<bool>? _helloCompleter;

  /// 等待回执的命令（FIFO，与宿主单线程 worker 的执行顺序一一对应）。
  final List<Completer<String>> _ackWaiters = [];

  /// 宿主推送的虚拟屏逻辑尺寸（`size W H` 文本行）：resize 之后会变，
  /// 悬浮小窗/原生悬浮窗的触摸坐标换算必须跟着刷新。
  final ValueNotifier<List<int>> displaySize = ValueNotifier<List<int>>(const [0, 0]);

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
  bool get isReconnecting => _connectInFlight > 0 || _reconnecting;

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
    // 宿主对每条连接都要求第一条命令是 `hello <token>`（令牌写在 state 的 token= 里）：
    // 没有令牌的连接连上也会被宿主立刻断开（收不到画面、命令也发不出去），
    // 直接判失败比为旧版宿主留着「免握手」的旁路诚实。
    // 不传 token（null）= 沿用上一次的（内部自动重连走这条）；显式传 '' = 宿主现在没有令牌
    // （流服务没起来），不能拿旧令牌顶上，并清掉旧值免得后续重连又拿它去撞。
    final nextToken = token == null ? _token : token;
    if (nextToken.isEmpty) {
      _token = '';
      logger.w('vd stream connect refused: host token is empty');
      return false;
    }
    _maxWidth = maxWidth.clamp(60, 2160).toInt();
    _fps = clampFps(fps);
    _format = format.clamp(0, 2).toInt();
    final tokenChanged = nextToken != _token;
    _token = nextToken;
    if (!tokenChanged && _socket != null && _port == port && connected.value && _helloCompleter == null) {
      requestFrames();
      return true;
    }
    // 重连循环里不能把用户刚 close() 掉的 _wantConnected 又置回 true
    if (autoReconnect) _wantConnected = true;
    _connectInFlight++;
    final seq = ++_connSeq;
    try {
      // 主动重连窗口内不把 connected 置 false，避免通知 UI 触发重复 status()+connect() 竞态
      // （放在 try 里：关闭旧连接要通知监听者，万一监听者抛异常也不能让
      //  _connectInFlight 永远减不回去 —— 那样 isReconnecting 会永远为 true）
      await _closeSocket(keepConnected: true);
      _port = port;
      final helloDone = Completer<bool>();
      _helloCompleter = helloDone;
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
      // 先握手，再发 stream start（顺序不能反：未认证的连接宿主会直接断开）。
      // 握手是否完成只看本次连接的 ack，不能看 connected.value：token 变化重连时
      // _closeSocket(keepConnected: true) 故意保留 connected=true（避免通知 UI 触发
      // 重复 status()+connect()），拿它判断就会跳过新实例的握手校验。
      _writeLine('hello $_token', socket);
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
      _connectInFlight--;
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

  /// 发一条控制命令并**等宿主回执**，用于把「宿主其实拒绝了」（未知命令 /
  /// displayId<=0 注入被拦 / resize 失败）变成调用方能感知的失败。
  ///
  /// 返回 `(sent, error)`：
  ///  - `sent=false`：这条 socket 用不了（没连接 / 写失败），调用方该回退 shell 通道；
  ///  - `sent=true, error==null`：成功（回执 `ok <op>`，或宿主超时没回执 —— 按成功处理，不误报失败）；
  ///  - `sent=true, error!=null`：宿主明确报错（如 `INJECT_SKIP invalid displayId=-1`）。
  Future<({bool sent, String? error})> sendCommandWithAck(String line,
      {int timeoutMs = 900}) async {
    final s = _socket;
    if (s == null || !connected.value) return (sent: false, error: null);
    final waiter = Completer<String>();
    _ackWaiters.add(waiter);
    if (!_writeLine(line, s)) {
      _ackWaiters.remove(waiter);
      return (sent: false, error: null);
    }
    String error;
    try {
      // 超时按成功处理并保留在队列里占位：宿主迟到的回执仍然对应这条命令，
      // 不能让它把后面某条命令的回执错认成自己的（_completeAck 会跳过已完成的）。
      error = await waiter.future.timeout(Duration(milliseconds: timeoutMs), onTimeout: () {
        if (!waiter.isCompleted) waiter.complete('');
        return '';
      });
    } catch (_) {
      error = '';
    }
    return (sent: true, error: error.isEmpty ? null : error);
  }

  /// 收到一条回执文本行（`ok ...` / `err ...`）：按 FIFO 交给最早的等待者。
  void _completeAck(String error) {
    if (_ackWaiters.isEmpty) return;
    final waiter = _ackWaiters.removeAt(0);
    if (!waiter.isCompleted) waiter.complete(error);
  }

  void _failAllAcks() {
    final pending = List<Completer<String>>.of(_ackWaiters);
    _ackWaiters.clear();
    for (final w in pending) {
      if (!w.isCompleted) w.complete('');
    }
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
    _failAllAcks();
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
    _failAllAcks();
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
        // 别的入口正在建连（页面/悬浮窗刚发起的 connect 还在握手）：这时再插一次
        // connect 会把它的 _connSeq 顶掉，那边返回 false 后调用方就会误以为
        // 「连不上」并切回定时截图 —— 等它出结果，下一拍再看。
        if (_connectInFlight > 0) continue;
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
      // 快路径：没有半帧，直接解析本次到达的数据（解析不拷贝，载荷在交付前按精确长度拷一次）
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
        // 载荷必须拷成「精确长度」的独立数组：
        //  - owned=true（累积缓冲）：缓冲会被后续数据覆盖，不拷就是脏数据；
        //  - owned=false（快路径）：view 会持有整块 TCP chunk（一次到达可能含多帧 +
        //    尾部半帧，几十~几百 KB），帧缓存只留几 KB 也会让整块 chunk 一直活着。
        final payload = Uint8List.fromList(view);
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
        final parsed = parseVdTextLine(line);
        if (parsed.helloAck) {
          final hello = _helloCompleter;
          _helloCompleter = null;
          if (!connected.value) connected.value = true;
          if (hello != null && !hello.isCompleted) hello.complete(true);
          continue;
        }
        if (parsed.commandOk) {
          _completeAck('');
          continue;
        }
        if (parsed.commandError != null) {
          _completeAck(parsed.commandError!);
          continue;
        }
        if (parsed.hasSize) {
          // resize 之后宿主主动推的新逻辑尺寸：触摸坐标换算要跟着换
          displaySize.value = [parsed.sizeWidth, parsed.sizeHeight];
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
