import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/util/url_pattern.dart';

void main() {
  group('UrlPattern.toWildcard（上游 c0e2b479：过滤规则显示还原）', () {
    test('toRegExpString → toWildcard 往返', () {
      const patterns = [
        '*.example.com',
        'api.example.com/v1/*',
        'example.com/search?a=1',
        '*.example.com/a*b?c',
      ];
      for (final p in patterns) {
        final source = UrlPattern.toRegExpString(p);
        expect(UrlPattern.toWildcard(source), p, reason: p);
      }
    });

    test('单独还原 .* 与 \\?', () {
      expect(UrlPattern.toWildcard(r'.*\.example\.com'), '*.example.com');
      expect(UrlPattern.toWildcard(r'a\?b'), 'a?b');
    });

    test('re: 正则规则原样返回', () {
      expect(UrlPattern.toWildcard(r're:^https://a\.com/api/$'), r're:^https://a\.com/api/$');
    });
  });
}
