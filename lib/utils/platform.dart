import 'dart:io';
import 'dart:typed_data';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:file_picker/file_picker.dart';
import 'package:proxypin/network/util/logger.dart';

class Platforms {
  /// 判断是否是桌面端
  static bool isDesktop() {
    return Platform.isWindows || Platform.isMacOS || Platform.isLinux;
  }

  /// 判断是否是移动端
  static bool isMobile() {
    return Platform.isAndroid || Platform.isIOS;
  }

  /// 判断是否是安卓
  static bool isAndroid() {
    return Platform.isAndroid;
  }

  /// 判断是否是 iOS
  static bool isIOS() {
    return Platform.isIOS;
  }

  /// 判断是否是ipad
  static Future<bool> isIpad() async {
    if (Platform.isIOS) {
      final deviceInfo = DeviceInfoPlugin();
      final iosInfo = await deviceInfo.iosInfo;
      return iosInfo.model.toLowerCase().contains('ipad');
    }
    return false;
  }

  /// 桌面端保存文件：只弹对话框选路径并返回，不自动写入。
  /// 调用方拿到路径后自行转换 bytes 并写入，避免用户取消时浪费性能。
  /// 移动端请直接使用 FilePicker.saveFile。
  static Future<String?> saveFileAdaptive({
    required String fileName,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    String? dialogTitle,
  }) async {
    final uri = await FilePicker.saveFile(
      fileName: fileName,
      bytes: Uint8List(0),
      type: type,
      allowedExtensions: allowedExtensions,
      dialogTitle: dialogTitle,
    );
    if (uri == null) return null;
    if (uri.scheme == 'file') return uri.toFilePath();
    // 少数平台/插件版本会返回没有 scheme 的本地路径，或者把 Windows 盘符
    // 当成 scheme（`c:`）。以前这里直接返回 null，调用方 `if (path == null) return;`
    // 静默结束 —— 用户看到的就是「点了导出什么都没发生」（上游 #1053 / #1048）。
    // 这里尽力还原成路径，还原不了再记日志暴露出来。
    final raw = uri.toString();
    if (uri.scheme.length == 1) return Uri.decodeFull(raw); // Windows: c:/a/b.har
    if (uri.scheme.isEmpty && raw.isNotEmpty) return Uri.decodeFull(raw);
    logger.w('saveFileAdaptive: unsupported uri scheme "${uri.scheme}" ($raw)');
    return null;
  }
}
