import 'dart:async';
import 'dart:convert' show latin1, utf8;
import 'dart:io';
import 'dart:typed_data';

import 'package:proxypin/native/process_info.dart';
import 'package:proxypin/network/channel/channel.dart';
import 'package:proxypin/network/channel/channel_context.dart';
import 'package:proxypin/network/channel/connection_registry.dart';
import 'package:proxypin/network/components/interceptor.dart';
import 'package:proxypin/network/handle/relay_handle.dart';
import 'package:proxypin/network/mqtt/mqtt_relay_handler.dart';
import 'package:proxypin/network/channel/host_port.dart';
import 'package:proxypin/network/handle/websocket_handle.dart';
import 'package:proxypin/network/http/codec.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/http/http_client.dart';
import 'package:proxypin/network/util/attribute_keys.dart';
import 'package:proxypin/network/util/byte_buf.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/network/util/process_info.dart';
import 'package:proxypin/network/handle/sse_handle.dart';
import 'package:proxypin/network/handle/http_proxy_handle.dart';

import '../util/task_queue.dart';

class ChannelDispatcher extends ChannelHandler<Uint8List> {
  late Decoder decoder;
  late Encoder encoder;
  late ChannelHandler handler;

  final ByteBuf buffer = ByteBuf();

  // TLS close_notify 不会单独触发 Dart SecureSocket 的 onDone，于是「无 Content-Length /
  // 无 chunked」的响应只能靠连接真正断开才收尾 —— 对端不关就一直挂着。
  // 这个总超时只是**有界等待**的兜底，不是空闲超时：后续数据不会延长截止时间。
  static const Duration closeDelimitedResponseTimeout = Duration(seconds: 30);
  Timer? _closeDelimitedTimer;
  bool _finishingCloseDelimitedBody = false;

  //h2 stream dependency Sequential exec
  SequentialTaskQueue taskQueue = SequentialTaskQueue();

  /// HTTP/1.1 读事件串行化专用队列。
  ///
  /// `Socket.listen` 的回调不会等待返回的 Future：上一条读事件若在
  /// `channelRead` 的 `await`（如 `remoteChannel.writeBytes`）期间尚未结束，
  /// 下一条读事件就会并发进入并再次读写**同一个** `buffer`，
  /// 造成帧边界/请求体交错（详见 docs/network_robustness.md §1）。
  /// 这里把每个读事件排入本队列，保证同一连接内读处理严格串行。
  ///
  /// 注意：这里**不**改用 taskQueue（其 id 语义是 h2 streamId、且带依赖排序），
  /// 也**不**把 `channelRead` 内部的递归改成队列任务——那会自锁；
  /// 本方案只闸住「两个 socket 读事件之间」的重叠，递归仍在同一任务内完成。
  final SequentialTaskQueue readQueue = SequentialTaskQueue();
  int _readSeq = 0;

  //正在处理中的读事件(HTTP/1.1 不走 taskQueue). 两处 listen(Network.listen / ChannelDispatcher.listen)
  //都汇聚到本 dispatcher 的 channelRead/channelInactive, 故在此层等待可覆盖所有连接类型.
  //channelInactive 需等待其完成再关闭对端连接, 避免服务端关闭时提前关闭客户端连接导致 socket hang up.
  final Set<Completer<void>> _pendingReads = {};

  void handle(Decoder decoder, Encoder encoder, ChannelHandler handler) {
    _closeDelimitedTimer?.cancel();
    _closeDelimitedTimer = null;
    this.encoder = encoder;
    this.decoder = decoder;
    this.handler = handler;
  }

  void channelHandle(Codec codec, ChannelHandler handler) {
    handle(codec, codec, handler);
  }

  /// 监听（已确定协议后的直接解析路径）。
  ///
  /// 走到这里说明不再需要 TLS / SOCKS / h2c 嗅探，因此把 [readEventHandler]
  /// 复位为默认的 [channelRead]。TLS 解包是在**同一个 Channel** 上替换 socket 后
  /// 重新调用本方法，若不复位会再次进入 `onEvent` 重复嗅探（甚至死循环）。
  void listen(Channel channel, ChannelContext channelContext) {
    readEventHandler = null;
    buffer.clear();
    channel.socket.done.onError((error, StackTrace trace) {
      logger.e('[${channelContext.clientChannel?.id}] secureSocket done error', error: error, stackTrace: trace);
      channel.dispatcher.exceptionCaught(channelContext, channel, error, trace: trace);
      return null;
    });
    final subscription = channel.socket.listen((data) => enqueueRead(channelContext, channel, data),
        onError: (error, trace) => channel.dispatcher.exceptionCaught(channelContext, channel, error, trace: trace),
        onDone: () => channel.dispatcher.channelInactive(channelContext, channel));
    // 记录读订阅：通道关闭时取消，避免停止后仍有残留回调处理数据
    channel.attachSocketSubscription(subscription);
  }

  /// 读事件的实际处理函数。
  ///
  /// 默认是 [channelRead]（已解析的连接，如 `ChannelDispatcher.listen` 接管后）。
  /// `Network.listen` 会在建立连接时把它换成 `onEvent`（需要先做 TLS / SOCKS /
  /// h2c 嗅探），但**仍然经由同一个 [readQueue]** —— 这样不分连接类型，
  /// 同一连接内所有读事件都严格串行，共享 [buffer] 不再被并发改写。
  Future<void> Function(ChannelContext channelContext, Channel channel, Uint8List data)? readEventHandler;

  /// 把一次 socket 读事件排入串行队列（所有读事件入口的唯一通道）。
  ///
  /// 走这里的理由见 [readQueue] 的注释：`Socket.listen` 回调不等待返回的 Future，
  /// 上一条读事件若在 `await` 期间未结束，下一条就会并发进入。
  void enqueueRead(ChannelContext channelContext, Channel channel, Uint8List data) {
    final handler = readEventHandler ?? channelRead;
    readQueue.add(++_readSeq, null, () => handler(channelContext, channel, data),
        onError: (error, trace) => exceptionCaught(channelContext, channel, error, trace: trace));
  }

  /// 订阅 socket 读事件并统一走 [enqueueRead]（供不走标准 listen 的处理器复用，
  /// 如出口 HTTP/2 的 [Http2ClientHandler]）。返回订阅以便通道关闭时取消。
  StreamSubscription<Uint8List> enqueueReadSubscription(
    ChannelContext channelContext,
    Channel channel, {
    Function? onError,
    void Function()? onDone,
  }) {
    final subscription = channel.socket.listen((data) => enqueueRead(channelContext, channel, data),
        onError: onError, onDone: onDone);
    channel.attachSocketSubscription(subscription);
    return subscription;
  }

  @override
  void channelActive(ChannelContext context, Channel channel) {
    handler.channelActive(context, channel);
  }

  ///远程转发请求
  Future<void> remoteForward(ChannelContext channelContext, HostAndPort remote) async {
    var clientChannel = channelContext.clientChannel!;
    Channel? remoteChannel =
        channelContext.serverChannel ?? await channelContext.connectServerChannel(remote, RelayHandler(clientChannel));
    ProxyInfo? proxyInfo = channelContext.getAttribute(AttributeKeys.proxyInfo);
    if (clientChannel.isSsl && !remoteChannel.isSsl) {
      //代理认证
      if (proxyInfo?.isAuthenticated == true) {
        await HttpClients.connectRequest(channelContext, remote, remoteChannel, proxyInfo: proxyInfo);
      }

      final tlsStart = DateTime.now();
      await remoteChannel.secureSocket(channelContext, host: channelContext.getAttribute(AttributeKeys.domain));
      channelContext.tlsTimeMs = DateTime.now().difference(tlsStart).inMilliseconds;
      channelContext.currentRequest?.tlsTimeMs = channelContext.tlsTimeMs;
    }

    relay(channelContext, clientChannel, remoteChannel);
  }

  /// 转发请求
  void relay(ChannelContext channelContext, Channel clientChannel, Channel remoteChannel) {
    var rawCodec = RawCodec();
    clientChannel.dispatcher.channelHandle(rawCodec, RelayHandler(remoteChannel));
    remoteChannel.dispatcher.channelHandle(rawCodec, RelayHandler(clientChannel));

    var body = buffer.bytes;
    buffer.clear();
    handler.channelRead(channelContext, clientChannel, body);
  }

  @override
  Future<void> channelRead(ChannelContext channelContext, Channel channel, Uint8List msg) async {
    //同步注册: 在首个 await 之前登记, 保证 onDone(channelInactive) 触发时本次读事件已在集合中
    final pending = Completer<void>();
    _pendingReads.add(pending);

    //手机扫码连接转发远程
    HostAndPort? remote = channelContext.getAttribute(AttributeKeys.remote);
    buffer.add(msg);

    try {
      // §4 迭代解码：一次 socket 读入可能含多帧（HTTP/2 尤其常见）。
      // 用 while 循环代替原来的尾部递归，避免 M 帧 -> M 层栈深，也让 _pendingReads 不被放大。
      while (true) {
        if (remote != null) {
          await remoteForward(channelContext, remote);
          return;
        }

        Channel? remoteChannel = channelContext.getAttribute(channel.id);

        //大body 不解析直接转发
        if (buffer.length > Codec.maxBodyLength && handler is! RelayHandler && handler is! MqttRelayHandler && remoteChannel != null) {
          logger.w("[$channel] forward large body");
          relay(channelContext, channel, remoteChannel);
          return;
        }

        // 告诉编解码器「这条消息属于哪个通道」，HTTP/2 分流据此取 ALPN（上游 #969）。
        // decode 是同步的，紧接着读取不会与另一条连接的读事件交错。
        channelContext.decodingChannel = channel;
        // close-delimited 响应是否要缓冲到连接关闭，取决于当前 handler 有没有
        // 响应拦截器：有则缓冲（拿完整 body 才能改写并写回，issue #956），
        // 没有则原样转发（流式响应立刻可见）。
        _updateCloseDelimitedPolicy(channelContext);

        var decodeResult = decoder.decode(channelContext, buffer);

        //If the body does not support parsing, forward directly
        if (decodeResult.supportedParse == false) {
          await notSupportedForward(channelContext, channel, decodeResult);
          return;
        }

        // 上游响应改用「连接关闭」定界时挂一个兜底超时（TLS 下 onDone 可能不来）。
        if (decoder is CloseDelimitedBodyFinalizer) {
          _armCloseDelimitedTimeout(channelContext, channel);
        }

        if (decodeResult.forward != null) {
          buffer.clearRead();

          final fromHttpClient = identical(channel, channelContext.clientChannel);
          if (remoteChannel != null) {
            if (fromHttpClient && channelContext.isHttpClientHttp2) {
              // 上游 TLS 未就绪时先缓存；翻译模式只保留 DATA 载荷。
              await channelContext.writeHttp2ClientFrames(remoteChannel, decodeResult.forward!);
            } else {
              final forwardBytes = decodeResult.forward!;
              if (forwardBytes.isNotEmpty) {
                await remoteChannel.writeBytes(forwardBytes);
              }
            }
          } else if (fromHttpClient && channelContext.isHttpClientHttp2) {
            // 透明 TLS 代理在首个 HEADERS 前还不知道 :authority，同样不能
            // 丢弃 preface/SETTINGS；等上游建连后按实际协议补发。
            channelContext.bufferHttp2Frames(decodeResult.forward!);
            if (channelContext.isHttp2PriorKnowledge) {
              await channelContext.sendInitialHttp2Settings();
            }
          } else {
            logger.w("[$channel] forward remoteChannel is null");
          }

          if (decodeResult.data == null) {
            return;
          }
        }

        if (!decodeResult.isDone) {
          return;
        }

        var length = buffer.length;
        buffer.clearRead();

        var data = decodeResult.data;

        // 大 body 流式请求的初始 HEADERS 已转发。trailers 不能重新走请求
        // 拦截器/监听器，也不能重发初始头部；只通过上游编码器补发尾部。
        if (data is HttpRequest && data.encodeTrailersOnly) {
          final streamId = data.streamId!;
          if (channelContext.isHttp2Translation) {
            // HTTP/1.1 没有对应的 trailing HEADERS；body 已按长度发完。
          } else if (channelContext.isHttp2StreamForwarded(streamId)) {
            final Channel? target = channelContext.getAttribute(channel.id);
            if (target != null) {
              await target.write(channelContext, data);
            }
          } else {
            // 初始 HEADERS 还在等待上游连接，排在已缓存的 DATA 之后发送。
            channelContext.bufferPendingHttp2Trailers(streamId, data);
          }
          if (buffer.isReadable()) await channelRead(channelContext, channel, Uint8List(0));
          return;
        }

        _fillMessageMeta(channelContext, channel, data, length);

        if (data is HttpRequest) {
          if (data.protocolVersion == 'HTTP/2') {
            final request = data;
            final sent = channelContext.http2Requests.submit(request.streamId!, () async {
              await prepareRequest(channelContext, channel, request);
              if (channelContext.http2Requests.canForward(request.streamId!)) {
                await handler.channelRead(channelContext, channel, request);
              }
            });
            final guarded = sent.catchError((Object error, StackTrace trace) {
              onError(channelContext, channel, error, trace: trace);
            });
            // 先排空现有帧，不能等较大流号发送后才去解析较小流号的后续 DATA。
            if (buffer.isReadable()) await channelRead(channelContext, channel, Uint8List(0));
            await guarded;
            return;
          }
          await prepareRequest(channelContext, channel, data);
        }

        if (data is HttpResponse) {
          data.request ??= channelContext.currentRequest;
          data.requestId = data.request?.requestId ?? data.requestId;
        }

        //websocket协议
        if (data is HttpResponse && data.isWebSocket && remoteChannel != null) {
          onWebSocketHandle(channelContext, channel, data);
          return;
        }

        if (data is HttpMessage && channelContext.containsStreamDependency(data.streamId)) {
          taskQueue.add(data.streamId!, channelContext.getStreamDependency(data.streamId!)?.streamDependency,
              () => handler.channelRead(channelContext, channel, data),
              onError: (error, stackTrace) => onError(channelContext, channel, error, trace: stackTrace));
        } else {
          await handler.channelRead(channelContext, channel, data!);
        }

        // h2 streaming 请求：HEADERS 帧 emit 后，buffer 里可能还留着已到达的 DATA
        // 帧字节（HEADERS 之后同一次 socket 读入的内容）。此时不再触发新的
        // channelRead（Chrome 已经把整段字节发到 socket），需要主动把剩余字节
        // 交给 decoder，让 DATA 帧走 forward 透传到远端。
        // 只做一次：递归调用里 decodeResult.data == null，走完 forward 后 return。
        if (data is HttpMessage && data.streamingBody && buffer.isReadable()) {
          Channel? remote = channelContext.getAttribute(channel.id);
          if (remote == null) {
            logger.e("[$channel] h2 streaming but remoteChannel is null, drop buffered data");
            buffer.clear();
          } else {
            // §4：尾部递归改为继续循环（见函数头的 while），避免栈深随帧数增长
            continue;
          }
        } else if (data is HttpMessage && buffer.isReadable()) {
          // 一次 TCP 读入可能包含多个完整消息：HTTP/2 是多个流，HTTP/1.1 则是
          // pipelining 的多个请求（也可能是紧跟其后的下一个 keep-alive 请求）。
          // 这些字节都已经到达，不会再触发新的 socket 读事件，必须在这里继续解码；
          // 否则剩余的请求会一直留在 buffer 里，客户端永远等不到响应。
          // 若剩余字节还不足以构成一条完整消息，decode 会返回 isDone == false，
          // 上面会直接 return，因此不会空转。
          continue;
        }
        // 本次读入已无更多可解码内容
        break;
      }
    } catch (error, trace) {
      onError(channelContext, channel, error, trace: trace);
    } finally {
      _pendingReads.remove(pending);
      if (!pending.isCompleted) pending.complete();
    }
  }

  /// 上游响应还在等「连接关闭」定界时，挂一个有界兜底超时。
  ///
  /// 只在「确实是上游 TLS 连接、且解码器还在等关闭」时才挂；条件不再成立就撤掉。
  /// 用 `??=` 是因为条件可能在多个读事件里反复成立，只保留第一个截止时间。
  void _armCloseDelimitedTimeout(ChannelContext channelContext, Channel channel) {
    if (_finishingCloseDelimitedBody) return;
    final decoder = this.decoder as CloseDelimitedBodyFinalizer;
    if (!decoder.awaitingCloseDelimitedBody ||
        !identical(channel, channelContext.serverChannel) ||
        !channel.isSsl) {
      _closeDelimitedTimer?.cancel();
      _closeDelimitedTimer = null;
      return;
    }
    _closeDelimitedTimer ??= Timer(closeDelimitedResponseTimeout, () {
      _onCloseDelimitedTimeout(channelContext, channel);
    });
  }

  Future<void> _onCloseDelimitedTimeout(ChannelContext channelContext, Channel channel) async {
    _closeDelimitedTimer = null;
    if (channelContext.clientChannel?.isClosed == true) {
      channel.close();
      return;
    }
    // 显式 cast，不依赖 Dart 的类型提升：`decoder` 声明为 `late Decoder`，
    // 对 late 字段派生的局部变量做 `is!` 提升在这里不可靠（实测报 getter 未定义）。
    final raw = this.decoder;
    if (raw is! CloseDelimitedBodyFinalizer) return;
    final CloseDelimitedBodyFinalizer finalizer = raw as CloseDelimitedBodyFinalizer;
    if (!finalizer.awaitingCloseDelimitedBody ||
        !identical(channel, channelContext.serverChannel)) {
      return;
    }

    _finishingCloseDelimitedBody = true;
    final pending = Completer<void>();
    _pendingReads.add(pending);
    logger.w("[$channel] close-delimited response exceeded $closeDelimitedResponseTimeout, "
        "deliver received body and close upstream");
    try {
      await _finishCloseDelimitedBody(channelContext, channel);
    } finally {
      _finishingCloseDelimitedBody = false;
      _pendingReads.remove(pending);
      pending.complete();
      channel.close();
    }
  }

  /// 把「等关闭」的响应收尾并交付给 handler（channelInactive 与超时路径共用）。
  Future<void> _finishCloseDelimitedBody(ChannelContext channelContext, Channel channel) async {
    if (decoder is! CloseDelimitedBodyFinalizer) return;
    final finalized = (decoder as CloseDelimitedBodyFinalizer).finishCloseDelimitedBody();
    final data = finalized?.data;
    if (data is! HttpResponse) return;

    _fillMessageMeta(channelContext, channel, data, buffer.length);
    buffer.clear();
    try {
      await handler.channelRead(channelContext, channel, data);
    } catch (error, trace) {
      onError(channelContext, channel, error, trace: trace);
    }
  }

  Future<void> prepareRequest(ChannelContext channelContext, Channel channel, HttpRequest data) async {
    channelContext.currentRequest = data;
    ConnectionRegistry.instance.noteRequest(channelContext, data);
    data.hostAndPort ??= channelContext.host ?? getHostAndPort(data, ssl: channel.isSsl);
    if (data.headers.host != null && data.headers.host?.contains(":") == false) {
      // 不能就地修改 data.hostAndPort.host：它与 channelContext.host 可能是同一个
      // 实例（`??=` 直接共享引用）。HTTP/2 一条连接复用多个 :authority 时，上一个流
      // 的 Host 头会把上下文改掉 → 后续流域名串台、WS 记录挂到错误的 host 下。
      data.hostAndPort = data.hostAndPort?.copyWith(host: data.headers.host!);
    }
    await _fixAndroidVpnPort(channelContext, channel, data);
    // processInfo 只是给列表加进程图标；域名解析不出来时不该让整条请求失败
    //（remoteDomain() 可返回 null，这里以前是强解包）。
    final domain = data.remoteDomain();
    if (domain != null) {
      data.processInfo ??= await ProcessInfoUtils.getProcessByPort(channel.remoteSocketAddress, domain);
    }
  }

  /// 修正 Android VPN 透明代理明文 HTTP 请求的目标端口。
  ///
  /// 客户端把请求当作直连发出时（uri 是路径而非绝对 URI），端口只能从 Host 头解析；
  /// 若 Host 头未携带端口（例如 `curl -H "Host: x" http://x:10120/`），
  /// [HostAndPort.of] 会兜底成 80，导致上游连接被拨到错误端口（#530）。
  /// 此时向 VPN 侧查真实目的端口进行覆盖。
  ///
  /// SSL / HTTP2 走 SNI 嗅探或 `:authority`，已经拿到正确端口；
  /// 其它明文情况（绝对 URI / Host 头自带端口）[getHostAndPort] 也能处理。
  /// 补齐消息的展示/关联元数据（包大小、对端地址、响应→请求关联）。
  /// 不覆盖已有值：解码器或响应处理器可能已填得更准。
  void _fillMessageMeta(ChannelContext channelContext, Channel channel, Object? data, int length) {
    if (data is! HttpMessage) return;
    data.packageSize ??= length;
    data.remoteHost = channel.remoteSocketAddress.host;
    data.remotePort = channel.remoteSocketAddress.port;
    if (data is HttpResponse) {
      data.request ??= channelContext.currentRequest;
      data.requestId = data.request?.requestId ?? data.requestId;
    }
  }

  Future<void> _fixAndroidVpnPort(ChannelContext channelContext, Channel channel, HttpRequest data) async {
    if (!Platform.isAndroid ||
        channel.isSsl ||
        data.protocolVersion == 'HTTP/2' ||
        !data.uri.startsWith("/") ||
        data.headers.host?.contains(":") == true ||
        data.hostAndPort == null) {
      return;
    }

    final vpnRemote = await ProcessInfoPlugin.getRemoteAddressByPort(channel.remoteSocketAddress.port);
    if (vpnRemote != null && vpnRemote.port != data.hostAndPort!.port) {
      data.hostAndPort = data.hostAndPort!.copyWith(port: vpnRemote.port);
    }
  }

  void onError(ChannelContext channelContext, Channel channel, dynamic error, {StackTrace? trace}) {
    _closeDelimitedTimer?.cancel();
    _closeDelimitedTimer = null;
    // 只打印缓冲区前缀：出错的连接可能已经攒了几 MB 二进制 body，
    // 整段转字符串既慢又可能把日志/内存打爆（而且对定位没有帮助）。
    const previewLimit = 512;
    final preview = buffer.length > previewLimit ? buffer.bytes.sublist(0, previewLimit) : buffer.bytes;
    logger.e(
        "[${channelContext.clientChannel?.id}] channelRead error isSsl:${channel.isSsl} client: ${channelContext.clientChannel?.selectedProtocol} server: ${channelContext.serverChannel?.selectedProtocol} bytes:${buffer.length} ${String.fromCharCodes(preview)}",
        error: error,
        stackTrace: trace);
    buffer.clear();
    exceptionCaught(channelContext, channel, error, trace: trace);
  }

  /// websocket 处理
  void onWebSocketHandle(ChannelContext channelContext, Channel channel, HttpResponse data) {
    Channel remoteChannel = channelContext.getAttribute(channel.id);

    data.request?.response = data;
    channelContext.host =
        channelContext.host?.copyWith(scheme: channel.isSsl ? HostAndPort.wssScheme : HostAndPort.wsScheme);
    channelContext.currentRequest?.hostAndPort = channelContext.host;

    logger.d("webSocket ${data.request?.hostAndPort}");
    remoteChannel.write(channelContext, data);

    channelContext.listener?.onResponse(channelContext, data);

    var rawCodec = RawCodec();
    channel.dispatcher.channelHandle(rawCodec, WebSocketChannelHandler(remoteChannel, data));
    remoteChannel.dispatcher.channelHandle(rawCodec, WebSocketChannelHandler(channel, data.request!));
  }

  /// SSE 处理 (text/event-stream)
  void onSseHandle(ChannelContext channelContext, Channel channel, HttpResponse response, List<int>? initialBody) {
    Channel remoteChannel = channelContext.getAttribute(channel.id);

    // h2 -> h1 协议转换：响应要关联到串行化槽位里的请求（currentRequest 在并发
    // h2 stream 下可能已错配），并按 h2 HEADERS(END_STREAM=0) + DATA 帧写回客户端。
    final translation = channelContext.isHttp2Translation;
    final pending = translation ? channelContext.pendingTranslatedRequest : null;
    final request = pending ?? response.request ?? channelContext.currentRequest;
    request?.response = response;
    response.request = request;
    if (pending != null) {
      response.streamId = pending.streamId;
      response.requestId = pending.requestId;
      // h2 编码只写 HEADERS（END_STREAM=0），后续事件由 SseChannelHandler
      // 包成 DATA 帧写回；否则流会被第一个 HEADERS 终结，客户端收不到事件。
      response.streamingBody = true;
    }
    channelContext.listener?.onResponse(channelContext, response);

    remoteChannel.write(channelContext, response);

    // Switch to raw streaming: server->client uses SseChannelHandler; client->server just relays
    var rawCodec = RawCodec();
    channel.dispatcher
        .channelHandle(rawCodec, SseChannelHandler(remoteChannel, response, wrapHttp2Data: translation));
    remoteChannel.dispatcher.channelHandle(rawCodec, RelayHandler(channel));

    // Flush any initial body bytes that were already read alongside the
    // headers. Feed them straight to the new handler — going through `buffer`
    // would replay the response-line/headers we already consumed, corrupting
    // the SSE stream.
    if (initialBody != null && initialBody.isNotEmpty) {
      buffer.clear();
      handler.channelRead(channelContext, channel, Uint8List.fromList(initialBody));
    }
  }

  Future<void> notSupportedForward(ChannelContext channelContext, Channel channel, DecoderResult decodeResult) async {
    // relay() 会把本 dispatcher 的 handler 换成 RelayHandler，故先捕获当前 handler，
    // 供后续给“不支持解析”的响应补跑响应拦截器（上游 #956）使用。
    final currentHandler = handler;
    Channel? remoteChannel = channelContext.getAttribute(channel.id);

    // If this is an SSE response, switch to SSE streaming mode instead of generic relay
    if (decodeResult.data is HttpResponse) {
      var response = decodeResult.data as HttpResponse;
      if (response.headers.contentType.toLowerCase().startsWith('text/event-stream') && remoteChannel != null) {
        logger.d("[$channel] switch to SSE streaming");
        onSseHandle(channelContext, channel, response, decodeResult.forward);
        return;
      }
    }

    // 没有可转发的对端通道（例如游离的 "200 Connection established" 代理应答），
    // 无法透传，直接丢弃并关闭连接，避免对 null 强制解包导致崩溃。
    if (remoteChannel == null) {
      logger.w("[$channel] not supported parse and remoteChannel is null, close channel");
      channel.close();
      return;
    }

    // ── #956 受限放开 ──────────────────────────────────────────────
    // 定长且已完整到达的响应体，允许「缓冲 → 跑拦截器 → 改写回写」；
    // 条件不满足时完全走下面的原样转发，行为与放开前逐字节一致，
    // 因此 close-delimited / 分片大 body 等流式场景不受影响。
    if (decodeResult.data is HttpResponse) {
      final handled = await _tryRewriteUnsupportedResponse(
          channelContext, channel, decodeResult.data as HttpResponse, currentHandler);
      if (handled) return;
    }

    // 协议转换（客户端 h2 / 上游 h1）：上游字节是 HTTP/1.1 语义（可能带 chunk 分帧），
    // 原样写进 h2 客户端连接会让对端解析失败并整条断开。这里回一个 h2 502 并关掉
    // 这条上游连接（不复用），而不是把垃圾字节灌给客户端。
    // 用粘性标记兜底：上游关闭后 selectedProtocol 读不到，isHttp2Translation 会失真。
    if ((channelContext.isHttp2Translation || channelContext.wasHttp2Translation) &&
        identical(channel, channelContext.serverChannel)) {
      final request = channelContext.pendingTranslatedRequest ?? channelContext.currentRequest;
      final body = utf8.encode('Unsupported response body framing under HTTP/2 translation');
      final resp = HttpResponse(HttpStatus.newStatus(502, 'Unsupported response framing'),
          protocolVersion: 'HTTP/2')
        ..request = request
        ..streamId = request?.streamId
        ..body = body
        ..headers.contentType = 'text/plain; charset=utf-8'
        ..headers.contentLength = body.length;
      if (request != null) resp.requestId = request.requestId;
      final client = channelContext.clientChannel;
      if (client != null) {
        try {
          await client.write(channelContext, resp);
        } catch (e) {
          logger.w('[$channel] write 502 for unsupported translated response failed', error: e);
        }
        channelContext.listener?.onResponse(channelContext, resp);
      }
      channelContext.completeTranslatedResponse();
      channel.close();
      return;
    }

    // Fallback: generic relay for unsupported body types.
    // `forward` is a view into the same buffer (decoder only advanced the
    // reader index), and `relay` flushes the raw buffer via `.bytes`, so it
    // must NOT be appended here or the body would be sent twice.
    relay(channelContext, channel, remoteChannel);

    if (decodeResult.data is HttpResponse) {
      var response = decodeResult.data as HttpResponse;
      logger.w("[$channel] not supported parse ${response.headers.contentType}");
      response.request ??= channelContext.currentRequest;
      channelContext.currentRequest?.response = response;
      // 上游 #956：close-delimited 等“不支持解析”的响应原样转发时不经 handler，
      // 会导致脚本/重写等的 onResponse 静默失效；此处对响应补跑一次拦截器链。
      final request = response.request;
      if (currentHandler is HttpResponseProxyHandler && request != null) {
        try {
          await currentHandler.interceptUnsupportedResponse(request, response);
        } catch (e, s) {
          logger.e("[$channel] intercept unsupported response failed", error: e, stackTrace: s);
        }
      }
      channelContext.listener?.onResponse(channelContext, response);
    }
  }

  void _updateCloseDelimitedPolicy(ChannelContext channelContext) {
    final h = handler;
    List<Interceptor>? interceptors;
    if (h is HttpProxyChannelHandler) {
      interceptors = h.interceptors;
    } else if (h is HttpResponseProxyHandler) {
      interceptors = h.interceptors;
    }
    channelContext.bufferCloseDelimited = interceptors?.isNotEmpty == true;
  }

  /// #956 受限放开：尝试对「不支持解析」的响应做缓冲-改写-回写。
  ///
  /// 返回 true 表示本次已接管转发与后续通知（调用方不得再 relay）；
  /// 返回 false 表示条件不成立，需回退到原样转发（拦截器尚未运行）。
  ///
  /// 仅当**同时**满足下列条件才接管，任一不满足即回退：
  /// 1. 声明了 `Content-Length`（流式/close-delimited 无此头，天然排除）；
  /// 2. body 已在本缓冲区**完整到达**（`buffer.length - headEnd == contentLength`）；
  /// 3. 体量不超过 [Codec.maxBodyLength]（避免大 body 驻留内存）。
  Future<bool> _tryRewriteUnsupportedResponse(
      ChannelContext channelContext, Channel channel, HttpResponse response, ChannelHandler currentHandler) async {
    final raw = buffer.bytes;
    final headEnd = _headerEndIndex(raw);
    final declared = response.headers.contentLength;
    if (headEnd <= 0 || declared <= 0 || declared > Codec.maxBodyLength || raw.length - headEnd != declared) {
      return false;
    }

    final request = response.request ?? channelContext.currentRequest;
    response.request ??= request;
    final originalBody = Uint8List.sublistView(raw, headEnd);
    response.body = originalBody;

    if (currentHandler is HttpResponseProxyHandler && request != null) {
      try {
        await currentHandler.interceptUnsupportedResponse(request, response);
      } catch (e, s) {
        logger.e("[$channel] intercept unsupported response failed", error: e, stackTrace: s);
      }
    }
    channelContext.currentRequest?.response = response;
    channelContext.listener?.onResponse(channelContext, response);

    final List<int>? newBody = response.body;
    if (newBody == null || _sameBytes(newBody, originalBody)) {
      // body 未被改写：按原字节转发（与放开前完全一致）。
      buffer.clear();
      handler.channelRead(channelContext, channel, raw);
      return true;
    }

    final head = _replaceContentLength(Uint8List.sublistView(raw, 0, headEnd), newBody.length);
    if (head == null) {
      // 找不到可改写的 Content-Length（异常写法）：安全起见按原字节转发，
      // 本次脚本改写被丢弃并告警，绝不发出长度不符的报文。
      logger.w("[$channel] cannot adjust Content-Length, keep original body");
      buffer.clear();
      handler.channelRead(channelContext, channel, raw);
      return true;
    }

    final out = Uint8List(head.length + newBody.length);
    out.setAll(0, head);
    out.setAll(head.length, newBody);
    buffer.clear();
    handler.channelRead(channelContext, channel, out);
    logger.d("[$channel] not-supported response body rewritten ($declared -> ${newBody.length} bytes)");
    return true;
  }

  /// 返回 header 段结束位置（`\r\n\r\n` 之后的下标），找不到返回 -1。
  static int _headerEndIndex(Uint8List raw) {
    for (var i = 0; i + 3 < raw.length; i++) {
      if (raw[i] == 13 && raw[i + 1] == 10 && raw[i + 2] == 13 && raw[i + 3] == 10) return i + 4;
    }
    for (var i = 0; i + 1 < raw.length; i++) {
      if (raw[i] == 10 && raw[i + 1] == 10) return i + 2;
    }
    return -1;
  }

  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// 用 latin1 就地替换头部里的 Content-Length 数值，保持其它字节不变。
  static Uint8List? _replaceContentLength(Uint8List head, int newLength) {
    final text = latin1.decode(head, allowInvalid: true);
    final pattern = RegExp(r'([Cc]ontent-[Ll]ength:\s*)\d+');
    if (!pattern.hasMatch(text)) return null;
    final replaced = text.replaceFirstMapped(pattern, (m) => '${m.group(1)}$newLength');
    // latin1.encode 返回的就是 Uint8List，再包一层 fromList 等于把整段头部多拷一次。
    return latin1.encode(replaced);
  }

  @override
  exceptionCaught(ChannelContext channelContext, Channel channel, dynamic error, {StackTrace? trace}) {
    handler.exceptionCaught(channelContext, channel, error, trace: trace);
  }

  @override
  channelInactive(ChannelContext channelContext, Channel channel) async {
    _closeDelimitedTimer?.cancel();
    _closeDelimitedTimer = null;
    if (identical(channel, channelContext.clientChannel)) channelContext.http2Requests.close();
    await taskQueue.waitForAll();
    // 等待已排队的读事件处理完成（读事件串行化队列），再判断是否还有在途读事件。
    await readQueue.waitForAll();
    //等待正在处理中的读事件完成(例如 HTTP/1.1 响应写回客户端), 避免服务端关闭时提前关闭对端连接导致 socket hang up。
    // 加超时上限：任一读事件因对端不释放而长期挂起时不再无限等待，避免连接/socket 永久悬挂。
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (_pendingReads.isNotEmpty && DateTime.now().isBefore(deadline)) {
      await Future.wait(_pendingReads.map((c) => c.future).toList());
    }
    if (_pendingReads.isNotEmpty) {
      logger.w("[$channel] channelInactive pending reads wait timeout, close anyway");
    }

    // 上游关闭：冲刷被缓冲的 close 定界响应（无 Content-Length / 无 chunked），
    // 让它照常进入响应拦截器链并被写回客户端（issue #956）。
    // 已在超时路径里收尾时不再重入（否则同一响应会被交付两次）。
    if (identical(channel, channelContext.serverChannel) &&
        decoder is CloseDelimitedBodyFinalizer &&
        !_finishingCloseDelimitedBody) {
      await _finishCloseDelimitedBody(channelContext, channel);
    }

    // 连接结束：释放 h2↔h1 协议转换的串行屏障，避免排队的 stream 永久等待。
    if (channelContext.isHttp2Translation || channelContext.wasHttp2Translation) {
      channelContext.completeTranslatedResponse();
    }

    channel.isOpen = false;
    handler.channelInactive(channelContext, channel);
  }
}

class RawCodec extends Codec<Uint8List, List<int>> {
  @override
  DecoderResult<Uint8List> decode(ChannelContext channelContext, ByteBuf byteBuf, {bool resolveBody = true}) {
    var decoderResult = DecoderResult<Uint8List>()..data = byteBuf.readAvailableBytes();
    return decoderResult;
  }

  @override
  List<int> encode(ChannelContext channelContext, dynamic data) {
    return data as List<int>;
  }
}

abstract interface class ChannelInitializer {
  void initChannel(Channel channel);
}
