import 'dart:async';

import 'package:flutter/services.dart';

import '../models/calendar_event.dart';
import '../models/reminder_item.dart';

/// M6b · 跨端原生「提醒事项（iOS EventKit Reminders）」仓库抽象。
abstract interface class ReminderRepository {
  Future<ReminderPermissionStatus> getPermissionStatus();

  Future<ReminderPermissionStatus> requestPermission();

  Future<bool> openSystemSettings();

  Future<List<ReminderItem>> listReminders({bool includeCompleted = false});

  Future<ReminderItem> createReminder(
    ReminderDraft draft, {
    required String idempotencyKey,
  });

  Future<void> setCompleted(String reminderId, {required bool completed});

  Future<ReminderItem> snoozeReminder(String reminderId, DateTime newDueDate);

  Future<void> deleteReminder(String reminderId);
}

/// 真实 MethodChannel 实现（复用 `com.pocketpilot/native_actions`，带内存幂等防重）。
class MethodChannelReminderRepository implements ReminderRepository {
  MethodChannelReminderRepository({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('com.pocketpilot/native_actions');

  final MethodChannel _channel;
  final Map<String, Future<ReminderItem>> _inFlightCreates = {};
  final Map<String, ReminderItem> _createdByKey = {};

  @override
  Future<ReminderPermissionStatus> getPermissionStatus() async {
    try {
      final raw = await _channel.invokeMethod<String>(
        'getReminderPermissionStatus',
      );
      return ReminderPermissionStatus.fromRaw(raw);
    } on MissingPluginException {
      return ReminderPermissionStatus.unsupported;
    } on PlatformException {
      return ReminderPermissionStatus.unsupported;
    }
  }

  @override
  Future<ReminderPermissionStatus> requestPermission() async {
    try {
      final raw = await _channel.invokeMethod<String>(
        'requestReminderPermission',
      );
      return ReminderPermissionStatus.fromRaw(raw);
    } on MissingPluginException {
      return ReminderPermissionStatus.unsupported;
    } on PlatformException {
      return ReminderPermissionStatus.denied;
    }
  }

  @override
  Future<bool> openSystemSettings() async {
    try {
      final ok = await _channel.invokeMethod<bool>('openAppSettings');
      return ok == true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<List<ReminderItem>> listReminders({
    bool includeCompleted = false,
  }) async {
    try {
      final raw = await _channel.invokeMethod<List<Object?>>('listReminders', {
        'includeCompleted': includeCompleted,
      });
      if (raw == null) return const [];
      return raw
          .whereType<Map<Object?, Object?>>()
          .map(ReminderItem.fromNativeMap)
          .toList(growable: false);
    } on MissingPluginException {
      return const [];
    } on PlatformException catch (e) {
      throw NativeActionException(
        e.code.isNotEmpty ? e.code : 'REMINDER_LIST_FAILED',
        e.message ?? '读取系统提醒事项失败。',
      );
    }
  }

  @override
  Future<ReminderItem> createReminder(
    ReminderDraft draft, {
    required String idempotencyKey,
  }) async {
    final key = idempotencyKey.trim();
    if (key.isNotEmpty) {
      final cached = _createdByKey[key];
      if (cached != null) return cached;
      final inFlight = _inFlightCreates[key];
      if (inFlight != null) return inFlight;
    }

    final future = _createInternal(draft);
    if (key.isNotEmpty) {
      _inFlightCreates[key] = future;
    }
    try {
      final item = await future;
      if (key.isNotEmpty) {
        _createdByKey[key] = item;
      }
      return item;
    } finally {
      if (key.isNotEmpty) {
        _inFlightCreates.remove(key);
      }
    }
  }

  Future<ReminderItem> _createInternal(ReminderDraft draft) async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'createReminder',
        {
          'title': draft.title.trim(),
          'dueIso': draft.dueDate?.toIso8601String(),
          'notes': draft.notes?.trim(),
        },
      );
      if (raw == null) {
        throw const NativeActionException(
          'REMINDER_CREATE_FAILED',
          '创建系统提醒事项未返回数据。',
        );
      }
      return ReminderItem.fromNativeMap(raw);
    } on MissingPluginException {
      throw const NativeActionException(
        'UNSUPPORTED_PLATFORM',
        '当前平台暂不支持写入系统提醒事项（仅 iOS 支持）。',
      );
    } on PlatformException catch (e) {
      throw NativeActionException(
        e.code.isNotEmpty ? e.code : 'REMINDER_CREATE_FAILED',
        e.message ?? '写入系统提醒事项失败。',
      );
    }
  }

  @override
  Future<void> setCompleted(String reminderId, {required bool completed}) async {
    try {
      await _channel.invokeMethod<Object?>('completeReminder', {
        'id': reminderId,
        'completed': completed,
      });
    } on MissingPluginException {
      throw const NativeActionException(
        'UNSUPPORTED_PLATFORM',
        '当前平台暂不支持操作提醒事项。',
      );
    } on PlatformException catch (e) {
      throw NativeActionException(
        e.code.isNotEmpty ? e.code : 'REMINDER_UPDATE_FAILED',
        e.message ?? '更新提醒状态失败。',
      );
    }
  }

  @override
  Future<ReminderItem> snoozeReminder(
    String reminderId,
    DateTime newDueDate,
  ) async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'snoozeReminder',
        {
          'id': reminderId,
          'dueIso': newDueDate.toIso8601String(),
        },
      );
      if (raw == null) {
        throw const NativeActionException(
          'REMINDER_UPDATE_FAILED',
          '顺延提醒事项失败。',
        );
      }
      return ReminderItem.fromNativeMap(raw);
    } on MissingPluginException {
      throw const NativeActionException(
        'UNSUPPORTED_PLATFORM',
        '当前平台暂不支持顺延提醒事项。',
      );
    } on PlatformException catch (e) {
      throw NativeActionException(
        e.code.isNotEmpty ? e.code : 'REMINDER_UPDATE_FAILED',
        e.message ?? '顺延提醒事项失败。',
      );
    }
  }

  @override
  Future<void> deleteReminder(String reminderId) async {
    try {
      await _channel.invokeMethod<Object?>('deleteReminder', {'id': reminderId});
    } on MissingPluginException {
      throw const NativeActionException(
        'UNSUPPORTED_PLATFORM',
        '当前平台暂不支持删除提醒事项。',
      );
    } on PlatformException catch (e) {
      throw NativeActionException(
        e.code.isNotEmpty ? e.code : 'REMINDER_DELETE_FAILED',
        e.message ?? '删除提醒事项失败。',
      );
    }
  }
}

/// 纯内存假实现：供单元测试与 Widget 测试零原生依赖运行。
class InMemoryReminderRepository implements ReminderRepository {
  InMemoryReminderRepository({
    ReminderPermissionStatus initialPermission = ReminderPermissionStatus.granted,
    List<ReminderItem> seedItems = const [],
  }) : _permission = initialPermission,
       _items = List<ReminderItem>.from(seedItems);

  final ReminderPermissionStatus _permission;
  final List<ReminderItem> _items;
  final Map<String, ReminderItem> _createdByKey = {};
  int _seq = 0;

  int createCallCount = 0;
  int completeCallCount = 0;
  int snoozeCallCount = 0;
  int deleteCallCount = 0;

  @override
  Future<ReminderPermissionStatus> getPermissionStatus() async => _permission;

  @override
  Future<ReminderPermissionStatus> requestPermission() async => _permission;

  @override
  Future<bool> openSystemSettings() async => true;

  @override
  Future<List<ReminderItem>> listReminders({
    bool includeCompleted = false,
  }) async {
    if (!_permission.isGranted) {
      throw const NativeActionException('PERMISSION_DENIED', '未授予提醒事项权限');
    }
    return _items
        .where((e) => includeCompleted || !e.isCompleted)
        .toList(growable: false);
  }

  @override
  Future<ReminderItem> createReminder(
    ReminderDraft draft, {
    required String idempotencyKey,
  }) async {
    if (!_permission.isGranted) {
      throw const NativeActionException('PERMISSION_DENIED', '未授予提醒事项权限');
    }
    final key = idempotencyKey.trim();
    if (key.isNotEmpty && _createdByKey.containsKey(key)) {
      return _createdByKey[key]!;
    }
    createCallCount += 1;
    _seq += 1;
    final item = ReminderItem(
      reminderId: 'rem_mem_$_seq',
      title: draft.title.trim(),
      dueDate: draft.dueDate,
      notes: draft.notes,
      listTitle: '提醒事项',
    );
    _items.add(item);
    if (key.isNotEmpty) {
      _createdByKey[key] = item;
    }
    return item;
  }

  @override
  Future<void> setCompleted(String reminderId, {required bool completed}) async {
    completeCallCount += 1;
    final idx = _items.indexWhere((e) => e.reminderId == reminderId);
    if (idx >= 0) {
      _items[idx] = _items[idx].copyWith(isCompleted: completed);
    }
  }

  @override
  Future<ReminderItem> snoozeReminder(
    String reminderId,
    DateTime newDueDate,
  ) async {
    snoozeCallCount += 1;
    final idx = _items.indexWhere((e) => e.reminderId == reminderId);
    if (idx < 0) {
      throw const NativeActionException('NOT_FOUND', '未找到目标提醒事项');
    }
    final updated = _items[idx].copyWith(dueDate: newDueDate);
    _items[idx] = updated;
    return updated;
  }

  @override
  Future<void> deleteReminder(String reminderId) async {
    deleteCallCount += 1;
    _items.removeWhere((e) => e.reminderId == reminderId);
  }
}
