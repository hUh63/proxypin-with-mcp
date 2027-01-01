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

/// 宿主推送的**文本行**（与二进制帧共用同一条 socket，以 `\n` 分隔、UTF-8、恒为 ASCII）。
///
///  - `ack hello`（旧）/ `ack hello v2`（新）：握手成功；带版本号的宿主还会对每条控制命令回执；
///  - `ok <op>`：命令执行成功（仅新版宿主）；
///  - `err <msg>`：命令被拒绝/失败，例如 `err tap: INJECT_SKIP invalid displayId=-1`
///    或 `err unknown foobar`（仅新版宿主）；
///  - `size <w> <h>`：resize 之后虚拟屏的新逻辑尺寸（触摸坐标换算必须跟着换）；
///  - 其它：调试日志（Dart 侧只记 logger）。
class VdTextLine {
  /// 原始文本（已 trim）
  final String raw;

  /// 握手回执（`ack hello` / `ack hello v2`）
  final bool helloAck;

  /// 该宿主是否会为控制命令回执（`ack hello v2` 起）。旧宿主为 false → Dart 不等待回执，绝不误报失败。
  final bool hostAck;

  /// 命令成功回执（`ok <op>`）
  final bool commandOk;

  /// 命令失败原因（`err <msg>`），非 null 即失败
  final String? commandError;

  /// `size <w> <h>` 解出的逻辑尺寸；不是尺寸行时为 0
  final int sizeWidth;
  final int sizeHeight;

  const VdTextLine({
    required this.raw,
    this.helloAck = false,
    this.hostAck = false,
    this.commandOk = false,
    this.commandError,
    this.sizeWidth = 0,
    this.sizeHeight = 0,
  });

  bool get hasSize => sizeWidth > 0 && sizeHeight > 0;

  @override
  String toString() => raw;
}

/// 解析一条宿主文本行。纯函数（可单测）。
VdTextLine parseVdTextLine(String line) {
  final raw = line.trim();
  if (raw.isEmpty) return const VdTextLine(raw: '');
  final lower = raw.toLowerCase();
  if (lower.startsWith('ack hello')) {
    // 带版本后缀（如 `ack hello v2`）说明宿主支持逐条命令回执
    return VdTextLine(raw: raw, helloAck: true, hostAck: lower.length > 9);
  }
  if (lower == 'ok' || lower.startsWith('ok ')) {
    return VdTextLine(raw: raw, commandOk: true);
  }
  if (lower == 'err') return VdTextLine(raw: raw, commandError: 'error');
  if (lower.startsWith('err ')) {
    final msg = raw.substring(4).trim();
    return VdTextLine(raw: raw, commandError: msg.isEmpty ? 'error' : msg);
  }
  if (lower.startsWith('size ')) {
    final parts = raw.split(RegExp(r'\s+'));
    if (parts.length >= 3) {
      final w = int.tryParse(parts[1]);
      final h = int.tryParse(parts[2]);
      if (w != null && h != null && w > 0 && h > 0) {
        return VdTextLine(raw: raw, sizeWidth: w, sizeHeight: h);
      }
    }
  }
  return VdTextLine(raw: raw);
}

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
