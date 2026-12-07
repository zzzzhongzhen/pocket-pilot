import 'dart:async';

import 'package:flutter/services.dart';

import '../models/calendar_event.dart';

/// 原生日历仓库抽象接口：
/// - iOS 真机走 [MethodChannelCalendarRepository] 对接 EventKit；
/// - 单元测试与无原生插件环境走 [InMemoryCalendarRepository]；
/// - 写入支持 `idempotencyKey` 幂等防重（同一幂等键重复调用仅写入 1 次）。
abstract interface class CalendarRepository {
  Future<CalendarPermissionStatus> getPermissionStatus();
  Future<CalendarPermissionStatus> requestPermission();
  Future<bool> openAppSettings();

  Future<List<CalendarEventItem>> listEvents({
    required DateTime start,
    required DateTime end,
  });

  Future<CalendarEventItem> createEvent(
    CalendarEventDraft draft, {
    String? idempotencyKey,
  });

  Future<CalendarEventItem> updateEvent(
    String eventId,
    CalendarEventDraft draft,
  );

  Future<void> deleteEvent(String eventId);
}

/// Flutter ↔ iOS `NativeActionPlugin` (EventKit) 真实桥接实现。
class MethodChannelCalendarRepository implements CalendarRepository {
  MethodChannelCalendarRepository({MethodChannel? methodChannel})
    : _channel =
          methodChannel ?? const MethodChannel('com.pocketpilot/native_actions');

  final MethodChannel _channel;
  final Map<String, CalendarEventItem> _createdByIdempotencyKey = {};
  final Map<String, Future<CalendarEventItem>> _inFlightCreates = {};

  @override
  Future<CalendarPermissionStatus> getPermissionStatus() async {
    try {
      final raw = await _channel.invokeMethod<String>(
        'getCalendarPermissionStatus',
      );
      return CalendarPermissionStatusX.parse(raw);
    } on MissingPluginException {
      return CalendarPermissionStatus.unsupported;
    } on PlatformException {
      return CalendarPermissionStatus.denied;
    }
  }

  @override
  Future<CalendarPermissionStatus> requestPermission() async {
    try {
      final raw = await _channel.invokeMethod<String>(
        'requestCalendarPermission',
      );
      return CalendarPermissionStatusX.parse(raw);
    } on MissingPluginException {
      return CalendarPermissionStatus.unsupported;
    } on PlatformException {
      return CalendarPermissionStatus.denied;
    }
  }

  @override
  Future<bool> openAppSettings() async {
    try {
      final ok = await _channel.invokeMethod<bool>('openAppSettings');
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<List<CalendarEventItem>> listEvents({
    required DateTime start,
    required DateTime end,
  }) async {
    try {
      final raw = await _channel.invokeMethod<List<Object?>>(
        'listCalendarEvents',
        {
          'startMs': start.millisecondsSinceEpoch,
          'endMs': end.millisecondsSinceEpoch,
        },
      );
      if (raw == null) return const [];
      return raw
          .whereType<Map<Object?, Object?>>()
          .map(CalendarEventItem.fromNativeMap)
          .toList();
    } on MissingPluginException {
      throw const NativeActionException(
        'UNSUPPORTED_PLATFORM',
        '当前平台暂不支持系统日历（本期仅支持 iOS EventKit）。',
      );
    } on PlatformException catch (e) {
      throw NativeActionException(
        e.code.isNotEmpty ? e.code : 'INTERNAL_ERROR',
        e.message ?? '读取系统日历失败。',
      );
    }
  }

  @override
  Future<CalendarEventItem> createEvent(
    CalendarEventDraft draft, {
    String? idempotencyKey,
  }) async {
    final key = idempotencyKey?.trim();
    if (key != null && key.isNotEmpty) {
      final cached = _createdByIdempotencyKey[key];
      if (cached != null) return cached;
      final inFlight = _inFlightCreates[key];
      if (inFlight != null) return inFlight;
    }

    final future = _createEventInternal(draft);
    if (key != null && key.isNotEmpty) {
      _inFlightCreates[key] = future;
    }
    try {
      final created = await future;
      if (key != null && key.isNotEmpty) {
        _createdByIdempotencyKey[key] = created;
      }
      return created;
    } finally {
      if (key != null && key.isNotEmpty) {
        _inFlightCreates.remove(key);
      }
    }
  }

  Future<CalendarEventItem> _createEventInternal(CalendarEventDraft draft) async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'createCalendarEvent',
        draft.toNativeArgs(),
      );
      if (raw == null) {
        throw const NativeActionException('INTERNAL_ERROR', '创建系统日历返回为空。');
      }
      return CalendarEventItem.fromNativeMap(raw);
    } on MissingPluginException {
      throw const NativeActionException(
        'UNSUPPORTED_PLATFORM',
        '当前平台暂不支持写入系统日历（本期仅支持 iOS EventKit）。',
      );
    } on PlatformException catch (e) {
      throw NativeActionException(
        e.code.isNotEmpty ? e.code : 'INTERNAL_ERROR',
        e.message ?? '写入系统日历失败。',
      );
    }
  }

  @override
  Future<CalendarEventItem> updateEvent(
    String eventId,
    CalendarEventDraft draft,
  ) async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'updateCalendarEvent',
        {'eventId': eventId, ...draft.toNativeArgs()},
      );
      if (raw == null) {
        throw const NativeActionException('INTERNAL_ERROR', '更新系统日历返回为空。');
      }
      return CalendarEventItem.fromNativeMap(raw);
    } on MissingPluginException {
      throw const NativeActionException(
        'UNSUPPORTED_PLATFORM',
        '当前平台暂不支持更新系统日历（本期仅支持 iOS EventKit）。',
      );
    } on PlatformException catch (e) {
      throw NativeActionException(
        e.code.isNotEmpty ? e.code : 'INTERNAL_ERROR',
        e.message ?? '更新系统日历失败。',
      );
    }
  }

  @override
  Future<void> deleteEvent(String eventId) async {
    try {
      await _channel.invokeMethod<Object?>('deleteCalendarEvent', {
        'eventId': eventId,
      });
    } on MissingPluginException {
      throw const NativeActionException(
        'UNSUPPORTED_PLATFORM',
        '当前平台暂不支持删除系统日历（本期仅支持 iOS EventKit）。',
      );
    } on PlatformException catch (e) {
      throw NativeActionException(
        e.code.isNotEmpty ? e.code : 'INTERNAL_ERROR',
        e.message ?? '删除系统日历失败。',
      );
    }
  }
}

/// 纯内存日历仓库假实现：供单元测试、Widget 测试与离线调试零原生依赖运行。
class InMemoryCalendarRepository implements CalendarRepository {
  InMemoryCalendarRepository({
    CalendarPermissionStatus initialPermission =
        CalendarPermissionStatus.granted,
    List<CalendarEventItem> seedEvents = const [],
  }) : _permission = initialPermission,
       _events = List<CalendarEventItem>.from(seedEvents);

  CalendarPermissionStatus _permission;
  final List<CalendarEventItem> _events;
  final Map<String, CalendarEventItem> _createdByKey = {};
  int _seq = 0;

  int createCallCount = 0;
  int updateCallCount = 0;
  int deleteCallCount = 0;
  bool openedSettings = false;

  void setPermission(CalendarPermissionStatus status) {
    _permission = status;
  }

  @override
  Future<CalendarPermissionStatus> getPermissionStatus() async => _permission;

  @override
  Future<CalendarPermissionStatus> requestPermission() async {
    if (_permission == CalendarPermissionStatus.notDetermined) {
      _permission = CalendarPermissionStatus.granted;
    }
    return _permission;
  }

  @override
  Future<bool> openAppSettings() async {
    openedSettings = true;
    return true;
  }

  void _ensureGranted() {
    if (!_permission.isGranted) {
      throw const NativeActionException('PERMISSION_DENIED', '未授予日历访问权限');
    }
  }

  @override
  Future<List<CalendarEventItem>> listEvents({
    required DateTime start,
    required DateTime end,
  }) async {
    _ensureGranted();
    final hits = _events
        .where((e) => e.end.isAfter(start) && e.start.isBefore(end))
        .toList()
      ..sort((a, b) => a.start.compareTo(b.start));
    return hits;
  }

  @override
  Future<CalendarEventItem> createEvent(
    CalendarEventDraft draft, {
    String? idempotencyKey,
  }) async {
    _ensureGranted();
    final key = idempotencyKey?.trim();
    if (key != null && key.isNotEmpty && _createdByKey.containsKey(key)) {
      return _createdByKey[key]!;
    }
    createCallCount += 1;
    _seq += 1;
    final item = CalendarEventItem(
      eventId: 'mem_evt_$_seq',
      title: draft.title.trim(),
      start: draft.start,
      end: draft.end,
      isAllDay: draft.isAllDay,
      location: draft.location,
      notes: draft.notes,
      calendarName: '本地测试日历',
    );
    _events.add(item);
    if (key != null && key.isNotEmpty) {
      _createdByKey[key] = item;
    }
    return item;
  }

  @override
  Future<CalendarEventItem> updateEvent(
    String eventId,
    CalendarEventDraft draft,
  ) async {
    _ensureGranted();
    final idx = _events.indexWhere((e) => e.eventId == eventId);
    if (idx < 0) {
      throw const NativeActionException('NOT_FOUND', '未找到对应日历事件');
    }
    updateCallCount += 1;
    final updated = CalendarEventItem(
      eventId: eventId,
      title: draft.title.trim(),
      start: draft.start,
      end: draft.end,
      isAllDay: draft.isAllDay,
      location: draft.location,
      notes: draft.notes,
      calendarName: _events[idx].calendarName,
    );
    _events[idx] = updated;
    return updated;
  }

  @override
  Future<void> deleteEvent(String eventId) async {
    _ensureGranted();
    final idx = _events.indexWhere((e) => e.eventId == eventId);
    if (idx < 0) {
      throw const NativeActionException('NOT_FOUND', '未找到待删除的日历事件');
    }
    deleteCallCount += 1;
    _events.removeAt(idx);
  }
}
