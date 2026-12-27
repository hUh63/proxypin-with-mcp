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

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:proxypin/network/bin/configuration.dart';
import 'package:path_provider/path_provider.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/ui/component/model/search_model.dart';
import 'package:proxypin/utils/platform.dart';

/// @author wanghongen
/// 2024/1/1
class ColorMapping {
  static final Map<String, Color> colors = {
    "Blue": Colors.blue,
    "Pink": Colors.pink,
    "Red": Colors.red,
    "Purple": Colors.deepPurple,
    "Green": Colors.green,
    "Teal": Colors.teal,
    "Cyan": Colors.cyan,
    "Orange": Colors.orange,
    "Yellow": Colors.yellow[900]!,
    "Grey": Colors.grey,
  };

  static Color getColor(String colorName) {
    return colors[colorName] ?? Colors.blue;
  }

  static String getColorName(Color color) {
    // 颜色表的 key 会写进配置文件（高亮关键字），传进来的若不是表里的预设色
    // （自定义色板、旧版本颜色），firstWhere 无 orElse 会抛 Bad state。
    return colors.entries
        .firstWhere((entry) => entry.value == color, orElse: () => const MapEntry("Blue", Colors.blue))
        .key;
  }
}

class ThemeModel {
  ThemeMode mode;
  bool useMaterial3;
  bool useAmoled;
  String color = "Pink";

  ThemeModel({this.mode = ThemeMode.system, this.useMaterial3 = true, this.useAmoled = false});

  ThemeModel copy({ThemeMode? mode, bool? useMaterial3, bool? useAmoled}) => ThemeModel(
        mode: mode ?? this.mode,
        useMaterial3: useMaterial3 ?? this.useMaterial3,
        useAmoled: useAmoled ?? this.useAmoled,
      );

  Color get themeColor => ColorMapping.colors[color] ?? Colors.blue;
}

class AppConfiguration {
  static const String version = appVersion;

  ValueNotifier<bool> globalChange = ValueNotifier(false);

  ThemeModel _theme = ThemeModel();
  Locale? _language;

  //是否显示更新内容公告
  bool upgradeNoticeV32 = true;

  /// 1.4.0 新功能公告（上游 v1.4.0）
  bool upgradeNoticeV40 = true;

  /// 1.4.1 新功能公告（上游 v1.4.1）
  bool upgradeNoticeV41 = true;

  /// 桌面端工具栏已固定的快捷功能 id 列表（上游 v1.4.0 Quick Tools）
  static const List<String> defaultToolbarPins = ['requestRewrite', 'requestMap', 'script'];
  final ValueNotifier<List<String>> toolbarPins = ValueNotifier(defaultToolbarPins);

  /// 是否启用画中画
  ValueNotifier<bool> pipEnabled = ValueNotifier(Platform.isAndroid);

  /// 显示画中画图标
  ValueNotifier<bool> pipIcon = ValueNotifier(Platform.isAndroid);

  /// Headers展示模式: table(逐行) / text(原始文本)
  String headerViewMode = "table";

  /// 底部导航栏
  bool bottomNavigation = true;

  /// 内存清理
  int? memoryCleanupThreshold;

  /// 抓包列表最大保留条数（0 = 不限，超出自动丢弃最旧请求）
  int maxRequestCount = 10000;

  ///自动已读
  bool autoReadEnabled = true;

  /// 清空抓包前确认
  bool clearConfirm = true;

  /// 是否记住上次搜索条件（上游 v1.4.2）。默认关闭：恢复并自动应用上次搜索
  /// 对新用户是「怎么一直在过滤」的困惑来源。关闭时同时清掉已保存的条件。
  bool _rememberSearch = false;

  Map<String, dynamic>? _trafficSearch;

  bool get rememberSearch => _rememberSearch;

  set rememberSearch(bool value) {
    _rememberSearch = value;
    if (!value) _trafficSearch = null;
  }

  SearchModel? get trafficSearch {
    if (!rememberSearch || _trafficSearch == null) return null;
    try {
      return SearchModel.fromSearchPreferences(_trafficSearch!);
    } catch (e) {
      logger.w('恢复搜索条件失败（已忽略）', error: e);
      return null;
    }
  }

  /// 请求时间是否用 12 小时制（AM/PM）显示（上游 v1.4.2）
  bool use12HourFormat = false;

  Future<void> saveTrafficSearch(SearchModel model) {
    if (!rememberSearch) return Future.value();
    _trafficSearch = model.toSearchPreferences();
    return flushConfig();
  }

  /// 启动页开关（移动端启动页）
  bool splashEnabled = true;

  /// 启动页展示时长（毫秒），默认 0.5 秒
  int splashDurationMs = 500;

  /// 启动页背景：off 原生启动页（默认，不叠加自定义启动页）/ gradient 主题色渐变 /
  /// custom 自定义图片 / transparent 跟随主题背景
  String splashBackground = "off";

  /// 自定义背景图片路径（splashBackground == custom 时使用）
  String? splashBackgroundPath;

  /// 启动页自定义小字（为空时显示默认副标题）
  String? splashSubtitle;

  /// 莫奈取色（Android 12+ Material You，跟随壁纸派生主题色与启动页配色）
  bool monetEnabled = true;

  /// 预测性返回（Android 14+ 预测返回手势动画，Material 3 页面转场）
  bool predictiveBackEnabled = false;

  /// Material 3 Expressive 风格（更大的圆角形状 + 悬浮 SnackBar 等；#1072）
  bool expressiveUi = true;

  //桌面window大小
  Size? windowSize;

  //桌面window位置
  Offset? windowPosition;

  //Windows保存窗口位置时使用的DPI比例
  double? windowPositionScale;

  //左侧面板占比
  double panelRatio = 0.3;

  /// 关闭窗口时最小化到系统托盘
  bool? minimizeToTray;

  /// 是否启用 MCP 服务
  // ---- MCP 配置：真源在 network 层 Configuration（MCP 服务读取它），这里仅做 UI 兼容转发 ----
  // 合并两套 MCP 后，配置只保留一份，避免「设置页改了、服务读不到」。

  bool get mcpEnabled {
    final c = Configuration.loaded;
    return c?.mcpEnabled ?? false;
  }

  set mcpEnabled(bool v) {
    final c = Configuration.loaded;
    if (c == null) return;
    c.mcpEnabled = v;
    ConfigAutoSave.markChanged();
  }

  /// 导出给 AI 时是否脱敏 Authorization/Cookie
  bool get mcpRedactEnabled {
    final c = Configuration.loaded;
    return c?.mcpRedactEnabled ?? true;
  }

  set mcpRedactEnabled(bool v) {
    final c = Configuration.loaded;
    if (c == null) return;
    c.mcpRedactEnabled = v;
    ConfigAutoSave.markChanged();
  }

  /// 移动端 LAN 模式的访问 token（桌面 loopback 不用，留空即可）
  String? get mcpToken => Configuration.loaded?.mcpToken;

  set mcpToken(String? v) {
    final c = Configuration.loaded;
    if (c == null) return;
    c.mcpToken = v;
    ConfigAutoSave.markChanged();
  }

  AppConfiguration._();

  /// 单例
  static AppConfiguration? _instance;

  static Future<AppConfiguration> get instance async {
    if (_instance == null) {
      try {
        AppConfiguration configuration = AppConfiguration._();
        await configuration.initConfig();
        _instance = configuration;
      } catch (e) {
        logger.e("load config error: $e");
        _instance = AppConfiguration._();
      }
    }
    return _instance!;
  }

  static AppConfiguration? get current => _instance;

  ThemeMode get themeMode => _theme.mode;

  set themeMode(ThemeMode mode) {
    if (mode == _theme.mode) return;
    _theme.mode = mode;
    globalChange.value = !globalChange.value;
    flushConfig();
  }

  ///Material3
  bool get useMaterial3 => _theme.useMaterial3;

  set useMaterial3(bool value) {
    if (value == useMaterial3) return;
    _theme.useMaterial3 = value;
    globalChange.value = !globalChange.value;
    flushConfig();
  }

  /// 深色模式下使用 AMOLED 纯黑背景
  bool get useAmoled => _theme.useAmoled;

  set useAmoled(bool value) {
    if (value == useAmoled) return;
    _theme.useAmoled = value;
    globalChange.value = !globalChange.value;
    flushConfig();
  }

  Color get themeColor => _theme.themeColor;

  set setThemeColor(String colorName) {
    var color = ColorMapping.colors[colorName];
    if (color == null || color == themeColor) return;

    _theme.color = colorName;
    globalChange.value = !globalChange.value;
    flushConfig();
  }

  ///language
  Locale? get language => _language;

  set language(Locale? locale) {
    if (locale == _language) return;
    _language = locale;
    globalChange.value = !globalChange.value;
    flushConfig();
  }

  Future<File> get _path async {
    if (Platforms.isDesktop()) {
      var userHome =
          Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
      return File(
        '$userHome${Platform.pathSeparator}.proxypin${Platform.pathSeparator}ui_config.json',
      );
    }

    final directory = await getApplicationSupportDirectory();
    var file = File('${directory.path}${Platform.pathSeparator}ui_config.json');
    if (!await file.exists()) {
      await file.create();
    }
    return file;
  }

  /// 初始化配置
  Future<void> initConfig() async {
    // 读取配置文件
    var file = await _path;
    logger.d(file);
    var exits = await file.exists();
    if (!exits) {
      return;
    }
    var json = await file.readAsString();
    if (json.isEmpty) {
      return;
    }

    try {
      Map<String, dynamic> config = jsonDecode(json);
      var mode =
          ThemeMode.values.firstWhere((element) => element.name == config['mode'], orElse: () => ThemeMode.system);
      _theme =
          ThemeModel(mode: mode, useMaterial3: config['useMaterial3'] ?? true, useAmoled: config['useAmoled'] ?? false);
      _theme.color = config['themeColor'] ?? "Blue";

      upgradeNoticeV32 = config['upgradeNoticeV32'] ?? true;
      upgradeNoticeV40 = config['upgradeNoticeV40'] ?? true;
      upgradeNoticeV41 = config['upgradeNoticeV41'] ?? true;
      _rememberSearch = config['rememberSearch'] == true;
      use12HourFormat = config['use12HourFormat'] == true;
      final search = config['trafficSearch'];
      _trafficSearch = _rememberSearch && search is Map<String, dynamic> ? search : null;
      var pins = config['toolbarPins'];
      if (pins is List) {
        toolbarPins.value = pins.map((e) => e.toString()).toList();
      }
      _language = config['language'] == null
          ? null
          : Locale.fromSubtags(
              languageCode: config['language'],
              scriptCode: config['languageScript'],
            );
      pipEnabled.value = config['pipEnabled'] ?? true;
      pipIcon.value = config['pipIcon'] ?? false;
      headerViewMode = config['headerViewMode'] ?? "table";
      bottomNavigation = config['bottomNavigation'] ?? true;
      memoryCleanupThreshold = config['memoryCleanupThreshold'];
      maxRequestCount = config['maxRequestCount'] ?? 10000;
      autoReadEnabled = config['autoReadEnabled'] ?? true;
      clearConfirm = config['clearConfirm'] ?? true;
      splashEnabled = config['splashEnabled'] ?? true;
      splashDurationMs = config['splashDurationMs'] ?? 500;
      splashBackground = config['splashBackground'] ?? "off";
      // 旧版本 "default"（渐变）迁移为 "gradient"，新默认值为 "off"（原生启动页）
      if (splashBackground == "default") splashBackground = "gradient";
      splashBackgroundPath = config['splashBackgroundPath'];
      splashSubtitle = config['splashSubtitle'];
      monetEnabled = config['monetEnabled'] ?? true;
      predictiveBackEnabled = config['predictiveBackEnabled'] ?? false;
      expressiveUi = config['expressiveUi'] ?? true;

      windowSize = config['windowSize'] == null
          ? null
          : Size(config['windowSize']['width'], config['windowSize']['height']);
      windowPosition = config['windowPosition'] == null
          ? null
          : Offset(config['windowPosition']['dx'], config['windowPosition']['dy']);
      final positionScale = config['windowPositionScale'];
      windowPositionScale = positionScale is num ? positionScale.toDouble() : null;
      if (config['panelRatio'] != null) {
        panelRatio = config['panelRatio'];
      }
      minimizeToTray = config['minimizeToTray'];

    } catch (e) {
      logger.e(e);
    }
  }

  /// 是否正在写入
  bool _isWriting = false;

  /// 写入期间又有新的修改需要落盘
  bool _pendingWrite = false;

  /// 刷新配置文件
  Future<void> flushConfig() async {
    // 旧实现「正在写就直接 return」：连续快速改两个设置时，第二次的修改
    // 只能在「下一次 flush」才落盘，用户随即退出就丢了。改为脏标记 + 尾随写。
    if (_isWriting) {
      _pendingWrite = true;
      return;
    }
    _isWriting = true;
    try {
      do {
        _pendingWrite = false;
        await _writeOnce();
      } while (_pendingWrite);
    } catch (e, st) {
      // 平台目录不可用（HOME/USERPROFILE 均为 null 等）时，旧实现的
      // _isWriting 会永久停在 true —— 之后整场会话所有设置保存都是静默 no-op。
      logger.e('保存界面配置失败', error: e, stackTrace: st);
      _pendingWrite = false;
    } finally {
      _isWriting = false;
    }
  }

  Future<void> _writeOnce() async {
    var file = await _path;
    final exists = await file.exists();
    if (!exists) {
      file = await file.create(recursive: true);
    }
    await file.writeAsString(jsonEncode(toJson()));
  }

  Map<String, dynamic> toJson() {
    return {
      'mode': _theme.mode.name,
      'themeColor': _theme.color,
      'useMaterial3': _theme.useMaterial3,
      'useAmoled': _theme.useAmoled,
      'upgradeNoticeV32': upgradeNoticeV32,
      'upgradeNoticeV40': upgradeNoticeV40,
      'upgradeNoticeV41': upgradeNoticeV41,
      if (Platforms.isDesktop()) 'toolbarPins': toolbarPins.value,
      "language": _language?.languageCode,
      "languageScript": _language?.scriptCode,
      "headerViewMode": headerViewMode,
      "autoReadEnabled": autoReadEnabled,
      "clearConfirm": clearConfirm,
      "rememberSearch": _rememberSearch,
      "use12HourFormat": use12HourFormat,
      if (_rememberSearch && _trafficSearch != null) "trafficSearch": _trafficSearch,
      "splashEnabled": splashEnabled,
      "splashDurationMs": splashDurationMs,
      "splashBackground": splashBackground,
      "monetEnabled": monetEnabled,
      "predictiveBackEnabled": predictiveBackEnabled,
      "expressiveUi": expressiveUi,
      if (splashBackgroundPath != null) "splashBackgroundPath": splashBackgroundPath,
      if (splashSubtitle != null) "splashSubtitle": splashSubtitle,
      if (memoryCleanupThreshold != null)
        'memoryCleanupThreshold': memoryCleanupThreshold,
      if (maxRequestCount > 0) 'maxRequestCount': maxRequestCount,
      if (Platforms.isMobile()) 'pipEnabled': pipEnabled.value,
      if (Platforms.isMobile()) 'pipIcon': pipIcon.value ? true : null,
      if (Platforms.isMobile()) 'bottomNavigation': bottomNavigation,
      if (Platforms.isDesktop())
        "windowSize": windowSize == null
            ? null
            : {"width": windowSize?.width, "height": windowSize?.height},
      if (Platforms.isDesktop())
        "windowPosition": windowPosition == null ? null : {"dx": windowPosition?.dx, "dy": windowPosition?.dy},
      if (Platform.isWindows) 'windowPositionScale': windowPositionScale,
      if (Platforms.isDesktop()) 'panelRatio': panelRatio,
      if (Platforms.isDesktop()) 'minimizeToTray': minimizeToTray,
      // MCP 配置所有平台都写入
    };
  }
}
