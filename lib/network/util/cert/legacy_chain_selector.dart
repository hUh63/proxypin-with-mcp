import '../client_hello.dart';
import 'emudhra.dart';
import 'ja3_registry.dart';

/// auto 模式的选链入口。
///
/// 优先级：固定链 > 已固化规则（手动或实测学到）> 试探（只对「拒过我们」的指纹）> 普通 CA。
/// 这里不做任何平台 IO，只查内存表，可以直接放在握手热路径上。
class LegacyChainSelector {
  LegacyChainSelector._();

  /// 返回本次连接强制使用的固定链 id；null 表示使用普通 ProxyPin/用户导入 CA。
  static String? resolve(String configuredChain,
      {TlsClientHello? clientHello, String? userAgent}) {
    final mode = EmudhraChains.normalize(configuredChain);
    if (mode == EmudhraChains.off) return null;
    if (mode != EmudhraChains.auto) return mode;
    if (clientHello == null) return null;

    // 1) 已固化的规则：这个指纹实测（或用户指定）能用某条链
    final ruleChain = Ja3Registry.ruleChainFor(clientHello.ja3Hash);
    if (ruleChain != null) return ruleChain;

    // 2) 第一次见到：先走普通 CA，绝不靠猜测换链
    final sample = Ja3Registry.samples[clientHello.ja3Hash];
    if (sample == null) return null;

    // 3) 拒过我们：按链轮换试探，每次连接只换一条
    return Ja3Registry.chainFor(sample);
  }
}
