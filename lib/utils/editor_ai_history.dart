/*
 * Copyright 2026 Hongen Wang All rights reserved.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      https://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

import 'dart:convert';

import 'package:proxypin/network/util/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 一条 AI 辅助记录。
///
/// 弹层里的多轮上下文只活在内存里，关掉就没了 —— 但「上周让 AI 解释过的
/// 那段代码」经常还要翻回来。这里只存问答本身（不存你的全文，避免把代码
/// 整段落在偏好里），答案截到 [AiHistoryStore.maxAnswerChars]。
class AiHistoryEntry {
  /// 毫秒时间戳。
  final int time;

  /// 动作枚举名（explain / comment / review / tests / improve / ask）。
  final String action;

  final String language;

  /// 用户的问题（ask 动作为空时是自动生成的说明）。
  final String ask;

  final String answer;

  const AiHistoryEntry({
    required this.time,
    required this.action,
    required this.language,
    required this.ask,
    required this.answer,
  });

  DateTime get at => DateTime.fromMillisecondsSinceEpoch(time);

  Map<String, dynamic> toJson() => {
        't': time,
        'a': action,
        'l': language,
        'q': ask,
        'r': answer,
      };

  static AiHistoryEntry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final t = raw['t'];
    final answer = raw['r'];
    if (t is! int || answer is! String) return null;
    return AiHistoryEntry(
      time: t,
      action: raw['a'] is String ? raw['a'] as String : 'ask',
      language: raw['l'] is String ? raw['l'] as String : '',
      ask: raw['q'] is String ? raw['q'] as String : '',
      answer: answer,
    );
  }
}

/// 记录读写。整表 json 存一个键，逐条容错（坏一条不丢全部）。
class AiHistoryStore {
  static const String key = 'text_editor_ai_history_v1';
  static const int maxEntries = 20;
  static const int maxAnswerChars = 8000;

  static Future<List<AiHistoryEntry>> load() async {
    try {
      final raw = await SharedPreferencesAsync().getString(key);
      if (raw == null || raw.isEmpty) return const [];
      final dynamic d = jsonDecode(raw);
      if (d is! List) return const [];
      final out = <AiHistoryEntry>[];
      for (final e in d) {
        final item = AiHistoryEntry.fromJson(e);
        if (item != null) out.add(item);
      }
      return out;
    } catch (e) {
      logger.w('ai history load failed: $e');
      return const [];
    }
  }

  static Future<void> add(AiHistoryEntry entry) async {
    if (entry.answer.trim().isEmpty) return;
    final list = await load();
    final clipped = AiHistoryEntry(
      time: entry.time,
      action: entry.action,
      language: entry.language,
      ask: entry.ask,
      answer: entry.answer.length > maxAnswerChars
          ? '${entry.answer.substring(0, maxAnswerChars)}\n…（已截断）'
          : entry.answer,
    );
    list.insert(0, clipped);
    if (list.length > maxEntries) list.removeRange(maxEntries, list.length);
    await _save(list);
  }

  static Future<void> remove(int time) async {
    final list = await load();
    list.removeWhere((e) => e.time == time);
    await _save(list);
  }

  static Future<void> clear() async {
    try {
      await SharedPreferencesAsync().remove(key);
    } catch (_) {}
  }

  static Future<void> _save(List<AiHistoryEntry> list) async {
    try {
      await SharedPreferencesAsync()
          .setString(key, jsonEncode([for (final e in list) e.toJson()]));
    } catch (e) {
      logger.w('ai history save failed: $e');
    }
  }
}
