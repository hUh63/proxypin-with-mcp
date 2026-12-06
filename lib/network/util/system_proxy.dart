/*
 * Copyright 2023 Hongen Wang All rights reserved.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      https://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

import 'dart:io';

import 'package:proxypin/network/channel/host_port.dart';
import 'package:proxypin/network/util/linux_proxy_backup.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/utils/ip.dart';
import 'package:proxypin/utils/lang.dart';
import 'package:proxy_manager/proxy_manager.dart';

/// @author wanghongen
/// 2023/7/26
class SystemProxy {
  static SystemProxy? _instance;

  ///单例
  static SystemProxy get instance {
    if (_instance == null) {
      if (Platform.isMacOS) {
        _instance = MacSystemProxy();
      } else if (Platform.isWindows) {
        _instance = WindowsSystemProxy();
      } else if (Platform.isLinux) {
        _instance = LinuxSystemProxy();
      } else {
        _instance = SystemProxy();
      }
    }
    return _instance!;
  }

  ///获取代理忽略地址
  static String get proxyPassDomains {
    if (Platform.isMacOS) {
      return '';
    }
    if (Platform.isWindows) {
      return '';
    }

    if (Platform.isAndroid) {
      return 'localhost;127.0.0.1;10.0.0.0/8;172.16.0.0/12;192.168.0.0/16';
    }
    if (Platform.isIOS) {
      return '';
    }

    return '';
  }

  ///获取系统代理
  static Future<ProxyInfo?> getSystemProxy(ProxyTypes types) async {
    return instance._getSystemProxy(types);
  }

  /// 设置系统代理。
  ///
  /// [host] 默认本机。**用外部代理时必须传外部代理的 host** —— 直接把系统代理
  /// 指向外部代理（少一次本地转发），此前调用方只传了 port，host 被写死成
  /// 127.0.0.1，外部代理在另一台机器上时等于把系统代理指向本机一个没人监听的
  /// 端口，浏览器直接断网。
  static Future<void> setSystemProxy(int port, bool sslSetting, String proxyPassDomains,
      {String host = '127.0.0.1'}) async {
    await instance._setSystemProxy(port, sslSetting, proxyPassDomains, host: host);
  }

  ///设置Https代理启用状态
  static void setSslProxyEnable(bool proxyEnable, port) {
    instance._setSslProxyEnable(proxyEnable, port);
  }

  /// 设置系统代理
  /// @param sslSetting 是否设置https代理只在mac中有效
  static Future<void> setSystemProxyEnable(int port, bool enable, bool sslSetting,
      {required String passDomains, String host = '127.0.0.1'}) async {
    //启用系统代理
    if (enable) {
      await setSystemProxy(port, sslSetting, passDomains, host: host);
      return;
    }

    await instance._setProxyEnable(enable, sslSetting);
  }

  ///设置代理忽略地址
  static Future<void> setProxyPassDomains(String proxyPassDomains) async {
    instance._setProxyPassDomains(proxyPassDomains);
  }

  /// 清除系统代理残留（上游 #886 的救援手段）。
  ///
  /// 应用异常退出/被强杀/卸载后，系统代理可能仍指向 `127.0.0.1:<端口>`，
  /// 而那个端口已经没人监听——结果是浏览器打不开任何网页，用户却找不到原因。
  /// 这里关闭系统代理并清掉代理地址，把网络恢复原状。
  static Future<void> resetSystemProxy() async {
    await instance._resetSystemProxy();
  }

  //子类抽象方法

  ///获取系统代理
  Future<ProxyInfo?> _getSystemProxy(ProxyTypes types) async {
    return null;
  }

  ///设置系统代理
  Future<void> _setSystemProxy(int port, bool sslSetting, String proxyPassDomains,
      {String host = '127.0.0.1'}) async {
    ProxyManager manager = ProxyManager();
    await manager.setAsSystemProxy(sslSetting ? ProxyTypes.https : ProxyTypes.http, host, port);
    setProxyPassDomains(proxyPassDomains);
  }

  ///设置代理是否启用
  Future<void> _setProxyEnable(bool proxyEnable, bool sslSetting) async {
    ProxyManager manager = ProxyManager();
    await manager.cleanSystemProxy();
  }

  ///设置Https代理启用状态
  Future<bool> _setSslProxyEnable(bool proxyEnable, int port) async {
    return false;
  }

  ///设置代理忽略地址
  Future<void> _setProxyPassDomains(String proxyPassDomains) async {}

  /// 清除系统代理残留（上游 #886）。默认：关闭系统代理开关。
  /// 需要额外清理地址/自动配置的平台可覆写。
  Future<void> _resetSystemProxy() async {
    await _setProxyEnable(false, true);
  }
}

class MacSystemProxy implements SystemProxy {
  /// 取 `Key: value` 输出行里第一个冒号之后的内容（IPv6 地址里还有冒号）。
  static String _valueAfterColon(String line) {
    final idx = line.indexOf(':');
    return idx < 0 ? '' : line.substring(idx + 1).trim();
  }

  static String? _hardwarePort;

  // Helper to safely quote a string for sh (single-quote and escape any internal single quotes)
  static String _shellQuote(String s) {
    // Replace ' with '\'' which is the safe way to include single quotes inside single-quoted strings in shell
    return "'${s.replaceAll("'", "'\\''")}'";
  }

  ///获取系统代理
  @override
  Future<ProxyInfo?> _getSystemProxy(ProxyTypes proxyTypes) async {
    _hardwarePort = _hardwarePort ?? await hardwarePort();

    // ensure we have a name
    if (_hardwarePort == null || _hardwarePort!.isEmpty) {
      logger.e('hardwarePort is empty, cannot get system proxy');
      return null;
    }

    final quotedName = _shellQuote(_hardwarePort!);

    var result = await Process.run('bash', [
      '-c',
      'networksetup ${proxyTypes == ProxyTypes.http ? '-getwebproxy' : '-getsecurewebproxy'} $quotedName'
    ]).then((results) => results.stdout.toString().split('\n'));

    // defensive parsing: find lines safely
    String enabledLine = result.firstWhere((item) => item.contains('Enabled'), orElse: () => '');
    if (enabledLine.isEmpty) {
      logger.e('Failed to parse Enabled line from networksetup output: ${result.join('\n')}');
      return null;
    }

    var proxyEnableParts = enabledLine.trim().split(RegExp(r":\s*"));
    var proxyEnable = proxyEnableParts.length > 1 ? proxyEnableParts[1] : 'No';
    if (proxyEnable == 'No') {
      return null;
    }

    String serverLine = result.firstWhere((item) => item.contains('Server'), orElse: () => '');
    String portLine = result.firstWhere((item) => item.contains('Port'), orElse: () => '');
    if (serverLine.isEmpty || portLine.isEmpty) {
      logger.e('Failed to parse Server/Port from networksetup output: ${result.join('\n')}');
      return null;
    }

    // 不能直接 split(RegExp(r":\s*"))[1]：Server 行写 IPv6（`Server: ::1`）时
    // 切出来是空串，端口行被系统清空时 int.parse('') 直接抛 FormatException。
    final proxyServer = _valueAfterColon(serverLine);
    final proxyPort = int.tryParse(_valueAfterColon(portLine));
    if (proxyEnable == 'Yes' && proxyServer.isNotEmpty && proxyPort != null) {
      return ProxyInfo.of(proxyServer, proxyPort);
    }
    return null;
  }

  ///mac设置代理地址
  @override
  Future<bool> _setSystemProxy(int port, bool sslSetting, String proxyPassDomains,
      {String host = '127.0.0.1'}) async {
    _hardwarePort = _hardwarePort ?? await hardwarePort();
    if (_hardwarePort == null || _hardwarePort!.isEmpty) {
      logger.e('hardwarePort is empty, cannot set system proxy');
      return false;
    }

    final quotedName = _shellQuote(_hardwarePort!);
    var bypass = proxyPassDomains.replaceAll(";", " ");
    if (bypass.isEmpty) {
      bypass = '""';
    }

    List<String> commands = [
      'networksetup -setwebproxy $quotedName $host $port',
      sslSetting == true ? 'networksetup -setsecurewebproxy $quotedName $host $port' : '',
      'networksetup -setproxybypassdomains $quotedName $bypass',
      'networksetup -setsocksfirewallproxystate $quotedName off',
    ];
    // 原来这里是 print：设置系统代理每次都会往 stdout 打一串命令，桌面发布版
    // 也一样（print 在 release 里照样输出），既吵又暴露用户网络配置。
    logger.d("Running commands:\n${commands.where((c) => c.isNotEmpty).join('\n')}");
    var results = await Process.run('bash', ['-c', _concatCommands(commands)]);
    logger.d('set proxyServer, name: $_hardwarePort, exitCode: ${results.exitCode}, stdout: ${results.stdout}');
    bool success = results.exitCode == 0;
    if (!success) {
      logger.e('setSystemProxy failed, stderr: ${results.stderr}');
      return setProxyWithAuth(commands);
    }
    return success;
  }

  ///设置Https代理
  @override
  Future<bool> _setSslProxyEnable(bool proxyEnable, port) async {
    var name = _hardwarePort ?? await hardwarePort();
    if (name.isEmpty) {
      logger.e('hardwarePort is empty, cannot set ssl proxy state');
      return false;
    }
    final quotedName = _shellQuote(name);

    List<String> commands = [
      proxyEnable
          ? 'networksetup -setsecurewebproxy $quotedName 127.0.0.1 $port'
          : 'networksetup -setsecurewebproxystate $quotedName off'
    ];

    var results = await Process.run('bash', ['-c', _concatCommands(commands)]);
    bool success = results.exitCode == 0;
    if (!success) {
      logger.e('setSystemProxy failed, stderr: ${results.stderr}');
      return setProxyWithAuth(commands);
    }
    return success;
  }

  ///mac获取当前网络名称
  static Future<String> hardwarePort() async {
    var name = await networkName();
    // Use a safer pipeline that avoids embedding awk's $2 (which complicates Dart string quoting).
    // This command finds the Device line, takes the following Hardware Port line, and extracts the part after ':'
    var cmd =
        'networksetup -listnetworkserviceorder | grep "Device: ${name}" -A 1 | grep "Hardware Port" | cut -d: -f2 | sed -n \'1p\'';
    var results = await Process.run('bash', ['-c', cmd]);
    var out = results.stdout.toString().trim();
    if (out.isEmpty) return '';
    // split on newlines or commas and take the first non-empty token
    var parts = out.split(RegExp(r"[\r\n,]+"));
    return parts.first.trim();
  }

  ///设置代理忽略地址
  @override
  Future<void> _setProxyPassDomains(String proxyPassDomains) async {
    _hardwarePort ??= await hardwarePort();
    if (_hardwarePort == null || _hardwarePort!.isEmpty) {
      logger.e('hardwarePort is empty, cannot set proxy bypass domains');
      return;
    }
    final quotedName = _shellQuote(_hardwarePort!);
    var pass = proxyPassDomains.replaceAll(";", " ");
    if (pass.isEmpty) {
      pass = '""';
    }
    var results = await Process.run('bash', ['-c', 'networksetup -setproxybypassdomains $quotedName $pass']);
    logger.d('set proxyPassDomains, name: $_hardwarePort, exitCode: ${results.exitCode}, stdout: ${results.stdout}');
  }

  ///mac设置代理是否启用
  @override
  Future<void> _setProxyEnable(bool proxyEnable, bool sslSetting) async {
    var proxyMode = proxyEnable ? 'on' : 'off';
    _hardwarePort ??= await hardwarePort();
    if (_hardwarePort == null || _hardwarePort!.isEmpty) {
      logger.e('hardwarePort is empty, cannot set proxy enable state');
      return;
    }
    logger.d('set proxyEnable: $proxyEnable, name: $_hardwarePort');
    final quotedName = _shellQuote(_hardwarePort!);
    List<String> commands = [
      'networksetup -setwebproxystate $quotedName $proxyMode',
      sslSetting ? 'networksetup -setsecurewebproxystate $quotedName $proxyMode' : ''
    ];

    var results = await Process.run('bash', ['-c', _concatCommands(commands)]);

    if (results.exitCode != 0) {
      logger.e('setProxyEnable failed, stderr: ${results.stderr}');
      await setProxyWithAuth(commands);
    }
  }

  Future<bool> setProxyWithAuth(List<String> commands) async {
    // 使用 quoted form of 确保 shell 指令被 AppleScript 正确转义
    String script = 'do shell script "${commands.join('; ')}" with administrator privileges';
    try {
      final result = await Process.run('osascript', ['-e', script]);
      bool success = result.exitCode == 0;
      if (!success) {
        logger.e("操作失败或用户取消: ${result.stderr}");
      }
      return success;
    } catch (e) {
      logger.e("执行 AppleScript 出错: $e");
      return false;
    }
  }

  static String _concatCommands(List<String> commands) {
    return commands.where((element) => element.isNotEmpty).join(' && ');
  }

  /// 上游 #886：macOS 残留清理——关闭各网络服务的 HTTP / HTTPS 代理
  @override
  Future<void> _resetSystemProxy() async {
    try {
      await _setProxyEnable(false, true);
      logger.i('已清除 macOS 系统代理残留');
    } catch (e, t) {
      logger.e('清除 macOS 系统代理残留失败', error: e, stackTrace: t);
    }
  }
}

class WindowsSystemProxy extends SystemProxy {
  /// 解析注册表里的 ProxyServer 值。
  ///
  /// 形如 `127.0.0.1:8080`、`[::1]:8080`、`http=127.0.0.1:8080;https=...`（后者由调用方
  /// 先拆开）。不能简单 `split(":")[1]`：IPv6 会切出空串，没有端口时直接 RangeError。
  static (String, int)? _splitHostPort(String raw) {
    var value = raw.trim();
    if (value.isEmpty) {
      return null;
    }
    // 分协议写法 `http=host:port` 只取第一个
    final eq = value.indexOf('=');
    if (eq > 0 && !value.startsWith('[')) {
      value = value.substring(eq + 1);
      final semi = value.indexOf(';');
      if (semi > 0) {
        value = value.substring(0, semi);
      }
      value = value.trim();
    }
    if (value.startsWith('[')) {
      final close = value.indexOf(']');
      if (close < 0) {
        return null;
      }
      final host = value.substring(1, close);
      final rest = value.substring(close + 1);
      if (!rest.startsWith(':')) {
        return null;
      }
      final port = int.tryParse(rest.substring(1).trim());
      return port == null ? null : (host, port);
    }
    final idx = value.lastIndexOf(':');
    if (idx <= 0) {
      return null;
    }
    final port = int.tryParse(value.substring(idx + 1).trim());
    if (port == null) {
      return null;
    }
    return (value.substring(0, idx), port);
  }

  ///设置windows代理是否启用
  @override
  Future<void> _setProxyEnable(bool proxyEnable, bool sslSetting) async {
    await _internetSettings('add', ['ProxyEnable', '/t', 'REG_DWORD', '/f', '/d', proxyEnable ? '1' : '0']);
  }

  ///获取系统代理
  @override
  Future<ProxyInfo?> _getSystemProxy(ProxyTypes types) async {
    // 全新 Windows 配置 / 被组策略或清理工具删过时，注册表里可能没有
    // ProxyEnable 值：旧实现 where(...).first 直接抛 Bad state: No element，
    // 而下面的 .catchError 只挂在后一个 Future 上，保护不到这里。
    final results = await _internetSettings('query', ['ProxyEnable']);
    final proxyEnableLine =
        results.split('\r\n').where((item) => item.contains('ProxyEnable')).firstOrNull?.trim();
    if (proxyEnableLine == null || proxyEnableLine.isEmpty || !proxyEnableLine.endsWith('1')) {
      return null;
    }

    return _internetSettings('query', ['ProxyServer']).then((results) {
      var proxyServerLine = results.split('\r\n').where((item) => item.contains('ProxyServer')).firstOrNull;
      var proxyServerLineSplits = proxyServerLine?.split(RegExp(r"\s+"));

      if (proxyServerLineSplits == null || proxyServerLineSplits.length < 2) {
        return null;
      }

      var proxyLine = proxyServerLineSplits[proxyServerLineSplits.length - 1];
      if (proxyLine.startsWith("http://") || proxyLine.startsWith("https:///")) {
        proxyLine = proxyLine.replaceFirst("http://", "").replaceFirst("https:///", "");
      }

      final parsed = _splitHostPort(proxyLine);
      if (parsed == null) {
        logger.w('无法解析系统代理地址: $proxyLine');
        return null;
      }
      logger.d("${parsed.$1}:${parsed.$2}");
      return ProxyInfo.of(parsed.$1, parsed.$2);
    }).catchError((e) {
      logger.e('getSystemProxy error', error: e, stackTrace: StackTrace.current);
      return null;
    });
  }

  ///设置代理忽略地址
  @override
  Future<void> _setProxyPassDomains(String proxyPassDomains) async {
    var results = await _internetSettings('add', ['ProxyOverride', '/t', 'REG_SZ', '/d', proxyPassDomains, '/f']);
    logger.i('set proxyPassDomains, stdout: $results');
  }

  static Future<String> _internetSettings(String cmd, List<String> args) async {
    return Process.run('reg', [
      cmd,
      'HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings',
      '/v',
      ...args,
    ]).then((results) => results.stdout.toString());
  }

  /// 上游 #886：Windows 残留清理——关掉开关、清空代理地址、删掉自动配置脚本（PAC）。
  /// 只清开关的话，PAC 或残留地址仍可能让浏览器走上已经不存在的代理端口。
  @override
  Future<void> _resetSystemProxy() async {
    try {
      await _internetSettings('add', ['ProxyEnable', '/t', 'REG_DWORD', '/f', '/d', '0']);
      await _internetSettings('add', ['ProxyServer', '/t', 'REG_SZ', '/f', '/d', '']);
      await Process.run('reg', [
        'delete',
        'HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings',
        '/v',
        'AutoConfigURL',
        '/f',
      ]);
      logger.i('已清除 Windows 系统代理残留');
    } catch (e, t) {
      logger.e('清除 Windows 系统代理残留失败', error: e, stackTrace: t);
    }
  }
}

class LinuxSystemProxy extends SystemProxy {
  @override
  Future<void> _setSystemProxy(int port, bool sslSetting, String proxyPassDomains,
      {String host = '127.0.0.1'}) async {
    // 覆盖之前先把用户原来的系统代理存一份，关闭时好还原（见 linux_proxy_backup）。
    await LinuxProxyBackup.snapshot();

    ProxyManager manager = ProxyManager();

    await manager.setAsSystemProxy(ProxyTypes.http, host, port);
    if (sslSetting) await manager.setAsSystemProxy(ProxyTypes.https, host, port);

    SystemProxy.setProxyPassDomains(proxyPassDomains);
  }

  ///linux 获取代理
  @override
  Future<ProxyInfo?> _getSystemProxy(ProxyTypes types) async {
    var mode = await Process.run("gsettings", ["get", "org.gnome.system.proxy", "mode"])
        .then((value) => value.stdout.toString().trim());
    if (mode.contains("manual")) {
      var hostFuture = Process.run("gsettings", ["get", "org.gnome.system.proxy.${types.name}", "host"])
          .then((value) => value.stdout.toString().trim());
      var portFuture = Process.run("gsettings", ["get", "org.gnome.system.proxy.${types.name}", "port"])
          .then((value) => value.stdout.toString().trim());

      return Future.wait([hostFuture, portFuture]).then((value) {
        var host = Strings.trimWrap(value[0], "'");
        var port = Strings.trimWrap(value[1], "'");
        final portValue = int.tryParse(port);
        if (host.isNotEmpty && portValue != null && portValue > 0) {
          return ProxyInfo.of(host, portValue);
        }
        return null;
      });
    }
    return null;
  }

  /// 关闭系统代理：**优先还原用户原来的设置**，没有备份才退回「清空」。
  ///
  /// 以前直接走 base 的 cleanSystemProxy()，用户原来配的公司代理就丢了。
  @override
  Future<void> _setProxyEnable(bool proxyEnable, bool sslSetting) async {
    if (proxyEnable) return;
    if (await LinuxProxyBackup.restore()) return;
    ProxyManager manager = ProxyManager();
    await manager.cleanSystemProxy();
  }

  /// 用户显式「清除系统代理残留」：连备份一起丢掉（当作从未改过）。
  @override
  Future<void> _resetSystemProxy() async {
    await LinuxProxyBackup.clear();
    ProxyManager manager = ProxyManager();
    await manager.cleanSystemProxy();
  }
}

void main() async {
  // single instance
  ProxyManager manager = ProxyManager();
// set a http proxy
  await manager.setAsSystemProxy(ProxyTypes.http, "127.0.0.1", 1087);
}
