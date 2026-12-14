import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/components/manager/request_map_manager.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/util/url_pattern.dart';

void main() {
  group('UrlPattern re: 前缀（上游 #1056 正则匹配）', () {
    test('通配符语义保持不变（无锚点子串匹配）', () {
      final reg = UrlPattern.toRegExp('https://a.com/api/');
      expect(reg.hasMatch('https://a.com/api/'), isTrue);
      expect(reg.hasMatch('https://a.com/api/others'), isTrue);
    });

    test('re: 前缀按正则匹配，可以精确限定路径', () {
      final reg = UrlPattern.toRegExp(r're:^https://a\.com/api/$');
      expect(reg.hasMatch('https://a.com/api/'), isTrue);
      expect(reg.hasMatch('https://a.com/api/others'), isFalse);
      expect(reg.hasMatch('https://a.com/api/?x=1'), isFalse);
    });

    test('re: 前缀支持更复杂的正则（分组/量词/字符类）', () {
      final reg = UrlPattern.toRegExp(r're:^https://a\.com/v[12]/(users|orders)/\d+$');
      expect(reg.hasMatch('https://a.com/v1/users/42'), isTrue);
      expect(reg.hasMatch('https://a.com/v3/users/42'), isFalse);
      expect(reg.hasMatch('https://a.com/v2/orders/1'), isTrue);
    });

    test('非法正则退化为永不匹配，不抛异常', () {
      final reg = UrlPattern.toRegExp(r're:[');
      expect(reg.hasMatch('anything'), isFalse);
      expect(reg, same(UrlPattern.never));
    });

    test('host 匹配同样支持 re:', () {
      expect(UrlPattern.toHostRegExp(r're:^api\d+\.example\.com$').hasMatch('api12.example.com'), isTrue);
      expect(UrlPattern.toHostRegExp(r're:^api\d+\.example\.com$').hasMatch('x.api12.example.com'), isFalse);
      expect(UrlPattern.toHostRegExp(r're:(').hasMatch('api12.example.com'), isFalse);
    });
  });

  group('RequestMapRule 按方法过滤（上游 #1056）', () {
    RequestMapRule rule(HttpMethod? method) => RequestMapRule(
        url: 'https://a.com/api/',
        type: RequestMapType.local,
        method: method);

    test('method=options 只匹配 OPTIONS，不影响 GET/POST', () {
      final r = rule(HttpMethod.options);
      expect(r.match('https://a.com/api/', method: HttpMethod.options), isTrue);
      expect(r.match('https://a.com/api/', method: HttpMethod.get), isFalse);
      expect(r.match('https://a.com/api/', method: HttpMethod.post), isFalse);
    });

    test('method=null 匹配任意方法（兼容旧规则）', () {
      final r = rule(null);
      expect(r.match('https://a.com/api/', method: HttpMethod.get), isTrue);
      expect(r.match('https://a.com/api/', method: HttpMethod.options), isTrue);
    });

    test('json 往返保留 method，未知方法丢弃不抛', () {
      final r = rule(HttpMethod.options);
      final back = RequestMapRule.fromJson(r.toJson());
      expect(back.method, HttpMethod.options);

      final legacy = Map<String, Object?>.from(r.toJson())..['method'] = 'NOT_A_METHOD';
      expect(RequestMapRule.fromJson(legacy).method, isNull);

      final noMethod = Map<String, Object?>.from(r.toJson())..remove('method');
      expect(RequestMapRule.fromJson(noMethod).method, isNull);
    });

    test('URL 支持 re: 正则', () {
      final r = RequestMapRule(
          url: r're:^https://a\.com/api/$', type: RequestMapType.local, method: HttpMethod.get);
      expect(r.match('https://a.com/api/', method: HttpMethod.get), isTrue);
      expect(r.match('https://a.com/api/others', method: HttpMethod.get), isFalse);
    });
  });
}
