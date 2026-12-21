import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

/// 任务执行期间持有 Android PARTIAL_WAKE_LOCK（issue #1062）。
///
/// 脚本 / 重放 / 定时任务在熄屏后可能被系统 Doze 冻结（表现为任务跑一半停住）。
/// 这里按引用计数 + 超时兜底持有原生唤醒锁；非 Android 平台直接 no-op。
class TaskWakeLock {
  static const _channel = MethodChannel('com.proxy/mcpScreen');

  /// 默认兜底超时：即使调用方异常路径忘了 release，锁最多持有 10 分钟。
  static const Duration defaultTimeout = Duration(minutes: 10);

  static Future<void> acquire({Duration timeout = defaultTimeout}) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel
          .invokeMethod('acquireWakeLock', {'timeoutMs': timeout.inMilliseconds})
          .timeout(const Duration(seconds: 3));
    } catch (_) {
      // 原生不可用时静默忽略：唤醒锁是增强，不能影响主流程
    }
  }

  static Future<void> release() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('releaseWakeLock').timeout(const Duration(seconds: 3));
    } catch (_) {}
  }

  /// 在 [action] 执行期间持有唤醒锁，结束后（含异常）自动释放。
  static Future<T> run<T>(Future<T> Function() action, {Duration timeout = defaultTimeout}) async {
    await acquire(timeout: timeout);
    try {
      return await action();
    } finally {
      await release();
    }
  }
}
