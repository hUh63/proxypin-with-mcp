import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../client_hello.dart';
import 'emudhra.dart';

/// 一条 JA3 观察样本（auto 模式的「样本表」一行）。
///
/// 指纹只能说明「这个客户端长什么样」，永远不能证明它信任某条中间 CA；
/// 所以这里记录的结论全部来自本机实测：握手被拒 [reject] / 握手通过 [accept]。
class Ja3Sample {
  final String ja3Hash;
  final String ja3Text;

  /// 最近一次 CONNECT 请求的 User-Agent（可能为 null：客户端不发 UA）
  String? userAgent;
  String? sni;

  /// 用普通 CA 握手通过的次数
  int accept = 0;

  /// 客户端拒掉我们证书的次数
  int reject = 0;

  /// 实测通过的兼容链 id；null 表示普通 CA 就够
  String? chainId;

  /// 同一条链连续握手通过次数：TLS1.3 下服务端先完成、客户端后验证书，
  /// 所以要么两次都过、要么看到应用数据才算真的能用，这里取「两次」这个保守值
  int chainOk = 0;

  /// 已经试过但被拒的链，避免反复试同一条
  final List<String> tried = <String>[];

  int updatedAt = 0;

  Ja3Sample(this.ja3Hash, this.ja3Text);

  bool get hasEdge => reject > 0 || tried.isNotEmpty;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'h': ja3Hash,
        't': ja3Text,
        'ua': userAgent,
        'sni': sni,
        'a': accept,
        'r': reject,
        'c': chainId,
        'co': chainOk,
        'tr': tried,
        'u': updatedAt,
      };

  static Ja3Sample? fromJson(Object? json) {
    if (json is! Map) return null;
    final hash = json['h'];
    if (hash is! String || hash.isEmpty) return null;
    final sample = Ja3Sample(hash, '${json['t'] ?? ''}');
    final ua = json['ua'];
    if (ua is String && ua.isNotEmpty) sample.userAgent = ua;
    final sni = json['sni'];
    if (sni is String && sni.isNotEmpty) sample.sni = sni;
    sample.accept = _intOf(json['a']);
    sample.reject = _intOf(json['r']);
    final chain = json['c'];
    if (chain is String && chain.isNotEmpty) sample.chainId = chain;
    sample.chainOk = _intOf(json['co']);
    final tried = json['tr'];
    if (tried is List) {
      for (final item in tried) {
        if (item is String && item.isNotEmpty) sample.tried.add(item);
      }
    }
    sample.updatedAt = _intOf(json['u']);
    return sample;
  }

  static int _intOf(Object? value) => value is int ? value : (value is num ? value.toInt() : 0);
}

/// 一条已生效的 JA3 → 兼容链规则。
class Ja3Rule {
  final String ja3Hash;
  String chainId;

  /// manual（手动指定）| learned（实测通过后自动固化）
  String source;

  int hits = 0;

  Ja3Rule(this.ja3Hash, this.chainId, this.source);

  Map<String, dynamic> toJson() =>
      <String, dynamic>{'h': ja3Hash, 'c': chainId, 's': source, 'n': hits};

  static Ja3Rule? fromJson(Object? json) {
    if (json is! Map) return null;
    final hash = json['h'];
    final chain = json['c'];
    if (hash is! String || hash.isEmpty || chain is! String || chain.isEmpty) return null;
    if (EmudhraChains.byId(chain) == null) return null;
    final rule = Ja3Rule(hash, chain, '${json['s'] ?? 'manual'}');
    final hits = json['n'];
    rule.hits = hits is int ? hits : 0;
    return rule;
  }
}

/// JA3 样本与规则注册表 + auto 模式的「试探 → 固化」学习器。
///
/// 三条纪律：
/// 1. **首次见到某个指纹时一定先走普通 CA**，不吃假设；
/// 2. 只有客户端真的拒过我们，才开始按链轮换试探，每次连接只换一条；
/// 3. 某条链握手通过即固化成规则，永久直连，不再试探。
///
/// 全部数据只在内存里查（转发路径零平台 IO），磁盘写入靠 2 秒合并的
/// fire-and-forget，`load()` 在 App 启动时调一次。
class Ja3Registry {
  Ja3Registry._();

  static const String _samplesKey = 'ja3_samples_v1';
  static const String _rulesKey = 'ja3_rules_v1';
  static const String _autoLearnKey = 'ja3_autolearn_v1';

  /// 观察样本：ja3Hash → 样本
  static final Map<String, Ja3Sample> samples = <String, Ja3Sample>{};

  /// 生效规则：ja3Hash → 规则
  static final Map<String, Ja3Rule> rules = <String, Ja3Rule>{};

  /// 是否允许自动试探（关掉后 auto 模式只用手动/已学到的规则）
  static bool autoLearn = true;

  static bool loaded = false;
  static Timer? _saveTimer;
  static bool _dirty = false;

  /// 从磁盘恢复；重复调用只生效一次，失败保持空表（不影响抓包）
  static Future<void> load() async {
    if (loaded) return;
    loaded = true;
    try {
      final prefs = SharedPreferencesAsync();
      autoLearn = await prefs.getBool(_autoLearnKey) ?? true;
      for (final rule in _decodeList(await prefs.getString(_rulesKey), Ja3Rule.fromJson)) {
        rules[rule.ja3Hash] = rule;
      }
      for (final sample in _decodeList(await prefs.getString(_samplesKey), Ja3Sample.fromJson)) {
        samples[sample.ja3Hash] = sample;
      }
    } catch (_) {
      /* 配置坏了就当空表，绝不阻塞启动 */
    }
  }

  /// 命中规则时返回该指纹固定使用的链
  static String? ruleChainFor(String ja3Hash) {
    final rule = rules[ja3Hash];
    if (rule == null) return null;
    rule.hits++;
    return rule.chainId;
  }

  /// 本次连接该用哪条链：没拒过就 null（普通 CA），拒过就换一条没试过的
  static String? chainFor(Ja3Sample sample) {
    if (!autoLearn || sample.reject == 0) return null;
    for (final chain in EmudhraChains.all) {
      if (!sample.tried.contains(chain.id)) return chain.id;
    }
    // 所有链都试过：回到普通 CA，等用户手动指定或重置试探记录
    return null;
  }

  static Ja3Sample sampleOf(TlsClientHello hello, {String? userAgent, String? sni}) {
    final sample = samples.putIfAbsent(hello.ja3Hash, () => Ja3Sample(hello.ja3Hash, hello.ja3));
    if (userAgent != null && userAgent.isNotEmpty) sample.userAgent = userAgent;
    if (sni != null && sni.isNotEmpty) sample.sni = sni;
    return sample;
  }

  /// 握手通过：普通 CA 通过说明它信任我们 → 清掉试探记录；兼容链通过 → 固化成规则
  static void recordAccept(TlsClientHello hello,
      {String? userAgent, String? sni, String? chainId}) {
    final sample = sampleOf(hello, userAgent: userAgent, sni: sni);
    sample.accept++;
    sample.updatedAt = DateTime.now().millisecondsSinceEpoch;
    // 每次握手都写盘等于给转发路径加 IO：只在第一次和每 10 次落一次计数
    if (sample.accept == 1 || sample.accept % 10 == 0) _markDirty();
    if (chainId == null) {
      // 普通 CA 能过，之前的拒绝只是偶发（例如旧叶子缓存），不要留下错误结论
      if (sample.reject > 0 || sample.tried.isNotEmpty) {
        sample.reject = 0;
        sample.tried.clear();
        sample.chainId = null;
        _markDirty();
      }
      return;
    }
    sample.chainOk = sample.chainId == chainId ? sample.chainOk + 1 : 1;
    sample.chainId = chainId;
    // 同一条链连续两次通过才固化，避免 TLS1.3 下「服务端先完成」被误判成客户端接受
    if (autoLearn && sample.chainOk >= 2) {
      final rule = rules.putIfAbsent(hello.ja3Hash, () => Ja3Rule(hello.ja3Hash, chainId!, 'learned'));
      rule.chainId = chainId;
      rule.source = 'learned';
    }
    _markDirty();
  }

  /// 客户端拒了我们的证书：记下结果，下一次连接换一条链
  static void recordReject(TlsClientHello hello,
      {String? userAgent, String? sni, String? chainId, String? reason}) {
    final sample = sampleOf(hello, userAgent: userAgent, sni: sni);
    sample.reject++;
    sample.updatedAt = DateTime.now().millisecondsSinceEpoch;
    if (chainId != null && chainId.isNotEmpty && !sample.tried.contains(chainId)) {
      sample.tried.add(chainId);
    }
    sample.chainOk = 0;
    // 某条链被证伪：撤销它对应的规则
    if (chainId != null && rules[hello.ja3Hash]?.chainId == chainId) {
      rules.remove(hello.ja3Hash);
    }
    _markDirty();
  }

  /// 手动指定 / 覆盖规则
  static void setRule(String ja3Hash, String chainId, {String source = 'manual'}) {
    if (EmudhraChains.byId(chainId) == null) return;
    final sample = samples[ja3Hash];
    sample?.tried.remove(chainId);
    rules[ja3Hash] = Ja3Rule(ja3Hash, chainId, source);
    _markDirty();
  }

  static void removeRule(String ja3Hash) {
    if (rules.remove(ja3Hash) != null) _markDirty();
  }

  /// 重新开始试探（用户手动点）
  static void resetTried(String ja3Hash) {
    final sample = samples[ja3Hash];
    if (sample == null) return;
    sample.tried.clear();
    sample.reject = 0;
    sample.chainId = null;
    sample.updatedAt = DateTime.now().millisecondsSinceEpoch;
    _markDirty();
  }

  static void removeSample(String ja3Hash) {
    if (samples.remove(ja3Hash) != null) _markDirty();
  }

  static void clearSamples() {
    if (samples.isEmpty) return;
    samples.clear();
    _markDirty();
  }

  static void setAutoLearn(bool value) {
    if (autoLearn == value) return;
    autoLearn = value;
    _markDirty();
  }

  /// 样本表按「先看被拒的、再看最近出现的」排序
  static List<Ja3Sample> sortedSamples() {
    final list = samples.values.toList();
    list.sort((a, b) {
      final byEdge = (b.hasEdge ? 1 : 0) - (a.hasEdge ? 1 : 0);
      if (byEdge != 0) return byEdge;
      final byReject = b.reject - a.reject;
      if (byReject != 0) return byReject;
      return b.updatedAt - a.updatedAt;
    });
    return list;
  }

  /// 客户端拒证书的错误：TLS alert 里出现这些关键字即认定（不同平台文案不同）
  static bool isCertificateRejection(Object error) {
    final text = error.toString().toUpperCase();
    return text.contains('UNKNOWN_CA') ||
        text.contains('CERTIFICATE_UNKNOWN') ||
        text.contains('BAD_CERTIFICATE') ||
        text.contains('UNSUPPORTED_CERTIFICATE') ||
        text.contains('CERTIFICATE_EXPIRED') ||
        text.contains('CERTIFICATE_REVOKED') ||
        text.contains('HANDSHAKE_FAILURE');
  }

  /// 逐条容错解析：一条坏记录不影响其它记录
  static List<T> _decodeList<T>(String? raw, T? Function(Object?) parse) {
    if (raw == null || raw.isEmpty) return const [];
    try {
      final list = jsonDecode(raw);
      if (list is! List) return const [];
      final result = <T>[];
      for (final item in list) {
        final value = parse(item);
        if (value != null) result.add(value);
      }
      return result;
    } catch (_) {
      return const [];
    }
  }

  static void _markDirty() {    _dirty = true;
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(seconds: 2), () => unawaited(flush()));
  }

  /// 立即落盘（退出/切后台时可显式调）
  static Future<void> flush() async {
    _saveTimer?.cancel();
    _saveTimer = null;
    if (!_dirty) return;
    _dirty = false;
    try {
      final prefs = SharedPreferencesAsync();
      await prefs.setString(_rulesKey, jsonEncode(rules.values.map((e) => e.toJson()).toList()));
      await prefs.setString(_samplesKey, jsonEncode(samples.values.map((e) => e.toJson()).toList()));
      await prefs.setBool(_autoLearnKey, autoLearn);
    } catch (_) {
      /* 落盘失败不重试：下一次改动会再写一遍 */
    }
  }
}
