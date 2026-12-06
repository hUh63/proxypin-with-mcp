import 'dart:convert';
import 'dart:io';

import 'package:proxypin/network/util/logger.dart';

/// Linux 系统代理的「覆盖前备份 / 关闭时恢复」。
///
/// 我们用 `proxy_manager` 覆盖系统代理，关闭代理时它会**清空**代理设置 ——
/// 用户原本配的公司代理 / 内网代理就这么没了，而且下次还得手动重配。
///
/// 这里在覆盖之前把原值存一份，关代理时优先还原；没有备份才退回清空。
///
/// 覆盖范围：
///  - GNOME 系（`gsettings`）：`org.gnome.system.proxy` 的 mode /
///    use-same-proxy / ignore-hosts 与 http/https/ftp/socks 的 host/port；
///  - KDE：`kioslaverc` 整文件（KIO 的代理配置就在这一个文件里）；
///  - 其它桌面（xfce 等）：直接返回 false，退回原来的清空行为。
///
/// 值的存取都用 **`gsettings get` 的原始输出**：它本来就是这个 set 想要的
/// GVariant 文本格式（`'127.0.0.1'`、`['localhost']`），原样存原样写，
/// 不需要解析再拼引号 —— 那是这类实现最容易把用户配置写坏的地方。
class LinuxProxyBackup {
  LinuxProxyBackup._();

  static const String _root = 'org.gnome.system.proxy';

  /// (schema, key) 组合
  static const List<List<String>> _gnomeKeys = [
    [_root, 'mode'],
    [_root, 'use-same-proxy'],
    [_root, 'ignore-hosts'],
    ['$_root.http', 'host'],
    ['$_root.http', 'port'],
    ['$_root.https', 'host'],
    ['$_root.https', 'port'],
    ['$_root.ftp', 'host'],
    ['$_root.ftp', 'port'],
    ['$_root.socks', 'host'],
    ['$_root.socks', 'port'],
  ];

  static const int _version = 1;

  /// 备份文件（放用户主目录，与上游保持一致）
  static File? _file() {
    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) return null;
    return File('$home/.proxypin/system_proxy_backup.json');
  }

  static bool get _isKde =>
      (Platform.environment['XDG_CURRENT_DESKTOP'] ?? '').toUpperCase().split(':').contains('KDE');

  static String? _kdeConfigPath() {
    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) return null;
    final configHome = Platform.environment['XDG_CONFIG_HOME'];
    final base = (configHome != null && configHome.isNotEmpty) ? configHome : '$home/.config';
    return '$base/kioslaverc';
  }

  static String? get backupPath => _file()?.path;

  /// 备份当前系统代理。已有备份时不覆盖（保留「最初的值」）。
  ///
  /// 返回 true 表示存在有效备份（本次写入或之前就写过）。
  static Future<bool> snapshot() async {
    final file = _file();
    if (file == null) return false;
    try {
      if (await file.exists()) return true;

      final map = <String, dynamic>{'version': _version};
      if (_isKde) {
        final path = _kdeConfigPath();
        if (path != null) {
          final kde = File(path);
          if (await kde.exists()) {
            map['kde'] = await kde.readAsString();
          }
        }
      }
      final gnome = <String, String>{};
      for (final key in _gnomeKeys) {
        final value = await _get(key[0], key[1]);
        if (value != null) gnome['${key[0]}|${key[1]}'] = value;
      }
      if (gnome.isNotEmpty) map['gnome'] = gnome;
      // 什么都没读到（不是 GNOME/KDE，或没有 gsettings）：别写一个空备份骗自己
      if (map.length <= 1) return false;

      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode(map));
      logger.i('backed up Linux system proxy to ${file.path}');
      return true;
    } catch (e) {
      logger.w('Linux proxy snapshot failed: $e');
      return false;
    }
  }

  /// 还原备份。返回 false 表示没有备份或还原失败（调用方应退回清空）。
  static Future<bool> restore({bool keepBackup = false}) async {
    final file = _file();
    if (file == null) return false;
    try {
      if (!await file.exists()) return false;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return false;

      final gnome = decoded['gnome'];
      if (gnome is Map) {
        for (final entry in gnome.entries) {
          final parts = entry.key.toString().split('|');
          if (parts.length != 2) continue;
          final value = entry.value;
          if (value is! String) continue;
          await _set(parts[0], parts[1], value);
        }
      }

      final kde = decoded['kde'];
      if (kde is String && kde.isNotEmpty) {
        final path = _kdeConfigPath();
        if (path != null) {
          await File(path).writeAsString(kde);
        }
      }

      if (!keepBackup) await file.delete();
      logger.i('restored Linux system proxy settings');
      return true;
    } catch (e) {
      logger.w('Linux proxy restore failed (falling back to clearing): $e');
      return false;
    }
  }

  /// 丢掉备份（用户显式「清除系统代理残留」时用）。
  static Future<void> clear() async {
    try {
      final file = _file();
      if (file != null && await file.exists()) await file.delete();
    } catch (e) {
      logger.d('clear Linux proxy backup failed: $e');
    }
  }

  static Future<String?> _get(String schema, String key) async {
    try {
      final r = await Process.run('gsettings', ['get', schema, key]);
      if (r.exitCode != 0) return null;
      return r.stdout.toString().trim();
    } catch (_) {
      return null;
    }
  }

  static Future<void> _set(String schema, String key, String value) async {
    try {
      // value 作为单个 argv 传进去，不经过 shell —— 里面带引号/方括号都安全。
      final r = await Process.run('gsettings', ['set', schema, key, value]);
      if (r.exitCode != 0) {
        logger.d('gsettings set $schema $key failed: ${r.stderr}');
      }
    } catch (e) {
      logger.d('gsettings set $schema $key error: $e');
    }
  }
}
