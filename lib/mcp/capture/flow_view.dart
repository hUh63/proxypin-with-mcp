/*
 * Copyright 2026 Hongen Wang All rights reserved.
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
import 'dart:typed_data';

import 'package:proxypin/mcp/capture/sensitive_data.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/http/websocket.dart';
import 'package:proxypin/network/util/crypto.dart';
import 'package:proxypin/utils/text_stats.dart' show utf8LengthOf;

/// 抓包数据的精简序列化层 —— MCP 与未来内嵌 AI 的唯一数据出口。
///
/// 统一负责：
///  - 列表只给元数据（零 body）；
///  - body 默认预览、按需分页、服务端硬上限；
///  - 二进制只描述（mime/size/sha256），绝不内联原文或 base64；
///  - 默认脱敏 Authorization/Cookie 等敏感头。
///
/// @author wanghongen
class FlowView {
  /// body 预览默认字节数
  static const int defaultPreviewBytes = 8 * 1024;

  /// 单次 body 分页硬上限
  static const int maxBodySliceBytes = 64 * 1024;

  /// 走「有界解码」的窗口上限：窗口超过它就退回完整解码（此时必然是用户在翻大 body 尾部）
  static const int _maxBoundedDecodeBytes = 512 * 1024;

  /// 小 body 的整条解码缓存（text + UTF-8 字节）。Expando 不阻止 GC：
  /// message 被 FlowStore 淘汰后缓存自然回收。
  static const int _sliceCacheMaxBody = 2 * 1024 * 1024;
  /// 校验位除了长度还要带 body 的对象指纹与「是否已解码」标记：同一条 flow 的
  /// body 可以被改写/重放换成等长的另一份，只比长度会读到上一次的文本。
  static final Expando<_DecodedBody> _sliceCache = Expando('FlowView.bodySlice');

  /// WebSocket 帧最多返回条数
  static const int maxWsFrames = 200;

  /// WebSocket 帧文本总量上限
  static const int maxWsPayloadBytes = 1024 * 1024;

  /// include_binary 时，单次响应内联的二进制帧原始字节总上限（base64 前），
  /// 与文本预算独立，最新帧优先分配，防止大帧撑爆 MCP 响应。
  static const int maxWsBinaryBytes = 64 * 1024;


  /// 快捷分享来源设备名；老客户端没带设备名时给 '?'（界面/模型都能理解）
  static String _shareDeviceName(HttpRequest request) {
    final name = request.attributes['shareDevice']?.toString().trim();
    return (name == null || name.isEmpty) ? '?' : name;
  }

  /// 列表项元数据（不含 headers/body）
  static Map<String, dynamic> summary(HttpRequest request) {
    var response = request.response;
    var durationMs = response == null
        ? -1
        : response.responseTime.difference(request.requestTime).inMilliseconds;
    return {
      'id': request.requestId,
      'method': request.methodLabel,
      'url': request.requestUrl,
      'host': request.requestUri?.host ?? request.remoteDomain() ?? '',
      'path': request.pathAndQuery,
      'status': response?.status.code ?? 0,
      'requestMime': _mime(request),
      'responseMime': _mime(response),
      'requestSize': request.body?.length ?? 0,
      'responseSize': response?.body?.length ?? 0,
      'durationMs': durationMs,
      'time': request.requestTime.toUtc().toIso8601String(),
      'websocket': request.isWebSocket || (response?.isWebSocket ?? false),
      // 快捷分享（手机协同）进来的流量标明来源设备，本机流量不带这个键（省 token）
      if (request.attributes['quickShare'] == true)
        'sourceDevice': _shareDeviceName(request),
      // 来自投在隐藏虚拟屏上的 App（用户用虚拟屏跑的那个应用）
      if (request.attributes['virtualDisplay'] == true) 'virtualDisplay': true,
    };
  }

  /// 单条详情：完整（脱敏后）头 + query + 请求/响应 body 预览
  static Future<Map<String, dynamic>> detail(HttpRequest request,
      {bool redact = true, int previewBytes = defaultPreviewBytes}) async {
    var response = request.response;
    return {
      'id': request.requestId,
      'method': request.methodLabel,
      'url': request.requestUrl,
      'httpVersion': request.protocolVersion,
      'time': request.requestTime.toUtc().toIso8601String(),
      if (request.attributes['quickShare'] == true)
        'sourceDevice': _shareDeviceName(request),
      if (request.attributes['virtualDisplay'] == true) 'virtualDisplay': true,
      'durationMs': response == null
          ? -1
          : response.responseTime.difference(request.requestTime).inMilliseconds,
      'request': {
        'headers': _headers(request, redact),
        'query': request.queries,
        'mimeType': _mime(request),
        'body': await _bodyPreview(request, previewBytes),
      },
      'response': response == null
          ? null
          : {
              'status': response.status.code,
              'statusText': response.status.reasonPhrase,
              'httpVersion': response.protocolVersion,
              'headers': _headers(response, redact),
              'mimeType': _mime(response),
              'body': await _bodyPreview(response, previewBytes),
            },
      if (request.isWebSocket || (response?.isWebSocket ?? false))
        // 客户端帧在 request.messages、服务端帧在 response.messages，统计必须用完整合并视图（#1065）
        'websocket': {'frameCount': request.allMessages.length},
    };
  }

  /// body 分页切片。二进制只返回描述信息。
  static Future<Map<String, dynamic>> bodySlice(HttpMessage? message,
      {int offset = 0, int limit = defaultPreviewBytes}) async {
    if (message == null) {
      return {'available': false, 'reason': 'message not available'};
    }
    offset = offset < 0 ? 0 : offset;
    limit = limit.clamp(1, maxBodySliceBytes).toInt();

    var mime = _mime(message);
    if (isBinary(message)) {
      return {
        'available': true,
        'binary': true,
        'mimeType': mime,
        'size': message.body?.length ?? 0,
        'sha256': _sha256(message.body),
      };
    }

    // 小 body（≤2MB）走「整条缓存」：一条响应被逐页翻（也可能是 detail 的
    // 预览 + 几次 get_flow_body）时，只解压/UTF-8 编码一次，后续翻页 O(1)。
    // 缓存挂在 message 上（Expando），message 被 FlowStore 淘汰后随对象回收，
    // 不会拖住内存。
    final rawLen = message.body?.length ?? 0;
    if (rawLen <= _sliceCacheMaxBody) {
      final bytes = await _cachedBytes(message);
      return _sliceOf(message, mime, bytes, offset, limit);
    }

    // 大 body 只解出 offset+limit 这一小段（bounded）：此前每次都把完整 body 解压
    // + 全量 UTF-8 编码 + 再复制一份字节，几十 MB 的响应翻几页就有几十 MB 抖动。
    final window = offset + limit;
    var full = window <= _maxBoundedDecodeBytes
        ? await message.decodeBodyStringBounded(maxBytes: window)
        : await message.decodeBodyString();
    var bytes = utf8.encode(full);
    return _sliceOf(message, mime, bytes, offset, limit);
  }

  /// 整条解码文本（小 body 走缓存）。body 搜索用它 —— 同一会话里做多次不同关键词
  /// 的搜索时，同一条 flow 只解压/转码一次。
  ///
  /// 超过 [maxBytes] 时返回 null，表示「太大，别整条解」，由调用方决定放弃搜索。
  static Future<String?> decodedText(HttpMessage message,
      {int maxBytes = _sliceCacheMaxBody}) async {
    final rawLen = message.body?.length ?? 0;
    if (rawLen > maxBytes) return null;
    await _cachedBytes(message);
    return _sliceCache[message]?.text ?? '';
  }

  /// 取整条 body 的 UTF-8 字节（缓存；校验 body 对象指纹与 bodyDecoded 标记）。
  static Future<Uint8List> _cachedBytes(HttpMessage message) async {
    final rawBody = message.body;
    final rawLen = rawBody?.length ?? 0;
    final bid = rawBody == null ? 0 : identityHashCode(rawBody);
    final decoded = message.bodyDecoded;
    var cached = _sliceCache[message];
    if (cached == null ||
        cached.len != rawLen ||
        cached.bid != bid ||
        cached.decoded != decoded) {
      cached = _DecodedBody(rawLen, bid, decoded, await message.decodeBodyString());
      _sliceCache[message] = cached;
    }
    final bytes = cached.bytes;
    if (bytes != null) return bytes;
    final encoded = utf8.encode(cached.text);
    cached.bytes = encoded;
    return encoded;
  }

  /// 在已解码的 UTF-8 字节上切一段。注意 offset/limit 都是**字节**偏移，
  /// 切点可能落在多字节字符中间 —— 用 allowMalformed 保证不抛，代价是边缘字符
  /// 变成替换符；宁可显示一个坏字符也不要整个调用失败。
  static Map<String, dynamic> _sliceOf(HttpMessage message, String? mime,
      Uint8List bytes, int offset, int limit) {
    var total = bytes.length;
    if (offset > total) {
      offset = total;
    }
    var end = (offset + limit).clamp(0, total);
    var slice = utf8.decode(bytes.sublist(offset, end), allowMalformed: true);
    return {
      'available': true,
      'binary': false,
      'mimeType': mime,
      'encoding': 'utf-8',
      'offset': offset,
      'returned': end - offset,
      'total': total,
      // bounded 解码在窗口处截断时，total 只代表「已解出的字节数」而非真实长度
      'totalExact': !message.bodyDecodeTruncated,
      'rawBodyBytes': message.body?.length ?? 0,
      'truncated': end < total || message.bodyDecodeTruncated,
      'text': slice,
    };
  }

  /// WebSocket/SSE 帧（最近 [maxWsFrames] 条，文本总量封顶）
  ///
  /// 文本帧始终返回 payload 文本；非文本帧（binary/continuation/control）默认只给
  /// `<binary frame N bytes>` 占位。[includeBinary] 为 true 时，非文本帧在独立的
  /// [maxWsBinaryBytes] 字节预算内以 base64 返回原始 payload，最新帧优先分配预算，
  /// 预算耗尽后的帧保留占位并标记 truncated，帧本身不会被丢弃。
  static Map<String, dynamic> messages(List<WebSocketFrame> frames,
      {int offset = 0, int limit = maxWsFrames, bool includeBinary = false}) {
    var total = frames.length;
    limit = limit.clamp(1, maxWsFrames);
    if (offset < 0) offset = 0;
    if (offset > total) offset = total;
    var end = (offset + limit).clamp(0, total);

    var items = <Map<String, dynamic>>[];
    var budget = maxWsPayloadBytes;
    var binaryBudget = maxWsBinaryBytes;
    // 倒序挑选后再正序输出，保证最新的帧优先获得字节预算。
    // 预算按 UTF-8 **字节**算：按字符算时中文帧实际字节是预算的 3 倍，
    // 一百多帧下来能把上下文撑爆。
    //
    // 倒序收集、最后一次性反转：旧实现在循环里 `items.insert(0, item)`，
    // 200 帧就是 200 次「整表前移」（约 2 万次元素搬移）。倒序 add + 结尾
    // `<reversed>` 得到同样的正序结果，且是 O(n)。
    for (var i = end - 1; i >= offset; i--) {
      var frame = frames[i];
      var item = <String, dynamic>{
        'index': i,
        'from': frame.isFromClient ? 'client' : 'server',
        'opcode': frame.opcode,
        'time': frame.time.toUtc().toIso8601String(),
        'payloadLength': frame.payloadLength,
      };

      if (frame.isText) {
        var full = frame.payloadDataAsString;
        var text = full;
        // 预算按 UTF-8 字节算（中文一字符 3 字节），否则一百多帧中文能把上下文撑爆。
        // 长度必须**不分配**地算：旧实现 `utf8.encode(text).length` 每帧都要把
        // 整段 payload 编成一份 Uint8List（总量上限 1MB 的帧表 = 每次多分配
        // 最多 1MB 垃圾），截断时还会再编一遍。
        var cost = utf8LengthOf(text);
        if (cost > budget) {
          final cut = _truncateToBytes(text, budget);
          text = cut.text;
          cost = cut.bytes;
        }
        budget -= cost;
        item['truncated'] = text.length < full.length;
        item['text'] = text;
      } else {
        item['binary'] = true;
        var raw = frame.payloadData;
        if (includeBinary && binaryBudget > 0 && raw.isNotEmpty) {
          var take = raw.length < binaryBudget ? raw.length : binaryBudget;
          item['encoding'] = 'base64';
          item['data'] = base64Encode(raw.sublist(0, take));
          item['returnedBytes'] = take;
          item['truncated'] = take < raw.length;
          binaryBudget -= take;
        } else {
          item['text'] = '<binary frame ${frame.payloadLength} bytes>';
          // 请求了二进制但预算已耗尽：数据被省略而非完整返回
          item['truncated'] = includeBinary && raw.isNotEmpty;
        }
      }
      items.add(item);

      if (budget <= 0 && (!includeBinary || binaryBudget <= 0)) break;
    }
    items = items.reversed.toList(growable: true);

    return {'total': total, 'offset': offset, 'returned': items.length, 'truncated': end < total, 'frames': items};
  }

  static Future<Map<String, dynamic>> _bodyPreview(HttpMessage message, int previewBytes) async {
    var slice = await bodySlice(message, offset: 0, limit: previewBytes);
    return slice;
  }

  static List<Map<String, String>> _headers(HttpMessage? message, bool redact) {
    var result = <Map<String, String>>[];
    message?.headers.forEach((name, values) {
      var sensitive = redact && SensitiveData.isRedactedHeader(name);
      for (var value in values) {
        result.add({'name': name, 'value': sensitive ? SensitiveData.placeholder : value});
      }
    });
    return result;
  }

  static String? _mime(HttpMessage? message) {
    var contentType = message?.headers.contentType ?? '';
    if (contentType.isEmpty) return null;
    var semi = contentType.indexOf(';');
    return (semi >= 0 ? contentType.substring(0, semi) : contentType).trim();
  }

  static bool isBinary(HttpMessage message) {
    if (message.contentType.isBinary) return true;
    var mime = _mime(message)?.toLowerCase() ?? '';
    return mime.startsWith('image/') ||
        mime.startsWith('audio/') ||
        mime.startsWith('video/') ||
        mime.startsWith('font/') ||
        mime.contains('octet-stream') ||
        mime.contains('zip') ||
        mime.contains('pdf') ||
        mime.contains('protobuf');
  }

  /// 按 UTF-8 字节上限截断字符串（不劈开多字节字符），同时返回截断后的字节数。
  ///
  /// 旧实现是 `for (final rune in text.runes) utf8.encode(String.fromCharCode(rune)).length`：
  /// **每个字符**都 `String.fromCharCode` + `utf8.encode` 各分配一次对象 —— 一段
  /// 500KB 的 WebSocket 文本帧就是 50 万次 String + 50 万次 Uint8List 分配（几秒级），
  /// 而且 `text.runes.take(end)` 又把整串重新扫了两遍。
  ///
  /// 现在直接按 UTF-16 码元算 UTF-8 字节数（与 `utf8LengthOf` 同一套口径：
  /// 代理对 4 字节、孤立代理按替换符 3 字节），单趟扫描、零分配，最后只切一刀
  /// `substring`，字节数顺带返回，调用方不必再算第二遍。
  static ({String text, int bytes}) _truncateToBytes(String text, int maxBytes) {
    if (maxBytes <= 0) return (text: '', bytes: 0);
    final n = text.length;
    var used = 0;
    var i = 0;
    while (i < n) {
      final c = text.codeUnitAt(i);
      int size;
      var units = 1;
      if (c < 0x80) {
        size = 1;
      } else if (c < 0x800) {
        size = 2;
      } else if (c >= 0xD800 && c <= 0xDBFF) {
        // 高位代理：后面跟低位代理才合成 4 字节的字符，否则按孤立代理（3 字节）算
        final d = i + 1 < n ? text.codeUnitAt(i + 1) : 0;
        if (d >= 0xDC00 && d <= 0xDFFF) {
          size = 4;
          units = 2;
        } else {
          size = 3;
        }
      } else {
        size = 3;
      }
      if (used + size > maxBytes) break;
      used += size;
      i += units;
    }
    return (text: i == 0 ? '' : text.substring(0, i), bytes: used);
  }

  static String? _sha256(List<int>? bytes) {
    if (bytes == null || bytes.isEmpty) return null;
    try {
      var digest = CryptoUtils.getHashPlain(Uint8List.fromList(bytes), algorithmName: 'SHA-256');
      return digest.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    } catch (_) {
      return null;
    }
  }
}

/// 一条 message 的解码结果（供 body 分页与 body 搜索复用）。
///
/// 为什么不用 record：`bytes` 是延迟计算的（只有分页才需要），record 不可变，
/// 每次都要重新构造一份完整 record 才能填 bytes，类型推断也容易在可空提升上出错。
class _DecodedBody {
  _DecodedBody(this.len, this.bid, this.decoded, this.text);

  /// 原始 body 字节长度
  final int len;

  /// body 对象指纹（identityHashCode）—— 同一条 flow 被换成等长的另一份内容时靠它发现
  final int bid;

  /// 解码时 [HttpMessage.bodyDecoded] 的值
  final bool decoded;

  /// 解码后的完整文本
  final String text;

  /// 延迟计算的 UTF-8 字节（分页切片用）
  Uint8List? bytes;
}
