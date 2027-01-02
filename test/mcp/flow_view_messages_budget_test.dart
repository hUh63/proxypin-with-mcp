/*
 * FlowView.messages 的 WebSocket 帧预算测试（v1.69.202）。
 *
 * 背景：帧列表的字节预算（maxWsPayloadBytes = 1MB）是按 **UTF-8 字节** 算的。
 * 旧实现为了拿字节数，每帧都 `utf8.encode(payload).length`，截断时再编一遍；
 * 截断函数更是 `for (final rune in text.runes) utf8.encode(String.fromCharCode(rune))`
 * —— 每个字符各分配一个 String 和一个 Uint8List，一段 1.2MB 的中文帧就是
 * 120 万次分配（秒级），还顺手把整串 runes 又扫了两遍。
 *
 * 现在：长度用 utf8LengthOf（零分配），截断按码元一趟算完并直接 substring。
 * 这里锁住三件正确性事实：
 *   1) 截断后的字节数一定不超过预算；
 *   2) 截断点不会劈开多字节字符（结果能原样 UTF-8 编码回去）；
 *   3) 帧仍是按下标正序返回（预算是倒序分配、结尾反转的）。
 */

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/mcp/capture/flow_view.dart';
import 'package:proxypin/network/http/websocket.dart';

WebSocketFrame _textFrame(String text, {bool fromClient = false}) {
  final frame = WebSocketFrame(
    fin: true,
    opcode: 0x01,
    mask: false,
    payloadLength: utf8.encode(text).length,
    maskingKey: 0,
    payloadData: Uint8List.fromList(utf8.encode(text)),
  );
  frame.isFromClient = fromClient;
  return frame;
}

void main() {
  group('FlowView.messages 字节预算', () {
    test('文本帧按下标正序返回，文本原样带回', () {
      final frames = [for (var i = 0; i < 6; i++) _textFrame('msg-$i')];
      final r = FlowView.messages(frames);
      final list = (r['frames'] as List).cast<Map>();
      expect(list.map((e) => e['index']).toList(), [0, 1, 2, 3, 4, 5]);
      expect(list.map((e) => e['text']).toList(),
          ['msg-0', 'msg-1', 'msg-2', 'msg-3', 'msg-4', 'msg-5']);
      expect(r['returned'], 6);
      expect(r['total'], 6);
      expect(list.every((e) => e['truncated'] == false), isTrue);
    });

    test('超出 1MB 预算的中文帧按 UTF-8 字节截断且不劈开多字节字符', () {
      // 40 万个「中」= 120 万字节，超过 maxWsPayloadBytes(1MB)
      final big = '中' * 400000;
      final r = FlowView.messages([_textFrame(big)]);
      final list = (r['frames'] as List).cast<Map>();
      expect(list.length, 1);
      final item = list.first;
      expect(item['truncated'], isTrue, reason: '超出预算必须标记 truncated');
      final text = item['text'] as String;
      final bytes = utf8.encode(text).length;
      expect(bytes, lessThanOrEqualTo(FlowView.maxWsPayloadBytes));
      // 1048576 / 3 = 349525.33 → 349525 个整字符 = 1048575 字节
      expect(text.length, 349525);
      expect(bytes, 349525 * 3);
      expect(text.endsWith('中'), isTrue, reason: '截断点落在一个字符中间会产出替换符');
    });

    test('最新的帧优先拿到预算（倒序分配），最早的帧被截断', () {
      // 每帧 ≈420KB（中文），1MB 预算不够完整放下 4 帧
      final chunk = '汉' * 140000; // ≈420KB
      final frames = [for (var i = 0; i < 4; i++) _textFrame('$i$chunk')];
      final r = FlowView.messages(frames);
      final list = (r['frames'] as List).cast<Map>();
      final indexes = list.map((e) => e['index'] as int).toList();
      expect(indexes, equals(List.of(indexes)..sort()), reason: '返回顺序必须仍是正序');
      expect(indexes.last, 3, reason: '最新的一帧必须拿到预算');
      expect(list.last['truncated'], isFalse, reason: '最新帧应完整返回');
      expect(list.first['truncated'], isTrue, reason: '预算耗尽后最早的帧必须被截断');
      // 所有返回帧的文本总量不得超过预算
      final totalBytes = list
          .map((e) => utf8.encode((e['text'] as String?) ?? '').length)
          .fold<int>(0, (a, b) => a + b);
      expect(totalBytes, lessThanOrEqualTo(FlowView.maxWsPayloadBytes));
    });

    test('二进制帧默认只给占位，不内联原文', () {
      final raw = Uint8List.fromList(List<int>.filled(64, 0xAB));
      final frame = WebSocketFrame(
        fin: true,
        opcode: 0x02,
        mask: false,
        payloadLength: raw.length,
        maskingKey: 0,
        payloadData: raw,
      );
      final r = FlowView.messages([frame]);
      final item = ((r['frames'] as List).first as Map);
      expect(item['binary'], isTrue);
      expect(item['text'], contains('binary frame 64 bytes'));
      expect(item.containsKey('data'), isFalse);
    });
  });
}
