import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/util/process_info.dart';
import 'package:proxypin/ui/component/model/search_model.dart';

/// 上游 cf331546：按接入客户端（本机 / 远程设备）与应用筛选实时流量。
void main() {
  test('client and application filters work together', () {
    final model = SearchModel()..clientSource = ClientSource.remote;

    HttpRequest request(String? remoteHost, {String? appId}) {
      final httpRequest = HttpRequest(HttpMethod.get, 'https://example.test/');
      httpRequest.remoteHost = remoteHost;
      if (appId != null) {
        httpRequest.processInfo = ProcessInfo(appId, appId, '', os: 'macos');
      }
      return httpRequest;
    }

    expect(model.isNotEmpty, isTrue);
    expect(model.filter(request('192.168.1.20'), null), isTrue);
    expect(model.filter(request('10.0.0.8'), null), isTrue);
    expect(model.filter(request('127.0.0.1'), null), isFalse);
    expect(model.filter(request('127.0.0.2'), null), isFalse);
    expect(model.filter(request('::1'), null), isFalse);
    expect(model.filter(request('::ffff:127.0.0.1'), null), isFalse);
    expect(model.filter(request('localhost'), null), isFalse);
    expect(model.filter(request(null), null), isFalse);

    model.clientHost = '192.168.1.20';
    expect(model.filter(request('192.168.1.20'), null), isTrue);
    expect(model.filter(request('10.0.0.8'), null), isFalse);

    model.clientHost = null;
    model.applicationId = 'chrome';
    expect(model.filter(request('127.0.0.1', appId: 'chrome'), null), isFalse);
    model.clientSource = ClientSource.all;
    expect(model.filter(request('127.0.0.1', appId: 'chrome'), null), isTrue);
    expect(model.filter(request('127.0.0.1'), null), isFalse);

    model.applicationId = SearchModel.unknownApplicationId;
    expect(model.filter(request('192.168.1.20'), null), isTrue);
    expect(model.filter(request('192.168.1.20', appId: 'chrome'), null), isFalse);

    final cloned = model.clone();
    expect(cloned.clientSource, ClientSource.all);
    expect(cloned.applicationId, SearchModel.unknownApplicationId);
    expect(cloned.toSearchPreferences().containsKey('applicationId'), isFalse);
    expect(cloned.toSearchPreferences().containsKey('clientSource'), isFalse);
  });
}
