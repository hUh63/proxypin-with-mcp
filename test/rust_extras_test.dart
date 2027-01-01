import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/native/rust_diff.dart';
import 'package:proxypin/network/util/grpc_decoder.dart';

/// Dart 参考实现：非重叠查找（与 Multipart.parse 的推进方式一致）。
List<int> _refFindAll(List<int> hay, List<int> needle) {
  final out = <int>[];
  if (needle.isEmpty) return out;
  var search = 0;
  while (true) {
    final limit = hay.length - needle.length;
    var found = -1;
    outer:
    for (var i = search; i <= limit; i++) {
      for (var j = 0; j < needle.length; j++) {
        if (hay[i + j] != needle[j]) continue outer;
      }
      found = i;
      break;
    }
    if (found < 0) break;
    out.add(found);
    search = found + needle.length;
  }
  return out;
}

/// Dart 参考实现：极简 JSONPath（与 McpServer._jsonPathHits 语义一致）。
List<dynamic> _refJsonPath(dynamic root, String path) {
  var p = path.trim();
  if (p.startsWith(r'$')) p = p.substring(1);
  if (p.startsWith('.')) p = p.substring(1);
  if (p.isEmpty) return <dynamic>[root];
  final tokens = <Object>[];
  var i = 0;
  while (i < p.length) {
    final c = p[i];
    if (c == '.') {
      i++;
      continue;
    }
    if (c == '[') {
      final close = p.indexOf(']', i);
      if (close < 0) return const <dynamic>[];
      final inner = p.substring(i + 1, close).trim();
      if (inner == '*') {
        tokens.add('*');
      } else {
        final bare = inner.replaceAll("'", '').replaceAll('"', '');
        final n = int.tryParse(bare);
        tokens.add(n ?? bare);
      }
      i = close + 1;
      continue;
    }
    var j = i;
    while (j < p.length && p[j] != '.' && p[j] != '[') {
      j++;
    }
    if (j > i) tokens.add(p.substring(i, j));
    i = j;
  }
  var cur = <dynamic>[root];
  for (final t in tokens) {
    final next = <dynamic>[];
    for (final v in cur) {
      if (t == '*') {
        if (v is List) {
          next.addAll(v);
        } else if (v is Map) {
          next.addAll(v.values);
        }
      } else if (t is int) {
        if (v is List && t >= 0 && t < v.length) next.add(v[t]);
      } else if (v is Map && v.containsKey(t)) {
        next.add(v[t]);
      }
    }
    cur = next;
    if (cur.isEmpty) break;
  }
  return cur;
}

String _fieldsSig(List<ProtoField> fields) =>
    jsonEncode(fields.map((f) => f.toJson()).toList());

void main() {
  test('Rust findAll 与 Dart 参考实现逐条一致', () {
    final rnd = Random(20270701);
    final cases = <(List<int>, List<int>)>[
      (<int>[], <int>[1]),
      (<int>[1, 2, 3], <int>[1]),
      (<int>[1, 2, 1, 2, 1, 2], <int>[1, 2]),
      (<int>[1, 1, 1, 1], <int>[1, 1]),
      (<int>[0, 0, 0], <int>[0, 0, 0]),
      (List<int>.generate(1000, (i) => i % 7), <int>[3, 4]),
    ];
    for (var k = 0; k < 200; k++) {
      final n = rnd.nextInt(400);
      final m = 1 + rnd.nextInt(8);
      final hay = List<int>.generate(n, (_) => rnd.nextInt(6));
      final needle = List<int>.generate(m, (_) => rnd.nextInt(6));
      cases.add((hay, needle));
    }
    for (final (h, nd) in cases) {
      final rust = RustDiff.findAll(Uint8List.fromList(h), Uint8List.fromList(nd));
      expect(rust, isNotNull, reason: 'native asset 未加载');
      expect(RustDiff.failed, isFalse);
      expect(rust, _refFindAll(h, nd), reason: 'hay=${h.length} needle=$nd');
    }
  });

  test('Rust jsonPath 与 Dart 参考实现一致（固定 + 随机）', () {
    const fixed = <String>[
      '{"a":1}',
      '{"a":{"b":[1,2,{"c":"x"}]},"d":true}',
      '[{"k":10},{"k":20},{"k":30}]',
      '{"esc":"a\\"b\\n\\u4e2d","num":-1.5e3,"n":null}',
      '{"arr":[]}',
      '{}',
      '"str"',
      '123',
    ];
    const paths = <String>[
      '',
      r'$',
      'a',
      'a.b[1]',
      'a.b[2].c',
      'a.b[*]',
      'a.b[*].c',
      '[*].k',
      'arr[*]',
      'k',
      '["k"]',
      'esc',
      'num',
      'missing',
      'a.b[9]',
      'a.b[-1]',
      'a.b[',
    ];
    for (final j in fixed) {
      for (final p in paths) {
        final slices = RustDiff.jsonPath(j, p);
        expect(slices, isNotNull, reason: 'j=$j p=$p');
        final rustValues = slices!.map((s) => jsonDecode(s)).toList();
        final exp = _refJsonPath(jsonDecode(j), p);
        expect(rustValues, exp, reason: 'j=$j p=$p');
        // 未命中时 Rust 返回 null 语义由调用方处理；命中数为 0 时切片列表应为空
      }
    }
    // 非法 JSON：Rust 返回 null（由调用方回退 Dart 产生报错文案）
    expect(RustDiff.jsonPath('{bad', 'a'), isNull);
    expect(RustDiff.jsonPath('{} trailing', 'a'), isNull);
  });

  test('Rust protoDump 与 Dart 回退解析逐字段一致', () {
    final rnd = Random(42);
    List<int> varint(int v) {
      final o = <int>[];
      var x = v;
      while (true) {
        final b = x & 0x7f;
        x >>= 7;
        if (x == 0) {
          o.add(b);
          break;
        }
        o.add(b | 0x80);
      }
      return o;
    }

    List<int> gen(int depth) {
      final buf = <int>[];
      final count = 1 + rnd.nextInt(6);
      for (var i = 0; i < count; i++) {
        final fieldNo = 1 + rnd.nextInt(15);
        final wire = const [0, 1, 2, 5][rnd.nextInt(4)];
        buf.addAll(varint((fieldNo << 3) | wire));
        if (wire == 0) {
          buf.addAll(varint(rnd.nextInt(100000)));
        } else if (wire == 1) {
          for (var k = 0; k < 8; k++) {
            buf.add(rnd.nextInt(256));
          }
        } else if (wire == 5) {
          for (var k = 0; k < 4; k++) {
            buf.add(rnd.nextInt(256));
          }
        } else {
          final kind = depth >= 3 ? rnd.nextInt(2) : rnd.nextInt(3);
          List<int> sub;
          if (kind == 0) {
            sub = utf8.encode('hello_$fieldNo');
          } else if (kind == 2) {
            sub = List<int>.generate(1 + rnd.nextInt(8), (_) => rnd.nextInt(256));
          } else {
            sub = gen(depth + 1);
          }
          buf.addAll(varint(sub.length));
          buf.addAll(sub);
        }
      }
      return buf;
    }

    final cases = <List<int>>[
      <int>[],
      varint(150),
      [0x0a, 0x02, 0x68, 0x69], // field 1 string "hi"
      [0x0a, 0xff, 0xff, 0xff], // 截断
      List<int>.generate(64, (i) => i % 13),
    ];
    for (var k = 0; k < 120; k++) {
      cases.add(gen(0));
    }
    for (final c in cases) {
      RustDiff.enabled = true;
      final rustFields = GrpcDecoder.parseProto(Uint8List.fromList(c));
      expect(RustDiff.failed, isFalse);
      RustDiff.enabled = false;
      final dartFields = GrpcDecoder.parseProto(Uint8List.fromList(c));
      RustDiff.enabled = true;
      expect(_fieldsSig(rustFields), _fieldsSig(dartFields), reason: 'data=${c.length} ${c.take(24).toList()}');
    }
  });

  test('Rust findAll 收益基准（大 buffer + 真实长度 boundary）', () {
    // 真实 multipart 场景：2MB body，boundary 40 字节、出现 8 次（其余位置只有前缀假阳性）
    final hay = Uint8List(2 * 1024 * 1024);
    for (var i = 0; i < hay.length; i++) {
      hay[i] = i % 251;
    }
    final needle = Uint8List.fromList(utf8.encode('------ProxyPin1780000000000ABCDEFGHIJKLMN'));
    final places = <int>[];
    for (var k = 0; k < 8; k++) {
      final p = 1000 + k * 250000;
      hay.setRange(p, p + needle.length, needle);
      places.add(p);
    }
    expect(RustDiff.findAll(hay, needle), places);
    // 预热
    RustDiff.findAll(hay, needle);
    final swRust = Stopwatch()..start();
    for (var k = 0; k < 10; k++) {
      RustDiff.findAll(hay, needle);
    }
    swRust.stop();
    final swDart = Stopwatch()..start();
    for (var k = 0; k < 10; k++) {
      _refFindAll(hay, needle);
    }
    swDart.stop();
    // 只记录，不做硬断言（CI 机器抖动 / flutter test 下 Rust 为 debug 构建）
    // ignore: avoid_print
    print('findAll 2MB(boundary 40B) x10: rust=${swRust.elapsedMilliseconds}ms dart=${swDart.elapsedMilliseconds}ms');
  });
}
