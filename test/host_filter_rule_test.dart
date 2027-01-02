/*
 * 域名白/黑名单规则的「通配符 → 正则」转换回归。
 *
 * 背景：别的规则类（重写 / 映射 / 拦截 / 上报服务器）都统一走 UrlPattern
 * 的转换约定（`*` → `.*`、`?` → `\?`、前缀 `re:` 表示原生正则），但
 * HostList.add 里还留着老写法 `reg.replaceAll("*", ".*")`：
 *   - 问号没转义，`RegExp("example.com/search?a=1")` 里的 `?` 成了「前一项可选」
 *     的量词 —— 真实的 `example.com/search?a=1` 反而匹配不到，
 *     而 `example.com/searca=1` 这种不存在的地址倒是命中了；
 *   - `re:` 前缀被当成普通字符，永远匹配不到东西。
 */
import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/components/host_filter.dart';

void main() {
  group('HostList 通配符规则', () {
    test('带查询串的规则按字面量匹配', () {
      final list = Whites()..add('example.com/search?a=1');
      final rule = list.list.single;

      expect(rule.hasMatch('example.com/search?a=1'), isTrue,
          reason: '规则本身就应该是这个 URL，必须命中');
      expect(rule.hasMatch('example.com/searca=1'), isFalse,
          reason: '问号被当成量词时，这个不存在的地址会误命中');
    });

    test('普通通配符仍然是 * → .*', () {
      final list = Whites()..add('*.example.com');
      final rule = list.list.single;

      expect(rule.hasMatch('api.example.com'), isTrue);
      expect(rule.hasMatch('example.org'), isFalse);
    });

    test('re: 前缀当原生正则直接编译', () {
      final list = Whites()..add(r're:^api\.example\.com/v[0-9]+/');
      final rule = list.list.single;

      expect(rule.pattern, r'^api\.example\.com/v[0-9]+/');
      expect(rule.hasMatch('api.example.com/v2/users'), isTrue);
      expect(rule.hasMatch('api.example.com/users'), isFalse);
    });

    test('remove 与 add 使用同一套转换，能精确删掉要删的那条', () {
      final list = Whites()
        ..add('*.example.com')
        ..add('example.com/search?a=1');
      expect(list.list.length, 2);

      list.remove('example.com/search?a=1');
      expect(list.list.length, 1);
      expect(list.list.single.hasMatch('api.example.com'), isTrue);
    });

    test('非法正则不抛异常，只是不入表', () {
      final list = Whites()..add('example.com/[');
      expect(list.list, isEmpty);
    });
  });
}
