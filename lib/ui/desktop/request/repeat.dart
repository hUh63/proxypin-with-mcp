/*
 * Copyright 2023 Hongen Wang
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
import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:proxypin/l10n/app_localizations.dart';
import 'package:proxypin/network/util/logger.dart';
import 'package:proxypin/network/components/repeat_task_manager.dart';
import 'package:proxypin/native/wakelock.dart';
import 'package:proxypin/utils/repeat_status.dart';
import 'package:shared_preferences/shared_preferences.dart';

///高级重放
/// @author wanghongen
class CustomRepeatDialog extends StatefulWidget {
  final Function onRepeat;
  final SharedPreferences prefs;

  /// 任务标题（用于「发送队列」展示）
  final String? taskTitle;

  /// 待发送请求清单（上游 #715）
  final List<String>? pendingItems;

  const CustomRepeatDialog(
      {super.key, required this.onRepeat, required this.prefs, this.taskTitle, this.pendingItems});

  @override
  State<StatefulWidget> createState() => _CustomRepeatState();
}

class _CustomRepeatState extends State<CustomRepeatDialog> {
  TextEditingController count = TextEditingController(text: '1');
  TextEditingController interval = TextEditingController(text: '0');
  TextEditingController minInterval = TextEditingController(text: '0');
  TextEditingController maxInterval = TextEditingController(text: '1000');
  TextEditingController delay = TextEditingController(text: '0');
  // 收到指定状态码自动停止（upstream #1071），空 = 不启用
  TextEditingController stopStatus = TextEditingController();

  bool fixed = true;
  bool keepSetting = true;

  DateTime? time;

  // 当前重放任务（#715/#401）
  RepeatTask? _task;

  AppLocalizations get localizations => AppLocalizations.of(context)!;

  bool get isCN => Localizations.localeOf(context).languageCode == "zh";

  @override
  void initState() {
    super.initState();

    // 存的是旧格式、或手工改坏的 JSON 时 jsonDecode 会抛 —— 那会让「重放」页
    // 直接打不开。解析不出来就当作「从没保存过设置」，页面上仍是默认值。
    final customerRepeat = widget.prefs.getString('customerRepeat');
    if (customerRepeat != null) {
      try {
        final data = jsonDecode(customerRepeat);
        if (data is Map) {
          String s(Object? v) => v == null ? '' : '$v';
          count.text = s(data['count']);
          interval.text = s(data['interval']);
          minInterval.text = s(data['minInterval']);
          maxInterval.text = s(data['maxInterval']);
          delay.text = s(data['delay']);
          stopStatus.text = s(data['stopStatus']);
          fixed = data['fixed'] == true;
          keepSetting = true;
        }
      } catch (e) {
        logger.w('重放设置解析失败，按默认值处理: $e');
      }
    }
  }

  @override
  void dispose() {
    count.dispose();
    interval.dispose();
    delay.dispose();
    minInterval.dispose();
    maxInterval.dispose();
    stopStatus.dispose();
    super.dispose();
  }


  String _two(int v) => v.toString().padLeft(2, '0');

  @override
  Widget build(BuildContext context) {
    final formKey = GlobalKey<FormState>();

    return AlertDialog(
      title: Text(localizations.customRepeat, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w500)),
      content: SingleChildScrollView(
          child: Form(
              key: formKey,
              child: ListBody(
                children: <Widget>[
                  field(localizations.repeatCount, textField(count)), //次数
                  const SizedBox(height: 8),
                  Row(
                    //间隔
                    children: [
                       SizedBox(width: !isCN ? 100 : 90, child: Text(localizations.repeatInterval)),
                      const SizedBox(height: 5),
                      Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        //Checkbox样式 固定和随机
                        Row(children: [
                          SizedBox(
                               width: !isCN ? 107 : 84,
                              height: 35,
                              child: Transform.scale(
                                  scale: 0.83,
                                  child: CheckboxListTile(
                                      contentPadding: EdgeInsets.zero,
                                      title: Text("${localizations.fixed}:"),
                                      value: fixed,
                                      dense: true,
                                      onChanged: (val) {
                                        setState(() {
                                          fixed = true;
                                        });
                                      }))),
                          SizedBox(width: 152, height: 32, child: textField(interval, style: const TextStyle(fontSize: 13))),
                        ]),
                        Row(children: [
                          SizedBox(
                               width: !isCN ? 107 : 84,
                              height: 35,
                              child: Transform.scale(
                                  scale: 0.83,
                                  child: CheckboxListTile(
                                      contentPadding: EdgeInsets.zero,
                                      title: Text("${localizations.random}:"),
                                      value: !fixed,
                                      dense: true,
                                      onChanged: (val) {
                                        setState(() {
                                          fixed = false;
                                        });
                                      }))),
                          SizedBox(width: 65, height: 32, child: textField(minInterval, style: const TextStyle(fontSize: 13))),
                          const Padding(padding: EdgeInsets.symmetric(horizontal: 5), child: Text("-")),
                          SizedBox(width: 70, height: 32, child: textField(maxInterval, style: const TextStyle(fontSize: 13))),
                        ]),
                      ]),
                    ],
                  ),
                  const SizedBox(height: 8),
                  field(localizations.repeatDelay, textField(delay)), //延时
                  const SizedBox(height: 8),
                  field(localizations.repeatStopStatus, textField(stopStatus)), //收到状态码自动停止
                  const SizedBox(height: 8),
                  field(
                      localizations.scheduleTime,
                      InkWell(
                        onTap: _pickScheduleDateTime,
                        child: Container(
                          height: 42,
                          padding: const EdgeInsets.only(left: 10, right: 10),
                              decoration: BoxDecoration(
                              border: Border.all(color: Theme.of(context).colorScheme.primary.withAlpha((0.5 * 255).round()), width: 1.0),
                              borderRadius: BorderRadius.circular(4)),
                          child: Row(
                            children: [
                              Text(time == null
                                  ? ''
                                  : "${time!.year}-${_two(time!.month)}-${_two(time!.day)} ${_two(time!.hour)}:${_two(time!.minute)}"),
                              const Expanded(child: SizedBox()),
                              if (time != null)
                                InkWell(
                                  onTap: () {
                                    setState(() {
                                      time = null;
                                    });
                                  },
                                  child: const Icon(Icons.clear, size: 18),
                                ),
                              if (time == null) Icon(Icons.access_time, size: 18, color: Theme.of(context).colorScheme.primary),
                            ],
                          ),
                        ),
                      )), //指定时间
                  const SizedBox(height: 8),
                  //记录选择
                  Row(mainAxisAlignment: MainAxisAlignment.start, children: [
                    Text(localizations.keepCustomSettings),
                    Expanded(
                      child: Checkbox(
                        value: keepSetting,
                        onChanged: (val) {
                          setState(() {
                            keepSetting = val == true;
                          });
                        },
                      ),
                    ),
                  ])
                ],
              ))),
      actions: <Widget>[
        TextButton(
          child: Text(localizations.cancel),
          onPressed: () => Navigator.of(context).pop(),
        ),
        TextButton(
          child: Text(localizations.done),
          onPressed: () {
            if (!formKey.currentState!.validate()) {
              return;
            }
            if (keepSetting) {
              widget.prefs.setString(
                  'customerRepeat',
                  jsonEncode({
                    'count': count.text,
                    'interval': interval.text,
                    'minInterval': minInterval.text,
                    'maxInterval': maxInterval.text,
                    'delay': delay.text,
                    'stopStatus': stopStatus.text,
                    'fixed': fixed
                  }));
            } else {
              widget.prefs.remove('customerRepeat');
            }

            // 这些输入框只有「非空」校验，用户可以输入字母：parse 会直接抛。
            final totalCount = int.tryParse(count.text) ?? 1;
            int delayValue = int.tryParse(delay.text) ?? 0;
            DateTime? schedule;
            if (time != null) {
              DateTime now = DateTime.now();
              if (time!.isBefore(now)) {
                time = time!.add(const Duration(days: 1));
              }
              schedule = time;
              delayValue += time!.difference(now).inMilliseconds;
            }

            // 上游 #715/#401：登记任务到「发送队列」，含计划时间与待发送清单
            _task = RepeatTaskManager.instance.create(
              title: widget.taskTitle ?? localizations.customRepeat,
              total: totalCount,
              scheduledAt: schedule,
              pending: widget.pendingItems ?? const [],
            );

            //定时发起请求
            Future.delayed(Duration(milliseconds: delayValue), () => submitTask(totalCount));
            // 重放任务运行期间持有唤醒锁（issue #1062）
            unawaited(TaskWakeLock.acquire());
            Navigator.of(context).pop();
          },
        ),
      ],
    );
  }

  //定时重放
  void submitTask(int counter) {
    // 用户已在「发送队列」取消该任务
    if (_task?.status == RepeatTaskStatus.canceled) {
      unawaited(TaskWakeLock.release());
      return;
    }
    if (counter <= 0) {
      if (_task != null) RepeatTaskManager.instance.markCompleted(_task!);
      unawaited(TaskWakeLock.release());
      return;
    }
    if (_task != null && _task!.status == RepeatTaskStatus.scheduled) {
      RepeatTaskManager.instance.markRunning(_task!);
    }
    submitOnce(counter);
  }

  // 发一次请求并决定是否继续（收到指定状态码时提前结束，upstream #1071）。
  Future<void> submitOnce(int counter) async {
    Object? result;
    try {
      result = await widget.onRepeat.call();
    } catch (e) {
      logger.e('重放失败', error: e);
    }
    final statusCode = repeatStatusCodeOf(result);
    if (statusCode != null && repeatStopStatusMatches(stopStatus.text, statusCode)) {
      if (_task != null) RepeatTaskManager.instance.markCompleted(_task!);
      unawaited(TaskWakeLock.release());
      return;
    }
    if (_task != null) RepeatTaskManager.instance.record(_task!, ok: true);

    int intervalValue = int.tryParse(interval.text) ?? 0;
    //随机
    if (!fixed) {
      final min = int.tryParse(minInterval.text) ?? 0;
      final max = int.tryParse(maxInterval.text) ?? 0;
      // max <= min 时 nextInt 会抛（上限必须大于 0 且区间非空）。
      if (max > min) {
        intervalValue = Random().nextInt(max - min) + min;
      } else if (min > 0) {
        intervalValue = min;
      }
    }

    Future.delayed(Duration(milliseconds: intervalValue), () {
      if (counter - 1 > 0) {
        submitTask(counter - 1);
      }
    });
  }

  Future<void> _pickScheduleDateTime() async {
    DateTime now = DateTime.now();

    // Normalize minimum date to minute precision to avoid millisecond/second mismatches
    DateTime minDate = DateTime(now.year, now.month, now.day, now.hour, now.minute);
    DateTime initial = time ?? minDate;
    if (initial.isBefore(minDate)) initial = minDate;

    DateTime temp = initial;
    // 上游 #887：指定时间此前只能选到分钟，这里补一个秒选择
    int tempSecond = initial.second;

    var date = await showDialog<DateTime>(
        context: context,
        builder: (BuildContext context) {
          return StatefulBuilder(
              builder: (context, setDialogState) => AlertDialog(
                    contentPadding: const EdgeInsets.all(16.0),
                    content: SizedBox(
                      height: 320,
                      width: 320,
                      child: Column(
                        children: [
                          Expanded(
                            child: CupertinoTheme(
                              data: CupertinoThemeData(brightness: Theme.of(context).brightness),
                              child: CupertinoDatePicker(
                                mode: CupertinoDatePickerMode.dateAndTime,
                                initialDateTime: initial,
                                minimumDate: minDate,
                                maximumDate: minDate.add(const Duration(days: 365)),
                                use24hFormat: true,
                                onDateTimeChanged: (val) {
                                  temp = val;
                                },
                              ),
                            ),
                          ),
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              Text(localizations.second),
                              const SizedBox(width: 10),
                              Expanded(
                                child: DropdownButtonFormField<int>(
                                  initialValue: tempSecond,
                                  isExpanded: true,
                                  decoration: const InputDecoration(border: OutlineInputBorder(), isDense: true),
                                  items: [
                                    for (var s = 0; s < 60; s++)
                                      DropdownMenuItem(value: s, child: Text(s.toString().padLeft(2, '0'))),
                                  ],
                                  onChanged: (value) => setDialogState(() => tempSecond = value ?? 0),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    actions: [
                      TextButton(onPressed: () => Navigator.pop(context), child: Text(localizations.cancel)),
                      TextButton(
                          onPressed: () => Navigator.pop(
                                context,
                                DateTime(temp.year, temp.month, temp.day, temp.hour, temp.minute, tempSecond),
                              ),
                          child: Text(localizations.done)),
                    ],
                  ));
        });

    if (date != null) {
      setState(() {
        // ensure selected date is not before now (safety)
        DateTime now2 = DateTime.now();
        if (date.isBefore(now2)) {
          // clamp to now to avoid scheduling into the past
          time = now2;
        } else {
          time = date;
        }
      });
    }
  }

  Widget field(String label, Widget child) {
    return Row(
      children: [
        SizedBox(width: !isCN ? 110 : 95, child: Text(label)),
        Expanded(child: child),
      ],
    );
  }

  Widget textField(TextEditingController? controller, {TextStyle? style}) {
    Color color = Theme.of(context).colorScheme.primary;

    return ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 42),
        child: TextFormField(
          controller: controller,
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          style: style,
          decoration: InputDecoration(
              errorStyle: const TextStyle(height: 2, fontSize: 0),
              contentPadding: const EdgeInsets.only(left: 10, right: 10, top: 5, bottom: 5),
              border: OutlineInputBorder(borderSide: BorderSide(width: 1, color: color.withAlpha((0.3 * 255).round()))),
              enabledBorder: OutlineInputBorder(borderSide: BorderSide(width: 1.5, color: color.withAlpha((0.5 * 255).round()))),
              focusedBorder: OutlineInputBorder(borderSide: BorderSide(width: 2, color: color))),
          validator: (val) => val == null || val.isEmpty ? localizations.cannotBeEmpty : null,
        ));
  }
}
