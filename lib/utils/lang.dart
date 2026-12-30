import 'dart:convert';

import 'package:date_format/date_format.dart';
import 'package:proxypin/native/rust_diff.dart';
import 'package:flutter/material.dart';

/// @author wanghongen
/// 2023/10/8
extension ListFirstWhere<T> on Iterable<T> {
  T? firstWhereOrNull(bool Function(T) test) {
    try {
      return firstWhere(test);
    } on StateError {
      return null;
    }
  }

  T elementAtOrElse(int index, T Function(int index) defaultValue) {
    if (index < 0) return defaultValue(index);
    var count = 0;
    for (final element in this) {
      if (index == count++) return element;
    }
    return defaultValue(index);
  }
}

extension DateTimeFormat on DateTime {
  String format() {
    return formatDate(this, [yyyy, '-', mm, '-', dd, ' ', HH, ':', nn, ':', ss]);
  }

  String formatMillisecond() {
    return formatDate(this, [yyyy, '-', mm, '-', dd, ' ', HH, ':', nn, ':', ss, '.', SSS]);
  }

  String dateFormat() {
    return formatDate(this, [yyyy, '-', mm, '-', dd]);
  }

  String timeFormat() {
    return formatDate(this, [HH, ':', nn, ':', ss]);
  }
}

/// 去掉开头的 UTF-8 BOM（U+FEFF）：Windows 存的文本常带，jsonDecode / XML 解析
/// 遇到它直接报错，表现为「点格式化没反应」。
String stripLeadingBom(String s) =>
    s.isNotEmpty && s.codeUnitAt(0) == 0xFEFF ? s.substring(1) : s;

class JSON {
  ///  格式化json。优先 Rust 内核（大 JSON 快数倍），不可用/非法时回退 Dart。
  static String pretty(String jsonString) {
    final text = stripLeadingBom(jsonString);
    final fast = RustDiff.jsonFormat(text, pretty: true);
    if (fast != null) return fast;
    try {
      var jsonObject = jsonDecode(text);
      var encoder = JsonEncoder.withIndent('  ');
      return encoder.convert(jsonObject);
    } catch (e) {
      return jsonString;
    }
  }

  /// 压缩json。优先 Rust 内核，不可用/非法时回退 Dart。
  static String compact(String jsonString) {
    final text = stripLeadingBom(jsonString);
    final fast = RustDiff.jsonFormat(text, pretty: false);
    if (fast != null) return fast;
    try {
      var jsonObject = jsonDecode(text);
      return jsonEncode(jsonObject);
    } catch (e) {
      return jsonString;
    }
  }
}

class ValueWrap<V> {
  V? _v;

  ValueWrap();

  factory ValueWrap.of(V v) {
    var valueWrap = ValueWrap<V>();
    valueWrap._v = v;
    return valueWrap;
  }

  void set(V? v) => this._v = v;

  V? get() => this._v;

  bool isNull() => this._v == null;
}

class Strings {
  static MapEntry<String, String>? splitFirst(String str, Pattern pattern) {
    var index = str.indexOf(pattern);
    if (index > 0) {
      // 用 pattern 的实际匹配长度切分，兼容多字符 pattern
      var end = pattern.matchAsPrefix(str, index)?.end ?? index + 1;
      return MapEntry(str.substring(0, index), str.substring(end));
    }

    return null;
  }

  static String trimWrap(String str, String wrap) {
    if (wrap.isNotEmpty && str.startsWith(wrap) && str.endsWith(wrap) && str.length >= wrap.length * 2) {
      // 按 wrap 的实际长度去除首尾包裹
      return str.substring(wrap.length, str.length - wrap.length);
    }
    return str;
  }

  ///防止文字自动换行
  static String autoLineString(String str) {
    return str.fixAutoLines();
  }
}

/// 防止文字自动换行
/// 当中英文混合，或者中文与数字或者特殊符号，或则英文单词时，文本会被自动换行，
/// 这样会导致，换行时上一行可能会留很大的空白区域
/// 把每个字符插入一个0宽的字符， \u{200B}
extension StringEnhance on String {

  String removePrefix(String prefix) {
    if (startsWith(prefix)) {
      return substring(prefix.length, length);
    } else {
      return this;
    }
  }

  String fixAutoLines() {
    return Characters(this).join('\u{200B}');
  }

  List<String> splitFirst(int code) {
    var index = codeUnits.indexOf(code);
    if (index == -1) {
      return [this];
    }
    var key = substring(0, index).trim();
    var value = substring(index + 1).trim();
    return [key, value];
  }

  String camelCaseToSpaced() {
    var input = this;
    return input.replaceAllMapped(RegExp(r'([a-z])([A-Z])'), (Match match) {
      return '${match.group(1)} ${match.group(2)}';
    }).toLowerCase();
  }
}

class Pair<K, V> {
  final K? key;
  V? value;

  Pair(this.key, this.value);
}

class Maps {
  static K? getKey<K, V>(Map<K, V> map, V? value) {
    for (var entry in map.entries) {
      if (entry.value == value) {
        return entry.key;
      }
    }
    return null;
  }
}

/// 用于存储一些数据，当数据超过指定大小时，删除最早的数据
class CapacityList<T> {
  final int capacity;
  final List<T> list = [];

  CapacityList(this.capacity);

  void add(T value) {
    if (list.length >= capacity) {
      list.removeAt(0);
    }
    list.add(value);
  }

  void remove(T value) {
    list.remove(value);
  }

  void clear() {
    list.clear();
  }
}
