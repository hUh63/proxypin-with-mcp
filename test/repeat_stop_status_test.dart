import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/utils/repeat_status.dart';

class _FakeStatus {
  final int code;
  _FakeStatus(this.code);
}

class _FakeResponse {
  _FakeStatus get status => _FakeStatus(204);
}

void main() {
  test('repeatStopStatusMatches：精确码 / 整百通配 / 区间 / 任意 / 组合', () {
    expect(repeatStopStatusMatches('200', 200), isTrue);
    expect(repeatStopStatusMatches('200', 201), isFalse);
    expect(repeatStopStatusMatches('2xx', 200), isTrue);
    expect(repeatStopStatusMatches('2XX', 299), isTrue);
    expect(repeatStopStatusMatches('2xx', 300), isFalse);
    expect(repeatStopStatusMatches('200-299', 250), isTrue);
    expect(repeatStopStatusMatches('200-299', 300), isFalse);
    expect(repeatStopStatusMatches('*', 500), isTrue);
    expect(repeatStopStatusMatches('200, 404 5xx', 404), isTrue);
    expect(repeatStopStatusMatches('200, 404 5xx', 503), isTrue);
    expect(repeatStopStatusMatches('200, 404 5xx', 403), isFalse);
    expect(repeatStopStatusMatches('200，302', 302), isTrue);
    expect(repeatStopStatusMatches('', 200), isFalse);
    expect(repeatStopStatusMatches(' , ', 200), isFalse);
    expect(repeatStopStatusMatches('abc', 200), isFalse);
  });

  test('repeatStatusCodeOf：宽容解析重放回调的返回值', () {
    expect(repeatStatusCodeOf(null), isNull);
    expect(repeatStatusCodeOf(200), 200);
    expect(repeatStatusCodeOf('200'), isNull);
    expect(repeatStatusCodeOf(_FakeResponse()), 204);
  });
}
