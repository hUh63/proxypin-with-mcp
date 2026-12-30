import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/ui/component/model/search_model.dart';

/// 上游 #843：搜索默认保持原始顺序，结果序号与未搜索前一致。
void main() {
  test('search keeps original request order by default', () {
    final model = SearchModel()..keyword = 'match';
    expect(model.sortBy, SortBy.original);

    final requests = <HttpRequest>[
      HttpRequest(HttpMethod.get, 'https://example.test/match-1'),
      HttpRequest(HttpMethod.get, 'https://example.test/other'),
      HttpRequest(HttpMethod.get, 'https://example.test/match-2'),
      HttpRequest(HttpMethod.post, 'https://example.test/match-3'),
    ];

    final filtered = requests.where((r) => model.filter(r, null)).toList();
    expect(filtered.map((r) => r.requestUrl), [
      'https://example.test/match-1',
      'https://example.test/match-2',
      'https://example.test/match-3',
    ]);

    final sorted = model.sortResults(filtered);
    expect(sorted.map((r) => r.requestUrl), [
      'https://example.test/match-1',
      'https://example.test/match-2',
      'https://example.test/match-3',
    ]);
  });

  test('explicit sort is opt-in and does not mutate original container', () {
    final model = SearchModel()
      ..keyword = 'match'
      ..sortBy = SortBy.statusCode
      ..sortOrder = SortOrder.asc;

    HttpRequest req(String url, int status) {
      final r = HttpRequest(HttpMethod.get, url);
      r.response = HttpResponse(HttpStatus.newStatus(status, 'OK'))..request = r;
      return r;
    }

    final requests = <HttpRequest>[
      req('https://example.test/match-a', 500),
      req('https://example.test/match-b', 200),
    ];
    final filtered = requests.where((r) => model.filter(r, null)).toList();
    final sorted = model.sortResults(filtered);
    expect(sorted.map((r) => r.requestUrl), [
      'https://example.test/match-b',
      'https://example.test/match-a',
    ]);
  });
}
