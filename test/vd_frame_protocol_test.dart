import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/vd_frame_protocol.dart';

void main() {
  test('老版 13 字节帧头（format=0）不再兼容：按错位丢弃', () {
    // 0xFF + width(720) + height(1280) + len(10)：第二字节是宽度最高位 0x00
    final legacy = Uint8List.fromList([
      0xFF, 0x00, 0x00, 0x02, 0xD0, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00, 0x00, 0x0A,
    ]);
    expect(parseVdFrameHeader(legacy, 0), isA<VdHeaderInvalid>());
  });

  test('parses v2 PNG and JPEG headers (14 bytes)', () {
    Uint8List build(int fmt, int w, int h, int len) {
      final b = ByteData(14);
      b.setUint8(0, 0xFF);
      b.setUint8(1, fmt);
      b.setInt32(2, w);
      b.setInt32(6, h);
      b.setInt32(10, len);
      return b.buffer.asUint8List();
    }

    final png = parseVdFrameHeader(build(1, 360, 640, 1234), 0);
    expect(png, isA<VdHeaderOk>());
    final hp = (png as VdHeaderOk).header;
    expect(hp.format, 1);
    expect(hp.width, 360);
    expect(hp.height, 640);
    expect(hp.length, 1234);
    expect(hp.headerLength, 14);

    final jpg = parseVdFrameHeader(build(2, 1080, 2340, 56789), 0);
    expect(jpg, isA<VdHeaderOk>());
    final hj = (jpg as VdHeaderOk).header;
    expect(hj.format, 2);
    expect(hj.width, 1080);
    expect(hj.height, 2340);
    expect(hj.length, 56789);
    expect(hj.headerLength, 14);
  });

  test('reports need-more for partial headers', () {
    expect(parseVdFrameHeader(Uint8List.fromList([0xFF]), 0), isA<VdHeaderNeedMore>());
    expect(parseVdFrameHeader(Uint8List.fromList([0xFF, 1, 0, 0]), 0), isA<VdHeaderNeedMore>());
    // 13 字节就结束（缺最后一个长度字节）仍然是 need-more，不是 invalid
    final shortPng = Uint8List.fromList([0xFF, 1, 0, 0, 2, 0xD0, 0, 0, 5, 0, 0, 0, 0]);
    expect(parseVdFrameHeader(shortPng, 0), isA<VdHeaderNeedMore>());
  });

  test('rejects misaligned / bogus headers', () {
    expect(parseVdFrameHeader(Uint8List.fromList([0x00, 0x01]), 0), isA<VdHeaderInvalid>());
    expect(parseVdFrameHeader(Uint8List.fromList([0xFF, 3, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1]), 0),
        isA<VdHeaderInvalid>());
    final b = ByteData(14);
    b.setUint8(0, 0xFF);
    b.setUint8(1, 2);
    b.setInt32(2, 360);
    b.setInt32(6, 640);
    b.setInt32(10, 0);
    expect(parseVdFrameHeader(b.buffer.asUint8List(), 0), isA<VdHeaderInvalid>());
    b.setInt32(10, kVdMaxFrameBytes + 1);
    expect(parseVdFrameHeader(b.buffer.asUint8List(), 0), isA<VdHeaderInvalid>());
  });

  test('honours non-zero offset', () {
    final b = ByteData(20);
    b.setUint8(0, 0xAA);
    b.setUint8(4, 0xFF);
    b.setUint8(5, 2);
    b.setInt32(6, 100);
    b.setInt32(10, 200);
    b.setInt32(14, 999);
    final r = parseVdFrameHeader(b.buffer.asUint8List(), 4);
    expect(r, isA<VdHeaderOk>());
    final h = (r as VdHeaderOk).header;
    expect(h.format, 2);
    expect(h.width, 100);
    expect(h.height, 200);
    expect(h.length, 999);
  });

  test('respects end limit (accumulated buffer has stale tail)', () {
    final raw = Uint8List(40);
    raw[0] = 0xFF;
    raw[1] = 2;
    final hdr = ByteData.sublistView(raw, 0, 14);
    hdr.setInt32(2, 360);
    hdr.setInt32(6, 640);
    hdr.setInt32(10, 1234);
    // 尾部全是 0xFF 的垃圾字节：不传 end 会被当成有效数据，传了 end 必须只看到帧头
    for (var i = 14; i < raw.length; i++) {
      raw[i] = 0xFF;
    }
    expect(parseVdFrameHeader(raw, 0, end: 14), isA<VdHeaderOk>());
    expect(parseVdFrameHeader(raw, 0, end: 10), isA<VdHeaderNeedMore>());
    expect(parseVdFrameHeader(raw, 0, end: 8), isA<VdHeaderNeedMore>());
  });

  group('文本行：命令序号回执', () {
    test('ok @seq <op> / err @seq <msg> 把序号带出来', () {
      final ok = parseVdTextLine('ok @12 tap');
      expect(ok.commandOk, isTrue);
      expect(ok.seq, 12);

      final err = parseVdTextLine('err @7 tap: INJECT_SKIP invalid displayId=-1');
      expect(err.commandError, 'tap: INJECT_SKIP invalid displayId=-1');
      expect(err.seq, 7);

      // 只有 ok/err 一行（宿主没带正文）也能拆出序号
      expect(parseVdTextLine('ok @3').commandOk, isTrue);
      expect(parseVdTextLine('ok @3').seq, 3);
    });

    test('没有序号的回执 / 非数字 @ 前缀都不当序号', () {
      expect(parseVdTextLine('ok launch').seq, 0);
      expect(parseVdTextLine('ok launch').commandOk, isTrue);
      expect(parseVdTextLine('err unknown foobar').seq, 0);
      expect(parseVdTextLine('err unknown foobar').commandError, 'unknown foobar');
      expect(parseVdTextLine('err @abc bad').seq, 0);
      expect(parseVdTextLine('err @abc bad').commandError, '@abc bad');
      expect(parseVdTextLine('err @0 bad').seq, 0);
      expect(parseVdTextLine('size 1080 1920').seq, 0);
      expect(parseVdTextLine('size 1080 1920').hasSize, isTrue);
      expect(parseVdTextLine('ack hello v2').helloAck, isTrue);
      expect(parseVdTextLine('@9 something').commandOk, isFalse);
      expect(parseVdTextLine('@9 something').seq, 0);
    });
  });
}
