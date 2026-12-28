/*
 * Copyright 2024 hongen Wang All rights reserved.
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

import 'package:flutter/painting.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/network/mcp/mcp_server.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/ui/configuration.dart';

/// Memory cleanup handle
/// @author wanghongen

class MemoryCleanupMonitor {
  static bool _processing = false;

  /// 释放已从抓包列表移除的请求所占用的字节数据（上游 #899）
  ///
  /// 列表移除只是断开引用，字节数据要等 GC；长时间抓包时堆积明显。
  /// 这里在清理后显式置空请求/响应体，让大对象尽早可回收。
  static void releaseAll(Iterable<HttpRequest> requests) {
    var count = 0;
    var bytes = 0;
    for (final request in requests) {
      bytes += (request.body?.length ?? 0) + (request.response?.body?.length ?? 0);
      request.release();
      count++;
    }
    if (count > 0) {
      logger.d('Memory cleanup: released $count requests, about ${bytes ~/ 1024} KB');
    }
  }

  /// 清理所有与抓包列表无关、但同样长期驻留的缓存（上游 #899 / #1015）：
  /// MCP FlowStore（默认 1000 条含 body）、Flutter 图片缓存、已解码预览。
  static void trimCaches({int retain = 32}) {
    try {
      McpServer().trimFlowStore(retain);
    } catch (_) {}
    try {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
    } catch (_) {}
  }

  static void onMonitor({Function? onCleanup}) {
    var threshold = AppConfiguration.current?.memoryCleanupThreshold;
    if (threshold == null || threshold <= 0) {
      return;
    }

    if (_processing) return;
    _processing = true;
    Future.delayed(const Duration(seconds: 3), () {
      _processing = false;
      _cleanup(threshold, onCleanup);
    });
  }

  static void _cleanup(int threshold, Function? onCleanup) {
    final memory = ProcessInfo.currentRss / 1024 / 1024;
    logger.d('Memory cleanup, current memory: ${memory.toInt()}M, threshold: ${threshold}M');
    if (memory > threshold) {
      onCleanup?.call();
      trimCaches();
      logger.i('Memory cleanup, current memory: ${memory.toInt()}M, threshold: ${threshold}M, cleanup');
    }
  }
}
