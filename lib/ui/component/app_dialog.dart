// 对话框统一规范（勿在单个对话框里写 `shape:`）：
//
//   圆角由主题层的 `ThemeData.dialogTheme.shape` 统一给出
//   （见 lib/main.dart 的 `theme()`：普通 10dp / Material 3 Expressive 28dp）。
//   `AlertDialog` / `SimpleDialog` / `Dialog` 都会在 `shape == null` 时回落到
//   `DialogTheme.shape`，所以任何一处硬编码 `shape: RoundedRectangleBorder(...)`
//   都会让该对话框在 M3E 模式下和别的对话框不一样 —— 已全部移除，新增对话框请直接
//   继承主题默认值；确实需要描边（side）时用 `dialogShapeRadius(context)` 取主题圆角。
//
// 本文件只提供对话框/提示的公共外壳。

import 'package:flutter/material.dart';
import 'package:toastification/toastification.dart';

/// 取主题层统一的对话框圆角（`ThemeData.dialogTheme.shape` 的圆角）。
///
/// 对话框只需要额外加描边（`side`）时用：
/// `shape: RoundedRectangleBorder(side: ..., borderRadius: dialogShapeRadius(context))`，
/// 这样圆角仍然和全局统一 shape 一致，不会在 M3E 下掉队。
/// 主题里没有配 dialogTheme.shape 时回落到普通模式的 10dp。
BorderRadius dialogShapeRadius(BuildContext context) {
  final shape = Theme.of(context).dialogTheme.shape;
  if (shape is RoundedRectangleBorder) {
    final radius = shape.borderRadius;
    if (radius is BorderRadius) return radius;
    return radius.resolve(Directionality.of(context));
  }
  return const BorderRadius.all(Radius.circular(10));
}

class AppAlertDialog extends StatelessWidget {
  const AppAlertDialog({
    super.key,
    this.title,
    required this.message,
  });

  final String? title;
  final String message;

  factory AppAlertDialog.fromErr(({String type, String? message}) err) => AppAlertDialog(
        title: err.message == null ? null : err.type,
        message: err.message ?? err.type,
      );

  Future<void> show(BuildContext context) async {
    await showDialog(
      context: context,
      useRootNavigator: true,
      builder: (context) => this,
    );
  }

  @override
  Widget build(BuildContext context) {
    final localizations = MaterialLocalizations.of(context);

    return AlertDialog(
      title: title != null ? Text(title!) : null,
      content: SingleChildScrollView(
        child: SizedBox(
          width: 468,
          child: Text(message),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            Navigator.of(context).pop();
          },
          child: Text(localizations.okButtonLabel),
        ),
      ],
    );
  }
}

enum AlertType {
  info,
  error,
  success;

  ToastificationType get _toastificationType => switch (this) {
        success => ToastificationType.success,
        error => ToastificationType.error,
        info => ToastificationType.info,
      };
}

class CustomToast extends StatelessWidget {
  const CustomToast(
    this.message, {
    super.key,
    this.type = AlertType.info,
    this.icon,
    this.duration = const Duration(seconds: 3),
  });

  const CustomToast.error(
    this.message, {
    super.key,
    this.duration = const Duration(seconds: 5),
  })  : type = AlertType.error,
        icon = Icons.error;

  const CustomToast.success(
    this.message, {
    super.key,
    this.duration = const Duration(seconds: 2),
  })  : type = AlertType.success,
        icon = Icons.check_circle;

  final String message;
  final AlertType type;
  final IconData? icon;
  final Duration duration;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        borderRadius: const BorderRadius.all(Radius.circular(4)),
        color: Theme.of(context).colorScheme.surface,
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(child: Text(message)),
        ],
      ),
    );
  }

  void show(BuildContext context, {Alignment alignment = Alignment.bottomLeft}) {
    toastification.show(
      context: context,
      title: Text(message),
      icon: icon == null ? null : Icon(icon),
      type: type._toastificationType,
      alignment: alignment,
      autoCloseDuration: duration,
      style: ToastificationStyle.flat,
      pauseOnHover: true,
      showProgressBar: false,
      dragToClose: true,
      closeOnClick: true,
      closeButton: ToastCloseButton(showType: CloseButtonShowType.onHover),
    );
  }
}
