import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';

class DeviceUtils {
  /// Get the device id
  static Future<String?> deviceId() async {
    var deviceInfoPlugin = DeviceInfoPlugin();
    if (Platform.isAndroid) {
      return deviceInfoPlugin.androidInfo.then((it) => it.id);
    } else if (Platform.isIOS) {
      return deviceInfoPlugin.iosInfo.then((it) => it.identifierForVendor);
    }

    return await desktopDeviceId();
  }

  /// 当前设备可读名（手机型号/电脑名），快捷分享时用来标识来源设备 (#1018)。
  /// 取不到时退回 hostname，永不抛异常。
  static Future<String> deviceName() async {
    try {
      final plugin = DeviceInfoPlugin();
      if (Platform.isAndroid) {
        final info = await plugin.androidInfo;
        return '${info.manufacturer} ${info.model}'.trim();
      } else if (Platform.isIOS) {
        final name = (await plugin.iosInfo).name;
        if (name.trim().isNotEmpty) return name.trim();
      } else if (Platform.isWindows) {
        final name = (await plugin.windowsInfo).computerName;
        if (name.trim().isNotEmpty) return name.trim();
      } else if (Platform.isMacOS) {
        final name = (await plugin.macOsInfo).computerName;
        if (name.trim().isNotEmpty) return name.trim();
      }
    } catch (_) {}
    return Platform.localHostname;
  }

  /// Get the desktop device id
  static Future<String?> desktopDeviceId() async {
    var deviceInfoPlugin = DeviceInfoPlugin();
    if (Platform.isWindows) {
      return deviceInfoPlugin.windowsInfo.then((it) => it.deviceId);
    } else if (Platform.isMacOS) {
      return deviceInfoPlugin.macOsInfo.then((it) => it.systemGUID);
    } else if (Platform.isLinux) {
      return deviceInfoPlugin.linuxInfo.then((it) => it.machineId);
    }
    return null;
  }
}
