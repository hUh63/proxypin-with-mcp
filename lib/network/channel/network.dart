/*
 * Copyright 2023 Hongen Wang All rights reserved.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      https://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:proxypin/native/process_info.dart';
import 'package:proxypin/network/bin/configuration.dart';
import 'package:proxypin/network/channel/channel.dart';
import 'package:proxypin/network/channel/channel_context.dart';
import 'package:proxypin/network/channel/channel_dispatcher.dart';
import 'package:proxypin/network/channel/connection_registry.dart';
import 'package:proxypin/network/components/host_filter.dart';
import 'package:proxypin/network/handle/relay_handle.dart';
import 'package:proxypin/network/mqtt/protocol_sniffer.dart';
import 'package:proxypin/network/socks/socks5.dart';
import 'package:proxypin/network/util/attribute_keys.dart';
import 'package:proxypin/network/util/client_hello.dart';
import 'package:proxypin/network/util/cert/emudhra.dart';
import 'package:proxypin/network/util/cert/ja3_registry.dart';
import 'package:proxypin/network/util/cert/legacy_chain_selector.dart';
import 'package:proxypin/network/util/crts.dart';
import 'package:proxypin/network/util/idn.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/network/util/process_info.dart';
import 'package:proxypin/network/util/tls.dart';

import '../bin/listener.dart';
import 'host_port.dart';

abstract class Network {
  late Function _channelInitializer;

  Network initChannel(void Function(Channel channel) initializer) {
    _channelInitializer = initializer;
    return this;
  }

  Channel listen(Channel channel, ChannelContext channelContext) {
    _channelInitializer.call(channel);
    channel.dispatcher.channelActive(channelContext, channel);

    // §1 读事件串行化：读事件先排进 dispatcher 的 readQueue，保证同一连接内严格
    // 串行——socket.listen 回调不会等待返回的 Future，若让 onEvent 并发执行，
    // 两条读事件会同时读写共享 buffer，并与 TLS/SOCKS 嗅探的状态切换交错。
    // 这里通过 readEventHandler 把 onEvent 挂进队列，语义不变但不再并发。
    channel.dispatcher.readEventHandler = (context, ch, data) => onEvent(data, context, ch);

    final subscription = channel.socket.listen(
        (data) => channel.dispatcher.enqueueRead(channelContext, channel, data),
        onError: (error, StackTrace trace) =>
            channel.dispatcher.exceptionCaught(channelContext, channel, error, trace: trace),
        onDone: () => channel.dispatcher.channelInactive(channelContext, channel));
    // 记录读订阅：通道关闭时取消，避免停止后仍有残留回调处理数据
    channel.attachSocketSubscription(subscription);

    channel.socket.done.onError((error, StackTrace trace) {
      logger.e('[${channelContext.clientChannel?.id}] socket done error', error: error, stackTrace: trace);
      channel.dispatcher.exceptionCaught(channelContext, channel, error, trace: trace);
    });
    return channel;
  }

  Future<void> onEvent(Uint8List data, ChannelContext channelContext, Channel channel);

  /// 转发请求
  void relay(Channel clientChannel, Channel remoteChannel) {
    var rawCodec = RawCodec();
    clientChannel.dispatcher.channelHandle(rawCodec, RelayHandler(remoteChannel));
    remoteChannel.dispatcher.channelHandle(rawCodec, RelayHandler(clientChannel));
  }
}

class Server extends Network {
  Configuration configuration;

  late ServerSocket serverSocket;
  bool isRunning = false;
  EventListener? listener;
  StreamSubscription? serverSubscription;
  final List<Channel> _connections = [];
  Timer? _connectionCleanupTimer;

  /// 已接受的连接上下文。停止时要连**远程侧通道**一起关闭——否则远程 socket 的
  /// 读订阅会悬挂、继续解析与转发，表现为"停止抓包后仍在处理流量"（上游 #674）。
  final List<ChannelContext> _contexts = [];

  Server(this.configuration, {this.listener});

  Future<ServerSocket> bind(int port) async {
    // #1076：仅本机模式绑定 127.0.0.1，从网络层阻断局域网设备访问代理端口。
    final bindAddress = configuration.proxyBindLocalOnly ? InternetAddress.loopbackIPv4 : InternetAddress.anyIPv4;
    serverSocket = await ServerSocket.bind(bindAddress, port);
    serverSubscription = serverSocket.listen((socket) {
      var channel = Channel(socket);
      _connections.add(channel);

      socket.done.whenComplete(() => _connections.remove(channel)).onError((_, __) {});

      ChannelContext channelContext = ChannelContext();
      channelContext.clientChannel = channel;
      channelContext.listener = listener;
      _contexts.add(channelContext);
      socket.done.whenComplete(() => _contexts.remove(channelContext));
      ConnectionRegistry.instance.register(channelContext);
      socket.done.whenComplete(() => ConnectionRegistry.instance.unregister(channelContext));
      listen(channel, channelContext);
    }, onError: (error, StackTrace trace) {
      logger.e('server socket listen error on port $port', error: error, stackTrace: trace);
    });
    isRunning = true;
    _connectionCleanupTimer = Timer.periodic(const Duration(seconds: 120), (timer) {
      if (!isRunning) {
        timer.cancel();
        _connectionCleanupTimer = null;
        return;
      }
      cleanupConnections();
    });
    return serverSocket;
  }

  Future<ServerSocket> stop() async {
    if (!isRunning) return serverSocket;
    isRunning = false;
    for (var channel in _connections) {
      if (channel.isClosed) continue;
      try {
        logger.d('Closing socket: ${channel.remoteSocketAddress.host}:${channel.remoteSocketAddress.port}');
        channel.close();
      } catch (e) {
        logger.e('Error closing socket: $e');
      }
    }
    _connections.clear();
    // 关闭各连接的远程侧通道，避免远程 socket 读订阅悬挂（上游 #674）
    for (final context in List<ChannelContext>.of(_contexts)) {
      final remote = context.serverChannel;
      if (remote != null && !remote.isClosed) {
        try {
          remote.close();
        } catch (e) {
          logger.e('Error closing remote socket: $e');
        }
      }
    }
    _contexts.clear();
    //关闭监听
    serverSubscription?.cancel();
    serverSubscription = null;
    // 有些平台在仍有半开连接时 close() 会一直等，加超时避免「停止抓包」卡死（#931）
    await serverSocket.close().timeout(const Duration(seconds: 2), onTimeout: () => serverSocket);
    _connectionCleanupTimer?.cancel();
    _connectionCleanupTimer = null;
    return serverSocket;
  }

  void cleanupConnections() {
    _connections.removeWhere((channel) {
      if (channel.isClosed) {
        logger.i('Cleaning up closed channel: ${channel.remoteSocketAddress.host}:${channel.remoteSocketAddress.port}');
        return true;
      }
      return false;
    });
  }

  @override
  Future<void> onEvent(Uint8List data, ChannelContext channelContext, Channel channel) async {
    // 已停止抓包：丢弃残留读数据，不再解析/转发（上游 #674）
    if (!isRunning) return;

    //手机扫码转发远程地址
    if (configuration.remoteHost != null) {
      channelContext.putAttribute(AttributeKeys.remote, HostAndPort.of(configuration.remoteHost!));
    }

    //外部代理信息
    if (configuration.externalProxy?.enabled == true) {
      ProxyInfo externalProxy = configuration.externalProxy!;
      channelContext.putAttribute(AttributeKeys.proxyInfo, externalProxy);

      if (externalProxy.capturePacket == false) {
        //不抓包直接转发到外部代理，但仍然允许脚本/重写了处理
        //设置 remote 属性让后续连接使用外部代理地址
        channelContext.putAttribute(AttributeKeys.remote, HostAndPort.host(externalProxy.host, externalProxy.port!));
        //标记需要跳过抓包但保留拦截器处理
        channelContext.putAttribute(AttributeKeys.skipCapture, true);
      }
    }

    // h2c一旦确认，后续TCP分片始终属于HTTP/2，不能再嗅探成TLS/SOCKS。
    // 过滤域名仍由HTTP处理器跳过记录，不在HPACK已重编码后切换为裸转发。
    if (channelContext.isHttp2PriorKnowledge) {
      channel.dispatcher.channelRead(channelContext, channel, data);
      return;
    }

    HostAndPort? hostAndPort = channelContext.host;

    //黑名单 或 没开启https 直接转发
    if ((HostFilter.filter(hostAndPort?.host)) || (hostAndPort?.isSsl() == true && configuration.enableSsl == false)) {
      var remoteChannel = channelContext.serverChannel ??
          await channelContext.connectServerChannel(hostAndPort!, RelayHandler(channel));
      relay(channel, remoteChannel);
      channel.dispatcher.channelRead(channelContext, channel, data);
      return;
    }

    //ssl握手（含分片到达的 ClientHello 重组：后量子 X25519MLKEM768 的 ClientHello ~2KB，
    //MSS=1460 时必被拆成多个 TCP 分段。只把首包交给 SecureSocket 会让后续分段落到
    //普通读路径被丢弃，握手一直等到客户端 30s 超时（上游 #1067）。）
    final bool hasPendingTls = channelContext.tlsHandshakePending != null;
    if (hasPendingTls || TLS.looksLikeHandshakeStart(data) || hostAndPort?.isSsl() == true) {
      if (hasPendingTls || TLS.looksLikeHandshakeStart(data)) {
        final pending = channelContext.tlsHandshakePending;
        final bytes = pending == null ? data : _concatTlsBytes(pending, data);
        final recordLength = TLS.recordTotalLength(bytes);
        // 首条 TLS record 还没收齐：先缓冲等后续分段（不足 6 字节时还看不出是不是 ClientHello，
        // 也要等）；头不合法且已够长说明不是 TLS，交给 ssl() 按原样处理。
        if (recordLength == null) {
          if (bytes.length < 6) {
            channelContext.tlsHandshakePending = bytes;
            return;
          }
        } else if (bytes.length < recordLength) {
          channelContext.tlsHandshakePending = bytes;
          return;
        }
        channelContext.tlsHandshakePending = null;
        ssl(channelContext, channel, bytes);
        return;
      }
      ssl(channelContext, channel, data);
      return;
    }

    //socks5
    if (configuration.enableSocks5 && Socks5.isSocks5(data) && channel.dispatcher.handler is! SocksServerHandler) {
      channel.dispatcher.channelHandle(RawCodec(),
          SocksServerHandler(channel.dispatcher.decoder, channel.dispatcher.encoder, channel.dispatcher.handler));
    }

    channel.dispatcher.channelRead(channelContext, channel, data);
  }

  /// ssl握手
  void ssl(ChannelContext channelContext, Channel channel, Uint8List data) async {
    // 等待上游 TLS 和证书期间，socket 读订阅必须先暂停：否则客户端后续的
    // 握手分片（ChangeCipherSpec/Finished）会再次进入 onEvent → 走 isSsl 分支
    // 再调一次 ssl()，并发发起第二次握手导致连接挂死。
    channel.pauseRead();
    var hostAndPort = channelContext.host;
    // 上游 #1066：SOCKS5 CONNECT 已经记下目标 host:port；没有 SNI（或没有显式 CONNECT）时
    // 必须沿用 SOCKS5 目标，否则非 443 端口的 HTTPS 会被转发到 443。
    final ProxyInfo? socksProxy = channelContext.getAttribute(AttributeKeys.socks5Proxy);
    String? serviceName = TLS.getDomain(data) ?? hostAndPort?.host ?? socksProxy?.host;
    Channel? remoteChannel;
    // 在任何 await 之前固定这次的兼容链：配置随时可能被改，握手却只能用同一条链签完
    final chainMode = EmudhraChains.normalize(configuration.emudhraChain);
    final boringfailEnabled = configuration.boringfail;
    TlsClientHello? clientHello;
    String? connectUserAgent;
    if (chainMode == EmudhraChains.auto) {
      // auto 模式按客户端指纹选链：先解析 ClientHello，再取 CONNECT 请求的 UA
      clientHello = TlsClientHello.parse(data);
      final connectRequest = channelContext.currentRequest;
      if (connectRequest != null && connectRequest.methodLabel.toLowerCase() == 'connect') {
        connectUserAgent = connectRequest.headers.get('User-Agent');
      }
    }
    final legacyChainId = LegacyChainSelector.resolve(chainMode,
        clientHello: clientHello, userAgent: connectUserAgent);
    if (chainMode == EmudhraChains.auto) {
      logger.d('[${channelContext.clientChannel?.id}] $serviceName auto chain: '
          '${legacyChainId ?? 'normal'}, ja3: ${clientHello?.ja3Hash ?? 'unavailable'}, '
          'ua: ${connectUserAgent == null ? 'absent' : 'present'}');
    }
    try {
      bool isHttp = true;

      if (hostAndPort == null) {
        var domain = serviceName;
        // SNI 只提供主机名，目标端口由 SOCKS5 CONNECT 指定（上游 #1066）。
        var port = socksProxy?.port ?? 443;

        if (domain == null) {
          var remote = await ProcessInfoPlugin.getRemoteAddressByPort(channel.remoteSocketAddress.port);
          domain = remote?.host;
          port = remote?.port ?? port;
          serviceName = domain;

          // DNS over HTTPS
          if (remote?.port == 853 && TLS.supportProtocols(data)?.contains("http/1.1") == false) {
            isHttp = false;
          }
        }

        hostAndPort = HostAndPort.host(domain!, port, scheme: HostAndPort.httpsScheme);
      }

      hostAndPort.scheme = HostAndPort.httpsScheme;
      channelContext.putAttribute(AttributeKeys.domain, hostAndPort.host);

      remoteChannel = channelContext.serverChannel;

      if (!isHttp || HostFilter.filter(hostAndPort.host) || !configuration.enableSsl) {
        // hostAndPort 的主机可能来自 SNI，TCP 落点仍以 SOCKS5 CONNECT 目标为准。
        final connectTarget = channelContext.resolveConnectTarget(hostAndPort);
        remoteChannel = remoteChannel ?? await channelContext.connectServerChannel(connectTarget, RelayHandler(channel));
        relay(channel, remoteChannel);
        channel.dispatcher.channelRead(channelContext, channel, data);
        channel.resumeRead();
        return;
      }

      if (remoteChannel != null && !remoteChannel.isSsl) {
        var supportProtocols = configuration.enabledHttp2 ? TLS.supportProtocols(data) : ['http/1.1'];
        // 与转发路径一致：含 h2 时带上 http/1.1 兜底，让 h1-only 上游显式选择
        if (supportProtocols?.contains('h2') == true && supportProtocols?.contains('http/1.1') == false) {
          supportProtocols = [...supportProtocols!, 'http/1.1'];
        }
        if (supportProtocols?.isEmpty == true) supportProtocols = null;
        final tlsStart = DateTime.now();
        await remoteChannel.startSecureSocket(channelContext, host: serviceName, supportedProtocols: supportProtocols);
        channelContext.tlsTimeMs = DateTime.now().difference(tlsStart).inMilliseconds;
        channelContext.currentRequest?.tlsTimeMs = channelContext.tlsTimeMs;
      }

      //ssl自签证书
      var certificate = await CertificateManager.getCertificateContext(serviceName!,
          chainId: legacyChainId, boringfail: boringfailEnabled, port: hostAndPort.port);
      var selectedProtocol = remoteChannel?.selectedProtocol;

      final offeredProtocols = TLS.supportProtocols(data);
      List<String>? supportedProtocols = selectedProtocol != null
          ? [selectedProtocol]
          : (offeredProtocols?.isNotEmpty == true
              ? (configuration.enabledHttp2
                  ? offeredProtocols
                  : offeredProtocols!.where((protocol) => protocol != 'h2').toList())
              : ['http/1.1']);
      if (supportedProtocols?.isEmpty == true) supportedProtocols = null;

      if (supportedProtocols != null) certificate.setAlpnProtocols(supportedProtocols, true);

      final httpDecoder = channel.dispatcher.decoder;
      final httpEncoder = channel.dispatcher.encoder;
      final httpHandler = channel.dispatcher.handler;
      channel.dispatcher.channelHandle(RawCodec(),
          ProtocolSniffer(hostAndPort, serviceName, httpDecoder, httpEncoder, httpHandler));

      //处理客户端ssl握手
      var secureSocket = await SecureSocket.secureServer(channel.socket, certificate,
          bufferedData: data, supportedProtocols: supportedProtocols);

      channel.serverSecureSocket(secureSocket, channelContext);
      // auto 模式：记下这个指纹的实测结果（普通 CA 通过 = 它信任我们）
      if (clientHello != null) {
        Ja3Registry.recordAccept(clientHello,
            userAgent: connectUserAgent, sni: serviceName, chainId: legacyChainId);
      }
      remoteChannel?.listen(channelContext);

      if (selectedProtocol != secureSocket.selectedProtocol) {
        logger.i(
            '[${channelContext.clientChannel?.id}] $hostAndPort ssl handshake done, clientSelectedProtocol: ${secureSocket.selectedProtocol}, serverSelectedProtocols: $supportedProtocols');
      }
    } catch (error, trace) {
      logger.e('[${channelContext.clientChannel?.id}] $hostAndPort ssl error', error: error, stackTrace: trace);

      // auto 模式：客户端拒了我们的证书 → 记样本，下次连接自动换一条链试探
      if (clientHello != null && Ja3Registry.isCertificateRejection(error)) {
        Ja3Registry.recordReject(clientHello,
            userAgent: connectUserAgent, sni: serviceName, chainId: legacyChainId, reason: '$error');
        logger.i('[${channelContext.clientChannel?.id}] $serviceName rejected our cert, ja3: '
            '${clientHello.ja3Hash}, chain: ${legacyChainId ?? 'normal'}');
      }

      //客户端ssl验证失败时, 拉取远程服务器真实证书重新生成叶子证书, 客户端重连后即可通过校验
      if (error is TlsException && serviceName != null && !boringfailEnabled) {
        try {
          var refreshed = await CertificateManager.generateByRemoteCert(serviceName, remoteChannel?.peerCertificate,
              chainId: legacyChainId);
          if (refreshed) {
            logger.i('[${channelContext.clientChannel?.id}] $serviceName regenerate certificate by remote cert');
          }
        } catch (ignore) {
          /*ignore*/
        }
      }

      try {
        channelContext.processInfo ??=
            await ProcessInfoUtils.getProcessByPort(channel.remoteSocketAddress, hostAndPort?.domain ?? 'unknown');
      } catch (ignore) {
        /*ignore*/
      }

      channelContext.host ??= hostAndPort;
      channel.dispatcher.exceptionCaught(channelContext, channel, error, trace: trace);
    }
  }
}

class Client extends Network {
  /// IPv6 地址在传给 [Socket.connect]/[SecureSocket.connect] 前需去掉方括号, 否则无法解析连接
  static String _stripIPv6Brackets(String host) {
    if (host.startsWith('[') && host.endsWith(']')) {
      return host.substring(1, host.length - 1);
    }
    return host;
  }

  /// 上游 #923：主机名清洗统一走 [sanitizeConnectHost]
  /// （去 IPv6 方括号 → 百分号解码还原 URL 编码域名 → 中文域名转 punycode）。
  static String _sanitizeHost(String host) => sanitizeConnectHost(host);

  Future<Channel> connect(HostAndPort hostAndPort, ChannelContext channelContext,
      {Duration timeout = const Duration(seconds: 3)}) async {
    String host = _sanitizeHost(_stripIPv6Brackets(hostAndPort.host));

    // logger.d('Connecting to $host:${hostAndPort.port}');
    return Socket.connect(host, hostAndPort.port, timeout: timeout).then((socket) {
      if (socket.address.type != InternetAddressType.unix) {
        socket.setOption(SocketOption.tcpNoDelay, true);
      }
      var channel = Channel(socket);
      channelContext.serverChannel = channel;
      return listen(channel, channelContext);
    });
  }

  /// ssl连接
  Future<Channel> secureConnect(HostAndPort hostAndPort, ChannelContext channelContext) async {
    return SecureSocket.connect(_sanitizeHost(_stripIPv6Brackets(hostAndPort.host)), hostAndPort.port,
        timeout: const Duration(seconds: 3), onBadCertificate: (certificate) => true).then((socket) {
      var channel = Channel(socket);
      channelContext.serverChannel = channel;
      return listen(channel, channelContext);
    });
  }

  @override
  Future<void> onEvent(Uint8List data, ChannelContext channelContext, Channel channel) async {
    // 出口连接没有 TLS / SOCKS / h2c 嗅探，直接进入解析。
    //
    // 注意：入队已由 [listen] 完成（读事件统一经 readQueue 串行）。此处**不能**
    // 再调 enqueueRead —— 本方法本身就是 readQueue 里的处理函数，再入队会形成
    // 「任务入队任务」的自循环，队列永远排不空（曾经因此让测试挂起）。
    await channel.dispatcher.channelRead(channelContext, channel, data);
  }
}

/// 拼接分片到达的 ClientHello 字节（最多 18KB，直接新分配即可）。
Uint8List _concatTlsBytes(Uint8List a, Uint8List b) {
  final out = Uint8List(a.length + b.length);
  out.setRange(0, a.length, a);
  out.setRange(a.length, out.length, b);
  return out;
}
