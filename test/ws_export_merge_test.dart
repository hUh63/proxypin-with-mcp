import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/http/websocket.dart';
import 'package:proxypin/utils/har.dart';
import 'package:proxypin/utils/ws_export.dart';

/// 上游 #1065：WebSocket 导出 / 历史会话丢帧。
///
/// 实时抓包把两个方向分别记在 `request.messages`（客户端）与 `response.messages`
/// （服务端）上；旧导出只看 `request.messages`，于是服务端方向的帧全丢了。
WebSocketFrame _frame(String text, {required bool fromClient, required int ms}) {
  final payload = Uint8List.fromList(utf8.encode(text));
  return WebSocketFrame(
    fin: true,
    opcode: 0x1,
    mask: false,
    payloadLength: payload.length,
    maskingKey: 0,
    payloadData: payload,
    time: DateTime.fromMillisecondsSinceEpoch(ms),
  )..isFromClient = fromClient;
}

HttpRequest _session() {
  final request = HttpRequest(HttpMethod.get, 'https://example.com/ws');
  final response = HttpResponse(HttpStatus.newStatus(101, 'Switching Protocols'));
  request.response = response;
  response.request = request;
  request.messages.add(_frame('subscribe', fromClient: true, ms: 1000));
  response.messages.add(_frame('ack', fromClient: false, ms: 1500));
  response.messages.add(_frame('data', fromClient: false, ms: 2000));
  return request;
}

void main() {
  test('allMessages merges client and server frames in time order', () {
    final request = _session();
    final merged = request.allMessages;
    expect(merged.map((f) => f.payloadDataAsString).toList(), ['subscribe', 'ack', 'data']);
    expect(merged.map((f) => f.isFromClient).toList(), [true, false, false]);
  });

  test('allMessages without response falls back to request frames', () {
    final request = HttpRequest(HttpMethod.get, 'https://example.com/ws');
    request.messages.add(_frame('only', fromClient: true, ms: 1000));
    expect(request.allMessages.length, 1);
  });

  test('Har.toHar exports frames from both directions', () {
    final har = Har.toHar(_session());
    final frames = har['_webSocketMessages'] as List;
    expect(frames.map((f) => f['type']).toList(), ['send', 'receive', 'receive']);
    expect(frames.map((f) => f['data']).toList(), ['subscribe', 'ack', 'data']);
  });

  test('Har round-trip keeps receive frames on response.messages', () {
    final har = Har.toHar(_session());
    final restored = Har.toRequest(Map<String, dynamic>.from(har));
    expect(restored.messages.map((f) => f.payloadDataAsString).toList(), ['subscribe']);
    expect(restored.response?.messages.map((f) => f.payloadDataAsString).toList(), ['ack', 'data']);
    expect(restored.allMessages.length, 3);
  });

  test('WsExport includes server direction frames', () {
    final request = _session();
    final jsonl = WsExport.buildJsonl(request);
    final dirs = jsonl
        .trim()
        .split('\n')
        .map((line) => jsonDecode(line)['dir'] as String)
        .toList();
    expect(dirs, ['client', 'server', 'server']);

    final zip = WsExport.buildZip(request);
    expect(zip.isNotEmpty, isTrue);
  });
}
