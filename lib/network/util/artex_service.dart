/*
 * Copyright 2026 Hongen Wang All rights reserved.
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

// ARTEX 本地服务管理（Termux 原生环境）。
//
// ARTEX 是跑在 Termux 里的 Go 二进制（`$HOME/artex-bin/artex`），数据在
// `$HOME/artex-bin/data`，PG 数据目录 `$HOME/pgdata`。本 App 与 Termux 是不同
// uid，所以要动它只能走 root：`su <termux用户> -c '<命令>'`。
//
// 三条实测纪律（踩过，别改）：
//   1. 环境变量三件套必须带：PATH / HOME / LD_PRELOAD（少了 LD_PRELOAD 会
//      在 bionic 上直接崩）；
//   2. 启动顺序 PG → ARTEX（ARTEX 启动即连 PG，连不上会降级/退出）；
//   3. `ARTEX_TRUST_LOOPBACK=1` 让本机回环免 token，本 App 才能免登录直连。
//
// 非 Android 平台（桌面）不支持：ARTEX 只跑在 Termux 里，桌面端连远程实例即可。

import 'dart:async';
import 'dart:io';

import 'package:proxypin/network/bin/configuration.dart';
import 'package:proxypin/network/util/logger.dart';

/// 一次 shell 操作的结果。
class ArtexServiceResult {
  final bool ok;
  final String output;

  const ArtexServiceResult(this.ok, this.output);

  ArtexServiceResult copyWith({bool? ok, String? output}) =>
      ArtexServiceResult(ok ?? this.ok, output ?? this.output);

  @override
  String toString() => output;
}

/// 本地运行状态快照。
class ArtexServiceStatus {
  final bool rooted;
  final bool processAlive;
  final bool pgAlive;
  final String pid;
  final String termuxUser;
  final String detail;

  const ArtexServiceStatus({
    required this.rooted,
    required this.processAlive,
    required this.pgAlive,
    required this.pid,
    required this.termuxUser,
    required this.detail,
  });

  static const ArtexServiceStatus unknown = ArtexServiceStatus(
    rooted: false,
    processAlive: false,
    pgAlive: false,
    pid: '',
    termuxUser: '',
    detail: '',
  );
}

class ArtexService {
  /// Termux 的默认 uid（多数机器上就是这个，探测失败时的兜底）。
  static const String defaultTermuxUser = 'u0_a353';

  /// 没有 su / 没 root 时返回的标记（调用方据此切到内置服务端，而不是弹异常）。
  static const String noRootMarker = 'PROXYPIN_NO_SU';

  static const String _termuxData = '/data/data/com.termux';
  static const String _home = '/data/data/com.termux/files/home';
  static const String _bin = '/data/data/com.termux/files/usr/bin';
  static const String _lib = '/data/data/com.termux/files/usr/lib';

  /// 所有命令共用的环境前缀（照抄实测命令，勿删改顺序）。
  static const String envPrefix =
      'export PATH=$_bin:\$PATH; export HOME=$_home; '
      'export LD_PRELOAD=$_lib/libandroid-shmem.so;';

  static bool get supported => Platform.isAndroid;

  /// 执行 root 命令，返回 (exitCode, 合并输出)。
  ///
  /// `su` 首次会弹授权框，等太久会让 UI 空转，所以加超时；失败不抛异常，
  /// 让调用方把输出直接展示出来（未 root 是很常见的正常状态）。
  static Future<(int, String)> _sh(String command,
      {Duration timeout = const Duration(seconds: 60)}) async {
    if (!supported) {
      return (-1, 'only supported on Android');
    }
    try {
      final r = await Process.run('su', ['-c', command]).timeout(
        timeout,
        onTimeout: () => throw TimeoutException('su timeout'),
      );
      final out = '${r.stdout}${r.stderr}'.trim();
      return (r.exitCode, out);
    } on ProcessException catch (e) {
      // 设备没 root / 没装 su 时 Process.run 抛 ProcessException
      // （"No such file or directory"）——这不是异常，是常态，给个可判定的标记。
      final missing = e.message.toLowerCase().contains('no such file') ||
          e.message.toLowerCase().contains('permission denied');
      logger.w('[ArtexService] su unavailable: ${e.message}');
      return (-1, missing ? noRootMarker : e.message);
    } catch (e) {
      logger.w('[ArtexService] su failed: $e');
      return (-1, '$e');
    }
  }

  /// 以 Termux 用户身份执行（带环境三件套）。
  static Future<ArtexServiceResult> asTermux(String user, String command,
      {Duration timeout = const Duration(seconds: 60)}) async {
    final u = user.trim().isEmpty ? defaultTermuxUser : user.trim();
    final escaped = command.replaceAll("'", "'\\''");
    final (code, out) = await _sh("su $u -c '$envPrefix $escaped'", timeout: timeout);
    return ArtexServiceResult(code == 0, out);
  }

  /// 探测 Termux 的 uid：`ls -ld /data/data/com.termux` 的 owner 就是它。
  ///
  /// 探测不到（没装 Termux / 无 root）时返回空串，由界面提示用户手填。
  static Future<String> detectTermuxUser() async {
    final (code, out) = await _sh('ls -ld $_termuxData 2>/dev/null', timeout: const Duration(seconds: 20));
    if (code != 0) return '';
    // 形如：drwx------ 5 u0_a353 u0_a353 4096 ...
    final parts = out.split(RegExp(r'\s+'));
    for (final p in parts) {
      if (RegExp(r'^u\d+_a\d+$').hasMatch(p)) return p;
    }
    return '';
  }

  /// 是否已 root（`id -u` 返回 0）。true 会缓存（root 授权不会自己消失），
  /// false 不缓存（用户刚在管理 App 里点了允许，下一次刷新就能看到）。
  static Future<bool> hasRoot() async {
    if (!supported) return false;
    final cached = _rootedCache;
    if (cached == true) return true;
    final (code, out) = await _sh('id -u', timeout: const Duration(seconds: 15));
    final ok = code == 0 && out.trim() == '0';
    if (ok) _rootedCache = true;
    return ok;
  }

  /// 清掉 root 探测缓存（自检/重新授权后调用）。
  static void resetProbeCache() {
    _rootedCache = null;
  }

  static Future<ArtexServiceResult> startPg(String user) {
    return asTermux(
      user,
      'pg_ctl -D \$HOME/pgdata -l \$HOME/pg.log start 2>&1 || echo PG_ALREADY_OR_FAILED',
    );
  }

  static Future<ArtexServiceResult> stopPg(String user) {
    return asTermux(user, 'pg_ctl -D \$HOME/pgdata -m fast stop 2>&1 || true');
  }

  static String _pick(String? a, String? b, String fallback) {
    final v = (a ?? '').trim().isNotEmpty ? a!.trim() : (b ?? '').trim();
    return v.isEmpty ? fallback : v;
  }

  /// 双引号内安全：把 shell 元字符转义，避免 DSN 里的 `$`/反引号被展开。
  static String _dq(String v) => v
      .replaceAll('\\', '\\\\')
      .replaceAll('"', '\\"')
      .replaceAll('\$', '\\\$')
      .replaceAll('`', '\\`');

  /// 扫 /proc 找 comm=artex 的进程计数片段（Termux 里 pgrep/pkill 属于 procps，
  /// 默认没装；而且进程 cmdline 是 `./artex ...`，`pgrep -f artex-bin/artex`
  /// 从来匹配不到 —— 所以状态恒为未运行、停止按钮也杀不掉）。
  static const String _procCount =
      r'for d in /proc/[0-9]*; do c=$(cat $d/comm 2>/dev/null); if [ "$c" = "artex" ]; then N=$((N+1)); fi; done';

  /// 状态采集脚本（输出 KEY=VALUE，由 [parseStatus] 解析）。
  ///
  /// 进程判定顺序：pid 文件 → `/proc` 的 comm=artex 兜底。PG 用
  /// `pg_ctl status`（退出码 0 = 在跑），不依赖 pgrep。
  static String statusScript() => 'P=""; '
      'if [ -f \$HOME/artex.pid ]; then p=\$(cat \$HOME/artex.pid 2>/dev/null); '
      'case "\$p" in ""|*[!0-9]*) p="";; esac; '
      'if [ -n "\$p" ] && kill -0 \$p 2>/dev/null; then P=\$p; fi; fi; '
      'for d in /proc/[0-9]*; do c=\$(cat \$d/comm 2>/dev/null); '
      'if [ "\$c" = "artex" ]; then P=\${d#/proc/}; break; fi; done; '
      'echo "PID=\$P"; '
      'N=0; $_procCount; echo "ARTC=\$N"; '
      'pg_ctl -D \$HOME/pgdata status >/dev/null 2>&1; echo "PG=\$?"';

  /// 停止脚本：先按 pid 文件 TERM，再扫 /proc 兜底 TERM，等 1 秒仍活就 KILL。
  static String stopScript() => 'K=0; '
      'if [ -f \$HOME/artex.pid ]; then p=\$(cat \$HOME/artex.pid 2>/dev/null); '
      'case "\$p" in ""|*[!0-9]*) p="";; esac; '
      'if [ -n "\$p" ] && kill -0 \$p 2>/dev/null; then kill -TERM \$p 2>/dev/null; K=1; fi; fi; '
      'for d in /proc/[0-9]*; do c=\$(cat \$d/comm 2>/dev/null); '
      'if [ "\$c" = "artex" ]; then kill -TERM \${d#/proc/} 2>/dev/null; K=1; fi; done; '
      'sleep 1; '
      'N=0; $_procCount; '
      'if [ \$N -gt 0 ]; then for d in /proc/[0-9]*; do c=\$(cat \$d/comm 2>/dev/null); '
      'if [ "\$c" = "artex" ]; then kill -KILL \${d#/proc/} 2>/dev/null; fi; done; sleep 1; fi; '
      'rm -f \$HOME/artex.pid; '
      'N=0; $_procCount; '
      'if [ \$N -gt 0 ]; then echo STILL_RUNNING; else if [ \$K -gt 0 ]; then echo STOPPED; else echo NOT_RUNNING; fi; fi';

  /// 启动脚本（命令与 SKILL.md 实测版本一致，额外落 pid 文件便于精准停止）。
  static String startScript({required String addr, required String proxy, required String dsn}) =>
      'export ARTEX_PG_DSN="${_dq(dsn)}"; export ARTEX_TRUST_LOOPBACK=1; '
      'cd \$HOME/artex-bin 2>/dev/null || { echo NO_ARTEX_BIN; exit 0; }; '
      'if [ -f \$HOME/artex.pid ]; then p=\$(cat \$HOME/artex.pid 2>/dev/null); '
      'case "\$p" in ""|*[!0-9]*) p="";; esac; '
      'if [ -n "\$p" ] && kill -0 \$p 2>/dev/null; then echo "ALREADY_RUNNING PID=\$p"; exit 0; fi; fi; '
      'nohup ./artex -addr ${_dq(addr)} -proxy ${_dq(proxy)} >> \$HOME/artex.log 2>&1 & '
      'np=\$!; echo \$np > \$HOME/artex.pid; sleep 1; '
      'if kill -0 \$np 2>/dev/null; then echo "PID=\$np"; '
      'else tail -n 20 \$HOME/artex.log 2>/dev/null; echo START_FAILED; fi';

  /// 启 ARTEX（命令与 SKILL.md 实测版本逐字一致）。
  ///
  /// 端口 / DSN 优先用调用方传入的，其次读 [Configuration]（「高级」里可改），
  /// 最后才是硬编码默认值 —— 以前这三个参数没人传，配置项等于摆设。
  static Future<ArtexServiceResult> startArtex(
    String user, {
    String? addr,
    String? proxy,
    String? pgDsn,
  }) {
    final conf = Configuration.loaded;
    final a = _pick(addr, conf?.artexAddr, '127.0.0.1:8787');
    final p = _pick(proxy, conf?.artexProxyAddr, '127.0.0.1:8788');
    final d = _pick(pgDsn, conf?.artexPgDsn,
        'postgres://postgres@127.0.0.1:5432/artex?sslmode=disable');
    return asTermux(user, startScript(addr: a, proxy: p, dsn: d),
        timeout: const Duration(seconds: 45));
  }

  static Future<ArtexServiceResult> stopArtex(String user) {
    return asTermux(user, stopScript(), timeout: const Duration(seconds: 30));
  }

  /// 解析 [statusScript] 的输出（纯函数，可单测）。
  static ArtexServiceStatus parseStatus(String output,
      {required bool rooted, required String user}) {
    String pick(String key) {
      for (final line in output.split('\n')) {
        final t = line.trim();
        if (t.startsWith('$key=')) return t.substring(key.length + 1).trim();
      }
      return '';
    }

    final pid = pick('PID');
    final artc = int.tryParse(pick('ARTC')) ?? 0;
    final pgCode = int.tryParse(pick('PG'));
    return ArtexServiceStatus(
      rooted: rooted,
      processAlive: artc > 0 || pid.isNotEmpty,
      pgAlive: pgCode == 0,
      pid: pid,
      termuxUser: user,
      detail: output,
    );
  }

  static bool? _rootedCache;

  /// 进程状态（进程 + PG）。
  static Future<ArtexServiceStatus> status(String user) async {
    if (!supported) return ArtexServiceStatus.unknown;
    final rooted = await hasRoot();
    final u = user.trim().isEmpty ? defaultTermuxUser : user.trim();
    final r = await asTermux(u, statusScript(), timeout: const Duration(seconds: 25));
    return parseStatus(r.output, rooted: rooted, user: u);
  }

  /// 读 ARTEX 的运行日志（用于「本地运行」面板的日志尾巴）。
  static Future<ArtexServiceResult> tailLog(String user, {int lines = 80}) {
    final n = lines.clamp(10, 2000);
    return asTermux(
      user,
      'tail -n $n \$HOME/artex.log 2>/dev/null || echo "NO_LOG_FILE"',
      timeout: const Duration(seconds: 25),
    );
  }

  /// 清空运行日志（重启前收一下，免得尾巴全是历史）。
  static Future<ArtexServiceResult> clearLog(String user) {
    return asTermux(user, ': > \$HOME/artex.log && echo CLEARED');
  }
}
