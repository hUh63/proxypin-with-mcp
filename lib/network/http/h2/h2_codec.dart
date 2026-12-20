/*
 * Copyright 2023 the original author or authors.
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

import 'dart:math';
import 'dart:typed_data';
import 'dart:convert' show latin1;

import 'package:proxypin/network/channel/channel_context.dart';
import 'package:proxypin/network/channel/host_port.dart';
import 'package:proxypin/network/http/codec.dart';
import 'package:proxypin/network/http/h2/setting.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/http/http_headers.dart';
import 'package:proxypin/network/util/byte_buf.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/network/util/attribute_keys.dart';
import 'package:proxypin/network/http/sse.dart';
import 'package:proxypin/network/http/websocket.dart';

import '../../util/byte_utils.dart';
import 'frame.dart';
import 'hpack/hpack.dart';

/// http编解码
abstract class Http2Codec<T extends HttpMessage> implements Codec<T, T> {
  static const maxFrameSize = 16384;
  static const int largeBodyThreshold = 4 * 1024 * 1024; // 4MB

  static final List<int> connectionPrefacePRI = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".codeUnits;

  HPackDecoder decoder = HPackDecoder();

  final HPackEncoder _hpackEncoder = HPackEncoder();

  T createMessage(ChannelContext channelContext, FrameHeader frameHeader, Map<String, List<String>> headers);

  /// 已有消息后到达的 HEADERS 是否为 trailers。trailers 不含
  /// `:method`/`:path`（请求）或 `:status`（响应）等伪头部。
  bool isTrailerHeaders(Map<String, List<String>> headers);

  T? getMessage(ChannelContext channelContext, FrameHeader frameHeader);

  // Per-stream SSE decoder instances keyed by HTTP/2 stream id
  final Map<int, SseDecoder> sseDecoders = {};

  // 大 body stream IDs - 这些 stream 的 DATA 帧直接转发不累积
  final Set<int> _largeBodyStreamIds = {};

  // HEADERS 帧记录了 END_STREAM=1 但还没 END_HEADERS 的 stream。
  // CONTINUATION 完成时用来判定"其实没 body"，避免激活 streaming 让远端空等。
  final Set<int> _headerEndStreamPending = {};

  // 等待 CONTINUATION 的 header block（按 streamId）。
  //
  // HPACK 是有状态解码：一个 header block 被切成 HEADERS + N 个 CONTINUATION
  // 时，必须收齐再解。旧实现第一片就送进 decoder：截断落在字符串中间 → 越界
  // 抛异常关连接；恰好落在字段边界 → 「解出半份 + 动态表被写入」，随后续片又被
  // 当成**新的 block** 再解一次，动态表与对端永久错位（后续请求头全错）。
  final Map<int, BytesBuilder> _pendingHeaderBlocks = {};
  final Map<int, FrameHeader> _pendingHeaderFrames = {};
  final Map<int, List<int>> _pendingHeaderForward = {};

  // DATA 帧 body 累积器（按 streamId）。
  // 旧实现每来一帧就 `BytesBuilder..add(body)..add(data)` 再 `toBytes()`，
  // 「分片多、body 大」时每帧都要把已累积部分整体拷贝一次 → O(N²)。
  // 这里把 builder 挂在流上，只在 END_STREAM 时物化一次；
  // 流被 RST / 移除时清理，避免连接存活期内累积器泄漏。
  final Map<int, BytesBuilder> _bodyBuilders = {};

  @override
  DecoderResult<T> decode(ChannelContext channelContext, ByteBuf byteBuf, {bool resolveBody = true}) {
    DecoderResult<T> result = DecoderResult<T>();

    //Connection Preface PRI * HTTP/2.0
    if (this is Http2RequestDecoder && hasConnectionPrefacePrefix(byteBuf)) {
      if (byteBuf.readableBytes() < connectionPrefacePRI.length) {
        return DecoderResult<T>(isDone: false);
      }
      result.forward = byteBuf.readBytes(connectionPrefacePRI.length);
      // logger.d(
      //     "Connection Preface ${connectionPrefacePRI.length} ${String.fromCharCodes(result.forward!)} ${byteBuf.readableBytes()}");
      if (byteBuf.readableBytes() <= 0) {
        result.isDone = false;
        return result;
      }
    }

    List<int>? forward = result.forward == null ? null : List.of(result.forward!);

    while (byteBuf.isReadable()) {
      FrameHeader? frameHeader = FrameReader.readFrameHeader(byteBuf);
      // logger.d(
      //     "frameHeader streamId: ${frameHeader?.streamIdentifier} frame ${frameHeader?.type.name} ${frameHeader?.length} ${byteBuf.readableBytes()}");
      if (frameHeader == null) {
        result.forward = forward;
        result.isDone = false;
        return result;
      }

      // 帧长度上限保护：对端只要在帧头里声明一个巨大的 length 却不真的发数据，
      // 下面 _readFramePayload 就会一直返回 null，byteBuf 只进不出地涨到那个长度
      //（单帧最大 16MB，多条连接叠加足以吃穿内存）。
      // 我们自己在 SETTINGS 里声明的 maxFrameSize 是对端必须遵守的上限，
      // 这里留 64 倍余量，避免误杀不规范但无害的实现。
      final settingsMax = channelContext.setting?.maxFrameSize ?? maxFrameSize;
      final frameLimit = (settingsMax < maxFrameSize ? maxFrameSize : settingsMax) * 64;
      if (frameHeader.length > frameLimit) {
        throw FormatException('HTTP/2 frame too large: ${frameHeader.length} > $frameLimit');
      }

      List<int>? framePayload = FrameReader._readFramePayload(byteBuf, frameHeader.length);
      if (framePayload == null) {
        result.isDone = false;
        byteBuf.readerIndex -= FrameReader.headerLength;

        result.forward = forward;
        return result;
      }

      var parseResult = parseHttp2Packet(channelContext, frameHeader, framePayload);
      if (parseResult.forward != null) {
        forward ??= [];
        forward.addAll(parseResult.forward!);
      }

      if (parseResult.isDone) {
        parseResult.forward = forward;
        return parseResult;
      }
    }

    result.forward = forward;
    result.isDone = false;
    return result;
  }

  DecoderResult<T> parseHttp2Packet(ChannelContext channelContext, FrameHeader frameHeader, List<int> framePayload) {
    var result = DecoderResult<T>(isDone: false);

    // 客户端已 RST_STREAM 取消该流：忽略其后续任何帧（HEADERS/CONTINUATION/DATA）。
    // 否则残留 DATA 会因为取不到流上下文而被当成「HEADERS 未到」原样转发给上游，
    // 而该流在上游从未打开，属于协议违例；残留 HEADERS 还会重新打开一个已取消的流。
    if (this is Http2RequestDecoder &&
        frameHeader.streamIdentifier != 0 &&
        channelContext.isStreamCancelled(frameHeader.streamIdentifier)) {
      return result;
    }

    // logger.d(
    //     "[${channelContext.clientChannel?.id}] ${this is Http2RequestDecoder ? 'request' : 'response'} streamId:${frameHeader.streamIdentifier} ${frameHeader.type} endHeaders: ${frameHeader.hasEndHeadersFlag} "
    //     "endStream: ${frameHeader.hasEndStreamFlag} ${frameHeader.length}");
    //根据帧类型进行处理
    switch (frameHeader.type) {
      case FrameType.headers:
        //处理HEADERS帧（先只解 padding/priority，拿到 header block fragment）
        var parsedHeaders = _readHeadersFragment(frameHeader, ByteBuf(framePayload));
        if (!frameHeader.hasEndHeadersFlag && frameHeader.streamIdentifier != 0) {
          // 分片：先暂存，等 CONTINUATION 收齐再解（HPACK 必须整块解码）
          _pendingHeaderBlocks[frameHeader.streamIdentifier] =
              BytesBuilder(copy: false)..add(parsedHeaders.headerBlockFragment);
          _pendingHeaderFrames[frameHeader.streamIdentifier] = frameHeader;
          _pendingHeaderForward[frameHeader.streamIdentifier] =
              List<int>.from(frameHeader.encode())..addAll(framePayload);
          // 记录 END_STREAM，供 CONTINUATION 完成时判定「无 body」
          if (frameHeader.hasEndStreamFlag) {
            _headerEndStreamPending.add(frameHeader.streamIdentifier);
          }
          break;
        }

        final decoded = _decodeHeaderBlock(channelContext, frameHeader, parsedHeaders);
        // 不能直接 return：switch 之后还有「isDone 时把 message 挂到 result.data
        // 并清理响应流」的公共逻辑，提前返回会让请求永远不 emit（上游等到超时）。
        _afterHeaders(channelContext, frameHeader, parsedHeaders, result,
            List<int>.from(frameHeader.encode())..addAll(framePayload),
            message: decoded.message, isTrailers: decoded.isTrailers);
        break;
      case FrameType.continuation:
        //处理CONTINUATION帧
        final pendingBlock = _pendingHeaderBlocks[frameHeader.streamIdentifier];
        if (pendingBlock != null) {
          pendingBlock.add(framePayload);
          // header block 跨帧累积没有天然上限：对端可以无限发 CONTINUATION，
          // 让 BytesBuilder 一路涨到 OOM。超过 1MB 判定为协议错误（正常 header
          // 块远小于此，HTTP/2 的头压缩后通常只有几 KB）。
          if (pendingBlock.length > 1024 * 1024) {
            _pendingHeaderBlocks.remove(frameHeader.streamIdentifier);
            _pendingHeaderFrames.remove(frameHeader.streamIdentifier);
            _pendingHeaderForward.remove(frameHeader.streamIdentifier);
            throw FormatException(
                'HTTP/2 header block too large on stream ${frameHeader.streamIdentifier}');
          }
          _pendingHeaderForward[frameHeader.streamIdentifier]!
            ..addAll(frameHeader.encode())
            ..addAll(framePayload);
          if (!frameHeader.hasEndHeadersFlag) break;

          final originalFrame = _pendingHeaderFrames.remove(frameHeader.streamIdentifier)!;
          final forwarded = _pendingHeaderForward.remove(frameHeader.streamIdentifier)!;
          final block = pendingBlock.takeBytes();
          _pendingHeaderBlocks.remove(frameHeader.streamIdentifier);

          // 用原始 HEADERS 的 flags（END_STREAM 只在这里合法）重建帧头：
          // 去掉 PADDED(0x08)/PRIORITY(0x20)（fragment 里已剥离），补 END_HEADERS。
          final completedFrame = FrameHeader(block.length, FrameType.headers,
              (originalFrame.flags & ~0x28) | FrameHeader.flagsEndHeaders, originalFrame.streamIdentifier);
          final completedHeaders = HeadersFrame(completedFrame, 0, false, null, null, block);
          final decoded = _decodeHeaderBlock(channelContext, completedFrame, completedHeaders);
          _afterHeaders(channelContext, completedFrame, completedHeaders, result, forwarded,
              message: decoded.message, isTrailers: decoded.isTrailers);
          break;
        }

        // 没有待收的 header block：保持旧行为（原样转发）
        var message = getMessage(channelContext, frameHeader);
        if (message == null) {
          logger.e("CONTINUATION frame but no message found");
          result.forward = List.from(frameHeader.encode())..addAll(framePayload);
          return result;
        }
        message.packageSize = (message.packageSize ?? 0) + frameHeader.length;
        break;
      case FrameType.data:
        //处理DATA帧
        var message = getMessage(channelContext, frameHeader);
        if (message == null) {
          // 流上下文不存在（HEADERS 未到或已被 RST 清理）：无法解析，直接转发原始 DATA 帧
          result.forward = List.from(frameHeader.encode())..addAll(framePayload);
          break;
        }
        bool isSseResponse =
            message is HttpResponse && message.headers.contentType.toLowerCase().startsWith('text/event-stream');
        if (isSseResponse) {
          _handleSseDataFrame(channelContext, frameHeader, message, ByteBuf(framePayload));
          result.forward = List.from(frameHeader.encode())..addAll(framePayload);
          return result;
        }

        // 大 body stream 直接转发 DATA 帧，不累积 body
        if (_largeBodyStreamIds.contains(frameHeader.streamIdentifier)) {
          final bytes = List<int>.from(frameHeader.encode())..addAll(framePayload);
          if (!channelContext.bufferPendingHttp2StreamFrame(frameHeader.streamIdentifier, bytes)) {
            result.forward = bytes;
          }
          if (frameHeader.hasEndStreamFlag) {
            _largeBodyStreamIds.remove(frameHeader.streamIdentifier);
          }
          return result;
        }

        _handleDataFrame(channelContext, frameHeader, message, ByteBuf(framePayload),
            endStream: frameHeader.hasEndStreamFlag);
        result.isDone = frameHeader.hasEndStreamFlag;
        if (frameHeader.hasEndStreamFlag) {
          _largeBodyStreamIds.remove(frameHeader.streamIdentifier);
        }
        break;
      case FrameType.settings:
        if (this is Http2RequestDecoder &&
            frameHeader.hasAckFlag &&
            frameHeader.streamIdentifier == 0 &&
            frameHeader.length == 0 &&
            channelContext.consumeInitialHttp2SettingsAck()) {
          // 仅消费代理自己发出的初始SETTINGS的确认，不转交给尚未发送该帧的上游。
          return result;
        }
        SettingHandler.handleSettingsFrame(channelContext, frameHeader, ByteBuf(framePayload));
        result.forward = List.from(frameHeader.encode())..addAll(framePayload);
        return result;
      case FrameType.rstStream:
        // stream 中断：清理 streaming upload 标记，避免泄漏
        _headerEndStreamPending.remove(frameHeader.streamIdentifier);
        // 清理该流的 body 累积器，避免流被 RST 后累积器常驻（资源泄漏）
        _bodyBuilders.remove(frameHeader.streamIdentifier);
        // HEADERS 分片还没收完该流就被 RST_STREAM 时，下面三个 pending map 也要一起清，
        // 否则 streamId + 已累积的 header 块会永久残留（每中断一次泄漏一条）。
        _pendingHeaderBlocks.remove(frameHeader.streamIdentifier);
        _pendingHeaderFrames.remove(frameHeader.streamIdentifier);
        _pendingHeaderForward.remove(frameHeader.streamIdentifier);
        if (_largeBodyStreamIds.remove(frameHeader.streamIdentifier)) {
          logger.w("[${channelContext.clientChannel?.id}] h2 streaming stream:${frameHeader.streamIdentifier} reset");
        }
        if (this is Http2RequestDecoder && !channelContext.cancelHttp2Request(frameHeader.streamIdentifier)) {
          return result;
        }
        // 清理该流的请求/响应上下文，避免连接存活期内无响应流累积（资源泄漏）
        channelContext.removeStream(frameHeader.streamIdentifier);
        result.forward = List.from(frameHeader.encode())..addAll(framePayload);
        return result;
      case FrameType.goaway:
        // 畸形/被截断的 GOAWAY（载荷 < 8 字节）会让 readInt32 越界抛 RangeError，
        // 异常穿透后关闭整条连接；这种帧原样转发即可。
        if (frameHeader.length < 8) {
          result.forward = List.from(frameHeader.encode())..addAll(framePayload);
          return result;
        }
        var lastStreamId = readInt32(framePayload, 0);
        var errorCode = readInt32(framePayload, 4);
        var debugData = viewOrSublist(framePayload, 8, frameHeader.length - 8);
        final debugText = String.fromCharCodes(debugData);
        
        // HTTP/2 错误码分类处理
        String errorCategory;
        bool shouldRetry = false;
        bool shouldFallbackToHttp1 = false;
        switch (errorCode) {
          case 0: // NO_ERROR - 优雅关闭
            errorCategory = '优雅关闭';
            break;
          case 1: // PROTOCOL_ERROR
            errorCategory = '协议错误';
            shouldRetry = true;
            shouldFallbackToHttp1 = true; // 协议错误时降级到 HTTP/1.1
            break;
          case 2: // INTERNAL_ERROR
            errorCategory = '内部错误';
            shouldRetry = true;
            break;
          case 3: // FLOW_CONTROL_ERROR
            errorCategory = '流控错误';
            shouldFallbackToHttp1 = true; // 流控错误时降级
            break;
          case 4: // SETTINGS_TIMEOUT
            errorCategory = '设置超时';
            shouldRetry = true;
            break;
          case 5: // STREAM_CLOSED
            errorCategory = '流已关闭';
            break;
          case 6: // FRAME_SIZE_ERROR
            errorCategory = '帧大小错误';
            shouldFallbackToHttp1 = true;
            break;
          case 7: // REFUSED_STREAM
            errorCategory = '流被拒绝';
            shouldRetry = true;
            break;
          case 8: // CANCEL
            errorCategory = '已取消';
            break;
          case 9: // COMPRESSION_ERROR
            errorCategory = '压缩错误';
            shouldFallbackToHttp1 = true; // HPACK 压缩错误时降级
            break;
          case 10: // CONNECT_ERROR
            errorCategory = '连接错误';
            shouldRetry = true;
            break;
          case 11: // ENHANCE_YOUR_CALM
            errorCategory = '速率限制';
            shouldFallbackToHttp1 = true; // 速率限制时降级
            break;
          case 12: // INADEQUATE_SECURITY
            errorCategory = '安全不足';
            shouldFallbackToHttp1 = true; // TLS 版本不足时降级
            break;
          case 13: // HTTP_1_1_REQUIRED
            errorCategory = '需要 HTTP/1.1';
            shouldFallbackToHttp1 = true;
            break;
          default:
            errorCategory = '未知错误 ($errorCode)';
        }
        
        // 标记连接需要优雅降级或重连
        if (shouldFallbackToHttp1) {
          channelContext.putAttribute(AttributeKeys.h2FallbackToHttp1, true);
          logger.w('[${channelContext.clientChannel?.id}] HTTP/2 连接需要降级到 HTTP/1.1: $errorCategory');
        }
        
        // 注意：shouldRetry 场景暂不自动重连（重试需要重新建立连接，
        // 链路复杂且容易造成请求重复），仅记录日志，由上层按需处理。
        if (shouldRetry) {
          logger.i('[${channelContext.clientChannel?.id}] HTTP/2 GOAWAY 建议重试：$errorCategory');
        }
        
        logger.i(
            "[${channelContext.clientChannel?.id}] ${this is Http2RequestDecoder ? 'request' : 'response'} h2 goaway "
            "streamId: ${frameHeader.streamIdentifier} "
            "lastStreamId: $lastStreamId "
            "errorCode: $errorCode ($errorCategory) "
            "debugData: $debugText "
            "shouldRetry: $shouldRetry "
            "fallbackToHttp1: $shouldFallbackToHttp1");
        
        result.forward = List.from(frameHeader.encode())..addAll(framePayload);
        return result;
      default:
        //其他帧类型 原文转发
        result.forward = List.from(frameHeader.encode())..addAll(framePayload);
        return result;
    }

    if (result.isDone && frameHeader.streamIdentifier > 0) {
      result.data = getMessage(channelContext, frameHeader);
      result.data?.streamId = frameHeader.streamIdentifier;
      channelContext.currentRequest = channelContext.getStreamRequest(frameHeader.streamIdentifier);

      if (result.data is HttpResponse) {
        channelContext.removeStream(frameHeader.streamIdentifier);
      }
    }

    return result;
  }

  /// 尝试把当前 stream 标记为大 body streaming 上传。
  ///
  /// 前置条件（调用方保证）：headers 已收全（END_HEADERS=1），且客户端还会继续发 body。
  /// 满足 content-length 阈值时，填充 [result] 让 dispatcher 立即 emit request，
  /// 让 handler 建立远端连接、发送 headers；后续 DATA 帧由 forward 透传。
  bool _tryStartStreamingUpload(
      ChannelContext channelContext, FrameHeader frameHeader, HttpMessage? possibleMessage, DecoderResult<T> result) {
    if (this is! Http2RequestDecoder ||
        possibleMessage is! HttpRequest ||
        possibleMessage.contentLength <= largeBodyThreshold ||
        _largeBodyStreamIds.contains(frameHeader.streamIdentifier)) {
      return false;
    }

    _largeBodyStreamIds.add(frameHeader.streamIdentifier);
    possibleMessage.streamingBody = true;
    possibleMessage.streamId = frameHeader.streamIdentifier;
    logger.w(
        "[${channelContext.clientChannel?.id}] h2 streaming upload stream:${frameHeader.streamIdentifier} contentLength:${possibleMessage.contentLength}");
    result.data = possibleMessage as T;
    result.isDone = true;
    return true;
  }

  List<Header> encodeHeaders(T message);

  /// trailers 只能包含普通字段，不能带伪头部或连接级字段。
  List<Header> encodeTrailerHeaders(HttpHeaders trailers) {
    const forbidden = {'connection', 'proxy-connection', 'keep-alive', 'transfer-encoding', 'upgrade', 'host'};
    final headers = <Header>[];
    trailers.forEach((key, values) {
      final lower = key.toLowerCase();
      if (lower.startsWith(':') || forbidden.contains(lower)) return;
      for (var value in values) {
        headers.add(Header(latin1.encode(lower), _sanitizeHeaderValue(latin1.encode(value))));
      }
    });
    return headers;
  }

  @override
  Uint8List encode(ChannelContext channelContext, T data) {
    var bytesBuilder = BytesBuilder();

    // 只补发尾部 HEADERS（大 body 流式上传时初始 HEADERS 已经写过）
    if (data.encodeTrailersOnly) {
      data.encodeTrailersOnly = false;
      writeHeadersFrame(
        bytesBuilder,
        channelContext,
        data.streamId!,
        encodeTrailerHeaders(data.trailers ?? HttpHeaders()),
        endStream: true,
        isTrailers: true,
      );
      return bytesBuilder.takeBytes();
    }

    // 流式转发：body 由上层 forward 透传，encoder 只写 HEADERS 帧，
    // 且 endStream=false 保留 stream 让后续 DATA 帧进来。
    if (data.streamingBody) {
      var headers = encodeHeaders(data);
      logger.w("h2 streaming encode streamId:${data.streamId} headerCount:${headers.length}");
      writeHeadersFrame(bytesBuilder, channelContext, data.streamId!, headers, endStream: false);
      return bytesBuilder.takeBytes();
    }

    if (data.headers.getInt(HttpHeaders.CONTENT_LENGTH) != null) {
      data.headers.set(HttpHeaders.CONTENT_LENGTH.toLowerCase(), "${data.body?.length ?? 0}");
    }

    var emptyBody = data.body == null || data.body!.isEmpty;
    final hasTrailers = data.trailers != null && data.trailers!.entries.isNotEmpty;

    // 1xx 信息响应（100 Continue / 103 Early Hints）只是中间响应，之后还有最终响应，
    // HEADERS 不能带 END_STREAM（RFC 9110 §15.2）——否则客户端认为流已终结，
    // 同一 stream 上的最终响应帧就是协议错误（上游 v1.4.0 修复）。
    var interimResponse = data is HttpResponse && data.status.code >= 100 && data.status.code < 200;

    //headers
    var headers = encodeHeaders(data);

    // 有 trailers 时 stream 由最后的 trailing HEADERS 结束：初始 HEADERS
    // 和最后一个 DATA 都不能提前带 END_STREAM。
    writeHeadersFrame(bytesBuilder, channelContext, data.streamId!, headers,
        endStream: emptyBody && !interimResponse && !hasTrailers);

    //body
    if (!emptyBody) {
      // O(n²) -> O(n)：原实现每轮 `payload = payload.sublist(n)` 会复制剩余全部字节，
      // 大 body 切成 M 帧就是 M 次整体拷贝。改为先统一成 Uint8List（至多一次拷贝），
      // 之后用 `Uint8List.view` 零拷贝切片；_writeFrame 是同步消费（直接 add 进 builder），
      // 不会在调用后持有视图，因此安全。
      final rawBody = data.body!;
      final body = rawBody is Uint8List ? rawBody : Uint8List.fromList(rawBody);
      var offset = 0;
      while (body.length - offset > maxFrameSize) {
        final chunk = Uint8List.view(body.buffer, body.offsetInBytes + offset, maxFrameSize);
        _writeFrame(channelContext, bytesBuilder, FrameType.data, 0, data.streamId!, chunk);
        offset += maxFrameSize;
      }
      final tail = Uint8List.view(body.buffer, body.offsetInBytes + offset, body.length - offset);
      _writeFrame(channelContext, bytesBuilder, FrameType.data,
          hasTrailers ? 0 : FrameHeader.flagsEndStream, data.streamId!, tail);
    }

    if (hasTrailers) {
      writeHeadersFrame(
        bytesBuilder,
        channelContext,
        data.streamId!,
        encodeTrailerHeaders(data.trailers!),
        endStream: true,
        isTrailers: true,
      );
    }

    return bytesBuilder.takeBytes();
  }

  void writeHeadersFrame(
    BytesBuilder bytesBuilder,
    ChannelContext channelContext,
    int streamId,
    List<Header> headers, {
    StreamSetting? setting,
    bool endStream = true,
    bool isTrailers = false,
  }) {
    var fragment = _hpackEncoder.encode(headers);
    var maxSize = channelContext.setting?.maxFrameSize ?? maxFrameSize;

    if (fragment.length < maxSize) {
      int flags = FrameHeader.flagsEndHeaders;
      if (endStream) {
        flags |= FrameHeader.flagsEndStream;
      }
      _writeHeadersFrame(bytesBuilder, channelContext, flags, streamId, fragment);
    } else {
      // O(n²) -> O(n)：同上，用视图切片代替反复 sublist 复制。
      final rawFragment = fragment is Uint8List ? fragment : Uint8List.fromList(fragment);
      var fragOffset = 0;
      final firstChunk = Uint8List.view(rawFragment.buffer, rawFragment.offsetInBytes, maxSize);
      fragOffset = maxSize;
      // CONTINUATION 不能携带 END_STREAM；trailers 跨帧时把它放在首个 HEADERS 上。
      final initialFlags = (isTrailers && endStream) ? FrameHeader.flagsEndStream : 0;
      _writeHeadersFrame(bytesBuilder, channelContext, initialFlags, streamId, firstChunk);

      while (rawFragment.length - fragOffset > maxSize) {
        final chunk = Uint8List.view(rawFragment.buffer, rawFragment.offsetInBytes + fragOffset, maxSize);
        _writeFrame(channelContext, bytesBuilder, FrameType.continuation, 0, streamId, chunk);
        fragOffset += maxSize;
      }

      final lastFragment = Uint8List.view(
          rawFragment.buffer, rawFragment.offsetInBytes + fragOffset, rawFragment.length - fragOffset);
      _writeFrame(
          channelContext, bytesBuilder, FrameType.continuation, FrameHeader.flagsEndHeaders, streamId, lastFragment);

      if (endStream && !isTrailers) {
        //如果没有body，发送一个空的DATA帧（trailers 的 END_STREAM 在 trailing HEADERS 上）
        _writeFrame(channelContext, bytesBuilder, FrameType.data, FrameHeader.flagsEndStream, streamId, []);
      }
    }
  }

  void _writeHeadersFrame(
      BytesBuilder bytesBuilder, ChannelContext channelContext, int flags, int streamId, List<int> payload) {
    var streamPriority = channelContext.removeStreamDependency(streamId);
    if (streamPriority != null) {
      flags |= FrameHeader.flagsPriority;
      bool exclusive = streamPriority.exclusiveDependency;
      int streamDependency = streamPriority.streamDependency!;

      payload = [
        (exclusive ? 0x80 : 0) | (streamDependency & 0x7FFFFFFF) >> 24,
        (streamDependency & 0x00FF0000) >> 16,
        (streamDependency & 0x0000FF00) >> 8,
        (streamDependency & 0x000000FF),
        streamPriority.weight!,
        ...payload
      ];
    }

    // logger.d(
    //     "[${channelContext.clientChannel?.id}] ${this is Http2RequestDecoder ? 'request' : 'response'} _writeHeadersFrame streamId:$streamId  flags:$flags originFlags:${streamPriority?.header.flags} ${streamPriority} ${payload.length}");

    _writeFrame(channelContext, bytesBuilder, FrameType.headers, flags, streamId, payload);
  }

  void _writeFrame(ChannelContext channelContext, BytesBuilder bytesBuilder, FrameType type, int flags, int streamId,
      List<int> payload) {
    FrameHeader frameHeader = FrameHeader(payload.length, type, flags, streamId);
    // logger.d(
    //     "[${channelContext.clientChannel?.id}] ${this is Http2RequestDecoder ? 'request' : 'response'} _writeFrame streamId:${frameHeader.streamIdentifier}  ${frameHeader.type} flags:${frameHeader.flags} endHeaders: ${frameHeader.hasEndHeadersFlag} endStream: ${frameHeader.hasEndStreamFlag} ${payload.length}");

    bytesBuilder.add(frameHeader.encode());
    bytesBuilder.add(payload);
  }

  static bool hasConnectionPrefacePrefix(ByteBuf data) {
    if (!data.isReadable()) {
      return false;
    }
    for (int i = 0; i < min(data.readableBytes(), connectionPrefacePRI.length); i++) {
      if (data.get(data.readerIndex + i) != connectionPrefacePRI[i]) {
        return false;
      }
    }
    return true;
  }

  void _handleSseDataFrame(
      ChannelContext channelContext, FrameHeader frameHeader, HttpMessage message, ByteBuf payload) {
    //  DATA 帧格式
    int padLength = 0;
    if (frameHeader.hasPaddedFlag) {
      padLength = payload.readByte();
    }
    int dataLength = payload.readableBytes() - padLength;
    var data = payload.readBytes(dataLength);
    // Incremental SSE parsing: do not accumulate full body to avoid large memory usage
    final decoder = sseDecoders.putIfAbsent(frameHeader.streamIdentifier, () => SseDecoder());
    final frames = decoder.feed(Uint8List.fromList(data));
    for (final WebSocketFrame frame in frames) {
      frame.isFromClient = false; // server -> client
      message.addMessage(frame);
      channelContext.listener?.onMessage(channelContext.clientChannel!, message, frame);
      logger.d(
          '[${channelContext.clientChannel?.id}] h2 sse streamId:${frameHeader.streamIdentifier} frame ${frame.payloadLength} ${frame.payloadDataAsString}');
    }

    if (frameHeader.hasEndStreamFlag) {
      // 流结束时补齐最后一条没有空行结尾的事件，否则最后一条消息永久丢失。
      final tail = decoder.flush();
      for (final WebSocketFrame frame in tail) {
        frame.isFromClient = false; // server -> client
        message.addMessage(frame);
        channelContext.listener?.onMessage(channelContext.clientChannel!, message, frame);
      }
      sseDecoders.remove(frameHeader.streamIdentifier);
      channelContext.removeStream(frameHeader.streamIdentifier);
    }
  }

  DataFrame _handleDataFrame(ChannelContext channelContext, FrameHeader frameHeader, HttpMessage message,
      ByteBuf payload, {required bool endStream}) {
    //  DATA 帧格式
    int padLength = 0;
    if (frameHeader.hasPaddedFlag) {
      // 畸形帧：声明了 PADDED 但载荷里连 Pad Length 字节都没有。
      // 以前 readByte() 直接抛 RangeError → 整条连接被关掉。
      if (payload.readableBytes() < 1) {
        return DataFrame(frameHeader, 0, Uint8List(0));
      }
      padLength = payload.readByte();
    }

    //读取数据
    // padLength 大于剩余字节同样是畸形帧：以前会算出负数长度交给 readBytes，
    // 抛 RangeError 把连接带走。这里按「无数据」处理，帧仍由上层原样转发。
    int dataLength = payload.readableBytes() - padLength;
    if (dataLength < 0) dataLength = 0;
    var data = payload.readBytes(dataLength);

    // Regular body accumulation.
    // 累积改为「流上常驻 BytesBuilder」，仅在 END_STREAM 时物化一次，
    // 消除旧实现每帧 `toBytes()` 整体拷贝造成的 O(N²)（见 _bodyBuilders 注释）。
    final streamId = frameHeader.streamIdentifier;
    // 上限保护：没有 content-length 的流式 body（fetch ReadableStream / gRPC /
    // 自研协议）会走这里无界累积，直到 END_STREAM 才物化 —— 对端只要不结束，
    // 内存就线性增长到 OOM。超过 Codec.maxBodyLength 后只保留前 4MB 用于展示，
    // 其余字节仍由 decode 的 forward 原样转发给客户端/上游。
    const int maxBodyLength = Codec.maxBodyLength;
    var truncated = false;
    if (message.body == null) {
      // 首帧直接引用（零拷贝）；若还有后续帧则建累积器继续追加。
      if (data.length <= maxBodyLength) {
        message.body = data;
      } else {
        message.body = Uint8List.sublistView(data, 0, maxBodyLength);
        truncated = true;
      }
      if (!endStream) {
        _bodyBuilders[streamId] = BytesBuilder(copy: false)..add(message.body!);
      }
    } else {
      final builder = _bodyBuilders.putIfAbsent(streamId, () {
        final b = BytesBuilder(copy: false);
        b.add(message.body!);
        return b;
      });
      if (builder.length < maxBodyLength) {
        final room = maxBodyLength - builder.length;
        if (data.length <= room) {
          builder.add(data);
        } else {
          builder.add(Uint8List.sublistView(data, 0, room));
          truncated = true;
        }
      } else {
        truncated = true;
      }
      if (endStream) {
        message.body = builder.takeBytes();
        _bodyBuilders.remove(streamId);
      }
    }
    if (truncated) {
      logger.w('[h2] stream:$streamId body 超过 $maxBodyLength 字节，仅保留前缀用于展示');
    }
    message.packageSize = (message.packageSize ?? 0) + frameHeader.length;
    return DataFrame(frameHeader, padLength, data);
  }

  /// 只解析 padding / priority 并取出 header block fragment，不做 HPACK 解码。
  HeadersFrame _readHeadersFragment(FrameHeader frameHeader, ByteBuf payload) {
    //  HEADERS 帧格式
    int padLength = 0;
    //如果帧头部有PADDED标志位，则需要读取PADDED长度
    if (frameHeader.hasPaddedFlag) {
      if (payload.readableBytes() < 1) {
        throw const FormatException('Invalid HEADERS frame: missing Pad Length');
      }
      padLength = payload.readByte();
    }

    int? streamDependency;
    bool exclusiveDependency = false;
    int? weight;
    //如果帧头部有PRIORITY标志位，则需要读取优先级信息
    if (frameHeader.hasPriorityFlag) {
      if (payload.readableBytes() < 5) {
        throw Exception("Invalid PRIORITY frame: insufficient data");
      }

      // 读取依赖流 ID 和权重
      int dependency = payload.readInt();
      exclusiveDependency = (dependency & 0x80000000) != 0; // 检查最高位是否为 1
      streamDependency = dependency & 0x7FFFFFFF; // 获取低 31 位
      weight = payload.readByte(); // 读取权重

      // logger.d(
      //     "PRIORITY frame parsed: streamId:${frameHeader.streamIdentifier} streamDependency=$streamDependency, weight=$weight $exclusiveDependency");
    }

    var headerBlockLength = payload.length - payload.readerIndex - padLength;
    if (headerBlockLength < 0) {
      throw Exception("headerBlockLength < 0");
    }

    var blockFragment = payload.readBytes(headerBlockLength);
    return HeadersFrame(frameHeader, padLength, exclusiveDependency, streamDependency, weight, blockFragment);
  }

  /// 对完整的 header block 做 HPACK 解码并创建 message（会注册到 channelContext）。
  ///
  /// 已有消息后到达的 HEADERS 如果是 trailers（如 gRPC 的 grpc-status /
  /// grpc-message），只追加到 [HttpMessage.trailers]，不能再次 createMessage
  /// —— trailers 没有 `:status` / `:method` 伪头部，再创建会直接抛异常把整条
  /// 连接打挂（表现为 gRPC 请求一直 status 0）。
  ({T message, bool isTrailers}) _decodeHeaderBlock(
      ChannelContext channelContext, FrameHeader frameHeader, HeadersFrame headersFrame) {
    Map<String, List<String>> headers = _parseHeaders(channelContext, headersFrame.headerBlockFragment);

    final existing = getMessage(channelContext, frameHeader);
    if (existing != null && isTrailerHeaders(headers)) {
      final trailers = existing.trailers ??= HttpHeaders();
      headers.forEach((key, values) {
        if (!key.startsWith(":")) {
          trailers.addValues(key, values);
        }
      });
      existing.packageSize = (existing.packageSize ?? 0) + frameHeader.length;
      return (message: existing, isTrailers: true);
    }

    T message = createMessage(channelContext, frameHeader, headers);

    headers.forEach((key, values) {
      if (!key.startsWith(":")) {
        message.headers.addValues(key, values);
      }
    });

    message.streamId = frameHeader.streamIdentifier;
    message.packageSize = frameHeader.length;
    return (message: message, isTrailers: false);
  }

  /// HEADERS（完整或分片收齐后）的统一后续处理：END_STREAM 判定、SSE 特例、
  /// 大 body 流式上传激活，以及原样转发。
  void _afterHeaders(ChannelContext channelContext, FrameHeader frameHeader,
      HeadersFrame headersFrame, DecoderResult<T> result, List<int> forwarded,
      {required T message, required bool isTrailers}) {
    result.isDone = frameHeader.hasEndStreamFlag && frameHeader.hasEndHeadersFlag;
    // 请求体是否还会以 DATA 帧到达（翻译模式据此决定 h1 侧是否用 chunked 定界）
    if (this is Http2RequestDecoder) {
      channelContext.pendingHttp2RequestBody = !frameHeader.hasEndStreamFlag;
    }
    if (headersFrame.streamDependency != null) {
      headersFrame.headerBlockFragment = [];
      channelContext.put(frameHeader.streamIdentifier, headersFrame);
    }

    if (frameHeader.hasEndHeadersFlag) {
      _headerEndStreamPending.remove(frameHeader.streamIdentifier);
    }

    if (isTrailers) {
      if (this is Http2RequestDecoder) {
        final streamId = frameHeader.streamIdentifier;
        if (_largeBodyStreamIds.remove(streamId)) {
          // 大 body 流式上传：初始 HEADERS 与 DATA 已经直传，只补发 trailing HEADERS
          message.encodeTrailersOnly = true;
          result.isDone = true;
        }
      }
      return;
    }

    //handle special case for SSE
    var possibleMessage = message;
    if (possibleMessage is HttpResponse &&
        possibleMessage.headers.contentType.toLowerCase().startsWith('text/event-stream')) {
      result.forward = forwarded;
      result.data = possibleMessage;
      var currentRequest = channelContext.getStreamRequest(frameHeader.streamIdentifier);
      currentRequest?.response = possibleMessage;
      possibleMessage.request ??= channelContext.currentRequest;
      channelContext.listener?.onResponse(channelContext, possibleMessage);
      return;
    }

    // 大 body 请求：HEADERS 收全就 emit request（body=null），让 handler 立即建立
    // 远端连接、发送 headers；后续 DATA 帧由 forward 透传。
    if (frameHeader.hasEndHeadersFlag &&
        !frameHeader.hasEndStreamFlag &&
        _tryStartStreamingUpload(channelContext, frameHeader, possibleMessage, result)) {
      return;
    }
  }

  Map<String, List<String>> _parseHeaders(ChannelContext channelContext, List<int> payload) {
    if (channelContext.setting != null) {
      decoder.updateMaxReceivingHeaderTableSize(channelContext.setting!.headTableSize);
    }

    // Decode the headers
    List<Header> headers = decoder.decode(payload);

    // Convert the headers to a map
    Map<String, List<String>> headerMap = {};
    for (Header header in headers) {
      final name = header.nameString;
      final value = header.valueString;
      headerMap[name] ??= [];
      headerMap[name]!.add(value);
    }

    return headerMap;
  }

  /// 清洗 h2 header 值：剥离 NUL/CR/LF（RFC 9113 禁止），避免 header injection
  /// 或 upstream 解析错误。请求与响应的编码共用同一实现。
  ///
  /// 注意：这里必须是实例方法——Dart 的 static 成员不被子类继承，
  /// 写成 static 的话两个子类里都无法直接调用（只能通过基类名限定）。
  Uint8List _sanitizeHeaderValue(Uint8List bytes) {
    for (final b in bytes) {
      if (b == 0x00 || b == 0x0A || b == 0x0D) {
        // 有非法字节才走 copy 路径
        return Uint8List.fromList(bytes.where((c) => c != 0x00 && c != 0x0A && c != 0x0D).toList());
      }
    }
    return bytes;
  }
}

class Http2RequestDecoder extends Http2Codec<HttpRequest> {
  @override
  bool isTrailerHeaders(Map<String, List<String>> headers) {
    return !headers.containsKey(':method') && !headers.containsKey(':path');
  }

  @override
  HttpRequest createMessage(ChannelContext channelContext, FrameHeader frameHeader, Map<String, List<String>> headers) {
    // 防御：畸形/恶意帧可能缺少伪头，抛受控异常交由上层降级处理，避免空指针崩溃
    final methodValues = headers[":method"];
    final pathValues = headers[":path"];
    if (methodValues == null || methodValues.isEmpty || pathValues == null || pathValues.isEmpty) {
      throw FormatException('Invalid HTTP/2 request headers, missing :method or :path pseudo-header: $headers');
    }

    HttpMethod httpMethod = HttpMethod.valueOf(methodValues.first);

    var httpRequest = HttpRequest(httpMethod, pathValues.first,
        protocolVersion: headers[":version"]?.firstOrNull ?? "HTTP/2",
        rawMethod: httpMethod == HttpMethod.unknown ? methodValues.first : null);

    String? authority = headers[":authority"]?.firstOrNull;
    String? scheme = headers[":scheme"]?.firstOrNull;

    if (authority == null || scheme == null) {
      logger.e("Invalid HTTP/2 request headers: $headers");
    } else {
      // 解析 authority，提取主机和端口
      String host = authority;
      int port = (scheme == 'https' ? 443 : 80);

      if (authority.startsWith("[")) {
        int closeBracketIndex = authority.indexOf(']');
        if (closeBracketIndex != -1) {
          host = authority.substring(0, closeBracketIndex + 1);
          if (authority.length > closeBracketIndex + 1 && authority[closeBracketIndex + 1] == ':') {
            port = int.tryParse(authority.substring(closeBracketIndex + 2)) ?? port;
          }
        }
      } else {
        int lastColonIndex = authority.lastIndexOf(':');
        if (lastColonIndex != -1) {
          var p = int.tryParse(authority.substring(lastColonIndex + 1));
          if (p != null) {
            host = authority.substring(0, lastColonIndex);
            port = p;
          }
        }
      }
      httpRequest.hostAndPort = HostAndPort("$scheme://", host, port);
    }

    var old = channelContext.putStreamRequest(frameHeader.streamIdentifier, httpRequest);
    assert(old == null, "old request is not null");
    return httpRequest;
  }

  @override
  HttpRequest? getMessage(ChannelContext channelContext, FrameHeader frameHeader) {
    return channelContext.getStreamRequest(frameHeader.streamIdentifier);
  }

  @override
  List<Header> encodeHeaders(HttpRequest message) {
    var headers = <Header>[];
    var uri = message.requestUri!;
    headers.add(Header.ascii(":method", message.methodLabel));
    headers.add(Header.ascii(":scheme", uri.scheme));
    // 上游 #871：:authority 优先沿用客户端原始 Host 头——MITM 场景下它才是权威值。
    // 直接用 uri.host 重建会丢掉非默认端口（upstream 可能据此路由/校验而返回 403）。
    final hostHeader = message.headers.get('host');
    final authority = (hostHeader != null && hostHeader.trim().isNotEmpty)
        ? hostHeader.trim()
        : ((uri.hasPort && uri.port != 443 && uri.port != 80) ? '${uri.host}:${uri.port}' : uri.host);
    headers.add(Header.ascii(":authority", authority));
    headers.add(Header.ascii(":path", message.uri));

    // h2 禁止的 hop-by-hop headers (RFC 7540 §8.1.2.2)：
    // Cloudflare 等严格 upstream 收到会直接返回 400。
    const forbidden = {'connection', 'proxy-connection', 'keep-alive', 'transfer-encoding', 'upgrade', 'host'};

    message.headers.forEach((key, values) {
      final lower = key.toLowerCase();
      if (forbidden.contains(lower)) return;
      if (lower == 'te') {
        // RFC 9113 §8.2.2：HTTP/2 里 te 只允许 "trailers" 这一个值，
        // 其它值一律不得发送；严格 upstream（如 Google 前端）会直接拒绝该请求（上游 #871）。
        if (!values.any((v) => v.trim().toLowerCase() == 'trailers')) {
          return;
        }
        headers.add(Header.ascii('te', 'trailers'));
        return;
      }
      for (var value in values) {
        // 用 latin1 编码：h2 header value 是 opaque bytes，Cookie 或
        // Content-Disposition 里可能出现非 ASCII 字符，用 ascii.encode 会抛异常。
        // 但要剥离 NUL/CR/LF（h2 禁止），避免 header injection 或 upstream 解析错误。
        final valueBytes = _sanitizeHeaderValue(latin1.encode(value));
        headers.add(Header(latin1.encode(lower), valueBytes));
      }
    });
    return headers;
  }
}

class Http2ResponseDecoder extends Http2Codec<HttpResponse> {
  @override
  bool isTrailerHeaders(Map<String, List<String>> headers) {
    return !headers.containsKey(':status');
  }

  @override
  HttpResponse createMessage(
      ChannelContext channelContext, FrameHeader frameHeader, Map<String, List<String>> headers) {
    // 防御：畸形帧缺少 :status 伪头时抛受控异常，避免空指针崩溃
    final statusValues = headers[':status'];
    if (statusValues == null || statusValues.isEmpty) {
      throw FormatException('Invalid HTTP/2 response headers, missing :status pseudo-header: $headers');
    }
    var httpResponse = HttpResponse(HttpStatus.valueOf(int.tryParse(statusValues.first.trim()) ?? 0),
        protocolVersion: headers[":version"]?.firstOrNull ?? 'HTTP/2');
    final requestId = channelContext.getStreamRequest(frameHeader.streamIdentifier)?.requestId;
    if (requestId != null) {
      httpResponse.requestId = requestId;
    }
    channelContext.putStreamResponse(frameHeader.streamIdentifier, httpResponse);
    return httpResponse;
  }

  @override
  HttpResponse? getMessage(ChannelContext channelContext, FrameHeader frameHeader) {
    return channelContext.getStreamResponse(frameHeader.streamIdentifier);
  }

  @override
  List<Header> encodeHeaders(HttpResponse message) {
    var headers = <Header>[];
    headers.add(Header.ascii(":status", message.status.code.toString()));

    // 上游 #871：HTTP/2 要求 header 名全小写（RFC 9113 §8.2.1），
    // 且不得出现连接相关的 hop-by-hop 头；下发大写/连接头会被严格客户端判为协议错误。
    const forbidden = {'connection', 'proxy-connection', 'keep-alive', 'transfer-encoding', 'upgrade'};

    message.headers.forEach((key, values) {
      final lower = key.toLowerCase();
      if (forbidden.contains(lower)) return;
      for (var value in values) {
        headers.add(Header(latin1.encode(lower), _sanitizeHeaderValue(latin1.encode(value))));
      }
    });
    return headers;
  }
}

class FrameReader {
  static int headerLength = 9;

  static List<int>? _readFramePayload(ByteBuf data, int length) {
    if (data.readableBytes() < length) {
      return null;
    }

    var readBytes = data.readBytes(length);
    data.clearRead();
    return readBytes;
  }

  static FrameHeader? readFrameHeader(ByteBuf data) {
    if (data.readableBytes() < headerLength) {
      return null;
    }

    int length = data.read() << 16 | data.read() << 8 | data.read();
    // RFC 9113 §4.1：未知帧类型必须忽略并继续。旧实现把类型字节当数组下标，
    // 遇到 ALTSVC / ORIGIN / PRIORITY_UPDATE / GREASE（CDN 常态化发送）会抛
    // RangeError，异常穿透 decode 后直接关闭整条连接。
    final int typeByte = data.read();
    final FrameType type =
        typeByte < FrameType.values.length ? FrameType.values[typeByte] : FrameType.unknown;
    int flags = data.read();
    int streamIdentifier = data.readInt();

    return FrameHeader(length, type, flags, streamIdentifier);
  }
}
