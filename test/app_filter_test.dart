/*
 * 上游 #1078「白名单应用独立开关」核心逻辑回归测试。
 * 仅依赖纯函数，不加载 Flutter binding / 原生插件。
 */

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/installed_apps.dart';
import 'package:proxypin/ui/mobile/setting/app_filter.dart';

void main() {
  group('toggleAppInFilter', () {
    test('开启新增、关闭移除，且不修改原列表', () {
      final orig = <String>['com.a'];
      final on = toggleAppInFilter(orig, 'com.b', true);
      expect(on, ['com.a', 'com.b']);
      expect(orig, ['com.a']);
      final off = toggleAppInFilter(on, 'com.a', false);
      expect(off, ['com.b']);
    });

    test('重复设置相同状态是幂等的（返回同一对象，避免无谓重建/VPN 重启）', () {
      final orig = <String>['com.a'];
      expect(identical(toggleAppInFilter(orig, 'com.a', true), orig), isTrue);
      expect(identical(toggleAppInFilter(orig, 'com.b', false), orig), isTrue);
    });
  });

  group('prepareAppFilterList', () {
    final apps = <AppInfo>[
      AppInfo(name: 'Zebra', packageName: 'com.z'),
      AppInfo(name: 'Alpha', packageName: 'com.a'),
      AppInfo(name: 'WeChat', packageName: 'com.tencent.mm'),
      AppInfo(name: 'Unknown app', packageName: 'com.gone', inValid: true),
    ];

    test('已开启的排在前面，组内按名称升序', () {
      final list = prepareAppFilterList(apps, {'com.z', 'com.a'}, null);
      expect(list.map((a) => a.packageName).toList(),
          ['com.a', 'com.z', 'com.gone', 'com.tencent.mm']);
    });

    test('关键字匹配名称或包名且忽略大小写', () {
      expect(prepareAppFilterList(apps, {}, 'WECHAT').map((a) => a.packageName).toList(),
          ['com.tencent.mm']);
      expect(prepareAppFilterList(apps, {}, 'TENCENT').map((a) => a.packageName).toList(),
          ['com.tencent.mm']);
      expect(prepareAppFilterList(apps, {}, '  ').length, apps.length);
    });
  });
}
