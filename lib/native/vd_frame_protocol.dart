import 'dart:typed_data';

/// 虚拟屏画面帧头解析（纯 Dart，可单测）。
///
/// 宿主 VdHost 推送的二进制帧两版协议：
///  - v1（13 字节）：`0xFF + width(4B) + height(4B) + len(4B)`，载荷恒为 PNG；
///  - v2（14 字节）：`0xFF + format(1B: 1=PNG 2=JPEG) + width(4B) + height(4B) + len(4B)`。
///
/// 两版可以共存判断：v1 的第二个字节是 width 的最高字节，宽度 < 16M 时恒为 0，
/// 而 v2 的 format 只可能是 1 或 2，所以第二字节为 0 即 v1、1/2 即 v2。
class VdFrameHeader {
  /// 1 = PNG，2 = JPEG
  final int format;
  final int width;
  final int height;
  final int length;
  final int headerLength;

  const VdFrameHeader({
    required this.format,
    required this.width,
    required this.height,
    required this.length,
    required this.headerLength,
  });
}

sealed class VdHeaderResult {
  const VdHeaderResult();
}

/// 解析出一个完整合法的帧头
class VdHeaderOk extends VdHeaderResult {
  final VdFrameHeader header;
  const VdHeaderOk(this.header);
}

/// 数据还不够，至少还需要 [need] 个字节才能判断
class VdHeaderNeedMore extends VdHeaderResult {
  final int need;
  const VdHeaderNeedMore(this.need);
}

/// 不是合法的帧头（数据错位）：调用方应丢弃该字节重新同步
class VdHeaderInvalid extends VdHeaderResult {
  const VdHeaderInvalid();
}

/// 单帧载荷上限（防御错位时按垃圾长度一直等字节，32MB 足够 4K RGBA PNG）
const int kVdMaxFrameBytes = 32 * 1024 * 1024;

/// 从 [buf] 的 [offset] 开始解析帧头（调用方已确认 `buf[offset] == 0xFF`）。
///
/// [end] 是有效数据结束位置（不含）：累积缓冲的容量通常大于已写入长度，
/// 不传的话会把缓冲区里的旧字节当成帧头/载荷长度来解析。
VdHeaderResult parseVdFrameHeader(Uint8List buf, int offset, {int? end}) {
  final limit = end == null || end > buf.length ? buf.length : end;
  final n = limit - offset;
  if (n < 1 || buf[offset] != 0xFF) return const VdHeaderInvalid();
  if (n < 2) return const VdHeaderNeedMore(2);
  final b1 = buf[offset + 1];
  int format;
  int headerLength;
  if (b1 == 0) {
    // v1：b1 是 width 的第一个字节（大端）
    format = 1;
    headerLength = 13;
    if (n < 13) return VdHeaderNeedMore(13);
    final w = ((b1 << 24) | (buf[offset + 2] << 16) | (buf[offset + 3] << 8) | buf[offset + 4]);
    final h = ((buf[offset + 5] << 24) |
        (buf[offset + 6] << 16) |
        (buf[offset + 7] << 8) |
        buf[offset + 8]);
    final len = ((buf[offset + 9] << 24) |
        (buf[offset + 10] << 16) |
        (buf[offset + 11] << 8) |
        buf[offset + 12]);
    if (w <= 0 || h <= 0 || len <= 0 || len > kVdMaxFrameBytes) return const VdHeaderInvalid();
    return VdHeaderOk(VdFrameHeader(
        format: format, width: w, height: h, length: len, headerLength: headerLength));
  }
  if (b1 != 1 && b1 != 2) return const VdHeaderInvalid();
  format = b1;
  headerLength = 14;
  if (n < 14) return VdHeaderNeedMore(14);
  final w = (buf[offset + 2] << 24) |
      (buf[offset + 3] << 16) |
      (buf[offset + 4] << 8) |
      buf[offset + 5];
  final h = (buf[offset + 6] << 24) |
      (buf[offset + 7] << 16) |
      (buf[offset + 8] << 8) |
      buf[offset + 9];
  final len = (buf[offset + 10] << 24) |
      (buf[offset + 11] << 16) |
      (buf[offset + 12] << 8) |
      buf[offset + 13];
  if (w <= 0 || h <= 0 || len <= 0 || len > kVdMaxFrameBytes) return const VdHeaderInvalid();
  return VdHeaderOk(VdFrameHeader(
      format: format, width: w, height: h, length: len, headerLength: headerLength));
}
