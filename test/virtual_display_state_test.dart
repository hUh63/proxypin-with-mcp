import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/virtual_display.dart';

void main() {
  test('parses token/port/locked from host state', () {
    final st = VirtualDisplayState.parse('display=3\npid=1234\nwidth=720\nheight=1280\n'
        'dpi=320\nlocked=1\nport=41234\ntoken=abcdef0123456789\n');
    expect(st.displayId, 3);
    expect(st.pid, 1234);
    expect(st.width, 720);
    expect(st.height, 1280);
    expect(st.dpi, 320);
    expect(st.locked, isTrue);
    expect(st.port, 41234);
    expect(st.token, 'abcdef0123456789');
  });

  test('old state without token still parses (empty token)', () {
    final st = VirtualDisplayState.parse('display=2\nwidth=1080\nheight=1920\ndpi=480\n');
    expect(st.displayId, 2);
    expect(st.token, '');
    expect(st.port, 0);
    expect(st.locked, isFalse);
  });
}
