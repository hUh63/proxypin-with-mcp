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

import 'package:dynamic_color/dynamic_color.dart';
import 'package:proxypin/ui/dynamic_color_bridge.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:proxypin/network/bin/configuration.dart';
import 'package:proxypin/mcp/transport/mcp_stdio_bridge.dart';
import 'package:proxypin/network/components/manager/environment_manager.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/network/util/backup_service.dart';
import 'package:proxypin/ui/component/log_viewer_page.dart' show LogManager, LogLevel;
import 'package:proxypin/ui/mobile/setting/mcp_connection.dart';
import 'package:proxypin/utils/reachability_probe_log.dart';
import 'package:proxypin/network/util/mtls.dart';
import 'package:proxypin/network/rules/websocket_rule_manager.dart';
import 'package:proxypin/network/mcp/mcp_scheduler.dart';
import 'package:proxypin/network/mcp/mcp_task_executor.dart';
import 'package:proxypin/network/util/root_proxy.dart';
import 'package:proxypin/network/util/cert/ja3_registry.dart';
import 'package:proxypin/storage/path.dart';
import 'package:proxypin/utils/kv_file_store.dart';
import 'package:proxypin/ui/component/chinese_font.dart';
import 'package:proxypin/ui/component/multi_window_compat.dart';
import 'package:proxypin/ui/component/utils.dart';
import 'package:proxypin/ui/component/multi_window.dart';
import 'package:proxypin/ui/component/splash_banner.dart';
import 'package:proxypin/ui/configuration.dart';
import 'package:proxypin/ui/desktop/desktop.dart';
import 'package:proxypin/ui/mobile/mobile.dart';
import 'package:proxypin/utils/desktop_support.dart';
import 'package:proxypin/utils/navigator.dart';
import 'package:proxypin/utils/platform.dart';
import 'package:proxypin/ui/component/surface_tint.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import 'l10n/app_localizations.dart';

/// 主窗口持有的实例锁。进程退出时由 OS 释放，所以只声明不关闭。
RandomAccessFile? _instanceLock;

/// 单实例保护（上游 #1016）。
///
/// Windows / Linux 没有「第二次启动转发给已有实例」的系统行为，双击两次就会
/// 起两份完整进程：两份抢 9099、两份写配置文件、两份各跑一份定时任务。
/// 这里用 OS 级文件锁：拿不到锁说明已有主窗口在跑，直接退出。
///
/// - macOS 的 Dock 本身会把第二次点击交给已运行的实例，不需要（也不会
///   干扰多窗口：多窗口子进程在 [main] 里走 `multi_window` 分支提前返回）。
/// - 锁机制本身出问题（目录不可写等）时不阻断启动 —— 宁可重复启动，
///   也不要让用户开不了软件。
Future<bool> _acquirePrimaryInstance() async {
  if (!Platforms.isDesktop() || Platform.isMacOS) return true;
  try {
    final root = await Paths.homePath();
    final file = File('$root/proxypin.instance.lock');
    final raf = await file.open(mode: FileMode.write);
    try {
      await raf.lock(FileLock.exclusive);
    } on FileSystemException {
      await raf.close();
      return false;
    }
    _instanceLock = raf;
    return true;
  } catch (e) {
    logger.w('单实例锁不可用，按可重复启动处理：$e');
    return true;
  }
}

///主入口
///@author wanghongen
void main(List<String> args) async {
  // MCP stdio 转发进程：不初始化任何 GUI/Rust，直接转发到 App 内 HTTP bridge
  if (args.contains('--mcp-stdio')) {
    await McpStdioBridge.run(args);
    return;
  }

  WidgetsFlutterBinding.ensureInitialized();

  // 单实例（上游 #1016）：必须在任何副作用（定时任务注册、自动备份、root 规则
  // 清理、悬浮球启动）之前判断 —— 否则第二份进程会先把这些做一遍才退出。
  // 多窗口子进程不参与锁：它本来就要和主进程共存。
  if (args.firstOrNull != 'multi_window' && !await _acquirePrimaryInstance()) {
    logger.w('检测到另一个 ProxyPin 实例在运行，退出本次启动');
    exit(0);
  }

  // 清理 kv_store 里没人引用的文件（键改名/旧版本遗留），失败不影响启动
  unawaited(KvFileStore.gc(const {
    'text_diff_content_v1',
    'text_diff_history_v1',
    'text_diff_tabs_v1',
    'text_diff_baseline_v1',
    'fuzz_dictionaries_v1',
    'text_editor_ai_history_v1',
    'text_editor_macros_v1',
  }));
  // 上游 #839 FR2：清理上次异常退出遗留的 root 抓包重定向规则。
  // 残留规则的表现是“连着 WiFi 但所有 App 上不了网”，必须在启动时兜住；
  // 没开过 root 模式的用户不会被唤起 su 授权框（内部有标记判断）。
  unawaited(Ja3Registry.load());
  unawaited(RootProxy.cleanupIfNeeded());

  // 上游 #839 FR1：提前加载 WebSocket 帧级规则。
  // 以前只有打开过“WebSocket 拦截”页面才会 init，
  // 导致应用刚启动时规则列表是空的、帧操纵不生效。
  unawaited(WebSocketRuleManager().init());

  // 定时任务的动作执行器：必须在启动阶段注册，不能等用户打开「MCP 自动化」页。
  // 否则重启后未进过该页的用户，到期的任务会以「执行器未注册」被静默跳过。
  try {
    McpScheduler().setActionExecutor(McpTaskExecutor.run);
    McpTaskExecutor.install();
  } catch (e) {
    logger.w('注册定时任务执行器失败: $e');
  }

  // 自动备份：旧实现 autoBackupConfig() 有实现、有开关，却全仓没有调用点，
  // 所以「自动备份」从来没触发过。这里按配置的间隔在启动后补一次。
  unawaited(BackupService.autoBackupNow());

  // 把运行日志同步进内存队列，供「工具箱 → 日志」页实时查看
  logBridge = (level, message, error, stackTrace) {
    LogManager().addLog(
      switch (level) {
        Level.debug => LogLevel.debug,
        Level.warning => LogLevel.warning,
        Level.error => LogLevel.error,
        _ => LogLevel.info,
      },
      'app',
      message,
      stackTrace: stackTrace?.toString(),
    );
  };

  // 原生（悬浮球面板「MCP 设置」等）请求跳转 MCP 设置页
  const MethodChannel('com.proxy/toFlutter').setMethodCallHandler((call) async {
    if (call.method == 'openMcpSettings' && Platform.isAndroid) {
      final nav = navigatorHelper.navigatorKey.currentState;
      if (nav == null) return;
      await nav.push(MaterialPageRoute(
          builder: (_) => const McpConnectionPage()));
    } else if (call.method == 'reachabilityProbe') {
      // ICMP 探测结果（原生侧每探一次回传一条），留给设置页展示真实探测历史
      final m = (call.arguments is Map) ? (call.arguments as Map) : null;
      if (m == null) return;
      final ip = m['ip'];
      final ok = m['ok'];
      if (ip is String && ok is bool) {
        final ms = m['latencyMs'];
        ReachabilityProbeLog.add(ip, ok, ms is int ? ms : 0);
      }
    } else if (call.method == 'floatingBallConfigChanged') {
      // 悬浮球面板原生直写偏好后，同步 Dart 侧 SharedPreferences 内存缓存，
      // 避免设置页读到旧值（如"关闭后自动启用"）
      final m = (call.arguments is Map) ? (call.arguments as Map) : null;
      if (m == null) return;
      try {
        final prefs = await SharedPreferences.getInstance();
        if (m['enabled'] is bool) {
          await prefs.setBool('floatingBallEnabled', m['enabled'] as bool);
        }
        if (m['autoDock'] is bool) {
          await prefs.setBool('floatingBallAutoDock', m['autoDock'] as bool);
        }
        if (m['color'] is int) {
          await prefs.setInt('floatingBallColor', m['color'] as int);
        }
        if (m['alpha'] is int) {
          await prefs.setInt('floatingBallAlpha', m['alpha'] as int);
        }
        // 通知 MCP 设置页立即同步（如悬浮球面板「关闭悬浮球」后开关马上变灰）
        McpConnectionPage.floatingBallExternalRevision.value++;
      } catch (_) {}
    }
  });

  // 冷启动自动恢复悬浮球：仅当用户开启过才随应用启动（默认关闭不打扰）；
  // 必须在启动早期执行，避免"重进设置页才出现"
  if (Platform.isAndroid) {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool('floatingBallEnabled') ?? false) {
        await const MethodChannel('com.proxy/floatingBall').invokeMethod('start', {
          'autoDock': prefs.getBool('floatingBallAutoDock') ?? true,
          'color': prefs.getInt('floatingBallColor') ?? 0xFF6750A4,
          'alpha': prefs.getInt('floatingBallAlpha') ?? 255,
          'running': false,
          'silent': true, // 无悬浮窗权限时静默跳过，不跳系统设置打扰
        });
      }
    } catch (_) {/* 插件未就绪或失败不影响启动 */}
  }

  final windowController = Platforms.isDesktop() ? await DesktopMultiWindow.ensureInitialized() : null;

  var instance = AppConfiguration.instance;

  //多窗口
  if (args.firstOrNull == 'multi_window') {
    final windowId = windowController!.windowId;
    // 参数来自外部（WindowController.arguments），不是 object / 不是合法 JSON
    // 时 `as Map<String, dynamic>` 会抛 TypeError —— 且发生在 runApp 之前，
    // 表现为白窗、无任何错误提示。
    Map<String, dynamic> argument = const {};
    if (windowController.arguments.isNotEmpty) {
      try {
        final decoded = jsonDecode(windowController.arguments);
        if (decoded is Map) argument = Map<String, dynamic>.from(decoded);
      } catch (e) {
        logger.w('多窗口参数解析失败：$e');
      }
    }
    DesktopMultiWindow.initializeFromArguments(argument);
    var appConfiguration = await instance;

    if (Platform.isMacOS) {
      windowManager.setTitleBarStyle(TitleBarStyle.hidden);
    }
    if (appConfiguration.themeMode != ThemeMode.system) {
      windowManager.setBrightness(appConfiguration.themeMode == ThemeMode.dark ? Brightness.dark : Brightness.light);
    }
    runApp(FluentApp(multiWindow(windowId, argument), appConfiguration));
    return;
  }

  var configuration = Configuration.instance;
  // 预热环境变量,避免第一个请求命中时才 IO
  unawaited(EnvironmentManager.preload());
  // 恢复 mTLS 客户端证书（上游 #366）
  unawaited(() async {
    try {
      var config = await configuration;
      await Mtls.restore(config.mtlsChainPath, config.mtlsKeyPath);
    } catch (e) {
      logger.e('mTLS 证书恢复失败', error: e);
    }
  }());
  //移动端
  if (Platforms.isMobile()) {
    // 两份配置是两个独立文件，一起发出去读：顺序 await 等于白等一次磁盘往返。
    final configF = configuration;
    var appConfiguration = await instance;
    var config = await configF;
    runApp(FluentApp(
        SplashGate(child: MobileHomePage(config, appConfiguration), appConfiguration: appConfiguration),
        appConfiguration));
    return;
  }

  // 桌面：主配置读取与 DesktopSupport.initialize 并行（后者只依赖 AppConfiguration）。
  final configF = configuration;
  var appConfiguration = await instance;
  if (Platforms.isDesktop()) {
    await DesktopSupport.initialize(appConfiguration);
  }

  runApp(FluentApp(DesktopHomePage(await configF, appConfiguration), appConfiguration));
}

/// 启动页门控：先展示 SplashBanner（Logo 动画 + 版本信息），完成后切换到主页面。
/// 仅移动端启用（手机应用启动页符合用户预期；桌面端保持直接进入，不拖慢启动）。
/// 支持偏好设置自定义：开关、时长、背景（默认/自定义图片/透明）、自定义小字。
class SplashGate extends StatefulWidget {
  final Widget child;
  final AppConfiguration appConfiguration;

  const SplashGate({super.key, required this.child, required this.appConfiguration});

  @override
  State<SplashGate> createState() => _SplashGateState();
}

class _SplashGateState extends State<SplashGate> {
  bool _showSplash = true;

  @override
  Widget build(BuildContext context) {
    if (!_showSplash) return widget.child;

    final config = widget.appConfiguration;
    // 总开关关闭：不做任何启动页，直接进入主界面
    if (!config.splashEnabled) {
      return widget.child;
    }
    // 背景选"原生启动页(off)"：不叠加品牌启动页，改为系统画面的延续——
    // 主题色背景 + 应用图标放大动画（跟随应用主题，含莫奈取色与深浅模式）
    if (config.splashBackground == 'off') {
      return NativeStyleSplash(
        onComplete: () {
          if (mounted) setState(() => _showSplash = false);
        },
      );
    }

    final backgroundFile =
        config.splashBackground == 'custom' && config.splashBackgroundPath != null
            ? File(config.splashBackgroundPath!)
            : null;

    return SplashBanner(
      duration: Duration(milliseconds: config.splashDurationMs.clamp(500, 10000)),
      backgroundMode: config.splashBackground,
      backgroundImage: backgroundFile,
      subtitle: config.splashSubtitle,
      onComplete: () {
        if (mounted) setState(() => _showSplash = false);
      },
    );
  }
}

class FluentApp extends StatelessWidget {
  final Widget home;
  final AppConfiguration appConfiguration;

  const FluentApp(this.home, this.appConfiguration, {super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
        valueListenable: appConfiguration.globalChange,
        builder: (_, current, __) {
          // 莫奈取色：Android 12+ 从壁纸提取动态色板（monetEnabled 关闭或低版本回退到固定主题）
          return DynamicColorBuilder(
              builder: (lightDynamic, darkDynamic) {
            final useMonet = appConfiguration.monetEnabled;
            final ThemeData lightTheme;
            final ThemeData darkTheme;
            // 莫奈取色：colorScheme 整体换成壁纸色板后，页面底色/分隔线必须跟着重算
            // —— 它们是 theme() 里按当时的 colorScheme 算出来的常量，只换 scheme 不改它们，
            // 页面底还是旧色（这也是「背景固定」的来源之一）。
            ThemeData withScheme(ThemeData base, ColorScheme scheme) {
              // 底色要在「换色板之后」重算：莫奈/主题色的 primary 变了，
              // 页面底色也要跟着带一点那个颜色，否则只有按钮在变。
              final tinted = surfaceTintOf(scheme);
              return base.copyWith(
                colorScheme: scheme.copyWith(surfaceContainerLowest: tinted),
                scaffoldBackgroundColor: tinted,
                dividerColor: scheme.outlineVariant,
              );
            }
            if (useMonet && lightDynamic != null) {
              lightTheme = withScheme(
                  theme(Brightness.light), dynamicToMaterialColorScheme(lightDynamic.harmonized()));
            } else {
              lightTheme = theme(Brightness.light);
            }
            if (useMonet && darkDynamic != null) {
              darkTheme =
                  withScheme(theme(Brightness.dark), dynamicToMaterialColorScheme(darkDynamic.harmonized()));
            } else {
              darkTheme = theme(Brightness.dark);
            }
            return MaterialApp(
              title: 'ProxyPin',
              debugShowCheckedModeBanner: false,
              navigatorKey: navigatorHelper.navigatorKey,
              theme: lightTheme,
              darkTheme: darkTheme,
              themeMode: appConfiguration.themeMode,
              locale: appConfiguration.language,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: home,
            );
          });
        });
  }

  ThemeData theme(Brightness brightness) {
    bool useMaterial3 = appConfiguration.useMaterial3;
    bool isDark = brightness == Brightness.dark;

    Color? themeColor = isDark ? appConfiguration.themeColor : appConfiguration.themeColor;
    Color? cardColor = isDark ? Color(0XFF3C3C3C) : Colors.white;
    Color? surfaceContainer = isDark ? Colors.grey[800] : Colors.white;

    Color? secondary = useMaterial3 ? null : themeColor;
    if (themeColor is MaterialColor) {
      secondary = themeColor[500];
    }

    var colorScheme = ColorScheme.fromSeed(
      brightness: brightness,
      seedColor: themeColor,
      primary: themeColor,
      surface: cardColor,
      secondary: secondary,
      onPrimary: isDark ? Colors.white : null,
      surfaceContainer: surfaceContainer,
      surfaceContainerHigh: surfaceContainer,
    );

    // 结构色按设计稿 token 注入（上游 v1.4.0）：
    // 浅色 --bg #F5F6F8 / --panel #FFF / --border #E4E6EB，暗黑见 DarkPalette。
    if (!isDark) {
      colorScheme = colorScheme.copyWith(
        surface: Colors.white,
        onSurface: const Color(0xFF1F2329),
        outlineVariant: const Color(0xFFE4E6EB),
        surfaceContainerLow: const Color(0xFFF5F6F8),
      );
    } else {
      colorScheme = colorScheme.copyWith(
        primary: appConfiguration.themeColor == const Color(0xFF4A6CF7) ? DarkPalette.primary : null,
        surface: DarkPalette.panel,
        onSurface: DarkPalette.text1,
        onSurfaceVariant: DarkPalette.text2,
        outlineVariant: DarkPalette.border,
        surfaceContainer: DarkPalette.panel,
        surfaceContainerHigh: DarkPalette.panel,
        surfaceContainerLow: DarkPalette.bg,
      );
    }

    // 页面底色跟随主题色：见 surface_tint.dart 的说明（M3 的最底层色几乎恒定，
    // 不混一点 primary 的话，换主题色时背景一个像素都不动）。
    colorScheme = colorScheme.copyWith(surfaceContainerLowest: surfaceTintOf(colorScheme));

    // 预测性返回：开启时使用 Material 3 预测返回页面转场（Android 14+ 生效，其他平台回退默认转场）
    final pageTransitions = appConfiguration.predictiveBackEnabled && !Platform.isWindows
        ? const PageTransitionsTheme(builders: {
            TargetPlatform.android: PredictiveBackPageTransitionsBuilder(),
          })
        : null;

    var themeData = ThemeData(
      brightness: brightness,
      useMaterial3: appConfiguration.useMaterial3,
      colorScheme: colorScheme,
      // 仅开启预测性返回时覆盖 Android 页面转场；关闭时不设置，保留主题默认转场
      pageTransitionsTheme: pageTransitions,
    );

    // 页面底色**从配色方案派生**，不再写死 白 / #F5F6F8 / DarkPalette.bg。
    //
    // 写死的时候，换主题色或开「莫奈取色」只换到按钮和选中态 —— 页面底、
    // 卡片间隙还是一片旧色，看上去就像「主题没生效、背景是固定的」。
    // surfaceContainerLowest 是 M3 里最"底层"的容器色：浅色时接近白、
    // 深色时是最深的灰，两种模式下都天然合适，而且会跟着 seed 一起变。
    themeData = themeData.copyWith(
      scaffoldBackgroundColor: colorScheme.surfaceContainerLowest,
      dividerColor: colorScheme.outlineVariant,
    );

    if (!appConfiguration.useMaterial3) {
      themeData = themeData.copyWith(
        appBarTheme: themeData.appBarTheme.copyWith(
          iconTheme: themeData.iconTheme.copyWith(size: 20),
          backgroundColor: themeData.canvasColor,
          elevation: 0,
          titleTextStyle: themeData.textTheme.titleMedium,
        ),
        tabBarTheme: themeData.tabBarTheme.copyWith(
          labelColor: themeData.colorScheme.primary,
          indicatorColor: themeColor,
          unselectedLabelColor: themeData.textTheme.titleMedium?.color,
        ),
      );
    }

    // Material 3 Expressive（#1072）：更大的圆角形状 + 悬浮 SnackBar。
    // 只改组件级主题（形状/行为），不动配色 token，避免影响既有配色与信息密度。
    final expressive = useMaterial3 && appConfiguration.expressiveUi;
    if (expressive) {
      themeData = themeData.copyWith(
        bottomSheetTheme: themeData.bottomSheetTheme.copyWith(
          shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.vertical(top: Radius.circular(28))),
          clipBehavior: Clip.antiAlias,
        ),
        cardTheme: themeData.cardTheme.copyWith(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          clipBehavior: Clip.antiAlias,
        ),
        snackBarTheme: themeData.snackBarTheme.copyWith(
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        ),
        floatingActionButtonTheme: themeData.floatingActionButtonTheme.copyWith(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        ),
        segmentedButtonTheme: const SegmentedButtonThemeData(
          style: ButtonStyle(
            shape: WidgetStatePropertyAll(
                RoundedRectangleBorder(borderRadius: BorderRadius.all(Radius.circular(20)))),
          ),
        ),
        // 胶囊式 Tab 指示器（M3E 风格，替代默认下划线）。
        // indicatorSize 必须是 tab：默认的 label 只给文字那一小块上色，
        // 用户点整段标签区域时看起来「只有中间文字变色」（文件拆分、编码工具等页都踩到）。
        tabBarTheme: themeData.tabBarTheme.copyWith(
          indicator: BoxDecoration(
            color: themeData.colorScheme.secondaryContainer,
            borderRadius: BorderRadius.circular(12),
          ),
          indicatorSize: TabBarIndicatorSize.tab,
          indicatorPadding: const EdgeInsets.all(4),
          splashBorderRadius: BorderRadius.circular(12),
          overlayColor: WidgetStateProperty.resolveWith((states) =>
              states.contains(WidgetState.pressed)
                  ? themeData.colorScheme.primary.withValues(alpha: 0.08)
                  : null),
          dividerColor: Colors.transparent,
          labelColor: themeData.colorScheme.onSecondaryContainer,
          unselectedLabelColor: themeData.colorScheme.onSurfaceVariant,
        ),
      );
    }

    if (Platform.isWindows) {
      themeData = themeData.useSystemChineseFont();
    }

    return themeData.copyWith(
        dialogTheme: themeData.dialogTheme.copyWith(
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(expressive ? 28 : 10))));
  }
}
