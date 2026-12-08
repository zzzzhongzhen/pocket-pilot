import '../models/calendar_event.dart';
import 'calendar_repository.dart';
import 'reminder_repository.dart';

/// M7b 批量重排方案中的单条操作模型。
class RescheduleOperation {
  const RescheduleOperation({
    required this.opId,
    required this.opType,
    required this.title,
    this.eventId = '',
    this.reminderId = '',
    this.beforeStartIso = '',
    this.beforeEndIso = '',
    this.afterStartIso = '',
    this.afterEndIso = '',
    this.location = '',
    this.notes = '',
    this.reason = '',
  });

  final String opId;

  /// `move_event` | `create_event` | `reschedule_reminder`
  final String opType;
  final String title;
  final String eventId;
  final String reminderId;
  final String beforeStartIso;
  final String beforeEndIso;
  final String afterStartIso;
  final String afterEndIso;
  final String location;
  final String notes;
  final String reason;

  static RescheduleOperation fromMap(Map<String, dynamic> map, int index) {
    return RescheduleOperation(
      opId: map['op_id']?.toString().trim().isNotEmpty == true
          ? map['op_id'].toString().trim()
          : 'op_$index',
      opType: map['op_type']?.toString() ?? 'move_event',
      title: map['title']?.toString().trim().isNotEmpty == true
          ? map['title'].toString().trim()
          : '未命名日程',
      eventId: map['event_id']?.toString() ?? '',
      reminderId: map['reminder_id']?.toString() ?? '',
      beforeStartIso: map['before_start_iso']?.toString() ?? '',
      beforeEndIso: map['before_end_iso']?.toString() ?? '',
      afterStartIso: map['after_start_iso']?.toString() ?? '',
      afterEndIso: map['after_end_iso']?.toString() ?? '',
      location: map['location']?.toString() ?? '',
      notes: map['notes']?.toString() ?? '',
      reason: map['reason']?.toString() ?? '',
    );
  }
}

/// M7b 确定性校验器随批量审批下发的验算报告。
class RescheduleVerifyReport {
  const RescheduleVerifyReport({
    required this.passed,
    this.conflictCount = 0,
    this.preferenceViolations = 0,
    this.checkedEventCount = 0,
    this.issues = const [],
    this.badges = const [],
  });

  final bool passed;
  final int conflictCount;
  final int preferenceViolations;
  final int checkedEventCount;
  final List<String> issues;
  final List<String> badges;

  static RescheduleVerifyReport fromMap(Map<String, dynamic>? map) {
    if (map == null || map.isEmpty) {
      return const RescheduleVerifyReport(passed: true);
    }
    return RescheduleVerifyReport(
      passed: map['passed'] != false,
      conflictCount: (map['conflict_count'] as num?)?.toInt() ?? 0,
      preferenceViolations: (map['preference_violations'] as num?)?.toInt() ?? 0,
      checkedEventCount: (map['checked_event_count'] as num?)?.toInt() ?? 0,
      issues: [
        if (map['issues'] is List)
          for (final item in map['issues'] as List) item.toString(),
      ],
      badges: [
        if (map['badges'] is List)
          for (final item in map['badges'] as List) item.toString(),
      ],
    );
  }
}

/// M7b 批量重排审批卡完整载荷。
class ReschedulePlanPayload {
  const ReschedulePlanPayload({
    required this.summary,
    required this.operations,
    required this.verifyReport,
  });

  final String summary;
  final List<RescheduleOperation> operations;
  final RescheduleVerifyReport verifyReport;

  static ReschedulePlanPayload fromArgs(Map<String, dynamic> args) {
    final ops = <RescheduleOperation>[];
    final rawOps = args['operations'];
    if (rawOps is List) {
      for (var i = 0; i < rawOps.length; i++) {
        final item = rawOps[i];
        if (item is Map) {
          ops.add(
            RescheduleOperation.fromMap(Map<String, dynamic>.from(item), i + 1),
          );
        }
      }
    }
    final rawReport = args['verify_report'];
    final report = rawReport is Map
        ? RescheduleVerifyReport.fromMap(Map<String, dynamic>.from(rawReport))
        : const RescheduleVerifyReport(passed: true);
    return ReschedulePlanPayload(
      summary: args['summary']?.toString() ?? '智能批量重排方案',
      operations: ops,
      verifyReport: report,
    );
  }
}

/// 单步补偿回滚动作记录。
class _RollbackAction {
  const _RollbackAction({required this.label, required this.undo});

  final String label;
  final Future<void> Function() undo;
}

/// 批量执行结果（含事务回滚状态）。
class BatchRescheduleResult {
  const BatchRescheduleResult({
    required this.success,
    required this.succeededCount,
    required this.failedCount,
    required this.rolledBack,
    required this.approvedOpIds,
    required this.items,
    this.errorMessage,
    this.rollbackErrors = const [],
  });

  final bool success;
  final int succeededCount;
  final int failedCount;
  final bool rolledBack;
  final List<String> approvedOpIds;
  final List<Map<String, Object?>> items;
  final String? errorMessage;
  final List<String> rollbackErrors;

  Map<String, Object?> toJson() => {
    'approved_op_ids': approvedOpIds,
    'succeeded_count': succeededCount,
    'failed_count': failedCount,
    'rolled_back': rolledBack,
    if (errorMessage != null) 'message': errorMessage,
    if (rollbackErrors.isNotEmpty) 'rollback_errors': rollbackErrors,
    'items': items,
  };
}

/// M7b 事务性批量重排执行器：
/// - 顺序执行用户勾选的日程移动/新建与提醒顺延；
/// - 任一步失败时按逆序执行补偿回滚（恢复已移动日程原时段、删除已新建日程、恢复提醒原截止时间）。
class RescheduleExecutor {
  const RescheduleExecutor({
    required this.calendarRepository,
    this.reminderRepository,
  });

  final CalendarRepository calendarRepository;
  final ReminderRepository? reminderRepository;

  Future<BatchRescheduleResult> execute({
    required List<RescheduleOperation> operations,
    required String baseIdempotencyKey,
  }) async {
    if (operations.isEmpty) {
      return const BatchRescheduleResult(
        success: true,
        succeededCount: 0,
        failedCount: 0,
        rolledBack: false,
        approvedOpIds: [],
        items: [],
      );
    }

    final rollbackStack = <_RollbackAction>[];
    final items = <Map<String, Object?>>[];
    final approvedIds = operations.map((e) => e.opId).toList(growable: false);
    var succeeded = 0;

    try {
      for (final op in operations) {
        switch (op.opType) {
          case 'move_event':
            final afterStart = DateTime.tryParse(op.afterStartIso);
            final afterEnd = DateTime.tryParse(op.afterEndIso);
            if (op.eventId.isEmpty ||
                afterStart == null ||
                afterEnd == null ||
                !afterEnd.isAfter(afterStart)) {
              throw StateError('移动日程「${op.title}」缺少有效 event_id 或新时间');
            }
            final beforeStart = DateTime.tryParse(op.beforeStartIso);
            final beforeEnd = DateTime.tryParse(op.beforeEndIso);

            await calendarRepository.updateEvent(
              op.eventId,
              CalendarEventDraft(
                title: op.title,
                start: afterStart,
                end: afterEnd,
                location: op.location.isEmpty ? null : op.location,
                notes: op.notes.isEmpty ? null : op.notes,
              ),
            );
            succeeded += 1;
            items.add({
              'op_id': op.opId,
              'op_type': op.opType,
              'status': 'ok',
              'title': op.title,
              'event_id': op.eventId,
            });
            if (beforeStart != null &&
                beforeEnd != null &&
                beforeEnd.isAfter(beforeStart)) {
              rollbackStack.add(
                _RollbackAction(
                  label: '恢复日程「${op.title}」',
                  undo: () async {
                    await calendarRepository.updateEvent(
                      op.eventId,
                      CalendarEventDraft(
                        title: op.title,
                        start: beforeStart,
                        end: beforeEnd,
                        location: op.location.isEmpty ? null : op.location,
                        notes: op.notes.isEmpty ? null : op.notes,
                      ),
                    );
                  },
                ),
              );
            }

          case 'create_event':
            final afterStart = DateTime.tryParse(op.afterStartIso);
            final afterEnd = DateTime.tryParse(op.afterEndIso);
            if (afterStart == null ||
                afterEnd == null ||
                !afterEnd.isAfter(afterStart)) {
              throw StateError('新建日程「${op.title}」时间范围无效');
            }
            final created = await calendarRepository.createEvent(
              CalendarEventDraft(
                title: op.title,
                start: afterStart,
                end: afterEnd,
                location: op.location.isEmpty ? null : op.location,
                notes: op.notes.isEmpty ? null : op.notes,
              ),
              idempotencyKey: baseIdempotencyKey.isNotEmpty
                  ? '${baseIdempotencyKey}_${op.opId}'
                  : null,
            );
            succeeded += 1;
            items.add({
              'op_id': op.opId,
              'op_type': op.opType,
              'status': 'ok',
              'title': op.title,
              'created_event_id': created.eventId,
            });
            rollbackStack.add(
              _RollbackAction(
                label: '删除新建日程「${op.title}」',
                undo: () => calendarRepository.deleteEvent(created.eventId),
              ),
            );

          case 'reschedule_reminder':
            final remRepo = reminderRepository;
            if (remRepo == null) {
              throw StateError('当前平台不支持提醒事项修改');
            }
            final newDue = DateTime.tryParse(op.afterStartIso);
            if (op.reminderId.isEmpty || newDue == null) {
              throw StateError('调整提醒「${op.title}」缺少有效 reminder_id 或新时间');
            }
            final oldDue = DateTime.tryParse(op.beforeStartIso);
            await remRepo.snoozeReminder(op.reminderId, newDue);
            succeeded += 1;
            items.add({
              'op_id': op.opId,
              'op_type': op.opType,
              'status': 'ok',
              'title': op.title,
              'reminder_id': op.reminderId,
            });
            if (oldDue != null) {
              rollbackStack.add(
                _RollbackAction(
                  label: '恢复提醒「${op.title}」',
                  undo: () async {
                    await remRepo.snoozeReminder(op.reminderId, oldDue);
                  },
                ),
              );
            }

          default:
            throw StateError('不支持的重排操作类型：${op.opType}');
        }
      }

      return BatchRescheduleResult(
        success: true,
        succeededCount: succeeded,
        failedCount: 0,
        rolledBack: false,
        approvedOpIds: approvedIds,
        items: items,
      );
    } catch (err) {
      // 事务性逆序补偿回滚
      final rollbackErrors = <String>[];
      for (final action in rollbackStack.reversed) {
        try {
          await action.undo();
        } catch (rbErr) {
          rollbackErrors.add('${action.label}回滚失败：$rbErr');
        }
      }
      return BatchRescheduleResult(
        success: false,
        succeededCount: 0,
        failedCount: operations.length - succeeded,
        rolledBack: rollbackStack.isNotEmpty,
        approvedOpIds: approvedIds,
        items: items,
        errorMessage: '$err',
        rollbackErrors: rollbackErrors,
      );
    }
  }
}
