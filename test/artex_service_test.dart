// ARTEX 本地服务的守卫测试：脚本不依赖 pgrep/pkill、状态解析、停止后不自动重启、
// 以及 pubspec 必须把 assets/artex_web 的每个子目录都列出来（Flutter 目录不递归）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/util/artex_service.dart';

String _src(String path) => File(path).readAsStringSync();

void main() {
  group('ArtexService.parseStatus', () {
    test('PID + ARTC>0 + PG=0 → 运行中且 PG 在跑', () {
      const out = 'PID=1234\nARTC=1\nPG=0';
      final st = ArtexService.parseStatus(out, rooted: true, user: 'u0_a1');
      expect(st.processAlive, isTrue);
      expect(st.pgAlive, isTrue);
      expect(st.pid, '1234');
      expect(st.rooted, isTrue);
      expect(st.termuxUser, 'u0_a1');
      expect(st.detail, out);
    });

    test('有 PID 但 ARTC=0 仍算运行（/proc 扫不到时的兜底）', () {
      final st = ArtexService.parseStatus(
        'PID=99\nARTC=0\nPG=3',
        rooted: false,
        user: 'u0_a1',
      );
      expect(st.processAlive, isTrue);
      expect(st.pgAlive, isFalse);
      expect(st.rooted, isFalse);
    });

    test('PID 空且 ARTC=0 → 未运行', () {
      final st = ArtexService.parseStatus(
        'PID=\nARTC=0\nPG=3',
        rooted: true,
        user: 'u0_a1',
      );
      expect(st.processAlive, isFalse);
      expect(st.pid, isEmpty);
    });

    test('输出为空（su 失败）→ 全 false，不抛异常', () {
      final st =
          ArtexService.parseStatus('', rooted: false, user: 'u0_a1');
      expect(st.processAlive, isFalse);
      expect(st.pgAlive, isFalse);
    });
  });

  group('ArtexService 脚本不依赖 procps', () {
    List<String> scripts() => [
          ArtexService.statusScript(),
          ArtexService.stopScript(),
          ArtexService.startScript(
              addr: '127.0.0.1:8787',
              proxy: '127.0.0.1:8788',
              dsn: 'postgres://postgres@127.0.0.1:5432/artex?sslmode=disable'),
        ];

    test('不含 pgrep / pkill（Termux 默认没装 procps，且旧模式 artex-bin/artex 匹配不到 ./artex）',
        () {
      for (final s in scripts()) {
        expect(s.contains('pgrep'), isFalse, reason: s);
        expect(s.contains('pkill'), isFalse, reason: s);
      }
    });

    test('状态与停止都按 /proc 的 comm=artex 扫进程', () {
      for (final s in [ArtexService.statusScript(), ArtexService.stopScript()]) {
        expect(s.contains('/proc/[0-9]*'), isTrue);
        expect(s.contains(r'$d/comm'), isTrue);
        expect(s.contains('"artex"'), isTrue);
      }
    });

    test('状态用 pg_ctl status 判 PG，不再 pgrep postgres', () {
      expect(ArtexService.statusScript().contains('pg_ctl -D'), isTrue);
      expect(ArtexService.statusScript().contains('pgdata status'), isTrue);
    });

    test('停止：pid 文件 → /proc 兜底 → TERM 后 KILL → 按实际存活输出', () {
      final s = ArtexService.stopScript();
      expect(s.contains(r'$HOME/artex.pid'), isTrue);
      expect(s.contains('kill -TERM'), isTrue);
      expect(s.contains('kill -KILL'), isTrue);
      expect(s.contains('STILL_RUNNING'), isTrue);
      expect(s.contains('STOPPED'), isTrue);
      expect(s.contains(r'rm -f $HOME/artex.pid'), isTrue);
    });

    test('启动：落 pid 文件、已运行不重复拉起、失败回显日志尾', () {
      final s = ArtexService.startScript(
          addr: '127.0.0.1:8787', proxy: '127.0.0.1:8788', dsn: 'postgres://x');
      expect(s.contains(r'echo $np > $HOME/artex.pid'), isTrue);
      expect(s.contains('ALREADY_RUNNING'), isTrue);
      expect(s.contains('START_FAILED'), isTrue);
      expect(s.contains('ARTEX_TRUST_LOOPBACK=1'), isTrue);
    });

    test('DSN 里的美元符号与引号会被转义（不被 shell 展开）', () {
      final s = ArtexService.startScript(
        addr: '127.0.0.1:8787',
        proxy: '127.0.0.1:8788',
        dsn: r'postgres://u:p$a"b@127.0.0.1/artex',
      );
      expect(s.contains(r'p\$a\"b'), isTrue, reason: s);
    });
  });

  group('ARTEX 页面守卫：停止不再自动重启 / 状态可见', () {
    const webPath = 'lib/ui/toolbox/artex_webview.dart';
    const panelPath = 'lib/ui/toolbox/artex_panels.dart';

    test('stop 分支里不能再调 _bootstrap（旧 bug：停止后立刻被拉起）', () {
      final src = _src(webPath);
      final i = src.indexOf("case 'stop':");
      expect(i >= 0, isTrue);
      final end = src.indexOf('break;', i);
      final seg = src.substring(i, end);
      expect(seg.contains('_bootstrap'), isFalse, reason: seg);
      expect(seg.contains('_serverStopped = true'), isTrue, reason: seg);
    });

    test('WebView 页有本地进程状态条 + 定时刷新（状态会自己更新）', () {
      final src = _src(webPath);
      expect(src.contains('Timer.periodic('), isTrue);
      expect(src.contains('_poll?.cancel()'), isTrue);
      expect(src.contains('Widget _localBar('), isTrue);
      expect(src.contains('_refreshLocal'), isTrue);
    });

    test('服务面板有本地页面服务状态卡与轮询刷新', () {
      final src = _src(panelPath);
      expect(src.contains('Widget _pageServerCard('), isTrue);
      expect(src.contains('Widget _localStatusTile('), isTrue);
      expect(src.contains('Timer.periodic('), isTrue);
      expect(src.contains('_poll?.cancel()'), isTrue);
    });
  });

  group('pubspec：assets/artex_web 的每个子目录都要声明（Flutter 目录不递归）', () {
    test('所有含文件的目录都在 assets 列表里', () {
      final root = Directory('assets/artex_web');
      if (!root.existsSync()) {
        return; // 精简工作副本（不含 assets）时跳过
      }
      final declared = <String>{};
      for (final line in _src('pubspec.yaml').split('\n')) {
        final m = RegExp(r'^\s*-\s+(assets/\S+)\s*$').firstMatch(line);
        if (m != null) declared.add(m.group(1)!);
      }
      final missing = <String>[];
      void walk(Directory d, String rel) {
        var hasFile = false;
        for (final e in d.listSync()) {
          if (e is File) {
            hasFile = true;
          } else if (e is Directory) {
            final name = e.path.substring(e.path.lastIndexOf('/') + 1);
            walk(e, '$rel$name/');
          }
        }
        if (hasFile && !declared.contains(rel)) missing.add(rel);
      }

      final rootName = root.path.split('/').last;
      walk(root, 'assets/$rootName/');
      expect(missing, isEmpty,
          reason: '这些目录没在 pubspec.yaml 的 assets 里声明，打包后会 404：\n'
              '${missing.join('\n')}');
    });
  });
}
