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

import 'dart:convert';
import 'dart:io' show zlib;
import 'dart:isolate';

import 'package:proxypin/network/channel/host_port.dart';
import 'package:proxypin/network/http/content_type.dart';
import 'package:proxypin/network/http/websocket.dart';
import 'package:proxypin/network/util/compress.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/network/util/process_info.dart';
import 'package:proxypin/network/util/random.dart';
import 'package:proxypin/network/util/stream_decode.dart';

import 'http_headers.dart';

///定义HTTP消息的接口，为HttpRequest和HttpResponse提供公共属性。
///@author WangHongEn
abstract class HttpMessage {
  /// HTTP/1.1
  static const String http1Version = "HTTP/1.1";

  ///内容类型
  static final Map<String, ContentType> contentTypes = {
    "javascript": ContentType.js,
    "text/css": ContentType.css,
    "font-woff": ContentType.font,
    "text/html": ContentType.html,
    "application/xhtml+xml": ContentType.html,
    "+xml": ContentType.xml,
    "application/xml": ContentType.xml,
    "text/xml": ContentType.xml,
    "text/plain": ContentType.text,
    "application/x-www-form-urlencoded": ContentType.formUrl,
    "form-data": ContentType.formData,
    "image": ContentType.image,
    "video": ContentType.video,
    "application/json": ContentType.json,
    "text/event-stream": ContentType.sse,
  };

  String protocolVersion;

  final HttpHeaders headers = HttpHeaders();

  /// HTTP/2 尾随头部（如 gRPC 的 grpc-status / grpc-message）。
  /// 没有 trailers 时为 null；与初始 [headers] 分开保存，避免污染响应头。
  HttpHeaders? trailers;

  int get contentLength => headers.contentLength;

  String? get requestUrl;

  //报文大小
  int? packageSize;

  List<int>? _body;
  String? _bodyString;

  String? remoteHost;
  int? remotePort;

  String requestId = (DateTime.now().millisecondsSinceEpoch).toRadixString(36) + RandomUtil.randomString(8); //请求id
  int? streamId; // http2 streamId

  /// 大 body 流式转发模式：为 true 时 encoder 只输出 headers，
  /// body 字节由上层通过 raw / forward 透传，避免累积到内存。
  bool streamingBody = false;

  /// 抓包内容上限（上游 #773）：body 超过用户设定上限时，只保留前 N 字节
  /// （压缩体整体释放）用于列表展示，减少长时抓包的内存驻留。
  /// 裁剪发生在**代理转发完成之后**，不影响转发完整性。
  bool bodyTruncated = false;

  /// 裁剪前的原始 body 长度（[bodyTruncated] 为 true 时有效）
  int? originalBodyLength;

  /// [body] 已经是解码后的明文（不再需要按 Content-Encoding 解压）。
  ///
  /// 抓包内容上限裁剪压缩体时，会本地解压出前 N 字节保存（直接截断压缩流会
  /// 让正文彻底不可读），此时响应头里的 gzip/br 已经「用过了」，后续解码路径
  /// 必须跳过解压，否则会解压失败退化成乱码。
  bool bodyDecoded = false;

  /// 响应体读取完成的时间（用于计算「接收」阶段耗时，仅响应会设置）。
  DateTime? completeTime;

  /// 只读预览解码是否因达到上限而截断（上游 #456）：
  /// 经 [bodyPreview] / [decodeBodyStringBounded] 解码大压缩体时置位，供界面提示。
  bool bodyDecodeTruncated = false;

  /// 内部转发标记：本次只编码 trailing HEADERS，不重发初始头和 body。
  /// 用于已经以 [streamingBody] 发出初始 HEADERS 的请求。
  bool encodeTrailersOnly = false;

  HttpMessage(this.protocolVersion);

  //json序列化
  factory HttpMessage.fromJson(Map<String, dynamic> json) {
    if (json["_class"] == "HttpRequest") {
      return HttpRequest.fromJson(json);
    }

    return HttpResponse.fromJson(json);
  }

  Map<String, dynamic> toJson();

  /// 是否是websocket协议
  bool get isWebSocket => headers.get("Upgrade") == 'websocket';

  ContentType get contentType => contentTypes.entries
      .firstWhere((element) => headers.contentType.contains(element.key),
          orElse: () => const MapEntry("unknown", ContentType.http))
      .value;

  List<int>? get body => _body;

  set body(List<int>? body) {
    _body = body;
    _bodyString = null;
  }

  /// 释放消息体占用的内存
  ///
  /// 上游 #899：请求从抓包列表移除后，Dart 并不会立刻回收这些字节数据，
  /// 长时间抓包会持续堆积。这里提供显式释放入口，由列表清理逻辑调用。
  void releaseBody() {
    _body = null;
    _bodyString = null;
    // 帧序列同样挂在消息上（WS/SSE 单条连接最多 2 万帧），不一起清掉的话
    // 列表清理后这些帧仍在内存里（上游 #899）。
    if (messages.isNotEmpty) messages.clear();
    trailers = null;
    bodyDecodeTruncated = false;
  }

  ///获取消息体编码
  String? get charset {
    var contentType = headers.contentType;
    if (contentType.isEmpty) {
      return 'utf-8';
    }

    MediaType? mediaType = MediaType.valueOf(contentType);
    if (mediaType == null) {
      return 'utf-8';
    }
    final declared = mediaType.charset;
    if (declared != null && declared.isNotEmpty) {
      return declared;
    }
    // 未声明 charset：HTTP 规范默认 ISO-8859-1，但现实互联网上的 text/* 几乎
    // 都是 UTF-8。按 latin1 解 UTF-8 中文必然乱码；反过来按 UTF-8 解 latin1
    // 只是个别字符异常（allowMalformed 不会抛）。所以统一按 UTF-8 处理，
    // 真正的 GBK 由 decodeBytesToText 的探测分支兜底。
    return 'utf-8';
  }

  ///获取消息
  ///
  /// 不再硬编码 utf-8：旧实现固定传 `charset: 'utf-8'`，把响应头已声明的
  /// charset（GBK/GB2312/Big5 等）直接忽略，中文老站点在列表/详情里全是乱码。
  String get bodyAsString {
    return getBodyString();
  }

  String getBodyString({String? charset}) {
    if (body == null || body?.isEmpty == true) {
      return "";
    }

    // 调用方显式指定了非 UTF-8 编码时不能走缓存——缓存里存的是默认编码的
    // 解码结果，直接返回会让「切换编码」看起来完全没生效。
    final bool isDefaultCharset = charset == null || charset == 'utf-8' || charset == 'utf8';
    if (_bodyString != null && isDefaultCharset) {
      return _bodyString!;
    }

    charset ??= this.charset;
    try {
      List<int> rawBody = body!;

      if (!bodyDecoded) {
        // 用 contains 而不是严格相等：`Content-Encoding: gzip, br` 这类多重编码、
        // 以及非标准的 `x-gzip` 以前全部匹配不上 → 直接把压缩字节当文本展示。
        final ce = headers.contentEncoding ?? '';
        if (ce.contains('gzip')) {
          rawBody = gzipDecode(body!);
        } else if (ce.contains('br')) {
          rawBody = brDecode(body!);
        } else if (ce.contains('deflate')) {
          rawBody = zlibDecode(body!);
        }
      }

      final result = decodeBytesToText(rawBody, charset);

      // 性能：缓存默认（UTF-8）解码结果，避免每次调用重复解压/解码大响应体
      if (isDefaultCharset && _bodyString == null) {
        _bodyString = result;
      }
      return result;
    } catch (e) {
      return String.fromCharCodes(body!);
    }
  }

  Future<String> decodeBodyString() async {
    if (body == null || body?.isEmpty == true) {
      return "";
    }

    if (_bodyString != null) {
      return _bodyString!;
    }

    List<int> rawBody = body!;
    if (!bodyDecoded && headers.contentEncoding == 'zstd') {
      rawBody = await zstdDecode(body!) ?? [];
      // 解压后的内容不保证是合法 UTF-8（GBK 页面、二进制附件），
      // 这里没有外层 try/catch，直接 utf8.decode 会抛到 UI / 脚本层。
      _bodyString = decodeBytesToText(rawBody, charset);
      return _bodyString!;
    }

    return getBodyString();
  }

  /// 只读预览：**有界**解码（同步；与 [bodyAsString] 一样不处理 zstd）。
  ///
  /// 最多解出 `maxBytes`（默认 [StreamDecoder.limitBytes]），达到上限立即停止，
  /// 避免大压缩体一次性解压把内存撑爆（上游 #456）。
  /// 需要完整内容的场景（脚本改写、重写规则、代码导出）请继续用 [decodeBodyString]。
  String get bodyPreview => getBodyStringBounded();

  /// 见 [bodyPreview]。可指定字符集与上限。
  String getBodyStringBounded({String? charset, int? maxBytes}) {
    if (body == null || body?.isEmpty == true) return '';
    // 已经全量解过一次，直接复用（那时内存早已付出，无需再解）
    if (_bodyString != null) return _bodyString!;

    charset ??= this.charset;
    final result = StreamDecoder.decode(body!, bodyDecoded ? '' : (headers.contentEncoding ?? ''),
        maxBytes: maxBytes);
    bodyDecodeTruncated = result.truncated || result.skipped;
    return decodeBytesToText(result.bytes, charset);
  }

  /// 只读预览：**有界**解码（异步，含 zstd）。语义同 [decodeBodyString]，
  /// 但不会因为解压出巨大内容而 OOM（上游 #456）。
  Future<String> decodeBodyStringBounded({int? maxBytes}) async {
    if (body == null || body?.isEmpty == true) return '';
    if (_bodyString != null) return _bodyString!;

    final result = await StreamDecoder.decodeAsync(body!, bodyDecoded ? '' : (headers.contentEncoding ?? ''),
        maxBytes: maxBytes);
    bodyDecodeTruncated = result.truncated || result.skipped;
    return decodeBytesToText(result.bytes, charset);
  }

  Future<List<int>?> decodeBodyBytes() async {
    final bytes = body;
    if (bytes == null || bytes.isEmpty) return bytes;
    final encoding = headers.contentEncoding;
    if (encoding == null || encoding.isEmpty || encoding == 'identity') return bytes;

    final decoded = encoding == 'zstd' ? await zstdDecode(bytes) : await _decodeBodyInIsolate(bytes, encoding);
    return identical(decoded, bytes) ? null : decoded;
  }

  static Future<List<int>?> _decodeBodyInIsolate(List<int> bytes, String encoding) => Isolate.run(() {
        return switch (encoding) {
          'gzip' => gzipDecode(bytes),
          'br' => brDecode(bytes),
          'deflate' => _decodeDeflate(bytes),
          _ => null,
        };
      });

  static List<int> _decodeDeflate(List<int> bytes) {
    try {
      return zlib.decode(bytes);
    } on FormatException {
      return zlibDecode(bytes);
    }
  }

  List<String> get cookies => headers.cookies;

  List<WebSocketFrame> messages = [];

  /// 单条连接保留的消息帧上限；超出后丢弃最旧的帧，避免长连接
  /// (WebSocket / SSE / MQTT) 长时间抓包导致内存无限增长。
  static const int maxMessages = 20000;

  /// 追加一帧并维持 [messages] 不超过 [maxMessages]。
  void addMessage(WebSocketFrame frame) {
    messages.add(frame);
    if (messages.length > maxMessages) {
      // 只删一条的话，到达上限后每来一帧都要搬动 20000 个元素（O(n)）；高频 WS
      // 连接（每秒几百帧）会持续占满主 isolate。一次裁到 90%，把搬移均摊掉。
      final keep = (maxMessages * 0.9).floor();
      messages.removeRange(0, messages.length - keep);
    }
  }

  /// SSE / WebSocket 的帧不在 [body] 里，这里按行拼出可读文本（上游 v1.4.0）。
  String? get messagesText {
    if (messages.isEmpty || (!isWebSocket && contentType != ContentType.sse)) return null;
    return messages.map((e) => e.payloadDataAsString).join('\n');
  }
}

///HTTP请求。
class HttpRequest extends HttpMessage {
  String _uri;
  HttpMethod method;

  /// [method] 为 [HttpMethod.unknown] 时的原始方法名（如 `PROPPATCH`）。
  /// 编码转发、展示、导出都必须用它，否则请求行会变成 `UNKNOWN`。
  String? rawMethod;

  /// 展示与编码使用的请求方法名。
  String get methodLabel => rawMethod ?? method.name;

  HostAndPort? hostAndPort;
  DateTime requestTime = DateTime.now(); //请求时间
  HttpResponse? response;
  Map<String, dynamic> attributes = {};

  /// 建立服务端连接耗时（毫秒，TCP，含 DNS 解析——Dart 的 Socket.connect 二者合一）。
  /// 仅在「本次请求触发了新建连接」时由网络层写入。
  int? connectTimeMs;

  /// TLS 握手耗时（毫秒），同上前提。
  int? tlsTimeMs;

  /// 是否复用了已有的服务端连接（复用则没有 connect/tls 耗时）。
  bool connectionReused = false;
  ProcessInfo? processInfo;

  String get uri => _uri;

  set uri(String uri) {
    _uri = uri;
    _requestUri = null;
  }

  HttpRequest(this.method, this._uri, {String protocolVersion = "HTTP/1.1", this.rawMethod}) : super(protocolVersion);

  /// 释放该请求及其响应占用的字节数据（上游 #899）
  ///
  /// 仅在请求已从抓包列表移除、界面不再展示它时调用，避免内存长期堆积。
  void release() {
    releaseBody();
    response?.releaseBody();
    // 脚本上下文/会话可能挂着大块数据，请求已从列表移除就不再需要。
    attributes.remove('scriptContext');
  }

  String? remoteDomain() {
    if (protocolVersion == 'MQTT') {
      final target = Uri.tryParse(uri);
      return target == null ? null : 'mqtts://${target.host}:${target.port}';
    }
    if (hostAndPort == null && HostAndPort.startsWithScheme(uri)) {
      try {
        var uri = Uri.parse(this.uri);
        return '${uri.scheme}://${uri.host}${uri.hasPort ? ':${uri.port}' : ''}';
      } catch (e) {
        return null;
      }
    }

    return hostAndPort?.domain;
  }

  @override
  String get requestUrl {
    if (protocolVersion == 'MQTT') return uri;
    if (HostAndPort.startsWithScheme(uri)) {
      return uri;
    }

    if (method == HttpMethod.connect) {
      return "${hostAndPort?.scheme ?? 'http://'}$uri";
    }

    return '${remoteDomain()}$uri';
  }

  /// 请求的uri
  Uri? _requestUri;

  Uri? get requestUri {
    try {
      _requestUri ??= Uri.parse(requestUrl);
      return _requestUri;
    } catch (e) {
      logger.w('parse uri error $requestUrl  ${hostAndPort?.scheme} ${hostAndPort?.host}: $e');
      return null;
    }
  }

  ///域名+路径
  String get domainPath => '${remoteDomain()}$path';

  /// 请求的path
  String get path => requestUri?.path ?? '';

  /// path and query
  String get pathAndQuery => '${requestUri?.path}${requestUri?.hasQuery == true ? '?${requestUri?.query}' : ''}';

  Map<String, String> get queries => requestUri?.queryParameters ?? {};

  /// GraphQL operationName，懒解析并缓存
  String? get graphqlOperationName {
    _parseGraphql();
    return attributes['_graphqlOperationName'] as String?;
  }

  /// GraphQL 操作类型：query / mutation / subscription，懒解析并缓存
  String? get graphqlOperationType {
    _parseGraphql();
    return attributes['_graphqlOperationType'] as String?;
  }

  /// 解析 GraphQL 请求体，提取 operationName 与操作类型，结果缓存到 attributes
  void _parseGraphql() {
    if (attributes.containsKey('_graphqlOperationName')) {
      return;
    }

    String? name;
    String? type;
    try {
      if (body != null && body!.isNotEmpty) {
        // 兼容 application/json、application/graphql、application/graphql+json 等
        var isGraphqlContentType = contentType == ContentType.json || headers.contentType.contains('graphql');
        if (isGraphqlContentType) {
          var bodyStr = bodyAsString;
          if (bodyStr.startsWith('{')) {
            var json = jsonDecode(bodyStr);
            if (json is Map) {
              if (json['operationName'] is String && (json['operationName'] as String).isNotEmpty) {
                name = json['operationName'] as String;
              }
              if (json['query'] is String) {
                type = _parseGraphqlOperationType(json['query'] as String);
              }
            }
          }
        }
      }
    } catch (_) {}

    attributes['_graphqlOperationName'] = name;
    attributes['_graphqlOperationType'] = type;
  }

  /// 从 GraphQL query 文本判断操作类型；匿名简写 `{ ... }` 视为 query
  static String? _parseGraphqlOperationType(String query) {
    var trimmed = query.trimLeft();
    var match = RegExp(r'^(query|mutation|subscription)\b').firstMatch(trimmed);
    if (match != null) {
      return match.group(1);
    }
    if (trimmed.startsWith('{')) {
      return 'query';
    }
    return null;
  }

  ///获取消息体编码
  @override
  String? get charset {
    return super.charset ?? 'utf-8';
  }

  /// WebSocket / SSE 的完整帧序列：客户端帧（[messages]）与服务端帧（[response]?.messages）。
  ///
  /// 实时抓包时两个方向分别挂在 request 与 response 上（见 WebSocketChannelHandler）；
  /// 导出 HAR / zip、历史会话、统计都必须用这份合并视图——只看 [messages] 会丢掉
  /// 服务端方向的所有帧（上游 #1065）。
  List<WebSocketFrame> get allMessages {
    final serverFrames = response?.messages;
    if (messages.isEmpty) return serverFrames ?? const <WebSocketFrame>[];
    if (serverFrames == null || serverFrames.isEmpty) return messages;
    return <WebSocketFrame>[...messages, ...serverFrames]..sort((a, b) => a.time.compareTo(b.time));
  }

  ///复制请求
  HttpRequest copy({String? uri}) {
    // 非标准方法（rawMethod）必须跟着复制，否则重放/另存时请求行会变成 UNKNOWN。
    var request = HttpRequest(method, uri ?? this.uri,
        protocolVersion: protocolVersion, rawMethod: rawMethod);
    request.headers.addAll(headers);
    if (uri != null && !uri.startsWith('/')) {
      request.hostAndPort = HostAndPort.of(uri);
    }
    request.hostAndPort ??= hostAndPort;
    request.streamId = streamId;
    request.body = body;
    request.messages = messages;
    if (trailers != null) request.trailers = HttpHeaders()..addAll(trailers);
    return request;
  }

  @override
  Map<String, dynamic> toJson() {
    return {
      '_class': 'HttpRequest',
      '_id': requestId,
      'uri': requestUrl,
      'method': method.name,
      'methodRaw': rawMethod,
      'bodyDecoded': bodyDecoded ? true : null,
      'protocolVersion': protocolVersion,
      'packageSize': packageSize,
      'headers': headers.toJson(),
      if (trailers != null) 'trailers': trailers!.toJson(),
      'body': body == null ? null : String.fromCharCodes(body!),
      'requestTime': requestTime.millisecondsSinceEpoch,
      'messages': messages.map((e) => e.toJson()).toList(),
    };
  }

  factory HttpRequest.fromJson(Map<String, dynamic> json) {
    final methodName = json['method']?.toString() ?? 'GET';
    final parsedMethod = HttpMethod.valueOf(methodName);
    var request = HttpRequest(parsedMethod, json['uri'],
        protocolVersion: json['protocolVersion'] ?? "HTTP/1.1");
    // 非标准方法：优先取持久化的原文，其次退回 json['method'] 本身。
    request.rawMethod = json['methodRaw']?.toString() ?? (parsedMethod == HttpMethod.unknown ? methodName : null);

    request.requestId = json['_id'] ?? request.requestId;
    request.headers.addAll(HttpHeaders.fromJson(json['headers']));
    if (json['trailers'] is Map) {
      request.trailers = HttpHeaders.fromJson(Map<String, dynamic>.from(json['trailers']));
    }
    request.body = json['body']?.toString().codeUnits;
    if (json['requestTime'] != null) {
      request.requestTime = DateTime.fromMillisecondsSinceEpoch(json['requestTime']);
    }

    if (json['messages'] is List) {
      request.messages = (json['messages'] as List)
          .whereType<Map>()
          .map((e) => WebSocketFrame.fromJson(Map<String, dynamic>.from(e)))
          .toList();
    }
    request.packageSize = json['packageSize'];
    request.bodyDecoded = json['bodyDecoded'] == true;
    return request;
  }

  @override
  String toString() {
    return 'HttpRequest{version: $protocolVersion, uri: $uri, method: $methodLabel, headers: $headers, contentLength: $contentLength, bodyLength: ${body?.length}}';
  }
}

///HTTP响应。
class HttpResponse extends HttpMessage {
  HttpStatus status;
  DateTime responseTime = DateTime.now();
  HttpRequest? request;
  String? _requestUrl;

  @override
  String? get requestUrl => request?.requestUrl ?? _requestUrl;

  HttpResponse(this.status, {String protocolVersion = "HTTP/1.1"}) : super(protocolVersion);

  /// 复制响应
  HttpResponse copy() {
    var response = HttpResponse(status, protocolVersion: protocolVersion);
    response.headers.addAll(headers);
    if (trailers != null) response.trailers = HttpHeaders()..addAll(trailers);
    response.body = body;
    response.request = request;
    response.messages = messages;
    return response;
  }

  String costTime() {
    if (request == null) {
      return '';
    }
    var cost = responseTime.difference(request!.requestTime).inMilliseconds;
    if (cost > 1000) {
      return '${(cost / 1000).toStringAsFixed(2)}s';
    }
    return '${cost}ms';
  }

  //json序列化
  factory HttpResponse.fromJson(Map<String, dynamic> json) {
    var httpResponse = HttpResponse(HttpStatus(json['status']['code'], json['status']['reasonPhrase']),
        protocolVersion: json['protocolVersion'])
      ..headers.addAll(HttpHeaders.fromJson(json['headers']))
      ..body = json['body']?.toString().codeUnits;
    if (json['trailers'] is Map) {
      httpResponse.trailers = HttpHeaders.fromJson(Map<String, dynamic>.from(json['trailers']));
    }
    if (json['responseTime'] != null) {
      httpResponse.responseTime = DateTime.fromMillisecondsSinceEpoch(json['responseTime']);
    }
    if (json['messages'] is List) {
      httpResponse.messages = (json['messages'] as List)
          .where((e) => e is Map)
          .map((e) => WebSocketFrame.fromJson(Map<String, dynamic>.from(e)))
          .toList();
    }
    httpResponse.packageSize = json['packageSize'];
    httpResponse.bodyDecoded = json['bodyDecoded'] == true;
    httpResponse._requestUrl = json['requestUrl'];
    return httpResponse;
  }

  @override
  Map<String, dynamic> toJson() {
    return {
      '_class': 'HttpResponse',
      'requestUrl': request?.requestUrl ?? _requestUrl,
      'protocolVersion': protocolVersion,
      'packageSize': packageSize,
      'status': {
        'code': status.code,
        'reasonPhrase': status.reasonPhrase,
      },
      'headers': headers.toJson(),
      if (trailers != null) 'trailers': trailers!.toJson(),
      'body': body == null ? null : String.fromCharCodes(body!),
      'responseTime': responseTime.millisecondsSinceEpoch,
      'bodyDecoded': bodyDecoded ? true : null,
      'messages': messages.map((e) => e.toJson()).toList(),
    };
  }

  @override
  String toString() {
    return 'HttpResponse{status: ${status.code}, protocolVersion: $protocolVersion headers: $headers, contentLength: $contentLength, bodyLength: ${body?.length}}';
  }
}

///HTTP请求方法。
enum HttpMethod {
  mqtt("MQTT"),
  get("GET"),
  post("POST"),
  put("PUT"),
  patch("PATCH"),
  delete("DELETE"),
  options("OPTIONS"),
  head("HEAD"),
  trace("TRACE"),
  connect("CONNECT"),
  propfind("PROPFIND"),
  report("REPORT"),

  /// 不在枚举内的自定义/扩展方法（WebDAV 的 MKCOL/COPY/MOVE/PROPPATCH/LOCK、
  /// 企业内网的 QUERY/PURGE 等）。原始方法名保存在 [HttpRequest.rawMethod]。
  unknown("UNKNOWN"),
  ;

  final String name;

  const HttpMethod(this.name);

  /// 解析请求方法。
  ///
  /// 以前遇到非枚举方法（WebDAV 的 MKCOL/COPY/PROPPATCH、企业内网的 QUERY/PURGE…）
  /// 会抛 StateError：解码路径上一条这样的请求就会关掉整条连接，客户端看到 RST；
  /// 历史/收藏/HAR 里带这种方法的记录还会让整批加载失败。
  /// 现在统一返回 [unknown]，由调用方把原始名记到 [HttpRequest.rawMethod]。
  static HttpMethod valueOf(String name) {
    final upper = name.toUpperCase();
    for (final method in values) {
      if (method.name == upper) return method;
    }
    return HttpMethod.unknown;
  }

  static List<HttpMethod> methods() {
    return values
        .where((method) =>
            method != HttpMethod.propfind &&
            method != HttpMethod.report &&
            method != HttpMethod.mqtt &&
            method != HttpMethod.unknown)
        .toList();
  }
}

///HTTP响应状态。
class HttpStatus {
  /// 200 OK
  static final HttpStatus ok = newStatus(200, "OK");

  /// 400 Bad Request
  static final HttpStatus badRequest = newStatus(400, "Bad Request");

  /// 401 Unauthorized
  static final HttpStatus unauthorized = newStatus(401, "Unauthorized");

  /// 403 Forbidden
  static final HttpStatus forbidden = newStatus(403, "Forbidden");

  /// 404 Not Found
  static final HttpStatus notFound = newStatus(404, "Not Found");

  /// 500 Internal Server Error
  static final HttpStatus internalServerError = newStatus(500, "Internal Server Error");

  /// 502 Bad Gateway
  static final HttpStatus badGateway = newStatus(502, "Bad Gateway");

  /// 503 Service Unavailable
  static final HttpStatus serviceUnavailable = newStatus(503, "Service Unavailable");

  /// 504 Gateway Timeout
  static final HttpStatus gatewayTimeout = newStatus(504, "Gateway Timeout");

  static HttpStatus newStatus(int statusCode, String? reasonPhrase) {
    if (reasonPhrase == null) {
      return HttpStatus.valueOf(statusCode);
    }

    return HttpStatus(statusCode, reasonPhrase);
  }

  static HttpStatus valueOf(int code) {
    switch (code) {
      case 200:
        return ok;
      case 400:
        return badRequest;
      case 401:
        return unauthorized;
      case 403:
        return forbidden;
      case 404:
        return notFound;
      case 500:
        return internalServerError;
      case 502:
        return badGateway;
      case 503:
        return serviceUnavailable;
      case 504:
        return gatewayTimeout;
    }
    return HttpStatus(code, "");
  }

  final int code;
  String reasonPhrase;

  HttpStatus reason(String reasonPhrase) {
    this.reasonPhrase = reasonPhrase;
    return this;
  }

  HttpStatus(this.code, this.reasonPhrase);

  bool isSuccessful() {
    return code >= 200 && code < 300;
  }

  @override
  String toString() {
    return '$code  $reasonPhrase';
  }
}
