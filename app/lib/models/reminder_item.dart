/// 系统「提醒事项（iOS EventKit Reminders）」权限状态。
enum ReminderPermissionStatus {
  granted,
  notDetermined,
  denied,
  restricted,
  unsupported;

  bool get isGranted => this == ReminderPermissionStatus.granted;

  bool get needsSettingsGuidance =>
      this == ReminderPermissionStatus.denied ||
      this == ReminderPermissionStatus.restricted;

  String get displayLabel => switch (this) {
    ReminderPermissionStatus.granted => '已授权（可读写与勾选系统提醒事项）',
    ReminderPermissionStatus.notDetermined => '尚未申请授权',
    ReminderPermissionStatus.denied => '已拒绝，请在系统设置中开启提醒事项权限',
    ReminderPermissionStatus.restricted => '受系统策略限制',
    ReminderPermissionStatus.unsupported => '当前平台暂不支持原生提醒事项（仅 iOS）',
  };

  static ReminderPermissionStatus fromRaw(String? raw) => switch (raw) {
    'granted' => ReminderPermissionStatus.granted,
    'notDetermined' => ReminderPermissionStatus.notDetermined,
    'denied' => ReminderPermissionStatus.denied,
    'restricted' => ReminderPermissionStatus.restricted,
    _ => ReminderPermissionStatus.unsupported,
  };
}

/// 写入系统提醒事项的草稿实体。
class ReminderDraft {
  const ReminderDraft({
    required this.title,
    this.dueDate,
    this.notes,
  });

  final String title;
  final DateTime? dueDate;
  final String? notes;
}

/// 系统提醒事项实体（对齐 iOS EKReminder）。
class ReminderItem {
  const ReminderItem({
    required this.reminderId,
    required this.title,
    this.dueDate,
    this.isCompleted = false,
    this.notes,
    this.listTitle = '',
  });

  final String reminderId;
  final String title;
  final DateTime? dueDate;
  final bool isCompleted;
  final String? notes;
  final String listTitle;

  bool isOverdue([DateTime? now]) {
    if (isCompleted || dueDate == null) return false;
    return dueDate!.isBefore(now ?? DateTime.now());
  }

  ReminderItem copyWith({
    String? title,
    DateTime? dueDate,
    bool? isCompleted,
    String? notes,
  }) {
    return ReminderItem(
      reminderId: reminderId,
      title: title ?? this.title,
      dueDate: dueDate ?? this.dueDate,
      isCompleted: isCompleted ?? this.isCompleted,
      notes: notes ?? this.notes,
      listTitle: listTitle,
    );
  }

  static ReminderItem fromNativeMap(Map<Object?, Object?> raw) {
    final map = Map<String, Object?>.from(raw);
    final dueIso = map['dueIso']?.toString();
    return ReminderItem(
      reminderId: map['id']?.toString() ?? '',
      title: map['title']?.toString() ?? '未命名提醒',
      dueDate: (dueIso != null && dueIso.isNotEmpty)
          ? DateTime.tryParse(dueIso)
          : null,
      isCompleted: map['isCompleted'] == true,
      notes: map['notes']?.toString(),
      listTitle: map['listTitle']?.toString() ?? '',
    );
  }
}
