import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';

/// MCP Screen Control - Dart 端桥接
///
/// 封装 Android 原生 MethodChannel "com.proxy/mcpScreen"，
/// 提供 UI 自动化和设备控制能力。
///
/// 仅 Android 平台可用，桌面端调用会抛出 UnsupportedError。
class McpScreen {
  static const _channel = MethodChannel('com.proxy/mcpScreen');

  // 原生若因异常/未授权没有回 result，await invokeMethod 会永久挂起，
  // 因此下面每处调用都带超时兜底（授权类等待用户操作，给到 60s）。

  static bool get isSupported => Platform.isAndroid;

  /// 获取设备信息（型号、品牌、Android 版本、IP、Root/无障碍状态）
  static Future<Map<String, dynamic>> getDeviceInfo() async {
    final result = await _channel.invokeMethod('getDeviceInfo').timeout(const Duration(seconds: 10));
    return Map<String, dynamic>.from(result);
  }

  /// 获取当前前台 Activity
  static Future<String> getCurrentActivity() async {
    return await _channel.invokeMethod('getCurrentActivity').timeout(const Duration(seconds: 5));
  }

  /// 导出当前 UI 层级
  /// [clickableOnly] 仅返回可点击元素
  /// [packageFilter] 按包名过滤
  /// [compact] 丢掉无文字/不可点/不可滚的纯布局节点（默认开，树常见缩到 1/3 体积）
  /// [withResId] 一并返回 hex 资源号（默认关，每节点要查一次 Resources，很贵）
  static Future<String> dumpUi({
    bool clickableOnly = false,
    String? packageFilter,
    int? displayId,
    bool compact = true,
    bool withResId = false,
  }) async {
    return await _channel.invokeMethod('dumpUi', {
      'clickableOnly': clickableOnly,
      if (packageFilter != null) 'packageFilter': packageFilter,
      // 读虚拟屏（非默认屏）的窗口树：rootInActiveWindow 只覆盖用户正在操作的那块屏
      if (displayId != null) 'displayId': displayId,
      'compact': compact,
      if (withResId) 'res_id': true,
    }).timeout(const Duration(seconds: 20));
  }

  /// 点击坐标
  static Future<bool> tap(int x, int y) async {
    return await _channel.invokeMethod('tap', {'x': x, 'y': y}).timeout(const Duration(seconds: 10));
  }

  /// 长按坐标（指定持续时长）
  static Future<bool> click(int x, int y, {int duration = 50}) async {
    return await _channel.invokeMethod('click', {
      'x': x,
      'y': y,
      'duration': duration,
    }).timeout(const Duration(seconds: 10));
  }

  /// 滑动手势
  static Future<bool> swipe(
    int x1,
    int y1,
    int x2,
    int y2, {
    int duration = 300,
  }) async {
    return await _channel.invokeMethod('swipe', {
      'x1': x1,
      'y1': y1,
      'x2': x2,
      'y2': y2,
      'duration': duration,
    }).timeout(const Duration(seconds: 10));
  }

  /// 按键事件
  /// keycode: 3=HOME, 4=BACK, 26=POWER, 82=MENU, 187=RECENTS
  static Future<bool> keyEvent(int keycode) async {
    return await _channel.invokeMethod('keyEvent', {'keycode': keycode}).timeout(const Duration(seconds: 10));
  }

  /// 在当前焦点元素上输入文本
  static Future<bool> inputText(String text) async {
    return await _channel.invokeMethod('inputText', {'text': text}).timeout(const Duration(seconds: 10));
  }

  /// 截屏（需 Root），返回 Base64 编码的 PNG
  static Future<String> screenshot() async {
    return await _channel.invokeMethod('screenshot').timeout(const Duration(seconds: 30));
  }

  /// 打开无障碍设置页面
  static Future<bool> openAccessibilitySettings() async {
    return await _channel.invokeMethod('openAccessibilitySettings').timeout(const Duration(seconds: 10));
  }

  /// 打开 Shizuku 授权页面（需已安装 Shizuku）
  static Future<bool> openShizukuSettings() async {
    return await _channel.invokeMethod('openShizukuSettings').timeout(const Duration(seconds: 10));
  }

  /// 请求 Shizuku 授权（弹出授权弹窗）
  static Future<bool> requestShizukuAuthorization() async {
    return await _channel.invokeMethod('requestShizukuAuthorization').timeout(const Duration(seconds: 60));
  }

  /// 请求 Dhizuku 授权
  static Future<bool> requestDhizukuAuthorization() async {
    return await _channel.invokeMethod('requestDhizukuAuthorization').timeout(const Duration(seconds: 60));
  }

  /// 请求 Root 授权（触发 Superuser 弹窗）
  static Future<bool> requestRootAuthorization() async {
    return await _channel.invokeMethod('requestRootAuthorization').timeout(const Duration(seconds: 60));
  }

  /// 本应用自己的签名指纹（包名 + MD5 / SHA-1 / SHA-256）。
  /// 非 Android 平台返回空 Map。
  static Future<Map<String, dynamic>> getOwnSignature() async {
    try {
      final r = await _channel.invokeMethod('getOwnSignature');
      return r is Map ? Map<String, dynamic>.from(r) : const {};
    } catch (_) {
      return const {};
    }
  }

  /// 往指定 display（虚拟屏）的输入框写文字。
  ///
  /// `input text` 只支持 ASCII；中文/emoji 必须走无障碍的 ACTION_SET_TEXT，需要无障碍服务已开启。
  static Future<bool> setTextOnDisplay(int displayId, String text) async {
    final result = await _channel.invokeMethod<bool>('setTextOnDisplay', {
      'displayId': displayId,
      'text': text,
    }).timeout(const Duration(seconds: 10));
    return result == true;
  }

  /// 截指定 display（虚拟屏）的 PNG 原始字节；失败返回 null。
  /// 虚拟屏不是默认屏，`screencap -p` 拿不到内容，必须带 -d <displayId>。
  static Future<Uint8List?> screencapDisplay(int displayId) async {
    final result = await _channel
        .invokeMethod<Uint8List>('screencapDisplay', {'displayId': displayId})
        .timeout(const Duration(seconds: 20));
    if (result == null || result.isEmpty) return null;
    return result;
  }

  /// 执行 Shell 命令
  /// [mode] 权限模式: root / shizuku / dhizuku / auto（默认 auto）
  /// [useSu] 是否使用 root 权限（mode 未指定时的兼容参数）
  /// [timeoutMs] 超时时间（毫秒）
  static Future<Map<String, dynamic>> shell(
    String command, {
    bool useSu = false,
    String? mode,
    int timeoutMs = 10000,
  }) async {
    final result = await _channel.invokeMethod('shell', {
      'command': command,
      'useSu': useSu,
      if (mode != null) 'mode': mode,
      'timeoutMs': timeoutMs,
    }).timeout(Duration(milliseconds: timeoutMs + 5000));
    return Map<String, dynamic>.from(result);
  }

  // ==================== 虚拟屏跨应用悬浮窗 ====================

  static const MethodChannel _fbChannel = MethodChannel('com.proxy/floatingBall');

  /// 是否已授予「显示在其他应用上层」权限（与悬浮球共用同一权限）
  static Future<bool> canDrawOverlays() async {
    final r = await _fbChannel.invokeMethod('checkOverlay').timeout(const Duration(seconds: 5));
    if (r is Map) return r['granted'] == true;
    if (r is bool) return r;
    return false;
  }

  /// 跳转系统悬浮窗权限设置页
  static Future<void> openOverlaySettings() async {
    await _fbChannel.invokeMethod('openOverlaySettings').timeout(const Duration(seconds: 5));
  }

  /// 启动跨应用悬浮窗（原生 TYPE_APPLICATION_OVERLAY 窗口，直连宿主画面流）
  static Future<Map<String, dynamic>> startVdOverlay({
    required int port,
    int fps = 60,
    int widthDp = 180,
    int heightDp = 320,
    int maxWidth = 360,
    int virtualW = 0,
    int virtualH = 0,
    String token = '',
  }) async {
    final r = await _channel.invokeMethod('startVdOverlay', {
      'port': port,
      'fps': fps,
      'widthDp': widthDp,
      'heightDp': heightDp,
      'maxWidth': maxWidth,
      'virtualW': virtualW,
      'virtualH': virtualH,
      if (token.isNotEmpty) 'token': token,
    }).timeout(const Duration(seconds: 10));
    if (r is Map) return Map<String, dynamic>.from(r);
    return {'success': r == true};
  }

  /// 关闭跨应用悬浮窗
  static Future<bool> stopVdOverlay() async {
    final r = await _channel.invokeMethod('stopVdOverlay').timeout(const Duration(seconds: 5));
    return r == true || (r is Map && r['success'] == true);
  }

  /// 跨应用悬浮窗是否正在显示
  static Future<bool> isVdOverlayRunning() async {
    final r = await _channel.invokeMethod('vdOverlayStatus').timeout(const Duration(seconds: 5));
    if (r is Map) return r['running'] == true;
    return r == true;
  }

  // ==================== 无障碍防掉线守护 ====================

  /// 无障碍守护状态：guardEnabled / serviceEnabled / running / canWriteSecureSettings /
  /// component / packageName / lastAttemptAt / lastResult / lastError / restoreCount
  static Future<Map<String, dynamic>> accessibilityGuardStatus() async {
    try {
      final r = await _channel.invokeMethod('accessibilityGuardStatus').timeout(const Duration(seconds: 8));
      return r is Map ? Map<String, dynamic>.from(r) : <String, dynamic>{};
    } catch (_) {
      return <String, dynamic>{};
    }
  }

  /// 开/关无障碍防掉线守护（原生持久化，服务被系统关闭时可自动补回）
  static Future<Map<String, dynamic>> setAccessibilityGuard(bool enabled) async {
    try {
      final r = await _channel
          .invokeMethod('setAccessibilityGuard', {'enabled': enabled}).timeout(const Duration(seconds: 15));
      return r is Map ? Map<String, dynamic>.from(r) : <String, dynamic>{};
    } catch (e) {
      return {'success': false, 'error': '$e'};
    }
  }

  /// 立即尝试把无障碍服务补回（写回 enabled_accessibility_services）
  static Future<Map<String, dynamic>> restoreAccessibility() async {
    try {
      final r = await _channel.invokeMethod('restoreAccessibility').timeout(const Duration(seconds: 20));
      return r is Map ? Map<String, dynamic>.from(r) : <String, dynamic>{};
    } catch (e) {
      return {'ok': false, 'error': '$e'};
    }
  }

  /// 通过 Shizuku / Root / Dhizuku 一次性授予 WRITE_SECURE_SETTINGS（守护自动恢复写设置需要它）
  static Future<Map<String, dynamic>> grantAccessibilityWrite() async {
    try {
      final r = await _channel.invokeMethod('grantAccessibilityWrite').timeout(const Duration(seconds: 20));
      return r is Map ? Map<String, dynamic>.from(r) : <String, dynamic>{};
    } catch (e) {
      return {'ok': false, 'error': '$e'};
    }
  }
}
