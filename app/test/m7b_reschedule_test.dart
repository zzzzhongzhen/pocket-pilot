import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pocket_pilot/models/calendar_event.dart';
import 'package:pocket_pilot/models/chat_event.dart';
import 'package:pocket_pilot/models/chat_message.dart';
import 'package:pocket_pilot/models/reminder_item.dart';
import 'package:pocket_pilot/services/calendar_repository.dart';
import 'package:pocket_pilot/services/client_action_coordinator.dart';
import 'package:pocket_pilot/services/reminder_repository.dart';
import 'package:pocket_pilot/services/reschedule_executor.dart';
import 'package:pocket_pilot/widgets/reschedule_diff_card.dart';

class _TrackingCalendarRepo implements CalendarRepository {
  _TrackingCalendarRepo(this.events);

  final List<CalendarEventItem> events;
  bool failOnSecondCreate = false;
  int createCalls = 0;
  final List<String> deletedIds = [];

  @override
  Future<CalendarPermissionStatus> getPermissionStatus() async =>
      CalendarPermissionStatus.granted;

  @override
  Future<CalendarPermissionStatus> requestPermission() async =>
      CalendarPermissionStatus.granted;

  @override
  Future<List<CalendarEventItem>> listEvents({
    required DateTime start,
    required DateTime end,
  }) async => List.of(events);

  @override
  Future<CalendarEventItem> createEvent(
    CalendarEventDraft draft, {
    String? idempotencyKey,
  }) async {
    createCalls += 1;
    if (failOnSecondCreate && createCalls >= 2) {
      throw const NativeActionException('WRITE_FAILED', '模拟 EventKit 写入失败');
    }
    final item = CalendarEventItem(
      eventId: 'new_ev_$createCalls',
      title: draft.title,
      start: draft.start,
      end: draft.end,
      location: draft.location,
      notes: draft.notes,
    );
    events.add(item);
    return item;
  }

  @override
  Future<CalendarEventItem> updateEvent(
    String eventId,
    CalendarEventDraft draft,
  ) async {
    final idx = events.indexWhere((e) => e.eventId == eventId);
    if (idx < 0) throw StateError('not found: $eventId');
    final updated = CalendarEventItem(
      eventId: eventId,
      title: draft.title,
      start: draft.start,
      end: draft.end,
      location: draft.location,
      notes: draft.notes,
    );
    events[idx] = updated;
    return updated;
  }

  @override
  Future<void> deleteEvent(String eventId) async {
    deletedIds.add(eventId);
    events.removeWhere((e) => e.eventId == eventId);
  }

  @override
  Future<bool> openAppSettings() async => true;
}

class _TrackingReminderRepo implements ReminderRepository {
  _TrackingReminderRepo(this.items);

  final List<ReminderItem> items;
  bool failOnUpdate = false;

  @override
  Future<ReminderPermissionStatus> getPermissionStatus() async =>
      ReminderPermissionStatus.granted;

  @override
  Future<ReminderPermissionStatus> requestPermission() async =>
      ReminderPermissionStatus.granted;

  @override
  Future<List<ReminderItem>> listReminders({
    bool includeCompleted = false,
  }) async => List.of(items);

  @override
  Future<ReminderItem> createReminder(
    ReminderDraft draft, {
    required String idempotencyKey,
  }) async {
    final item = ReminderItem(
      reminderId: 'rem_new_${items.length + 1}',
      title: draft.title,
      dueDate: draft.dueDate,
      notes: draft.notes,
    );
    items.add(item);
    return item;
  }

  @override
  Future<bool> openSystemSettings() async => true;

  @override
  Future<void> setCompleted(
    String reminderId, {
    required bool completed,
  }) async {}

  @override
  Future<ReminderItem> snoozeReminder(
    String reminderId,
    DateTime newDueDate,
  ) async {
    if (failOnUpdate) {
      throw const NativeActionException('REM_ERR', '模拟提醒事项写入异常');
    }
    final idx = items.indexWhere((r) => r.reminderId == reminderId);
    if (idx < 0) throw StateError('rem not found');
    final updated = items[idx].copyWith(dueDate: newDueDate);
    items[idx] = updated;
    return updated;
  }

  @override
  Future<void> deleteReminder(String reminderId) async {
    items.removeWhere((r) => r.reminderId == reminderId);
  }
}

void main() {
  group('M7b RescheduleExecutor & Snapshot Coordinator', () {
    test('事务性批量执行成功并正确修改日历、新建日程与顺延提醒', () async {
      final origStart = DateTime(2026, 12, 8, 15, 0);
      final origEnd = DateTime(2026, 12, 8, 16, 0);
      final calRepo = _TrackingCalendarRepo([
        CalendarEventItem(
          eventId: 'ek_1',
          title: '需求评审',
          start: origStart,
          end: origEnd,
        ),
      ]);
      final remRepo = _TrackingReminderRepo([
        ReminderItem(
          reminderId: 'rem_1',
          title: '提交报销单',
          dueDate: DateTime(2026, 12, 7, 18, 0),
        ),
      ]);

      final executor = RescheduleExecutor(
        calendarRepository: calRepo,
        reminderRepository: remRepo,
      );
      final res = await executor.execute(
        baseIdempotencyKey: 'idem_m7_ok',
        operations: const [
          RescheduleOperation(
            opId: 'op_1',
            opType: 'move_event',
            eventId: 'ek_1',
            title: '需求评审',
            beforeStartIso: '2026-12-08T15:00:00',
            beforeEndIso: '2026-12-08T16:00:00',
            afterStartIso: '2026-12-08T17:15:00',
            afterEndIso: '2026-12-08T18:15:00',
          ),
          RescheduleOperation(
            opId: 'op_2',
            opType: 'create_event',
            title: '架构评审',
            afterStartIso: '2026-12-08T15:00:00',
            afterEndIso: '2026-12-08T17:00:00',
          ),
          RescheduleOperation(
            opId: 'op_3',
            opType: 'reschedule_reminder',
            reminderId: 'rem_1',
            title: '提交报销单',
            beforeStartIso: '2026-12-07T18:00:00',
            afterStartIso: '2026-12-08T18:30:00',
          ),
        ],
      );

      expect(res.success, isTrue);
      expect(res.succeededCount, 3);
      expect(res.rolledBack, isFalse);
      expect(calRepo.events.length, 2);
      expect(calRepo.events.first.start, DateTime(2026, 12, 8, 17, 15));
      expect(remRepo.items.first.dueDate, DateTime(2026, 12, 8, 18, 30));
    });

    test('中途写入失败时自动逆序回滚已移动和已新建的日程', () async {
      final origStart = DateTime(2026, 12, 8, 15, 0);
      final origEnd = DateTime(2026, 12, 8, 16, 0);
      final calRepo = _TrackingCalendarRepo([
        CalendarEventItem(
          eventId: 'ek_1',
          title: '需求评审',
          start: origStart,
          end: origEnd,
        ),
      ]);
      final remRepo = _TrackingReminderRepo([
        ReminderItem(
          reminderId: 'rem_1',
          title: '提交报销单',
          dueDate: DateTime(2026, 12, 7, 18, 0),
        ),
      ])..failOnUpdate = true;

      final executor = RescheduleExecutor(
        calendarRepository: calRepo,
        reminderRepository: remRepo,
      );
      final res = await executor.execute(
        baseIdempotencyKey: 'idem_m7_rb',
        operations: const [
          RescheduleOperation(
            opId: 'op_1',
            opType: 'move_event',
            eventId: 'ek_1',
            title: '需求评审',
            beforeStartIso: '2026-12-08T15:00:00',
            beforeEndIso: '2026-12-08T16:00:00',
            afterStartIso: '2026-12-08T17:15:00',
            afterEndIso: '2026-12-08T18:15:00',
          ),
          RescheduleOperation(
            opId: 'op_2',
            opType: 'create_event',
            title: '架构评审',
            afterStartIso: '2026-12-08T15:00:00',
            afterEndIso: '2026-12-08T17:00:00',
          ),
          RescheduleOperation(
            opId: 'op_3',
            opType: 'reschedule_reminder',
            reminderId: 'rem_1',
            title: '提交报销单',
            beforeStartIso: '2026-12-07T18:00:00',
            afterStartIso: '2026-12-08T18:30:00',
          ),
        ],
      );

      expect(res.success, isFalse);
      expect(res.rolledBack, isTrue);
      expect(res.rollbackErrors, isEmpty);
      // 确认新建的「架构评审」被删除，原「需求评审」恢复到 15:00-16:00
      expect(calRepo.deletedIds, contains('new_ev_1'));
      expect(calRepo.events.length, 1);
      expect(calRepo.events.first.start, origStart);
      expect(calRepo.events.first.end, origEnd);
    });

    test('ClientActionCoordinator 合并采集当日日程与待办快照', () async {
      final calRepo = _TrackingCalendarRepo([
        CalendarEventItem(
          eventId: 'ek_1',
          title: '产品周会',
          start: DateTime(2026, 12, 8, 14, 0),
          end: DateTime(2026, 12, 8, 15, 0),
        ),
      ]);
      final remRepo = _TrackingReminderRepo([
        ReminderItem(
          reminderId: 'rem_1',
          title: '交周报',
          dueDate: DateTime(2026, 12, 7, 18, 0),
        ),
      ]);
      final coordinator = ClientActionCoordinator(
        calendarRepository: calRepo,
        reminderRepository: remRepo,
      );

      final outcome = await coordinator.executeReadOnlyTool(
        const ActionRequiredEvent(
          eventId: 1,
          runId: 'run_snap',
          actionId: 'act_snap',
          kind: ActionRequiredKind.clientTool,
          riskLevel: 'read_only',
          tool: 'get_schedule_and_tasks_snapshot',
          idempotencyKey: 'idem_snap',
          summary: '采集快照',
          args: {
            'start_date': '2026-12-08',
            'end_date': '2026-12-08',
            'include_overdue_reminders': true,
          },
        ),
      );

      expect(outcome.status, 'ok');
      expect((outcome.result['events'] as List).length, 1);
      expect((outcome.result['reminders'] as List).length, 1);
    });
  });

  group('M7b RescheduleDiffCard Widget', () {
    testWidgets('展示校验徽章、Before/After 对比，并支持取消勾选后仅批准选中项', (tester) async {
      Set<String>? approvedIds;
      final approval = PendingApprovalState(
        event: const ActionRequiredEvent(
          eventId: 2,
          runId: 'run_batch',
          actionId: 'act_batch',
          kind: ActionRequiredKind.batchRescheduleApproval,
          riskLevel: 'high',
          tool: 'propose_reschedule_plan',
          idempotencyKey: 'idem_batch',
          summary: '已为架构评审腾出下午时段',
          args: {
            'summary': '已为架构评审腾出下午时段',
            'verify_report': {
              'passed': true,
              'conflict_count': 0,
              'preference_violations': 0,
              'badges': ['0 冲突校验通过', '已避开偏好时段'],
            },
            'operations': [
              {
                'op_id': 'op_1',
                'op_type': 'move_event',
                'event_id': 'ek_1',
                'title': '需求评审',
                'before_start_iso': '2026-12-08T15:00:00+08:00',
                'before_end_iso': '2026-12-08T16:00:00+08:00',
                'after_start_iso': '2026-12-08T17:15:00+08:00',
                'after_end_iso': '2026-12-08T18:15:00+08:00',
                'reason': '避开架构评审',
              },
              {
                'op_id': 'op_2',
                'op_type': 'create_event',
                'title': '架构评审',
                'after_start_iso': '2026-12-08T15:00:00+08:00',
                'after_end_iso': '2026-12-08T17:00:00+08:00',
                'reason': '新增会议',
              },
            ],
          },
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: RescheduleDiffCard(
                approval: approval,
                onApprove: (ids) => approvedIds = ids,
                onCancel: () {},
              ),
            ),
          ),
        ),
      );

      expect(find.text('0 冲突校验通过'), findsOneWidget);
      expect(find.text('已避开偏好时段'), findsOneWidget);
      expect(find.text('批准并一键重排 (2项)'), findsOneWidget);

      // 取消勾选第 1 项「需求评审」
      await tester.tap(find.byType(Checkbox).first);
      await tester.pumpAndSettle();

      expect(find.text('批准并一键重排 (1项)'), findsOneWidget);
      await tester.tap(find.text('批准并一键重排 (1项)'));
      await tester.pumpAndSettle();

      expect(approvedIds, equals({'op_2'}));
    });
  });
}
