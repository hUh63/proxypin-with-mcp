import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 「大块偏好值」的落盘存储。
///
/// 为什么需要：SharedPreferences（Android 上是 DataStore）每次启动都要整份读出
/// 再解析。文本对比页的会话 / 历史 / 基线合起来最多能有 2MB 的 JSON —— 塞在偏好
/// 里等于每次冷启动白读 2MB，Android 上还容易在主线程卡住甚至 ANR。
///
/// 超过 [threshold] 的值改存到应用目录下的文件，偏好里只留一行指针
/// （`file:<name>`，几十字节），读取时再按需加载。
///
/// 兼容：偏好里如果躺着旧版的完整值（不以指针前缀开头），[read] 原样返回，
/// 下次 [write] 时自动迁到文件，用户升级后旧会话不会丢。
class KvFileStore {
  KvFileStore._();

  /// 超过这个长度（字符）就走文件。小值留在偏好里读起来更快。
  static const int threshold = 24 * 1024;

  /// 偏好里存的指针前缀。
  static const String _pointer = 'file:';

  static Directory? _dir;

  static Future<Directory> _baseDir() async {
    final cached = _dir;
    if (cached != null) return cached;
    final root = await getApplicationSupportDirectory();
    final dir = Directory('${root.path}${Platform.pathSeparator}kv_store');
    if (!await dir.exists()) await dir.create(recursive: true);
    return _dir = dir;
  }

  /// 键名里可能有 `/`、`:` 等路径敏感字符，统一替换掉。
  static String _fileName(String key) =>
      '${key.replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_')}.txt';

  static Future<File> _fileOf(String name) async =>
      File('${(await _baseDir()).path}${Platform.pathSeparator}$name');

  static Future<String?> read(String key) async {
    try {
      final raw = await SharedPreferencesAsync().getString(key);
      if (raw == null || raw.isEmpty) return null;
      // 旧版把完整值存偏好里 —— 原样返回
      if (!raw.startsWith(_pointer)) return raw;
      final file = await _fileOf(raw.substring(_pointer.length));
      if (!await file.exists()) return null;
      return await file.readAsString();
    } catch (e, s) {
      logger.w('KvFileStore.read($key) failed: $e\n$s');
      return null;
    }
  }

  static Future<void> write(String key, String value) async {
    final prefs = SharedPreferencesAsync();
    String? oldName;
    try {
      final old = await prefs.getString(key);
      if (old != null && old.startsWith(_pointer)) {
        oldName = old.substring(_pointer.length);
      }
      if (value.length <= threshold) {
        await prefs.setString(key, value);
        if (oldName != null) await _deleteFile(oldName);
        return;
      }
      final dir = await _baseDir();
      final name = _fileName(key);
      final target = File('${dir.path}${Platform.pathSeparator}$name');
      final tmp = File('${target.path}.tmp');
      // 先写临时文件再改名：写到一半被杀也不会把上一份存档弄成半截
      await tmp.writeAsString(value, flush: true);
      if (await target.exists()) await target.delete();
      await tmp.rename(target.path);
      await prefs.setString(key, '$_pointer$name');
      if (oldName != null && oldName != name) await _deleteFile(oldName);
    } catch (e, s) {
      logger.w('KvFileStore.write($key) failed: $e\n$s');
      // 兜底：至少把值留在偏好里（宁可下次启动慢一点，也别丢用户的内容）
      try {
        await prefs.setString(key, value);
      } catch (_) {}
    }
  }

  /// 清理目录里没人引用的文件。
  ///
  /// 键改名、或者某一版改用别的存储之后，旧文件会留在 `kv_store/` 里再也读不到
  /// （用户看不到，但占着磁盘）。这里按「当前仍在用的键」反推该保留哪些文件名，
  /// 其余删掉。[liveKeys] 由调用方给（清单只可能在代码里，不能靠猜）。
  static Future<void> gc(Iterable<String> liveKeys) async {
    try {
      final dir = await _baseDir();
      final keep = {for (final k in liveKeys) _fileName(k)};
      await for (final e in dir.list()) {
        if (e is! File) continue;
        final name = e.path.split(Platform.pathSeparator).last;
        if (name.endsWith('.tmp')) {
          // 上次写到一半被杀留下的临时文件
          try {
            await e.delete();
          } catch (_) {}
          continue;
        }
        if (!keep.contains(name)) {
          try {
            await e.delete();
          } catch (_) {}
        }
      }
    } catch (e, s) {
      logger.w('KvFileStore.gc failed: $e\n$s');
    }
  }

  static Future<void> remove(String key) async {
    try {
      final prefs = SharedPreferencesAsync();
      final old = await prefs.getString(key);
      if (old != null && old.startsWith(_pointer)) {
        await _deleteFile(old.substring(_pointer.length));
      }
      await prefs.remove(key);
    } catch (e, s) {
      logger.w('KvFileStore.remove($key) failed: $e\n$s');
    }
  }

  static Future<void> _deleteFile(String name) async {
    try {
      final f = await _fileOf(name);
      if (await f.exists()) await f.delete();
    } catch (_) {
      // 删不掉就留着，不影响下一次写入（同名会覆盖）
    }
  }
}
