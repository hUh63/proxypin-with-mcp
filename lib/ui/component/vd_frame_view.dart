import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

/// 把实时帧字节（PNG / JPEG）解码成 `ui.Image` 直接绘制。
///
/// 为什么不用 `Image.memory`：
///  - `Image.memory` 每帧都是新字节 → MemoryImage key 每次都不同，Flutter 的 ImageCache
///    会不停缓存新解码位图并淘汰旧位图，30~120fps 下 GC/内存分配很重；
///  - 这里自己持有当前 `ui.Image`，换帧/销毁时立即 `dispose()`，完全不进 ImageCache；
///  - 解码跟不上时只保留最新一帧（自动丢中间帧），不会排队越积越多；
///  - 解码按显示宽度 `decodeWidth` 走 `instantiateImageCodec` 的缩解码，省 CPU 和内存。
class VdFrameView extends StatefulWidget {
  final Uint8List? bytes;

  /// 目标解码宽度（像素）；null = 按原尺寸解码
  final int? decodeWidth;
  final BoxFit fit;

  /// 还没有可显示的图像时展示的内容
  final Widget? placeholder;

  const VdFrameView({
    super.key,
    required this.bytes,
    this.decodeWidth,
    this.fit = BoxFit.contain,
    this.placeholder,
  });

  @override
  State<VdFrameView> createState() => _VdFrameViewState();
}

class _VdFrameViewState extends State<VdFrameView> {
  ui.Image? _image;
  bool _decoding = false;
  Uint8List? _pending;
  int _decodeWidth = 0;

  /// 解码代次：清帧（bytes 变 null）时递增，让在途解码回来时作废，避免旧帧把画面又画回去。
  int _gen = 0;

  @override
  void initState() {
    super.initState();
    _decodeWidth = widget.decodeWidth ?? 0;
    final b = widget.bytes;
    if (b != null && b.isNotEmpty) _enqueue(b);
  }

  @override
  void didUpdateWidget(VdFrameView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final widthChanged = (widget.decodeWidth ?? 0) != _decodeWidth;
    if (widthChanged) _decodeWidth = widget.decodeWidth ?? 0;
    final b = widget.bytes;
    if (b == null || b.isEmpty) {
      // 断流 / 清帧：必须把上一帧清掉并作废排队中的解码，否则画面会永远停在最后一帧。
      _gen++;
      _pending = null;
      final old = _image;
      if (old != null) {
        _image = null;
        WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
      }
      return;
    }
    if (b != oldWidget.bytes || widthChanged) {
      _enqueue(b);
    }
  }

  void _enqueue(Uint8List bytes) {
    if (_decoding) {
      _pending = bytes;
      return;
    }
    _decoding = true;
    _decode(bytes);
  }

  Future<void> _decode(Uint8List bytes) async {
    final gen = _gen;
    ui.Codec? codec;
    ui.Image? img;
    try {
      final target = _decodeWidth > 0 ? _decodeWidth : null;
      codec = await ui.instantiateImageCodec(bytes, targetWidth: target);
      final frame = await codec.getNextFrame();
      img = frame.image;
    } catch (_) {
      img = null;
    } finally {
      // getNextFrame 抛异常时也必须释放 codec，否则每帧坏数据都会泄漏原生解码器
      codec?.dispose();
    }
    if (!mounted || gen != _gen) {
      img?.dispose();
      _decoding = false;
      _pending = null;
      return;
    }
    if (img != null) {
      final old = _image;
      setState(() => _image = img);
      if (old != null) {
        // 等这一帧画完再释放旧图：RawImage 这帧可能还在引用它
        WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
      }
    }
    _decoding = false;
    final next = _pending;
    if (next != null) {
      _pending = null;
      // 同一份坏数据解码失败就算了，不无限重试
      if (next != bytes || img != null) _enqueue(next);
    }
  }

  @override
  void dispose() {
    _image?.dispose();
    _image = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final img = _image;
    if (img == null) return widget.placeholder ?? const SizedBox.expand();
    return RawImage(image: img, fit: widget.fit, filterQuality: FilterQuality.low);
  }
}
