import 'dart:io';
import 'package:proxypin/network/util/cert/cert_data.dart';
import 'package:proxypin/network/util/logger.dart';

class CertInstaller {
  static Future<bool> installCertificate(File certFile) async {
    try {
      if (Platform.isMacOS) {
        // 使用 security add-trusted-cert 安装证书到登录钥匙串并设为信任根
        final result = await Process.run('security', [
          'add-trusted-cert',
          '-r',
          'trustRoot',
          '-k',
          '${Platform.environment['HOME']}/Library/Keychains/login.keychain-db',
          certFile.path,
        ]);
        logger.d('security add-trusted-cert result: \\${result.stdout} \\${result.stderr}');
        return result.exitCode == 0;
      }

      if (Platform.isWindows) {
        // Windows: 使用 certutil 命令行安装证书到根证书存储区
        final result = await Process.run('certutil', [
          '-addstore',
          '-user',
          'Root',
          certFile.path,
        ]);
        logger.d('certutil addstore result: \\${result.stdout} \\${result.stderr}');
        return result.exitCode == 0;
      }

      if (Platform.isLinux) {
        // 上游 #661：Linux 上普通用户写不进系统信任库，
        // 旧实现直接 copy，权限不足就静默失败（用户只看到“安装失败”）。
        return await _installOnLinux(certFile);
      }

      // 其他平台已预留，可通过平台通道扩展
      return false;
    } catch (e) {
      logger.e('Failed to install certificate: $e');
      return false;
    }
  }

  /// Linux 证书安装（上游 #661）：分三步，尽量让普通用户也能装上。
  ///
  /// 1) 直接写系统信任库（以 root 运行时可用）；
  /// 2) 失败则用 pkexec 提权（桌面环境会弹出图形授权框）；
  /// 3) 再失败则装进用户级 NSS 库 ~/.pki/nssdb（Chrome/Chromium 实际信任的是它，
  ///    需要 libnss3-tools 提供 certutil）。
  /// 三步都失败会写明原因，不再静默返回 false。
  /// Linux 各发行版的信任库目录（顺序无关，按「命令存在 + 目录存在」挑）。
  ///
  /// Linux 没有统一根证书库，写错目录会**静默无效**：
  ///  - Debian/Ubuntu: /usr/local/share/ca-certificates + update-ca-certificates
  ///  - openSUSE/SLE:  /etc/pki/trust/anchors + update-ca-certificates（只扫这个目录，
  ///                  写到 Debian 目录会返回 0 但完全不生效）
  ///  - Fedora/RHEL:   /etc/pki/ca-trust/source/anchors + update-ca-trust extract
  ///  - Arch:           p11-kit anchor + trust extract-compat
  static const String _debianAnchorDir = '/usr/local/share/ca-certificates';
  static const String _suseAnchorDir = '/etc/pki/trust/anchors';
  static const String _fedoraAnchorDir = '/etc/pki/ca-trust/source/anchors';
  static const String _p11kitAnchorDir = '/etc/ca-certificates/trust-source/anchors';

  /// 挑出「这份系统上真正生效」的 anchor 目录与刷新命令。
  static (String, List<String>)? _linuxTrustTarget() {
    String? debianRefresh;
    for (final path in const ['/usr/sbin/update-ca-certificates', '/usr/bin/update-ca-certificates']) {
      if (File(path).existsSync()) {
        debianRefresh = path;
        break;
      }
    }
    if (File('/usr/bin/update-ca-trust').existsSync() &&
        Directory(_fedoraAnchorDir).existsSync()) {
      return (_fedoraAnchorDir, ['/usr/bin/update-ca-trust', 'extract']);
    }
    if (debianRefresh != null && Directory(_suseAnchorDir).existsSync()) {
      return (_suseAnchorDir, [debianRefresh]);
    }
    if (debianRefresh != null) {
      return (_debianAnchorDir, [debianRefresh]);
    }
    if (File('/usr/bin/trust').existsSync()) {
      return (_p11kitAnchorDir, ['/usr/bin/trust', 'extract-compat']);
    }
    return null;
  }

  static Future<bool> _installOnLinux(File certFile) async {
    final last = certFile.uri.pathSegments.last;
    final certName = last.endsWith('.crt') ? last : '$last.crt';
    final target = _linuxTrustTarget();
    final anchorDir = target?.$1 ?? _debianAnchorDir;
    final refresh = target?.$2 ?? const ['update-ca-certificates'];
    final destPath = '$anchorDir/$certName';
    // 刷新命令可能带子命令（fedora 的 `update-ca-trust extract`），拼成一行 sh。
    final refreshCmd = refresh.map(_shellQuoteArg).join(' ');

    // 1) 直接写系统信任库（以 root 运行时可用）
    try {
      Directory(anchorDir).createSync(recursive: true);
      await certFile.copy(destPath);
      final result = await Process.run('sh', ['-c', refreshCmd]);
      logger.d('$refreshCmd: ${result.stdout} ${result.stderr}');
      if (result.exitCode == 0) return true;
    } catch (e) {
      logger.d('write system ca store ($anchorDir) failed (need root?), trying pkexec: $e');
    }

    // 2) pkexec 提权（图形授权）
    try {
      final res = await Process.run('pkexec', [
        'sh',
        '-c',
        'mkdir -p "\$2" && cp "\$1" "\$3" && $refreshCmd',
        'sh',
        certFile.path,
        anchorDir,
        destPath,
      ]);
      logger.d('pkexec install ca: ${res.stdout} ${res.stderr}');
      if (res.exitCode == 0) return true;
    } catch (e) {
      logger.d('pkexec install ca failed: $e');
    }

    // 3) 用户级 NSS 信任库（Chrome/Chromium）
    try {
      final home = Platform.environment['HOME'];
      if (home != null && home.isNotEmpty) {
        final db = '$home/.pki/nssdb';
        await Directory(db).create(recursive: true);
        for (final tool in ['certutil', 'nsscertutil']) {
          try {
            final add = await Process.run(tool, [
              '-d',
              'sql:$db',
              '-A',
              '-t',
              'C,,',
              '-n',
              'ProxyPin',
              '-i',
              certFile.path,
            ]);
            logger.d('$tool add user ca: ${add.stdout} ${add.stderr}');
            if (add.exitCode == 0) return true;
          } on ProcessException {
            continue; // 工具不存在，试下一个
          }
        }
      }
    } catch (e) {
      logger.d('install ca to user nss db failed: $e');
    }

    logger.w('install ca on linux failed: need root, or install libnss3-tools for user-level trust');
    return false;
  }

  /// 命令行的单引号转义（目录路径里理论上不该有空格，但别让它拼坏整条命令）。
  static String _shellQuoteArg(String s) => "'${s.replaceAll("'", "'\\''")}'";

  /// 检查证书是否已安装
  static Future<bool> isCertInstalled(File filePath, X509CertificateData caCert) async {
    String commonName = caCert.subject['2.5.4.3'] ?? 'ProxyPin CA';
    String? sha1 = caCert.sha1Thumbprint;
    logger.d('Checking if certificate is installed: CN=$commonName, SHA1=$sha1');
    try {
      if (Platform.isWindows) {
        List<String> args = ['-user', '-store', 'root'];
        if (sha1 != null) {
          args.add(sha1);
        }
        var res = await Process.run('certutil', args);
        return res.stdout.toString().toLowerCase().contains(commonName.toLowerCase());
      } else if (Platform.isMacOS) {
        var res = await Process.run('security', ['find-certificate', '-c', commonName]);

        if ((res.stdout as String).isNotEmpty) {
          // check if trusted
          var trustRes = await Process.run('security', ['verify-cert', '-c', filePath.path]);

          logger.d('security verify-cert $commonName result: ${trustRes.stdout} ${trustRes.stderr}');
          return (trustRes.stdout as String).contains('certificate verification successful');
        }
        return false;
      } else if (Platform.isLinux) {
        // 只检查 /usr/local/share/ca-certificates/ 下是否有对应证书文件
        final certName = filePath.uri.pathSegments.last.endsWith('.crt')
            ? filePath.uri.pathSegments.last
            : '${filePath.uri.pathSegments.last}.crt';

        var paths = [
          '/usr/local/share/ca-certificates/$certName',
          '/etc/ssl/certs/$certName',
        ];
        for (var p in paths) {
          if (await File(p).exists()) return true;
        }
        // 上游 #661：普通用户装的是用户级 NSS 库，这里一并检查
        final home = Platform.environment['HOME'];
        if (home != null && home.isNotEmpty) {
          try {
            final res = await Process.run('certutil', ['-d', 'sql:$home/.pki/nssdb', '-L']);
            if (res.exitCode == 0 && '${res.stdout}'.contains(commonName)) return true;
          } catch (_) {}
        }
        return false;
      }
    } catch (_) {}
    return false;
  }
}
