import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pocket_pilot/models/calendar_event.dart';
import 'package:pocket_pilot/models/chat_event.dart';
import 'package:pocket_pilot/models/reminder_item.dart';
import 'package:pocket_pilot/services/calendar_repository.dart';
import 'package:pocket_pilot/services/demo_scenario_seeder.dart';
import 'package:pocket_pilot/services/reminder_repository.dart';
import 'package:pocket_pilot/storage/local_memory_store.dart';
import 'package:pocket_pilot/storage/local_notes_store.dart';
import 'package:pocket_pilot/widgets/plan_stepper_widget.dart';

class _MemCalendarRepo implements CalendarRepository {
  final List<CalendarEventItem> events = [];
  int _seq = 0;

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
    _seq += 1;
    final ev = CalendarEventItem(
      eventId: 'ev_$_seq',
      title: draft.title,
      start: draft.start,
      end: draft.end,
      location: draft.location,
      notes: draft.notes,
    );
    events.add(ev);
    return ev;
  }

  @override
  Future<CalendarEventItem> updateEvent(
    String eventId,
    CalendarEventDraft draft,
  ) async => throw UnimplementedError();

  @override
  Future<void> deleteEvent(String eventId) async {
    events.removeWhere((e) => e.eventId == eventId);
  }

  @override
  Future<bool> openAppSettings() async => true;
}

class _MemReminderRepo implements ReminderRepository {
  final List<ReminderItem> items = [];
  int _seq = 0;

  @override
  Future<ReminderPermissionStatus> getPermissionStatus() async =>
      ReminderPermissionStatus.granted;

  @override
  Future<ReminderPermissionStatus> requestPermission() async =>
      ReminderPermissionStatus.granted;

  @override
  Future<bool> openSystemSettings() async => true;

  @override
  Future<List<ReminderItem>> listReminders({
    bool includeCompleted = false,
  }) async => List.of(items);

  @override
  Future<ReminderItem> createReminder(
    ReminderDraft draft, {
    required String idempotencyKey,
  }) async {
    _seq += 1;
    final item = ReminderItem(
      reminderId: 'rem_$_seq',
      title: draft.title,
      dueDate: draft.dueDate,
      notes: draft.notes,
    );
    items.add(item);
    return item;
  }

  @override
  Future<void> setCompleted(
    String reminderId, {
    required bool completed,
  }) async {}

  @override
  Future<ReminderItem> snoozeReminder(
    String reminderId,
    DateTime newDueDate,
  ) async => throw UnimplementedError();

  @override
  Future<void> deleteReminder(String reminderId) async {
    items.removeWhere((r) => r.reminderId == reminderId);
  }
}

void main() {
  group('M7c PlanStepperWidget', () {
    testWidgets('默认折叠为 1 行进度摘要，点击展开展示端侧/云端/确定性验算轨迹与耗时', (tester) async {
      const steps = [
        AgentPlanStep(
          id: 'step_collect',
          title: '采集本地日程与待办快照',
          domain: 'edge',
          status: 'done',
          detail: '已读取 3 条日程、2 条待办',
          latencyMs: 42,
        ),
        AgentPlanStep(
          id: 'step_verify',
          title: '多约束冲突求解与确定性验算',
          domain: 'verify',
          status: 'done',
          detail: '0 冲突校验通过 · 已避开偏好时段',
          latencyMs: 5,
        ),
        AgentPlanStep(
          id: 'step_approve',
          title: '生成 Before/After 方案等待批准',
          domain: 'approval',
          status: 'running',
          detail: '共 2 项变更待确认',
        ),
      ];

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: PlanStepperWidget(steps: steps, goal: '重排今日日程'),
          ),
        ),
      );

      // 默认收起，展示当前运行步骤与「查看轨迹」
      expect(find.text('生成 Before/After 方案等待批准'), findsOneWidget);
      expect(find.text('查看轨迹'), findsOneWidget);
      expect(find.text('端侧隐私'), findsNothing);

      // 点击展开轨迹
      await tester.tap(find.text('查看轨迹'));
      await tester.pumpAndSettle();

      expect(find.text('收起轨迹'), findsOneWidget);
      expect(find.text('端侧隐私'), findsOneWidget);
      expect(find.text('确定性验算'), findsOneWidget);
      expect(find.text('人工审批'), findsOneWidget);
      expect(find.text('42ms'), findsOneWidget);
    });
  });

  group('M7c DemoScenarioSeeder', () {
    test('幂等加载演示剧本并一键精准清理，绝不误删用户真实数据', () async {
      final calRepo = _MemCalendarRepo();
      final remRepo = _MemReminderRepo();
      final memRepo = InMemoryMemoryStore();
      final notesRepo = InMemoryNotesStore();

      // 预置 1 条真实日程 + 1 条真实提醒 + 1 条真实私密备忘
      await calRepo.createEvent(
        CalendarEventDraft(
          title: '真实牙医预约',
          start: DateTime(2026, 12, 8, 10, 0),
          end: DateTime(2026, 12, 8, 11, 0),
        ),
      );
      await remRepo.createReminder(
        const ReminderDraft(title: '真实买牛奶'),
        idempotencyKey: 'real_rem_1',
      );
      await notesRepo.addNote(content: '真实医保卡号备注');

      final now = DateTime(2026, 12, 8, 9, 0);
      final s1 = await DemoScenarioSeeder.seed(
        calendarRepository: calRepo,
        reminderRepository: remRepo,
        memoryRepository: memRepo,
        notesRepository: notesRepo,
        now: now,
      );
      expect(s1.eventsAffected, 3);
      expect(s1.remindersAffected, 2);
      expect(s1.memoriesAffected, 2);
      expect(s1.notesAffected, 1);
      expect(calRepo.events.length, 4); // 1 真实 + 3 Demo
      expect((await notesRepo.listNotes()).length, 2);

      // 二次加载幂等，不会叠加成 6 条 Demo 日程或 2 条 Demo 备忘
      await DemoScenarioSeeder.seed(
        calendarRepository: calRepo,
        reminderRepository: remRepo,
        memoryRepository: memRepo,
        notesRepository: notesRepo,
        now: now,
      );
      expect(calRepo.events.length, 4);
      expect((await notesRepo.listNotes()).length, 2);

      // 一键清理仅删除 Demo 数据，真实数据完好无损
      final cleared = await DemoScenarioSeeder.clear(
        calendarRepository: calRepo,
        reminderRepository: remRepo,
        memoryRepository: memRepo,
        notesRepository: notesRepo,
        now: now,
      );
      expect(cleared.eventsAffected, 3);
      expect(cleared.remindersAffected, 2);
      expect(cleared.memoriesAffected, 2);
      expect(cleared.notesAffected, 1);
      expect(calRepo.events.map((e) => e.title), ['真实牙医预约']);
      expect(remRepo.items.map((r) => r.title), ['真实买牛奶']);
      expect((await notesRepo.listNotes()).map((n) => n.content), ['真实医保卡号备注']);
    });
  });
}
