/// 系统日历权限状态（统一映射 iOS EventKit 权限与非 iOS 平台降级态）。
enum CalendarPermissionStatus {
  granted,
  denied,
  notDetermined,
  restricted,
  unsupported,
}

extension CalendarPermissionStatusX on CalendarPermissionStatus {
  static CalendarPermissionStatus parse(String? raw) {
    return switch (raw) {
      'granted' => CalendarPermissionStatus.granted,
      'denied' => CalendarPermissionStatus.denied,
      'restricted' => CalendarPermissionStatus.restricted,
      'notDetermined' => CalendarPermissionStatus.notDetermined,
      'unsupported' => CalendarPermissionStatus.unsupported,
      _ => CalendarPermissionStatus.denied,
    };
  }

  String get displayLabel => switch (this) {
    CalendarPermissionStatus.granted => '已授权',
    CalendarPermissionStatus.denied => '未授权（可前往设置开启）',
    CalendarPermissionStatus.notDetermined => '未申请',
    CalendarPermissionStatus.restricted => '受系统限制',
    CalendarPermissionStatus.unsupported => '当前平台暂不支持（本期仅 iOS）',
  };

  bool get isGranted => this == CalendarPermissionStatus.granted;

  bool get needsSettingsGuidance =>
      this == CalendarPermissionStatus.denied ||
      this == CalendarPermissionStatus.restricted;
}

/// 原生行动桥接异常（结构化错误码，便于 UI 展示引导或测试断言）。
class NativeActionException implements Exception {
  const NativeActionException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'NativeActionException($code): $message';
}

/// 系统日历事件实体。
class CalendarEventItem {
  const CalendarEventItem({
    required this.eventId,
    required this.title,
    required this.start,
    required this.end,
    this.isAllDay = false,
    this.location,
    this.notes,
    this.calendarName = '',
  });

  final String eventId;
  final String title;
  final DateTime start;
  final DateTime end;
  final bool isAllDay;
  final String? location;
  final String? notes;
  final String calendarName;

  Map<String, Object?> toJson() => {
    'eventId': eventId,
    'title': title,
    'startMs': start.millisecondsSinceEpoch,
    'endMs': end.millisecondsSinceEpoch,
    'isAllDay': isAllDay,
    'location': location,
    'notes': notes,
    'calendarName': calendarName,
  };

  static CalendarEventItem fromNativeMap(Map<Object?, Object?> raw) {
    final map = Map<String, Object?>.from(raw);
    return CalendarEventItem(
      eventId: map['eventId']?.toString() ?? '',
      title: map['title']?.toString() ?? '无标题日程',
      start: DateTime.fromMillisecondsSinceEpoch(
        (map['startMs'] as num?)?.toInt() ?? 0,
      ),
      end: DateTime.fromMillisecondsSinceEpoch(
        (map['endMs'] as num?)?.toInt() ?? 0,
      ),
      isAllDay: map['isAllDay'] == true,
      location: map['location']?.toString(),
      notes: map['notes']?.toString(),
      calendarName: map['calendarName']?.toString() ?? '',
    );
  }
}

/// 待创建或待更新的日历事件草案。
class CalendarEventDraft {
  const CalendarEventDraft({
    required this.title,
    required this.start,
    required this.end,
    this.isAllDay = false,
    this.location,
    this.notes,
  });

  final String title;
  final DateTime start;
  final DateTime end;
  final bool isAllDay;
  final String? location;
  final String? notes;

  CalendarEventDraft copyWith({
    String? title,
    DateTime? start,
    DateTime? end,
    bool? isAllDay,
    String? location,
    String? notes,
  }) {
    return CalendarEventDraft(
      title: title ?? this.title,
      start: start ?? this.start,
      end: end ?? this.end,
      isAllDay: isAllDay ?? this.isAllDay,
      location: location ?? this.location,
      notes: notes ?? this.notes,
    );
  }

  Map<String, Object?> toNativeArgs() => {
    'title': title.trim(),
    'startMs': start.millisecondsSinceEpoch,
    'endMs': end.millisecondsSinceEpoch,
    'isAllDay': isAllDay,
    if (location != null && location!.trim().isNotEmpty)
      'location': location!.trim(),
    if (notes != null && notes!.trim().isNotEmpty) 'notes': notes!.trim(),
  };
}
