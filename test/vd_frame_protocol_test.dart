import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/vd_frame_protocol.dart';

void main() {
  test('parses v1 header (13 bytes, PNG)', () {
    // 0xFF + width(720) + height(1280) + len(10)
    final buf = Uint8List.fromList([
      0xFF, 0x00, 0x00, 0x02, 0xD0, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00, 0x00, 0x0A,
    ]);
    final r = parseVdFrameHeader(buf, 0);
    expect(r, isA<VdHeaderOk>());
    final h = (r as VdHeaderOk).header;
    expect(h.format, 1);
    expect(h.width, 720);
    expect(h.height, 1280);
    expect(h.length, 10);
    expect(h.headerLength, 13);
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
    final shortV1 = Uint8List.fromList([0xFF, 0, 0, 0, 2, 0, 0, 2, 0, 0, 0, 0]);
    expect(parseVdFrameHeader(shortV1, 0), isA<VdHeaderNeedMore>());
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
}
