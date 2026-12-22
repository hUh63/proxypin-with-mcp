import 'dart:async';
import 'dart:convert';

import 'package:proxypin/network/bin/listener.dart';
import 'package:proxypin/network/channel/channel.dart';
import 'package:proxypin/network/channel/channel_context.dart';
import 'package:proxypin/network/components/host_filter.dart';
import 'package:proxypin/network/components/interceptor.dart';
import 'package:proxypin/network/components/manager/request_rewrite_manager.dart';
import 'package:proxypin/network/components/manager/rewrite_rule.dart';
import 'package:proxypin/network/components/request_rewrite.dart';
import 'package:proxypin/network/channel/host_port.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/http/http_client.dart';
import 'package:proxypin/network/http/connection_pool.dart';
import 'package:proxypin/network/http/http_headers.dart';
import 'package:proxypin/network/mcp/mcp_automation_manager.dart';
import 'package:proxypin/network/mcp/mcp_event_automation.dart';
import 'package:proxypin/network/mcp/mcp_rule_engine.dart';
import 'package:proxypin/network/reverse/reverse_proxy.dart';
import 'package:proxypin/network/util/capture_body_limiter.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/network/util/proxy_helper.dart';
import 'package:proxypin/network/util/attribute_keys.dart';
import 'package:proxypin/network/util/uri.dart';
import 'package:proxypin/utils/ip.dart';

/// http请求处理器
class HttpProxyChannelHandler extends ChannelHandler<HttpRequest> {
  EventListener? listener;

  final List<Interceptor> interceptors;

  /// 本连接是否由反向代理监听端口接入。为 true 时，请求目标由路径规则决定，
  /// 而不是由客户端指定（见 [ReverseProxy.rewrite]）。
  final bool reverseProxy;

  HttpProxyChannelHandler({this.listener, required this.interceptors, this.reverseProxy = false});

  /// 本地合成的响应写回客户端。
  ///
  /// HTTP/2 客户端连接是多路复用的：写完这条流立刻 close() 会把同一连接上其它
  /// 正在进行的请求一起打断（h2 编码器已经给该流带上 END_STREAM，不需要关连接）；
  /// HTTP/1.1 才需要在写完后关闭，避免客户端继续复用一条没有上游的连接。
  Future<void> _writeLocalResponse(ChannelContext channelContext, Channel channel, HttpResponse resp) async {
    await channel.write(channelContext, resp);
    if (resp.protocolVersion != 'HTTP/2') {
      channel.close();
    }
  }

  @override
  Future<void> channelRead(ChannelContext channelContext, Channel channel, HttpRequest msg) async {
    //下载证书
    if (msg.uri == 'http://proxy.pin/ssl' || msg.requestUrl == 'http://127.0.0.1:${channel.socket.port}/ssl') {
      ProxyHelper.crtDownload(channelContext, channel, msg);
      return;
    }

    // 反向代理：先把请求目标改写成规则指定的上游，再走正常转发。
    // 必须放在下面「请求本服务」判断之前——否则 Host 指向本机监听端口时会被
    // 误判为「请求本服务」而短路。
    if (reverseProxy) {
      if (!ReverseProxy.rewrite(channelContext, msg)) {
        final body = utf8.encode('No reverse proxy rule matched: ${msg.path}');
        final resp = HttpResponse(
            HttpStatus.newStatus(502, 'Reverse proxy: no rule matched'),
            protocolVersion: msg.protocolVersion)
          ..request = msg
          ..body = body
          ..headers.contentType = 'text/plain; charset=utf-8'
          ..headers.contentLength = body.length;
        listener?.onResponse(channelContext, resp);
        await _writeLocalResponse(channelContext, channel, resp);
        return;
      }
    }

    //请求本服务
    if (((await localIps()).contains(msg.hostAndPort?.host) || '127.0.0.1' == msg.hostAndPort?.host) &&
        msg.hostAndPort?.port == channel.socket.port) {
      ProxyHelper.localRequest(channelContext, msg, channel, listener: listener);
      return;
    }

    //代理转发请求
    try {
      await forward(channelContext, channel, msg).catchError((error, trace) {
        exceptionCaught(channelContext, channel, error, trace: trace);
      });
    } catch (error, trace) {
      exceptionCaught(channelContext, channel, error, trace: trace);
    }
  }

  @override
  void exceptionCaught(ChannelContext channelContext, Channel channel, error, {StackTrace? trace}) {
    super.exceptionCaught(channelContext, channel, error, trace: trace);
    ProxyHelper.exceptionHandler(channelContext, channel, listener, channelContext.currentRequest, error);
    for (var interceptor in interceptors) {
      interceptor.onError(channelContext.currentRequest, error, trace);
    }
  }

  @override
  void channelInactive(ChannelContext channelContext, Channel channel) {
    if (identical(channel, channelContext.clientChannel)) {
      channelContext.clientInactive = true;
      // 重定向上游使用独立 context，不会出现在 serverChannel 中。
      channelContext.closeAuxiliaryChannels();
    }
    Channel? remoteChannel = channelContext.serverChannel;
    remoteChannel?.close();
    // log.d("[${channel.id}] close  ${channel.error}");
  }

  /// 转发请求
  Future<void> forward(ChannelContext channelContext, Channel channel, HttpRequest httpRequest) async {
    // log.d("[${channel.id}] ${httpRequest.methodLabel} ${httpRequest.requestUrl}");
    //获取远程连接
    Channel? remoteChannel;

    if (channel.error != null) {
      final tryRewriteHandler =
          await _tryHandleRewriteResponseOnConnectFailure(channelContext, channel, httpRequest, channel.error);
      if (!tryRewriteHandler) {
        ProxyHelper.exceptionHandler(channelContext, channel, listener, httpRequest, channel.error);
        return;
      }
    } else {
      try {
        remoteChannel = await _getRemoteChannel(channelContext, channel, httpRequest);
      } catch (error, stackTrace) {
        log.e("[${channel.id}] 连接异常 ${httpRequest.methodLabel} ${httpRequest.requestUrl}",
            error: error, stackTrace: stackTrace);
        if (httpRequest.method == HttpMethod.connect) {
          channel.error = error; //记录异常
          //https代理新建connect连接请求 返回ok 会继续发起正常请求 可以获取到请求内容
          await channel.write(
              channelContext,
              HttpResponse(HttpStatus.ok.reason('Connection established'),
                  protocolVersion: httpRequest.protocolVersion));
          return;
        } else {
          final tryRewriteHandler =
              await _tryHandleRewriteResponseOnConnectFailure(channelContext, channel, httpRequest, channel.error);
          if (!tryRewriteHandler) {
            rethrow;
          }
        }
      }
    }

    //实现抓包代理转发
    if (httpRequest.method != HttpMethod.connect) {
      // log.d(
      //     "[${channel.id}] streamId:${httpRequest.streamId ?? ''} ${httpRequest.protocolVersion}  ${httpRequest.methodLabel} ${httpRequest.requestUrl}");
      if (HostFilter.filter(httpRequest.hostAndPort?.host, path: httpRequest.pathAndQuery)) {
        // 走 channelContext：h2 stream 需要在这里登记/串行化（协议转换时还要
        // 等上一个 stream 的响应写完才放行下一个）。
        if (remoteChannel != null) await channelContext.writeForwardedRequest(remoteChannel, httpRequest);
        return;
      }

      HttpRequest? request = httpRequest;

      //拦截器
      for (var interceptor in interceptors) {
        try {
          request = await interceptor.onRequest(request!);
        } catch (e, s) {
          // 单个脚本/重写规则抛异常不能让整条请求挂掉（异常会冒到 dispatcher，
          // 直接关闭客户端连接，表现为「一开脚本所有请求都失败」）。
          log.e('请求拦截器执行失败: ${interceptor.runtimeType}', error: e, stackTrace: s);
          continue;
        }
        if (request == null) {
          listener?.onRequest(channel, httpRequest);
          channel.close();
          remoteChannel?.close();
          return;
        }
      }
      channelContext.currentRequest = request;

      listener?.onRequest(channel, request!);

      // 触发 MCP 事件自动化（HTTP 请求事件，按 URL 正则匹配）。
      // 未注册监听器时为空操作，不阻塞代理转发。
      try {
        McpEventAutomation().triggerHttpRequest(request!);
      } catch (e, s) {
        log.e('MCP triggerHttpRequest 失败', error: e, stackTrace: s);
      }

      // MCP 自动化任务与「拦截请求」动作共用同一份请求描述。
      // 以前两处各构造一次（含 headers.toMap() 全量复制），每条请求白付两倍开销。
      final reqMap = <String, dynamic>{
        // requestId 是「修改请求/响应」动作回查活对象的唯一凭据，之前漏传，
        // 导致 _modifyRequest/_modifyResponse 一进函数就 return，动作静默无效。
        'requestId': request!.requestId,
        'url': request.requestUrl,
        'method': request.methodLabel,
        'headers': request.headers.toMap(),
      };

      // 触发 MCP 自动化任务（onRequest 触发器，按 URL/方法/Header 条件匹配）。
      // 未注册任务时为空操作，不阻塞代理转发。
      try {
        unawaited(MCPAutomationManager().onRequest(reqMap).catchError((e, s) {
          log.e('MCP 自动化 onRequest 触发失败', error: e, stackTrace: s);
          // 必须返回与 Future 同类型的值：onRequest 是 Future<List<String>>，
          // handler 返回 void 会抛 Invalid argument(s) (onError)，
          // 异常就会逃出 catchError 并打断转发链路。
          return const <String>[];
        }));
      } catch (e, s) {
        log.e('MCP 自动化 onRequest 触发失败', error: e, stackTrace: s);
      }

      // MCP 自动化「拦截请求」动作：命中 onRequest 触发器 + blockRequest 动作的任务时，
      // 在真实发出请求前短路返回 403，不再转发。
      try {
        if (await MCPAutomationManager().shouldBlockRequest(reqMap)) {
          log.i('[MCP Automation] Blocked request by automation rule: ${request.requestUrl}');
          final blockResp = HttpResponse(HttpStatus.newStatus(403, 'Blocked by MCP Automation'),
              protocolVersion: request.protocolVersion)
            ..request = request;
          blockResp.headers.set('X-ProxyPin-MCP-Blocked', 'true');
          listener?.onResponse(channelContext, blockResp);
          await _writeLocalResponse(channelContext, channel, blockResp);
          remoteChannel?.close();
          return;
        }
      } catch (e, s) {
        log.e('MCP 自动化 blockRequest 检查失败', error: e, stackTrace: s);
      }

      for (var interceptor in interceptors) {
        HttpResponse? response;
        try {
          response = await interceptor.execute(request);
        } catch (e, s) {
          log.e('本地 mock 拦截器执行失败: ${interceptor.runtimeType}', error: e, stackTrace: s);
          continue;
        }
        if (response != null) {
          listener?.onResponse(channelContext, response);
          await _writeLocalResponse(channelContext, channel, response);
          // 上游连接在 forward 开头就建好了。本地 mock / 阻断短路时必须关掉：
          // Channel.close() 会先 cancel 读订阅，onDone 不再触发，channelInactive
          // 里的兜底也随之失效 → 每条被 mock 的请求都留一条无人回收的 socket。
          remoteChannel?.close();
          return;
        }
      }

      //重定向
      var uri = request.domainPath;
      String? redirectUrl = await (RequestRewriteInterceptor.instance)
          .getRedirectRule(uri, method: request.method);
      if (redirectUrl?.isNotEmpty == true) {
        await redirect(channelContext, channel, request, redirectUrl!);
        return;
      }

      //http1 直接请求  不需要携带域名
      if ((remoteChannel != null && !remoteChannel.useProxy) &&
          request.protocolVersion == HttpMessage.http1Version &&
          request.uri.startsWith(HostAndPort.httpScheme)) {
        final requestUri = request.requestUri!;
        request.uri = "${requestUri.path}${requestUri.hasQuery ? '?${requestUri.query}' : ''}";
      }
      if (remoteChannel != null) await channelContext.writeForwardedRequest(remoteChannel, request);
      // 转发完成后按「抓包内容上限」裁剪请求体（上游 #773）
      CaptureBodyLimiter.limit(request);
    }
  }

  Future<bool> _tryHandleRewriteResponseOnConnectFailure(
      ChannelContext channelContext, Channel clientChannel, HttpRequest request, dynamic error) async {
    final manager = await RequestRewriteManager.instance;
    final rewriteRule = manager.getRewriteRule(request.requestUrl, [RuleType.responseReplace, RuleType.responseUpdate],
        method: request.method);
    if (rewriteRule == null) {
      return false;
    }

    final message = error.toString();
    final body = utf8.encode(message);
    final response = HttpResponse(HttpStatus.newStatus(502, message), protocolVersion: request.protocolVersion)
      ..request = request
      ..body = body
      ..headers.contentType = 'text/plain'
      ..headers.contentLength = body.length;

    log.d(
        "[${clientChannel.id}] tryHandleRewriteResponseOnConnectFailure for ${request.requestUrl} with rule ${rewriteRule.url} error: $error");
    var proxyHandler = HttpResponseProxyHandler(clientChannel, interceptors, listener: listener);
    await proxyHandler.channelRead(channelContext, clientChannel, response);
    return true;
  }

  //重定向
  Future<void> redirect(
      ChannelContext channelContext, Channel channel, HttpRequest httpRequest, String redirectUrl) async {
    var proxyHandler = HttpResponseProxyHandler(channel, interceptors, listener: listener);

    var redirectUri = UriBuild.build(redirectUrl, params: httpRequest.queries.isEmpty ? null : httpRequest.queries);
    log.d("[${channel.id}] 重定向 $redirectUri");

    if (redirectUri.isScheme('https')) {
      httpRequest.uri = redirectUri.path + (redirectUri.hasQuery ? '?${redirectUri.query}' : '');
    } else {
      httpRequest.uri = redirectUri.toString();
    }
    httpRequest.headers.host = '${redirectUri.host}${redirectUri.hasPort ? ':${redirectUri.port}' : ''}';

    // 重定向目标可能是另一个 host，不能复用或覆盖原连接的 serverChannel：
    // 否则同一客户端后续发往原 host 的请求会被写到重定向通道（#1058）。
    final redirectContext = channelContext.createAuxiliaryContext(httpRequest);
    final h2Client = httpRequest.protocolVersion == 'HTTP/2' ||
        channelContext.clientChannel?.selectedProtocol == 'h2' ||
        channelContext.clientChannel?.selectedProtocol == 'h2-14';
    if (h2Client && channelContext.isHttp2Translation) {
      // 上游 h1 的翻译场景还没有真实 h2 SETTINGS 可转发；重定向绕过了
      // writeForwardedRequest 的常规前言流程，这里补上。主 context 的粘性
      // 标记保证同一连接只发送一次。h2 上游和 h2c 已有自己的初始 SETTINGS。
      await channelContext.sendTranslationServerPreface();
    }
    final Channel redirectChannel;
    try {
      redirectChannel = await HttpClients.connect(redirectUri, proxyHandler, redirectContext);
    } catch (error) {
      redirectContext.serverChannel?.close();
      rethrow;
    }
    if (channelContext.clientInactive || channel.isClosed) {
      redirectChannel.close();
      return;
    }

    channelContext.addAuxiliaryChannel(redirectChannel);
    redirectContext.putAttribute(channel.id, redirectChannel);
    redirectContext.putAttribute(redirectChannel.id, channel);
    redirectChannel.socket.done.whenComplete(() {
      channelContext.removeAuxiliaryChannel(redirectChannel);
    }).ignore();
    await redirectChannel.write(redirectContext, httpRequest);
  }

  /// 获取远程连接
  Future<Channel> _getRemoteChannel(
      ChannelContext channelContext, Channel clientChannel, HttpRequest httpRequest) async {
    //客户端连接 作为缓存
    Channel? remoteChannel = await channelContext.readyServerChannel;
    if (remoteChannel != null) {
      return remoteChannel;
    }

    var hostAndPort = httpRequest.hostAndPort ?? getHostAndPort(httpRequest);
    channelContext.host = hostAndPort;

    //远程转发
    HostAndPort? remote = channelContext.getAttribute(AttributeKeys.remote);
    //外部代理
    ProxyInfo? proxyInfo = channelContext.getAttribute(AttributeKeys.proxyInfo);

    if (remote != null || proxyInfo != null) {
      HostAndPort connectHost = remote ?? HostAndPort.host(proxyInfo!.host, proxyInfo.port!);
      final proxyChannel = await connectRemote(channelContext, clientChannel, connectHost);
      proxyChannel.useProxy = true;

      //代理建立完连接判断是否是https 需要发起connect请求
      if (httpRequest.method == HttpMethod.connect) {
        //proxy Authorization
        if (proxyInfo?.isAuthenticated == true) {
          String auth = base64Encode(utf8.encode("${proxyInfo?.username}:${proxyInfo?.password}"));
          httpRequest.headers.set(HttpHeaders.PROXY_AUTHORIZATION, 'Basic $auth');
        }

        await proxyChannel.write(channelContext, httpRequest);
      } else {
        if (clientChannel.isSsl) {
          await HttpClients.connectRequest(channelContext, hostAndPort, proxyChannel, proxyInfo: proxyInfo);
          await proxyChannel.secureSocket(channelContext,
              // h2 客户端也提供 http/1.1 兜底：h1-only 上游能显式选择，
              // 避免严苛 ALPN 配置的服务器直接握手失败。
              host: hostAndPort.host,
              supportedProtocols: httpRequest.protocolVersion == "HTTP/2" ? ["h2", "http/1.1"] : null);
        }
      }

      return proxyChannel;
    }

    HostAndPort remoteAddress = hostAndPort;

    final ProxyInfo? socksProxy = channelContext.getAttribute(AttributeKeys.socks5Proxy);
    if (socksProxy != null) {
      remoteAddress = hostAndPort.copyWith(host: socksProxy.host, port: socksProxy.port!);
    }

    for (var interceptor in interceptors) {
      remoteAddress = await interceptor.preConnect(remoteAddress);
    }

  /// 连上游时需要提议的 ALPN 协议列表。
  ///
  /// 客户端协商了 h2 时不能只给 ["h2"]：h1-only 服务器/中间盒会因为没有共同
  /// 协议直接握手失败（上游 v1.4.0 修复）。给 ["h2", "http/1.1"] 让上游显式
  /// 选择；客户端本身是 h1 时保持原样透传。
  List<String>? _upstreamAlpnProtocols(ChannelContext channelContext) {
    final clientProtocol = channelContext.clientChannel?.selectedProtocol;
    if (clientProtocol == null) return null;
    if (clientProtocol == 'h2' || clientProtocol == 'h2-14') {
      return const ['h2', 'http/1.1'];
    }
    return [clientProtocol];
  }

    final proxyChannel = await connectRemote(channelContext, clientChannel, remoteAddress);
    // 是否对上游做 TLS：反向代理必须看 target 的 scheme（旧实现只看
    // clientChannel.isSsl —— 明文反代到 https:// 上游会把明文 HTTP 打进 443，
    // TLS 反代到 http:// 上游又会强行握手，两种情况都必然失败）。
    // 正向代理保持原语义（CONNECT 目标不一定是 443，不能只看端口）。
    final bool needsTls = reverseProxy ? remoteAddress.isSsl() : clientChannel.isSsl;
    if (needsTls) {
      await proxyChannel.secureSocket(channelContext,
          host: hostAndPort.host,
          supportedProtocols: _upstreamAlpnProtocols(channelContext));
    }

    //https代理新建连接请求
    if (httpRequest.method == HttpMethod.connect) {
      await clientChannel.write(channelContext,
          HttpResponse(HttpStatus.ok.reason('Connection established'), protocolVersion: httpRequest.protocolVersion));
    }
    return proxyChannel;
  }

  /// 连接远程
  Future<Channel> connectRemote(ChannelContext channelContext, Channel clientChannel, HostAndPort connectHost) async {
    var proxyHandler = HttpResponseProxyHandler(clientChannel, interceptors, listener: listener);
    var proxyChannel = await channelContext.connectServerChannel(connectHost, proxyHandler);
    return proxyChannel;
  }
}

/// 顺序执行响应拦截器链：任一回调返回 null 即中断（表示停止处理），空列表为空操作。
///
/// 供 [HttpResponseProxyHandler] 的正常路径与 close-delimited 直通路径共用（上游 #956）。
Future<void> runResponseInterceptors(
    List<Interceptor> interceptors, HttpRequest request, HttpResponse response) async {
  if (interceptors.isEmpty) return;
  HttpResponse? r = response;
  for (var interceptor in interceptors) {
    try {
      r = await interceptor.onResponse(request, r!);
    } catch (e, s) {
      // 同请求方向：单个拦截器异常不应吞掉整条响应（此前会让客户端收不到任何数据）。
      logger.e('响应拦截器执行失败: ${interceptor.runtimeType}', error: e, stackTrace: s);
      continue;
    }
    if (r == null) break;
  }
}

/// http响应代理
class HttpResponseProxyHandler extends ChannelHandler<HttpResponse> {
  //客户端的连接
  final Channel clientChannel;

  EventListener? listener;
  final List<Interceptor> interceptors;

  HttpResponseProxyHandler(this.clientChannel, this.interceptors, {this.listener});

  /// 对“不支持解析”的响应（如 close-delimited、超大 body）补跑一次响应拦截器链，
  /// 使脚本/重写等的 onResponse 仍被触发（修复上游 #956）。空拦截器为空操作。
  Future<void> interceptUnsupportedResponse(HttpRequest request, HttpResponse response) =>
      runResponseInterceptors(interceptors, request, response);

  /// 上报性能统计（性能面板的请求量 / 成功率 / 平均耗时 / QPS 全依赖它）。
  ///
  /// 早先这些数字只由 [ConnectionPool.execute] 累加，而转发走的是自研网络层、
  /// execute() 从未被调用，面板因此长期显示 0。
  void _recordTraffic(HttpRequest? request, HttpResponse response) {
    try {
      final start = request?.requestTime;
      final elapsed = start == null ? 0 : response.responseTime.difference(start).inMilliseconds;
      ConnectionPool.instance.recordTraffic(elapsedMs: elapsed, statusCode: response.status.code);
    } catch (e) {
      log.w('record traffic failed', error: e);
    }
  }

  @override
  Future<void> channelRead(ChannelContext channelContext, Channel channel, HttpResponse msg) async {
    // h2 -> h1 协议转换：响应关联以串行化槽位为准（currentRequest 在并发 h2
    // stream 下可能已被覆盖而错配），并挂上原 h2 streamId 供编码回客户端。
    final pendingTranslated = channelContext.isHttp2Translation ? channelContext.pendingTranslatedRequest : null;
    if (pendingTranslated != null) {
      msg.request = pendingTranslated;
      msg.streamId = pendingTranslated.streamId;
      msg.requestId = pendingTranslated.requestId;
    }

    final finalResponse = msg.status.code < 100 || msg.status.code >= 200;
    try {
      final delivered = await _channelRead(channelContext, channel, msg);
      if (delivered && finalResponse && channelContext.parentContext != null) {
        channelContext.responseDelivered = true;
        // h2 stream 状态属于主连接 context；子 context 的解码清理不会触及它。
        final streamId = msg.streamId;
        if (streamId != null) channelContext.parentContext?.removeStream(streamId);
      }
    } finally {
      // 1xx（100 Continue / 103 Early Hints）之后还有最终响应，不能释放屏障。
      if (pendingTranslated != null && finalResponse) {
        channelContext.completeTranslatedResponse();
      }
      // 重定向上游是一次性的：最终响应写回客户端后关闭，避免长连接客户端
      // 每触发一次重定向就遗留一条空闲连接。SSE/WebSocket 会切换 dispatcher
      // handler，不能在此关闭，仍由各自的连接生命周期管理。
      if (finalResponse &&
          !msg.isWebSocket &&
          !msg.headers.contentType.toLowerCase().startsWith('text/event-stream') &&
          channelContext.parentContext != null &&
          identical(channel.dispatcher.handler, this) &&
          !channel.isClosed) {
        channelContext.parentContext?.removeAuxiliaryChannel(channel);
        channel.close();
      }
    }
  }

  /// 返回是否已把响应写回客户端。拦截器丢弃响应时返回 false。
  Future<bool> _channelRead(ChannelContext channelContext, Channel channel, HttpResponse msg) async {
    // 写回客户端时使用主连接 context（重定向的临时 context 里没有主连接的
    // h2 setting / stream 状态，直接用会让 h2 编码器拿不到客户端 SETTINGS）。
    final clientContext = channelContext.parentContext ?? channelContext;
    var request = msg.request ?? channelContext.currentRequest;
    request?.response = msg;
    _recordTraffic(request, msg);

    // 响应就绪后评估 MCP 规则引擎（此时 request/response 字段齐全，
    // 可匹配 URL、方法、状态码、耗时、大小等全部条件）。
    // 未注册规则时为空操作，不阻塞转发。
    if (request != null) {
      unawaited(McpRuleEngine().evaluate(request).catchError((e, s) {
        log.e('MCP 规则引擎评估失败', error: e, stackTrace: s);
      }));
      // 触发 MCP 自动化任务（onResponse 触发器，按 URL/状态码条件匹配）。
      // 未注册任务时为空操作，不阻塞转发。
      try {
        final respMap = <String, dynamic>{
          // 同 reqMap：modifyResponse 靠它回查活对象
          'requestId': request.requestId,
          'url': request.requestUrl,
          'statusCode': msg.status.code,
        };
        unawaited(MCPAutomationManager().onResponse(respMap).catchError((e, s) {
          log.e('MCP 自动化 onResponse 触发失败', error: e, stackTrace: s);
          return const <String>[];
        }));
      } catch (e, s) {
        log.e('MCP 自动化 onResponse 触发失败', error: e, stackTrace: s);
      }
    }

    //域名是否过滤
    if (HostFilter.filter(request?.hostAndPort?.host, path: request?.pathAndQuery) || request?.method == HttpMethod.connect) {
      await clientChannel.write(clientContext, msg);
      return true;
    }

    // log.i("[${clientChannel.id}] Response $msg");

    HttpResponse? response = msg;
    //请求上下文缺失（如 h2 响应早于请求关联）时直接透传，不走拦截器
    if (request == null) {
      listener?.onResponse(channelContext, msg);
      await clientChannel.write(clientContext, msg);
      return true;
    }
    //拦截器
    for (var interceptor in interceptors) {
      try {
        response = await interceptor.onResponse(request, response!);
      } catch (e, s) {
        // 单个脚本/规则异常不能让整条响应失败（异常冒到 dispatcher 会直接关连接，
        // 客户端什么都收不到）。这是主转发路径，#956 的 close-delimited 路径已单独兜底。
        log.e('响应拦截器执行失败: ${interceptor.runtimeType}', error: e, stackTrace: s);
        continue;
      }
      if (response == null) {
        // 拦截器返回 null = 丢弃这条响应（屏蔽响应 / 脚本拦下）。
        //
        // 以前这里只关上游通道：客户端既收不到响应也不会被断开，请求一直挂到
        // 自己的超时才失败；而且 channelContext.serverChannel 仍指向这条已关闭
        // 的通道，后续 keep-alive 请求会被写进死通道（整条连接变黑洞）。
        logger.d("[${clientChannel.id}] Interceptor returned null, stopping processing");
        listener?.onResponse(channelContext, msg);
        channelContext.serverChannel = null;
        channel.close();
        final isHttp2 = request.protocolVersion == 'HTTP/2';
        if (isHttp2) {
          // h2 不能整条关掉（其它流还在用），给这条流回一个响应收尾
          final dropped = HttpResponse(HttpStatus.newStatus(502, 'Response dropped by ProxyPin'),
              protocolVersion: 'HTTP/2')
            ..request = request;
          await clientChannel.write(clientContext, dropped);
        } else {
          clientChannel.close();
        }
        return false;
      }
    }

    // Ensure request is linked if not present
    response?.request ??= request;
    listener?.onResponse(channelContext, response!);
    //发送给客户端
    await clientChannel.write(clientContext, response!);
    // 转发完成后按「抓包内容上限」裁剪 body（上游 #773）
    CaptureBodyLimiter.limit(response);
    return true;
  }

  @override
  void channelInactive(ChannelContext channelContext, Channel channel) {
    channelContext.completeTranslatedResponse();
    final parent = channelContext.parentContext;
    if (parent != null) {
      parent.removeAuxiliaryChannel(channel);
      final client = channelContext.clientChannel;
      if (client != null && !client.isClosed && channelContext.responseDelivered) {
        // 最终响应已写回，临时上游随后关闭不能连带关闭仍健康的客户端连接。
        return;
      }
    }
    clientChannel.close();
  }

  @override
  void exceptionCaught(ChannelContext channelContext, Channel channel, error, {StackTrace? trace}) {
    super.exceptionCaught(channelContext, channel, error, trace: trace);
    for (var interceptor in interceptors) {
      try {
        interceptor.onError(channelContext.currentRequest, error, trace);
      } catch (e) {
        // 错误回调本身再抛异常会变成未捕获异步错误。
        log.w('拦截器 onError 回调失败: ${interceptor.runtimeType}', error: e);
      }
    }
  }
}
