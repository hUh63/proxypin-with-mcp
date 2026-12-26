import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/utils/url_selection.dart';

void main() {
  test('extractUrlFromSelection：整段即链接 / 句中链接 / 句尾标点 / 包裹标点', () {
    expect(extractUrlFromSelection('https://example.com/a?b=1'), 'https://example.com/a?b=1');
    expect(extractUrlFromSelection('  http://example.com  '), 'http://example.com');
    expect(extractUrlFromSelection('https://example.com/x.'), 'https://example.com/x');
    expect(extractUrlFromSelection('(https://example.com/x)'), 'https://example.com/x');
    expect(extractUrlFromSelection('请看 https://example.com/x，谢谢'), 'https://example.com/x');
    expect(extractUrlFromSelection('"https://example.com/a/b"'), 'https://example.com/a/b');
    expect(extractUrlFromSelection('www.example.com/path'), 'https://www.example.com/path');
  });

  test('extractUrlFromSelection：非链接返回 null', () {
    expect(extractUrlFromSelection(''), isNull);
    expect(extractUrlFromSelection('   '), isNull);
    expect(extractUrlFromSelection('just some text'), isNull);
    expect(extractUrlFromSelection('ftp://example.com/x'), isNull);
    expect(extractUrlFromSelection('https://'), isNull);
    expect(extractUrlFromSelection('http://'), isNull);
    expect(extractUrlFromSelection('hello http world'), isNull);
    // 非 http(s) scheme 里的 http(s) 子串不应误判
    expect(extractUrlFromSelection('nothttps://x.com'), isNull);
  });

  test('extractUrlFromSelection：多链接取第一个', () {
    expect(extractUrlFromSelection('a https://one.example.com b https://two.example.com'),
        'https://one.example.com');
  });
}
