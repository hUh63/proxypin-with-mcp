import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/rust_diff.dart';
import 'package:proxypin/utils/hash_audit.dart';
import 'package:proxypin/utils/smali_tool.dart';

void main() {
  test('Rust 哈希与 crypto 包逐字节一致（MD5/SHA-1/SHA-256/SHA-512）', () {
    final rnd = Random(11);
    final inputs = <List<int>>[
      [],
      [0x61],
      utf8.encode('abc'),
      utf8.encode('password123'),
      utf8.encode('中文口令🔐—emoji'),
      List<int>.generate(55, (i) => i),
      List<int>.generate(56, (i) => (i * 7) & 0xff),
      List<int>.generate(64, (i) => (i * 3) & 0xff),
      List<int>.generate(127, (i) => (i * 5) & 0xff),
      List<int>.generate(128, (i) => (i * 9) & 0xff),
      List<int>.generate(1000, (_) => rnd.nextInt(256)),
    ];
    for (var i = 0; i < 40; i++) {
      inputs.add(Uint8List.fromList(List<int>.generate(rnd.nextInt(600), (_) => rnd.nextInt(256))));
    }
    for (final raw in inputs) {
      final data = Uint8List.fromList(raw);
      final md5Hex = md5.convert(data).toString();
      final sha1Hex = sha1.convert(data).toString();
      final sha256Hex = sha256.convert(data).toString();
      final sha512Hex = sha512.convert(data).toString();
      expect(RustDiff.hashHex(RustDiff.hashAlgMd5, data), md5Hex, reason: 'md5 len=${raw.length}');
      expect(RustDiff.hashHex(RustDiff.hashAlgSha1, data), sha1Hex, reason: 'sha1 len=${raw.length}');
      expect(RustDiff.hashHex(RustDiff.hashAlgSha256, data), sha256Hex, reason: 'sha256 len=${raw.length}');
      expect(RustDiff.hashHex(RustDiff.hashAlgSha512, data), sha512Hex, reason: 'sha512 len=${raw.length}');
      // 非 Uint8List 路径（普通 List<int>）也要一致
      if (raw.isNotEmpty && raw.length < 200) {
        expect(RustDiff.hashHex(RustDiff.hashAlgMd5, List<int>.of(raw)), md5Hex);
      }
    }
    expect(RustDiff.failed, isFalse, reason: 'Rust 哈希已回退 Dart');
  });

  test('HashAudit.verify 走 Rust 内核后结果与之前一致', () {
    const cand = 'Passw0rd!';
    final md5Hex = md5.convert(utf8.encode(cand)).toString();
    final sha256Hex = sha256.convert(utf8.encode(cand)).toString();
    final tMd5 = HashTarget(user: 'a', raw: md5Hex, kind: HashKind.md5, digest: md5Hex);
    final tSha = HashTarget(user: 'b', raw: sha256Hex, kind: HashKind.sha256, digest: sha256Hex);
    final tMiss = HashTarget(user: 'c', raw: md5Hex, kind: HashKind.md5, digest: ''.padRight(32, '0'));

    RustDiff.enabled = false;
    final dartOkMd5 = HashAudit.verify(tMd5, cand);
    final dartOkSha = HashAudit.verify(tSha, cand);
    final dartMiss = HashAudit.verify(tMiss, cand);
    RustDiff.enabled = true;
    expect(HashAudit.verify(tMd5, cand), dartOkMd5);
    expect(HashAudit.verify(tSha, cand), dartOkSha);
    expect(HashAudit.verify(tMiss, cand), dartMiss);
    expect(dartOkMd5, isTrue);
    expect(dartOkSha, isTrue);
    expect(dartMiss, isFalse);
    expect(RustDiff.failed, isFalse);
  });

  test('Rust CRC32 与 Dart 查表实现一致（含 offset/length）', () {
    expect(RustDiff.crc32([]), 0);
    expect(RustDiff.crc32(utf8.encode('123456789')), 0xCBF43926);
    expect(Crc32Tool.compute(utf8.encode('123456789')), 0xCBF43926);
    expect(Crc32Tool.hex(Crc32Tool.compute(utf8.encode('123456789'))), 'CBF43926');

    final rnd = Random(23);
    final data = Uint8List.fromList(List<int>.generate(4096, (_) => rnd.nextInt(256)));
    RustDiff.enabled = false;
    final dartAll = Crc32Tool.compute(data);
    final dartMid = Crc32Tool.compute(data, offset: 100, length: 777);
    final dartTail = Crc32Tool.compute(data, offset: 4090, length: 100); // 越界要按原语义截断
    RustDiff.enabled = true;
    expect(Crc32Tool.compute(data), dartAll);
    expect(Crc32Tool.compute(data, offset: 100, length: 777), dartMid);
    expect(Crc32Tool.compute(data, offset: 4090, length: 100), dartTail);
    final prefix = List<int>.generate(300, (i) => i & 0xff);
    RustDiff.enabled = false;
    final dartPrefix = Crc32Tool.compute(prefix);
    RustDiff.enabled = true;
    expect(Crc32Tool.compute(List<int>.of(prefix)), dartPrefix);
    expect(RustDiff.failed, isFalse);
  });


  test('Rust NTLM(MD4) 与 Dart pointycastle 实现一致', () {
    expect(HashAudit.ntlm(''), '31d6cfe0d16ae931b73c59d7e0c089c0');
    expect(HashAudit.ntlm('password'), '8846f7eaee8fb117ad06bdd830b7586c');

    List<int> utf16le(String pw) {
      final units = <int>[];
      for (final rune in pw.runes) {
        if (rune <= 0xFFFF) {
          units.add(rune & 0xFF);
          units.add((rune >> 8) & 0xFF);
        } else {
          final v = rune - 0x10000;
          final hi = 0xD800 + (v >> 10);
          final lo = 0xDC00 + (v & 0x3FF);
          units.addAll([hi & 0xFF, (hi >> 8) & 0xFF, lo & 0xFF, (lo >> 8) & 0xFF]);
        }
      }
      return units;
    }

    final cases = ['', 'a', 'password', 'Passw0rd!', '中文口令', '🔐emoji', 'x' * 64, 'y' * 100];
    for (final cand in cases) {
      RustDiff.enabled = false;
      final dart = HashAudit.ntlm(cand);
      RustDiff.enabled = true;
      final rust = HashAudit.ntlm(cand);
      expect(rust, dart, reason: 'ntlm "$cand"');
      expect(RustDiff.ntlmHex(Uint8List.fromList(utf16le(cand))), dart);
    }
    expect(RustDiff.failed, isFalse);
  });

  test('基准：Rust vs Dart NTLM(MD4) 候选', () {
    const iters = 10000;
    const cand = 'password123';

    RustDiff.enabled = false;
    var sw = Stopwatch()..start();
    var sink = 0;
    for (var i = 0; i < iters; i++) {
      sink += HashAudit.ntlm(cand).length;
    }
    sw.stop();
    final dartMs = sw.elapsedMicroseconds / 1000.0;

    RustDiff.enabled = true;
    sw = Stopwatch()..start();
    for (var i = 0; i < iters; i++) {
      sink += HashAudit.ntlm(cand).length;
    }
    sw.stop();
    final rustMs = sw.elapsedMicroseconds / 1000.0;
    // ignore: avoid_print
    print('[bench][ntlm] $iters x ntlm("$cand"): Dart=${dartMs.toStringAsFixed(1)}ms '
        'Rust=${rustMs.toStringAsFixed(1)}ms speedup=${(dartMs / rustMs).toStringAsFixed(2)}x sink=$sink');
    expect(RustDiff.failed, isFalse);
  });


  test('Rust JSON 美化/压缩与 dart:convert 语义一致', () {
    final samples = <String>[
      '{}',
      '[]',
      '{"a":1,"b":[true,false,null,"中文\\n\\u0041"],"c":{"d":-0.5e2}}',
      ' { "x" : [ 1 , 2 , { "y" : "z" } ] } ',
      '[[[[1]]]]',
      '"just a string"',
      '123',
    ];
    for (final src in samples) {
      final pretty = RustDiff.jsonFormat(src, pretty: true);
      final compact = RustDiff.jsonFormat(src, pretty: false);
      expect(pretty, isNotNull, reason: src);
      expect(compact, isNotNull, reason: src);
      expect(jsonDecode(pretty!), jsonDecode(src), reason: 'pretty $src');
      expect(jsonDecode(compact!), jsonDecode(src), reason: 'compact $src');
      expect(compact.contains('\n'), isFalse, reason: 'compact has newline: $src');
    }
    // 与 Dart 的格式化结果保持一致（同一数据结构）
    final obj = {
      'name': 'proxy',
      'list': [1, 2, 3],
      'nested': {'ok': true, 'nil': null},
      'empty': {},
    };
    final src = jsonEncode(obj);
    final dartPretty = const JsonEncoder.withIndent('  ').convert(obj);
    expect(RustDiff.jsonFormat(src, pretty: true), dartPretty);
    expect(RustDiff.jsonFormat(dartPretty, pretty: false), src);

    // 非法 JSON 返回 null（由调用方回退原有逻辑）
    for (final bad in ['', '{', '{"a":1} x', '[1,]', '"\\q"', '{"a":01}']) {
      expect(RustDiff.jsonFormat(bad, pretty: true), isNull, reason: 'bad: $bad');
    }
    expect(RustDiff.failed, isFalse);
  });

  test('基准：Rust vs Dart JSON 美化（约 300KB）', () {
    final big = <String, dynamic>{
      'items': List.generate(2000, (i) => {
            'id': i,
            'name': 'item-$i-中文',
            'tags': ['a', 'b', 'c'],
            'enabled': i.isEven,
            'score': i * 0.5,
            'meta': {'nested': i % 7, 'note': null},
          }),
      'total': 2000,
    };
    final src = jsonEncode(big);
    // ignore: avoid_print
    print('[bench][json] input=${src.length} chars');
    const iters = 5;

    var sw = Stopwatch()..start();
    String out = '';
    for (var i = 0; i < iters; i++) {
      out = const JsonEncoder.withIndent('  ').convert(jsonDecode(src));
    }
    sw.stop();
    final dartMs = sw.elapsedMicroseconds / 1000.0;

    sw = Stopwatch()..start();
    String out2 = '';
    for (var i = 0; i < iters; i++) {
      out2 = RustDiff.jsonFormat(src, pretty: true)!;
    }
    sw.stop();
    final rustMs = sw.elapsedMicroseconds / 1000.0;
    expect(out2.length, out.length);
    // ignore: avoid_print
    print('[bench][json] 5 x pretty(${src.length} chars): Dart=${dartMs.toStringAsFixed(1)}ms '
        'Rust=${rustMs.toStringAsFixed(1)}ms speedup=${(dartMs / rustMs).toStringAsFixed(2)}x');
    expect(RustDiff.failed, isFalse);

    // compact 基准
    sw = Stopwatch()..start();
    for (var i = 0; i < iters; i++) {
      out = jsonEncode(jsonDecode(out));
    }
    sw.stop();
    final dartCMs = sw.elapsedMicroseconds / 1000.0;
    sw = Stopwatch()..start();
    for (var i = 0; i < iters; i++) {
      out2 = RustDiff.jsonFormat(out, pretty: false)!;
    }
    sw.stop();
    final rustCMs = sw.elapsedMicroseconds / 1000.0;
    // ignore: avoid_print
    print('[bench][json] 5 x compact: Dart=${dartCMs.toStringAsFixed(1)}ms '
        'Rust=${rustCMs.toStringAsFixed(1)}ms speedup=${(dartCMs / rustCMs).toStringAsFixed(2)}x');
  });

  test('基准：Rust vs Dart 哈希与 CRC32', () {
    final rnd = Random(31);
    // 1) 字典破解常见的短候选（"password123"）：MD5 + SHA-256 各 20000 次
    const iters = 20000;
    final cand = 'password123';
    final candBytes = utf8.encode(cand);
    String dartDigest(int alg, List<int> b) {
      switch (alg) {
        case 1:
          return md5.convert(b).toString();
        case 3:
          return sha256.convert(b).toString();
        default:
          return '';
      }
    }

    // 预热
    RustDiff.hashHex(RustDiff.hashAlgMd5, candBytes);
    RustDiff.hashHex(RustDiff.hashAlgSha256, candBytes);

    var sw = Stopwatch()..start();
    var sink = 0;
    for (var i = 0; i < iters; i++) {
      sink += dartDigest(1, candBytes).length + dartDigest(3, candBytes).length;
    }
    sw.stop();
    final dartMs = sw.elapsedMicroseconds / 1000.0;

    sw = Stopwatch()..start();
    for (var i = 0; i < iters; i++) {
      sink += RustDiff.hashHex(RustDiff.hashAlgMd5, candBytes)!.length;
      sink += RustDiff.hashHex(RustDiff.hashAlgSha256, candBytes)!.length;
    }
    sw.stop();
    final rustMs = sw.elapsedMicroseconds / 1000.0;
    // ignore: avoid_print
    print('[bench][hash] $iters x (md5+sha256) on "$cand": Dart=${dartMs.toStringAsFixed(1)}ms '
        'Rust=${rustMs.toStringAsFixed(1)}ms speedup=${(dartMs / rustMs).toStringAsFixed(2)}x sink=$sink');
    expect(RustDiff.failed, isFalse);

    // 2) CRC32：4MB 随机字节 × 3
    final big = Uint8List.fromList(List<int>.generate(4 * 1024 * 1024, (_) => rnd.nextInt(256)));
    RustDiff.enabled = false;
    sw = Stopwatch()..start();
    for (var i = 0; i < 3; i++) {
      sink += Crc32Tool.compute(big);
    }
    sw.stop();
    final dartCrcMs = sw.elapsedMicroseconds / 1000.0;
    RustDiff.enabled = true;
    sw = Stopwatch()..start();
    for (var i = 0; i < 3; i++) {
      sink += Crc32Tool.compute(big);
    }
    sw.stop();
    final rustCrcMs = sw.elapsedMicroseconds / 1000.0;
    // ignore: avoid_print
    print('[bench][crc32] 4MB x3: Dart=${dartCrcMs.toStringAsFixed(1)}ms '
        'Rust=${rustCrcMs.toStringAsFixed(1)}ms speedup=${(dartCrcMs / rustCrcMs).toStringAsFixed(2)}x sink=$sink');
    expect(RustDiff.failed, isFalse);
  });
}
