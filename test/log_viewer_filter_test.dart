import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/ui/component/log_viewer_page.dart';

/// `LogManager` 的纯逻辑口径（不渲染任何 Widget）。
///
/// 重点锁住原来那两个 bug：
///  * 开了搜索之后级别过滤被 `searchLogs` 整体覆盖 → 选了 ERROR 还能看到 INFO；
///  * 底部统计栏每帧全表扫 5 遍（改成 countsByLevel 一次扫完）后的计数口径。
void main() {
  final manager = LogManager();

  setUp(() {
    manager.startRecording();
    manager.clear();
  });

  tearDown(() {
    manager.clear();
  });

  void seed() {
    manager.d('net', '握手开始');
    manager.i('net', '连接已建立');
    manager.w('net', '响应较慢');
    manager.e('net', '证书校验失败');
  }

  group('filterLogs', () {
    test('不带条件返回全部，且新的在前', () {
      seed();
      final all = manager.filterLogs();
      expect(all.length, 4);
      expect(all.first.level, LogLevel.error); // insert(0) → 最新在前
    });

    test('只按级别过滤', () {
      seed();
      final errors = manager.filterLogs(level: LogLevel.error);
      expect(errors.length, 1);
      expect(errors.single.message, '证书校验失败');
    });

    test('只按关键字过滤（命中 message 或 tag）', () {
      seed();
      expect(manager.filterLogs(query: '连接').length, 1);
      expect(manager.filterLogs(query: 'NET').length, 4); // tag 也参与匹配
      expect(manager.filterLogs(query: '不存在的词').isEmpty, isTrue);
    });

    test('级别 + 关键字同时生效（搜索不再顶掉级别过滤）', () {
      seed();
      // 关键字 'net' 命中全部 tag，但级别限定 ERROR → 只剩 1 条。
      final hit = manager.filterLogs(level: LogLevel.error, query: 'net');
      expect(hit.length, 1);
      expect(hit.single.level, LogLevel.error);
      // 级别过滤保留，但关键字不命中任何 error 日志 → 空。
      expect(manager.filterLogs(level: LogLevel.error, query: '连接').isEmpty, isTrue);
    });
  });

  group('countsByLevel / length', () {
    test('各等级计数与总条数一致', () {
      seed();
      final counts = manager.countsByLevel;
      expect(counts[LogLevel.debug], 1);
      expect(counts[LogLevel.info], 1);
      expect(counts[LogLevel.warning], 1);
      expect(counts[LogLevel.error], 1);
      expect(manager.length, 4);
      expect(counts.values.reduce((a, b) => a + b), manager.length);
    });

    test('没见过的等级是 0 而不是缺 key', () {
      manager.i('t', 'x');
      final counts = manager.countsByLevel;
      expect(counts[LogLevel.debug], 0);
      expect(counts[LogLevel.error], 0);
    });
  });

  group('revision', () {
    test('增删日志都会推进序号（日志页据此跳过无效刷新）', () {
      final before = manager.revision;
      manager.i('t', '一条日志');
      final afterAdd = manager.revision;
      expect(afterAdd, isNot(before));

      manager.clear();
      expect(manager.revision, isNot(afterAdd));
    });

    test('停止录制后新日志不入库，序号也不变', () {
      manager.stopRecording();
      final before = manager.revision;
      manager.e('t', '不该进来');
      expect(manager.revision, before);
      expect(manager.length, 0);
    });
  });

  test('超过 500 条时淘汰最旧的（列表无界增长保护仍然有效）', () {
    for (var i = 0; i < 520; i++) {
      manager.i('t', 'msg-$i');
    }
    expect(manager.length, 500);
    expect(manager.getLogs().first.message, 'msg-519');
    expect(manager.getLogs().last.message, 'msg-20');
  });
}
