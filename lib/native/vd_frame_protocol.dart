import 'dart:typed_data';

/// 虚拟屏画面帧头解析（纯 Dart，可单测）。
///
/// 宿主 VdHost 推送的二进制帧（14 字节头 + 载荷）：
/// `0xFF + format(1B: 1=PNG 2=JPEG) + width(4B) + height(4B) + len(4B)`。
///
/// 宿主与客户端同一个 APK 打包，不存在版本错配；老版 13 字节纯 PNG 帧头
/// （第二字节是宽度的最高字节、恒为 0）已随兼容层一起删除，第二字节不是
/// 1/2 就按「数据错位」处理，由调用方丢弃该字节重新同步。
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
///  - `ack hello v2`：握手成功（宿主从此开始对每条控制命令回执）；
///  - `ok @<seq> <op>`：命令执行成功（`@<seq>` 是客户端下发的命令序号，宿主原样带回）；
///  - `err @<seq> <msg>`：命令被拒绝/失败，例如 `err @7 tap: INJECT_SKIP invalid displayId=-1`
///    或 `err @8 unknown foobar`；
///  - `size <w> <h>`：resize 之后虚拟屏的新逻辑尺寸（触摸坐标换算必须跟着换）；
///  - 其它：调试日志（Dart 侧只记 logger）。
class VdTextLine {
  /// 原始文本（已 trim）
  final String raw;

  /// 握手回执（`ack hello v2`）
  final bool helloAck;

  /// 命令成功回执（`ok @<seq> <op>`）
  final bool commandOk;

  /// 命令失败原因（`err @<seq> <msg>`），非 null 即失败
  final String? commandError;

  /// 回执对应的命令序号（0 = 这一行没有带序号，例如宿主对「没有序号的命令」的回执、
  /// 或 `size W H` 这种广播行）。
  ///
  /// 回执按序号配对而不是按 FIFO 猜：以前 FIFO 队列要靠「超时的等待者继续占位」来避免
  /// 回执错配，占位对象永远没人认领（每条等不到回执的命令留一个，无限增长）；
  /// 序号回执可以当场把迟到的回执丢掉。
  final int seq;

  /// `size <w> <h>` 解出的逻辑尺寸；不是尺寸行时为 0
  final int sizeWidth;
  final int sizeHeight;

  const VdTextLine({
    required this.raw,
    this.helloAck = false,
    this.commandOk = false,
    this.commandError,
    this.seq = 0,
    this.sizeWidth = 0,
    this.sizeHeight = 0,
  });

  bool get hasSize => sizeWidth > 0 && sizeHeight > 0;

  @override
  String toString() => raw;
}

/// 从回执正文里拆出命令序号：`@12 tap 10 20` → `(12, 'tap 10 20')`；
/// 没有序号前缀 → `(0, 原文)`。序号必须是正整数，`@abc` 这类按原文处理。
(int, String) splitVdAckSeq(String body) {
  if (!body.startsWith('@')) return (0, body);
  final space = body.indexOf(' ');
  final token = space < 0 ? body.substring(1) : body.substring(1, space);
  if (token.isEmpty) return (0, body);
  for (var i = 0; i < token.length; i++) {
    final c = token.codeUnitAt(i);
    if (c < 0x30 || c > 0x39) return (0, body);
  }
  final seq = int.tryParse(token);
  if (seq == null || seq <= 0) return (0, body);
  return (seq, space < 0 ? '' : body.substring(space + 1).trim());
}

/// 解析一条宿主文本行。纯函数（可单测）。
VdTextLine parseVdTextLine(String line) {
  final raw = line.trim();
  if (raw.isEmpty) return const VdTextLine(raw: '');
  final lower = raw.toLowerCase();
  if (lower.startsWith('ack hello')) {
    return VdTextLine(raw: raw, helloAck: true);
  }
  if (lower == 'ok' || lower.startsWith('ok ')) {
    final seq = raw.length > 3 ? splitVdAckSeq(raw.substring(3).trim()).$1 : 0;
    return VdTextLine(raw: raw, commandOk: true, seq: seq);
  }
  if (lower == 'err') return VdTextLine(raw: raw, commandError: 'error');
  if (lower.startsWith('err ')) {
    final (seq, rest) = splitVdAckSeq(raw.substring(4).trim());
    final msg = rest.isEmpty ? 'error' : rest;
    return VdTextLine(raw: raw, commandError: msg, seq: seq);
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
  final format = buf[offset + 1];
  // 只认 1=PNG / 2=JPEG：老版 13 字节纯 PNG 帧头已随兼容层删除，其它值按错位处理
  if (format != 1 && format != 2) return const VdHeaderInvalid();
  const headerLength = 14;
  if (n < 14) return const VdHeaderNeedMore(14);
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
