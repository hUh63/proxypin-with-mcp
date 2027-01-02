import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/utils/local_history.dart';

/// 覆盖 `LocalHistory.list()` 的行数口径（改成按字节数 0x0A 之后的行为）。
///
/// 条数/去重逻辑见 `local_history_test.dart`；这里只盯「行数 + 字节数」。
void main() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('lh_scan_');
    LocalHistory.overrideRoot = root;
    LocalHistory.maxEntries = 20;
    LocalHistory.maxBytes = 2 * 1024 * 1024;
  });

  tearDown(() {
    LocalHistory.overrideRoot = null;
    try {
      root.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<LocalSnapshot> onlySnapshot(String path) async {
    final list = await LocalHistory.list(path);
    expect(list.length, 1);
    return list.first;
  }

  test('单行文本算 1 行', () async {
    await LocalHistory.record('/p/a.txt', 'abc', epoch: 1000);
    final snap = await onlySnapshot('/p/a.txt');
    expect(snap.lines, 1);
    expect(snap.bytes, 3);
  });

  test('末尾没有换行：两行', () async {
    await LocalHistory.record('/p/a.txt', 'a\nb', epoch: 1000);
    expect((await onlySnapshot('/p/a.txt')).lines, 2);
  });

  test('以换行结尾时最后空行不算一行（和状态栏口径一致）', () async {
    await LocalHistory.record('/p/a.txt', 'a\nb\n', epoch: 1000);
    expect((await onlySnapshot('/p/a.txt')).lines, 2);
  });

  test('多字节中文不会被误当成换行', () async {
    // '你' 的 UTF-8 是 E4 BD A0，'好' 是 E5 A5 BD，都不含 0x0A；两字各 3 字节 + 两个换行。
    await LocalHistory.record('/p/a.txt', '你\n好\n', epoch: 1000);
    final snap = await onlySnapshot('/p/a.txt');
    expect(snap.lines, 2);
    expect(snap.bytes, 8);
  });

  test('多份快照各自的行数/字节数都正确', () async {
    await LocalHistory.record('/p/a.txt', 'one', epoch: 1000);
    await LocalHistory.record('/p/a.txt', 'one\ntwo\nthree', epoch: 2000);
    final list = await LocalHistory.list('/p/a.txt');
    expect(list.map((e) => e.lines).toList(), [1, 3]);
    expect(list.map((e) => e.bytes).toList(), [3, 13]);
  });

  test('内容相同的连续保存不会多留一份（去重走只读最新一份的路径）', () async {
    expect(await LocalHistory.record('/p/a.txt', 'same', epoch: 1000), isTrue);
    expect(await LocalHistory.record('/p/a.txt', 'same', epoch: 2000), isFalse);
    expect(await LocalHistory.record('/p/a.txt', 'same', epoch: 3000), isFalse);
    expect((await LocalHistory.list('/p/a.txt')).length, 1);
  });

  test('超过 maxEntries 时按时间戳删最旧，不依赖读取文件内容', () async {
    LocalHistory.maxEntries = 3;
    for (var i = 1; i <= 6; i++) {
      expect(await LocalHistory.record('/p/a.txt', 'v$i', epoch: 1000 + i), isTrue);
    }
    final list = await LocalHistory.list('/p/a.txt');
    expect(list.map((e) => e.epoch).toList(), [1004, 1005, 1006]);
  });
}
