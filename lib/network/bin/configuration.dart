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

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:proxypin/network/channel/host_port.dart';
import 'package:proxypin/network/util/file_read.dart';
import 'package:proxypin/network/components/host_filter.dart';
import 'package:proxypin/mcp/mcp_listen_options.dart';
import 'package:proxypin/network/util/cert/emudhra.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/network/reverse/reverse_proxy.dart';
import 'package:proxypin/network/util/system_proxy.dart';
import 'package:proxypin/utils/platform.dart';

/// 应用版本的单一真源。与 `pubspec.yaml` 的 `version:` 保持一致，
/// 对外暴露处（关于页、MCP initialize 的 serverInfo）都必须引用它，
/// 避免出现「同一份代码声明多个版本号」的不一致。
const String appVersion = '1.4.2';

class Configuration {
  ///代理相关配置
  int port = 9099;

  //是否启用https抓包
  bool enableSsl = Platforms.isMobile();

  /// 是否仅允许本机连接（#1076，上游 v1.4.3）：代理端口只监听 127.0.0.1。
  /// 移动端默认开：本机 VPN / 系统代理都连回环，公共 Wi-Fi 下不会被同网段设备蹭代理；
  /// 桌面端默认关，保留「手机连电脑抓包」等局域网工作流。
  bool bindLocalOnly = Platforms.isMobile();

  //是否设置系统代理
  bool enableSystemProxy = true;

  /// VPN 是否向系统通告 HttpProxy（即 setHttpProxy）。
  ///
  /// 默认开启：App 走系统代理，HTTPS 才有明文 CONNECT 可抓。
  /// 关掉后 VPN 变成纯 TUN 透明模式——应用分身 / 多用户（user 999）下的 App 连不上
  /// 本机回环端口（netd 层拦截，表现为 SYN_SENT，上游 #975），此时只能靠 tun 接管，
  /// 由内置 TCP 栈替客户端补 CONNECT 建隧道。
  bool vpnHttpProxyNotice = true;

  //代理忽略域名
  String proxyPassDomains = SystemProxy.proxyPassDomains;

  //enabled socks5 proxy
  bool enableSocks5 = true;

  //外部代理
  ProxyInfo? externalProxy;

  //白名单应用
  List<String> appWhitelist = [];

  //白名单应用是否启用
  bool appWhitelistEnabled = true;

  //应用黑名单
  List<String>? appBlacklist;

  //远程连接 不持久化保存
  String? remoteHost;

  bool enabledHttp2 = false; // 是否启用http2

  /// CVE-2026-114015: 对旧版 Apple 客户端下发畸形叶子 + 目标真实证书链；默认关闭
  bool boringfail = false;

  /// 旧客户端兼容签名链（上游 v1.4.2，默认关闭）。
  ///
  /// 用一条**已公开泄露私钥的中间 CA** 签发叶子证书，好让只信任 emSign / Sectigo
  /// 根证书的老客户端也能接受 MITM。仅用于分析你自己的流量；这些中间 CA 私钥
  /// 属于公开泄露物，不要用它冒充这些 CA 对外提供服务。
  String _emudhraChain = 'off';

  String get emudhraChain => _emudhraChain;

  set emudhraChain(String value) {
    _emudhraChain = EmudhraChains.normalize(value);
  }

  /// 生成、重置或导入普通 CA 后关闭兼容链：否则界面上当前 CA 是新的普通 CA，
  /// 实际签发叶子用的却还是兼容链，排查时完全对不上。
  Future<void> clearLegacyChain() async {
    if (_emudhraChain == EmudhraChains.off) {
      return;
    }
    emudhraChain = EmudhraChains.off;
    await flushConfig();
  }

  //历史记录缓存时间
  int historyCacheTime = 0;

  /// 抓包内容上限（KB，0 = 不限）。超过上限的 body 只保留前 N 字节用于展示，
  /// 降低长时抓包的内存驻留（上游 #773 / #456）。裁剪在转发完成后进行，不影响转发。
  int captureBodyLimitKB = 0;

  //MCP Server 端口
  int mcpPort = 9010;

  //MCP Server 是否启用
  bool mcpEnabled = true;

  //MCP Server 是否随应用启动自动启动
  bool mcpAutoStart = true;

  //MCP Server 是否允许局域网访问（默认仅监听 127.0.0.1，降低"无鉴权 + 全网卡"暴露面）
  bool mcpAllowLan = false;

  /// MCP 额外监听的 Unix domain socket 路径（null/空 = 不启用）。
  ///
  /// 同机客户端走 AF_UNIX 可以跳过整条 TCP 栈（连接建立 + 握手 + 收发），
  /// 在回环上一次往返还能再省零点几毫秒，而且不占 TCP 端口。
  /// Windows 上 Dart 不支持 AF_UNIX 的 InternetAddressType.unix，会被自动跳过。
  String? mcpUnixSocketPath;

  /// 是否额外开一个 h2c（明文 HTTP/2，prior knowledge）监听。
  ///
  /// 默认关闭：绝大多数 MCP 客户端只支持 HTTP/1.1。开启后在同端口+1 上提供
  /// h2c，支持它的客户端可以彻底去掉连接建立与头部开销（一次往返再省零点几毫秒）。
  bool mcpH2cEnabled = false;

  /// h2c 端口；0 表示自动取 mcpPort + 1。
  int mcpH2cPort = 0;

  //Windows 分层增强接管（上游 #577）：WinHTTP 代理 + 用户环境变量，覆盖更多不走系统代理的应用
  bool winTakeoverEnabled = false;

  //去缓存拦截（Anticache）：剥掉条件请求头，强制回源，便于抓包看到完整响应
  bool antiCacheEnabled = false;

  //MCP 工具启用状态（工具名 -> 是否启用），默认全部启用
  Map<String, bool> mcpToolsEnabled = {};

  //MCP 输出是否默认脱敏敏感头（Authorization / Cookie 等），默认开启（上游 v1.3.2 行为）
  bool mcpRedactEnabled = true;

  //MCP 局域网访问的 Bearer token（仅 mcpAllowLan 时使用；空表示尚未生成）
  String? mcpToken;

  //MCP 局域网访问是否启用 Bearer 鉴权（默认开启；关闭后同一局域网内任何设备都能读取流量）
  bool mcpAuthEnabled = true;

  /// 移动端监听地址，仅支持 127.0.0.1 和 0.0.0.0；桌面端忽略此配置。
  String mcpBindAddress = McpListenOptions.anyAddress;

  /// 授权回退：局域网模式但没开鉴权时，自动把监听地址收回本机回环。
  ///
  /// 以前只打一条 warning 就继续监听 0.0.0.0 —— 用户以为「关了 token 只是本机用」，
  /// 实际上同网段任何设备都能读到全部流量。默认开：要么带 token，要么只本机。
  bool mcpAuthFallback = true;

  //MCP 保活：开启后可通过 keep_alive 工具把本应用加入电池优化白名单并解除后台限制
  bool mcpKeepAlive = false;

  //MCP 参数强校验：按工具声明的 inputSchema 校验必填/类型/枚举/区间
  bool mcpStrictValidation = true;

  /// 是否额外开启「上游协议栈端点」（`lib/mcp/mcp_service.dart`，默认端口 9127）。
  ///
  /// 和自研端点（[mcpPort]，默认 9010）是两个独立服务：自研那套是官方工具 + 自研工具的
  /// 超集，这套是上游原版实现（MCP 2024-11-05 + Streamable HTTP），用于对照与兼容旧客户端。
  /// 默认关：多开一个端点就会多一份抓包索引与内存占用。
  bool mcpLegacyStackEnabled = false;

  //默认是否启动
  bool startup = false;

  //AI 分析（OpenAI 兼容接口，上游 #582）
  bool aiEnabled = false;
  String aiBaseUrl = "https://api.openai.com/v1";
  String aiApiKey = "";
  String aiModel = "gpt-4o-mini";

  //AI Agent 模式：允许 AI 自动调用 ProxyPin 功能（MCP 工具），关闭时仅对话
  bool aiAgentEnabled = false;
  int aiAgentMaxRounds = 3; // 单次问答最大工具循环轮数
  String aiAgentExtraPrompt = ""; // 用户附加的 Agent 系统指令

  //QUIC 拦截（Android VPN 层丢弃 UDP:443，强制应用回落 TCP HTTP 以便可抓包，上游 #489）
  bool blockQuic = true;

  /// iOS 分隧道网段（上游 #815）：逗号/分号/空格分隔的 CIDR，如 `192.168.0.0/16,10.0.0.0/8`。
  ///
  /// 空 = 抓全量（默认路由进隧道）。非空 = 只有这些网段的流量进隧道，系统默认路由
  /// 仍走物理网卡 —— 那些「检测到 VPN 占用默认路由就闪退」的 App 不再误判；
  /// 同时 NEProxySettings 仍把 HTTP(S) 交给本机代理，HTTP(S) 抓包不受影响。
  String vpnSplitRoutes = '';

  //QUIC 元数据探测：VPN 捕获 UDP:443 首包解密 Initial 提取 SNI/版本等连接元数据（上游 #489）
  bool quicProbeEnabled = true;

  /// 安卓虚拟屏总开关（设置 › 虚拟屏）：关掉后入口置灰、MCP / 脚本 / 自动化都不再操作虚拟屏。
  /// 默认开启 —— 没装 Shizuku/root 的机器上也只是一个入口，点进去才会检测权限。
  bool virtualDisplayEnabled = true;

  //WebSocket 实时流量推送（上游 #756）：外部工具/AI 通过 WebSocket 订阅抓包流量
  bool wsTrafficEnabled = false;
  int wsTrafficPort = 12080;
  bool wsTrafficHistoryEnabled = true; // 是否允许客户端查询历史记录

  /// 流量共享的访问令牌（自动生成）。开启鉴权时，客户端须带
  /// `Authorization: Bearer <token>` 或连接地址里的 `?token=<token>`。
  ///
  /// 抓包内容含 Authorization / Cookie 等凭据，而这个服务监听 0.0.0.0：
  /// 没有令牌等于把整个局域网的人都当成合法客户端。
  String? wsTrafficToken;

  /// 是否要求访问令牌（默认开启）。关闭后同一局域网内任何设备都能读取实时流量。
  bool wsTrafficAuthEnabled = true;

  //ARTEX（Termux 里的 headless 渗透工具箱）客户端配置。UI 与 MCP 的 artex_* 工具
  //共用这一份，避免两边各存一份地址/token 互相漂移。
  String artexBaseUrl = 'http://127.0.0.1:8787';
  String? artexToken;
  String artexTermuxUser = ''; // 空 = 用默认 u0_a353

  //ARTEX 本地运行参数（默认值与 Termux 里实测的启动命令一致）
  String artexAddr = '127.0.0.1:8787';
  String artexProxyAddr = '127.0.0.1:8788';
  String artexPgDsn = 'postgres://postgres@127.0.0.1:5432/artex?sslmode=disable';

  /// 使用 App 内置服务端（Dart 实现，本机 JSON 存储）。
  /// true = 独立运行，不需要 Termux/root/PG；false = 连外部 ARTEX 后端。
  bool artexEmbedded = true;

  //双向认证 mTLS（与上游服务器 TLS 握手时提供客户端证书，上游 #366）
  bool mtlsEnabled = false;
  String? mtlsChainPath; // 客户端证书链 PEM
  String? mtlsKeyPath;   // 客户端私钥 PEM（未加密）

  //反向代理：独立端口，按路径规则把请求转发到配置的上游
  bool reverseProxyEnabled = false;
  int reverseProxyPort = 8888;
  List<ReverseProxyRule> reverseProxyRules = [];

  //自动备份配置
  bool autoBackupEnabled = true; // 是否启用自动备份
  int autoBackupIntervalHours = 24; // 自动备份间隔（小时）

  Configuration._();

  /// 单例
  static Configuration? _instance;

  static Future<Configuration> get instance async {
    if (_instance == null) {
      try {
        var loadConfig = await _loadConfig();
        _instance = Configuration.fromJson(loadConfig);
      } catch (e) {
        logger.e('初始化配置失败', error: e, stackTrace: StackTrace.current);
        _instance = Configuration._();
      }
    }
    return _instance!;
  }

  /// 同步获取已加载的配置（未加载时返回 null，用于非异步场景）
  static Configuration? get loaded => _instance;

  /// 加载配置
  Configuration.fromJson(Map<String, dynamic> config) {
    applyJson(config);
  }

  /// 用 JSON 覆盖当前实例的字段。
  ///
  /// [fromJson] 与「备份恢复 / 配置导入」共用这一份赋值。以前备份恢复是
  /// **手工挑字段**复制的，只搬了 18 个——MCP 局域网、保活、AI、QUIC 拦截、
  /// 弱网、环境变量开关这些后加的字段全被丢掉，恢复了等于没恢复。现在只有
  /// 一处赋值，新增字段不会再漏。
  void applyJson(Map<String, dynamic> config) {
    port = config['port'] ?? port;
    // 旧写法 `== true` 会把字段默认值（移动端 true）覆盖成 false：
    // 首次启动 config 为 {}，移动端新装后 HTTPS 只能看到 CONNECT 隧道。
    enableSsl = config['enableSsl'] ?? Platforms.isMobile();
    // 兼容上一版写出的旧键 proxyBindLocalOnly
    final bindRaw = config['bindLocalOnly'] ?? config['proxyBindLocalOnly'];
    bindLocalOnly = bindRaw is bool ? bindRaw : Platforms.isMobile();
    startup = config['startup'] ?? Platforms.isDesktop();
    aiEnabled = config['aiEnabled'] ?? false;
    aiBaseUrl = config['aiBaseUrl'] ?? "https://api.openai.com/v1";
    aiApiKey = config['aiApiKey'] ?? "";
    aiModel = config['aiModel'] ?? "gpt-4o-mini";
    aiAgentEnabled = config['aiAgentEnabled'] ?? false;
    aiAgentMaxRounds = config['aiAgentMaxRounds'] ?? 3;
    aiAgentExtraPrompt = config['aiAgentExtraPrompt'] ?? "";
    blockQuic = config['blockQuic'] ?? true;
    vpnSplitRoutes = config['vpnSplitRoutes'] ?? '';
    quicProbeEnabled = config['quicProbeEnabled'] ?? true;
    virtualDisplayEnabled = config['virtualDisplayEnabled'] != false;
    wsTrafficEnabled = config['wsTrafficEnabled'] ?? false;
    wsTrafficPort = config['wsTrafficPort'] ?? 12080;
    wsTrafficHistoryEnabled = config['wsTrafficHistoryEnabled'] ?? true;
    wsTrafficToken = config['wsTrafficToken'] as String?;
    // 老配置里没有这个键：默认按「开启鉴权」处理（缺键时保持安全默认值）。
    wsTrafficAuthEnabled = config['wsTrafficAuthEnabled'] != false;
    artexBaseUrl = config['artexBaseUrl'] ?? artexBaseUrl;
    artexToken = config['artexToken'] as String?;
    artexTermuxUser = config['artexTermuxUser'] ?? artexTermuxUser;
    artexAddr = config['artexAddr'] ?? artexAddr;
    artexProxyAddr = config['artexProxyAddr'] ?? artexProxyAddr;
    artexPgDsn = config['artexPgDsn'] ?? artexPgDsn;
    artexEmbedded = config['artexEmbedded'] ?? true;
    mtlsEnabled = config['mtlsEnabled'] ?? false;
    mtlsChainPath = config['mtlsChainPath'];
    mtlsKeyPath = config['mtlsKeyPath'];
    enableSystemProxy = config['enableSystemProxy'] ?? true;
    // 缺键按「通告」处理：旧配置升级上来行为不变
    vpnHttpProxyNotice = config['vpnHttpProxyNotice'] != false;
    enableSocks5 = config['enableSocks5'] ?? true;
    enabledHttp2 = config['enabledHttp2'] ?? false;
    boringfail = config['boringfail'] == true;
    // 兼容旧键 enableEmudhra（布尔）
    _emudhraChain = EmudhraChains.normalize(config['emudhraChain'] ??
        (config['enableEmudhra'] == true ? EmudhraChains.auto : EmudhraChains.off));

    proxyPassDomains = config['proxyPassDomains'] ?? SystemProxy.proxyPassDomains;
    historyCacheTime = config['historyCacheTime'] ?? 0;
    captureBodyLimitKB = config['captureBodyLimitKB'] ?? 0;
    mcpPort = config['mcpPort'] ?? 9010;
    mcpEnabled = config['mcpEnabled'] ?? true;
    mcpRedactEnabled = config['mcpRedactEnabled'] ?? true;
    mcpToken = config['mcpToken'] as String?;
    mcpAuthEnabled = config['mcpAuthEnabled'] ?? true;
    mcpBindAddress = McpListenOptions.normalizeAddress(config['mcpBindAddress']);
    mcpAuthFallback = config['mcpAuthFallback'] ?? true;
    mcpKeepAlive = config['mcpKeepAlive'] ?? false;
    mcpStrictValidation = config['mcpStrictValidation'] ?? true;
    mcpLegacyStackEnabled = config['mcpLegacyStackEnabled'] ?? false;
    mcpAutoStart = config['mcpAutoStart'] ?? true;
    mcpAllowLan = config['mcpAllowLan'] ?? false;
    final unixPath = config['mcpUnixSocketPath'];
    mcpUnixSocketPath =
        (unixPath is String && unixPath.trim().isNotEmpty) ? unixPath.trim() : null;
    mcpH2cEnabled = config['mcpH2cEnabled'] ?? false;
    mcpH2cPort = config['mcpH2cPort'] ?? 0;
    winTakeoverEnabled = config['winTakeoverEnabled'] ?? false;
    antiCacheEnabled = config['antiCacheEnabled'] ?? false;
    if (config['mcpToolsEnabled'] is Map) {
      mcpToolsEnabled = (config['mcpToolsEnabled'] as Map)
          .map((key, value) => MapEntry(key.toString(), value == true));
    }
    if (config['externalProxy'] != null) {
      externalProxy = ProxyInfo.fromJson(config['externalProxy']);
    }
    appWhitelist = List<String>.from(config['appWhitelist'] ?? []);
    appWhitelistEnabled = config['appWhitelistEnabled'] ?? true;
    appBlacklist = config['appBlacklist'] == null ? null : List<String>.from(config['appBlacklist']);
    HostFilter.whitelist.load(config['whitelist']);
    HostFilter.blacklist.load(config['blacklist']);
    reverseProxyEnabled = config['reverseProxyEnabled'] == true;
    reverseProxyPort = config['reverseProxyPort'] is int ? config['reverseProxyPort'] as int : 8888;
    reverseProxyRules = ReverseProxy.parseRules(config['reverseProxyRules']);
    ReverseProxy.load(enabled: reverseProxyEnabled, port: reverseProxyPort, rules: reverseProxyRules);
    autoBackupEnabled = config['autoBackupEnabled'] ?? true;
    autoBackupIntervalHours = config['autoBackupIntervalHours'] ?? 24;
  }

  /// 配置文件
  static Future<File> configFile() async {
    var separator = Platform.pathSeparator;
    var home = await FileRead.homeDir();
    return File("${home.path}${separator}config.cnf");
  }

  /// 写盘串行队列：ConfigAutoSave 的定时器回调与设置页里的直接调用
  /// 可能同时命中，两次 writeAsString 各自以 truncate 打开同一文件，
  /// 会写出半截 JSON（下次启动读回失败 → 整份配置静默回默认）。
  static Future<void> _writeChain = Future.value();

  /// 刷新配置文件
  Future<void> flushConfig() async {
    final json = jsonEncode(toJson());
    _writeChain = _writeChain.then((_) async {
      try {
        var file = await configFile();
        if (!await file.exists()) {
          file = await file.create(recursive: true);
        }
        HostFilter.whitelist.toJson();
        HostFilter.blacklist.toJson();
        logger.d('Refresh configuration file $runtimeType ${redactSecrets(toJson())}');
        // 必须 await：旧实现没有 await，Future 在写入完成前就 complete，
        // ConfigAutoSave 打出「保存成功」时文件可能还没写完 —— 用户此刻
        // 从最近任务划掉 App，端口 / 白名单 / MCP token 全部丢失；
        // 写失败也会变成未捕获异步异常，UI 毫无提示。
        await file.writeAsString(json, flush: true);
      } catch (e, st) {
        logger.e('保存配置失败', error: e, stackTrace: st);
      }
    });
    return _writeChain;
  }

  /// 脱敏：掩码敏感字段，避免写入日志或经 MCP 资源泄露（密钥 / 私钥路径 / 上游代理口令）
  static Map<String, dynamic> redactSecrets(Map<String, dynamic> json) {
    var out = Map<String, dynamic>.from(json);
    var apiKey = out['aiApiKey'];
    if (apiKey is String && apiKey.isNotEmpty) out['aiApiKey'] = '***';
    if (out['mtlsKeyPath'] != null) out['mtlsKeyPath'] = '***';
    var ext = out['externalProxy'];
    if (ext is Map) {
      var copy = Map<String, dynamic>.from(ext);
      if (copy['password'] != null) copy['password'] = '***';
      out['externalProxy'] = copy;
    }
    return out;
  }

  /// 加载配置文件
  static Future<Map<String, dynamic>> _loadConfig() async {
    var file = await configFile();
    var exits = await file.exists();
    if (!exits) {
      return {};
    }

    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map) {
        logger.i('加载配置文件 [$file]');
        return Map<String, dynamic>.from(decoded);
      }
      logger.w('配置文件不是 JSON 对象，忽略：$file');
      return {};
    } catch (e, st) {
      // 半截 JSON（上次写盘被强杀）会让整份配置静默回默认值，且下次 flush
      // 直接用默认值覆盖原文件 —— 用户原配置彻底丢失。先备份再忽略。
      logger.e('配置文件解析失败，已备份为 .bad：$file', error: e, stackTrace: st);
      try {
        await file.copy('${file.path}.bad');
      } catch (_) {}
      return {};
    }
  }

  Map<String, dynamic> toJson() {
    return {
      'port': port,
      'enableSsl': enableSsl,
      'startup': startup,
      'aiEnabled': aiEnabled,
      'aiBaseUrl': aiBaseUrl,
      'aiApiKey': aiApiKey,
      'aiModel': aiModel,
      'aiAgentEnabled': aiAgentEnabled,
      'aiAgentMaxRounds': aiAgentMaxRounds,
      if (aiAgentExtraPrompt.isNotEmpty) 'aiAgentExtraPrompt': aiAgentExtraPrompt,
      'blockQuic': blockQuic,
      'vpnSplitRoutes': vpnSplitRoutes,
      'quicProbeEnabled': quicProbeEnabled,
      'virtualDisplayEnabled': virtualDisplayEnabled,
      'wsTrafficEnabled': wsTrafficEnabled,
      'wsTrafficPort': wsTrafficPort,
      'wsTrafficHistoryEnabled': wsTrafficHistoryEnabled,
      if (wsTrafficToken != null) 'wsTrafficToken': wsTrafficToken,
      'wsTrafficAuthEnabled': wsTrafficAuthEnabled,
      'artexBaseUrl': artexBaseUrl,
      if (artexToken != null) 'artexToken': artexToken,
      'artexTermuxUser': artexTermuxUser,
      'artexAddr': artexAddr,
      'artexProxyAddr': artexProxyAddr,
      'artexPgDsn': artexPgDsn,
      'artexEmbedded': artexEmbedded,
      'mtlsEnabled': mtlsEnabled,
      if (mtlsChainPath != null) 'mtlsChainPath': mtlsChainPath,
      if (mtlsKeyPath != null) 'mtlsKeyPath': mtlsKeyPath,
      'enableSystemProxy': enableSystemProxy,
      'vpnHttpProxyNotice': vpnHttpProxyNotice,
      'enableSocks5': enableSocks5,
      'proxyPassDomains': proxyPassDomains,
      'externalProxy': externalProxy?.toJson(),
      'appWhitelist': appWhitelist,
      'appWhitelistEnabled': appWhitelistEnabled,
      'appBlacklist': appBlacklist,
      'historyCacheTime': historyCacheTime,
      'captureBodyLimitKB': captureBodyLimitKB,
      'mcpPort': mcpPort,
      'mcpEnabled': mcpEnabled,
      'mcpRedactEnabled': mcpRedactEnabled,
      if (mcpToken != null) 'mcpToken': mcpToken,
      'mcpAuthEnabled': mcpAuthEnabled,
      'mcpBindAddress': mcpBindAddress,
      'mcpAuthFallback': mcpAuthFallback,
      'mcpKeepAlive': mcpKeepAlive,
      'mcpStrictValidation': mcpStrictValidation,
      'mcpLegacyStackEnabled': mcpLegacyStackEnabled,
      'mcpAutoStart': mcpAutoStart,
      'mcpAllowLan': mcpAllowLan,
      if (mcpUnixSocketPath != null) 'mcpUnixSocketPath': mcpUnixSocketPath,
      'mcpH2cEnabled': mcpH2cEnabled,
      if (mcpH2cPort != 0) 'mcpH2cPort': mcpH2cPort,
      'winTakeoverEnabled': winTakeoverEnabled,
      'antiCacheEnabled': antiCacheEnabled,
      'mcpToolsEnabled': mcpToolsEnabled,
      'enabledHttp2': enabledHttp2,
      'bindLocalOnly': bindLocalOnly,
      'boringfail': boringfail,
      'emudhraChain': _emudhraChain,
      'reverseProxyEnabled': reverseProxyEnabled,
      'reverseProxyPort': reverseProxyPort,
      if (reverseProxyRules.isNotEmpty)
        'reverseProxyRules': reverseProxyRules.map((e) => e.toJson()).toList(),
      'autoBackupEnabled': autoBackupEnabled,
      'autoBackupIntervalHours': autoBackupIntervalHours,
      'whitelist': HostFilter.whitelist.toJson(),
      'blacklist': HostFilter.blacklist.toJson(),
    };
  }
}

/// 导出配置到 JSON 字符串（用于备份/分享）
extension ConfigurationExport on Configuration {
  String exportConfig() {
    return jsonEncode(toJson());
  }
}

/// 配置导入工具类
class ConfigImportExport {
  /// 从 JSON 字符串导入配置
  static Future<Configuration> importConfig(String jsonStr) async {
    try {
      Map<String, dynamic> config = jsonDecode(jsonStr);
      return Configuration.fromJson(config);
    } catch (e) {
      logger.e('导入配置失败', error: e, stackTrace: StackTrace.current);
      rethrow;
    }
  }

}

/// 配置自动保存（MCP 自动化第一阶段）
/// 配置变更时自动保存，防止配置丢失
class ConfigAutoSave {
  static Timer? _saveTimer;
  static bool _enabled = true;
  
  /// 启用自动保存
  static void enable() {
    _enabled = true;
  }
  
  /// 禁用自动保存
  static void disable() {
    _enabled = false;
    _saveTimer?.cancel();
  }
  
  /// 配置变更时调用（防抖 2 秒）
  static void markChanged() {
    if (!_enabled) return;
    
    _saveTimer?.cancel();
    _saveTimer = Timer(Duration(seconds: 2), () async {
      try {
        final config = await Configuration.instance;
        await config.flushConfig();
        logger.d('配置自动保存成功');
      } catch (e) {
        logger.e('配置自动保存失败', error: e);
      }
    });
  }
}
