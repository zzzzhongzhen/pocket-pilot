import '../models/calendar_event.dart';
import '../models/reminder_item.dart';
import '../models/user_memory.dart';
import '../storage/local_memory_store.dart';
import '../storage/local_notes_store.dart';
import 'calendar_repository.dart';
import 'reminder_repository.dart';

/// M7c Demo 剧本注入/清理回执。
class DemoSeedSummary {
  const DemoSeedSummary({
    required this.eventsAffected,
    required this.remindersAffected,
    required this.memoriesAffected,
    this.notesAffected = 0,
    this.calendarSkipped = false,
    this.reminderSkipped = false,
  });

  final int eventsAffected;
  final int remindersAffected;
  final int memoriesAffected;
  final int notesAffected;
  final bool calendarSkipped;
  final bool reminderSkipped;
}

/// M7c · 一键 Demo 剧本沙箱（30 秒复现高光演示，带 `[Demo]` 隔离标记，清理绝不误伤真实数据）。
class DemoScenarioSeeder {
  const DemoScenarioSeeder._();

  static const String demoTag = '[Demo]';

  /// 一键高光演示指令（端云协同）：触发多步快照采集 → 冲突求解 → 确定性校验器验算 → Before/After 批量重排审批。
  static const String highlightReschedulePrompt =
      '今天下午 3 点临时加了个 2 小时的架构评审，帮我把冲突的日程和逾期待办重新排好，注意避开我晚上健身';

  /// 一键高光演示指令（纯端侧隐私）：命中 L1 隐私红线，本地检索私密备忘，0 字节上传云端。
  static const String highlightPrivacyPrompt = '帮我查下家里门禁和 WiFi 密码';

  /// 幂等注入一套逼真的冲突日程 + 逾期待办 + 个人长期偏好 + 本地私密备忘（先清理旧 Demo 数据避免重复叠加）。
  static Future<DemoSeedSummary> seed({
    required CalendarRepository calendarRepository,
    required ReminderRepository reminderRepository,
    required LocalMemoryRepository memoryRepository,
    LocalNotesRepository? notesRepository,
    DateTime? now,
  }) async {
    await clear(
      calendarRepository: calendarRepository,
      reminderRepository: reminderRepository,
      memoryRepository: memoryRepository,
      notesRepository: notesRepository,
      now: now,
    );

    final base = now ?? DateTime.now();
    final today = DateTime(base.year, base.month, base.day);

    var eventsCreated = 0;
    var calSkipped = false;
    try {
      final calPerm = await calendarRepository.getPermissionStatus();
      if (calPerm.isGranted) {
        final demoEvents = [
          CalendarEventDraft(
            title: '$demoTag 需求评审',
            start: today.add(const Duration(hours: 14, minutes: 30)),
            end: today.add(const Duration(hours: 16)),
            location: '3号会议室',
            notes: '$demoTag 核心功能排期对齐',
          ),
          CalendarEventDraft(
            title: '$demoTag 客户方案同步',
            start: today.add(const Duration(hours: 15, minutes: 30)),
            end: today.add(const Duration(hours: 16, minutes: 30)),
            location: '线上会议',
            notes: '$demoTag 故意与需求评审重叠，用于演示冲突化解',
          ),
          CalendarEventDraft(
            title: '$demoTag 晚间跑步健身',
            start: today.add(const Duration(hours: 19, minutes: 30)),
            end: today.add(const Duration(hours: 20, minutes: 30)),
            location: '滨江绿道',
            notes: '$demoTag 固定锻炼时段',
          ),
        ];
        for (var i = 0; i < demoEvents.length; i++) {
          await calendarRepository.createEvent(
            demoEvents[i],
            idempotencyKey:
                'demo_ev_${today.year}_${today.month}_${today.day}_$i',
          );
          eventsCreated += 1;
        }
      } else {
        calSkipped = true;
      }
    } catch (_) {
      calSkipped = true;
    }

    var remindersCreated = 0;
    var remSkipped = false;
    try {
      final remPerm = await reminderRepository.getPermissionStatus();
      if (remPerm.isGranted) {
        final demoReminders = [
          ReminderDraft(
            title: '$demoTag 提交季度报销单',
            dueDate: today.subtract(const Duration(hours: 6)),
            notes: '$demoTag 逾期待办演示项',
          ),
          ReminderDraft(
            title: '$demoTag 整理架构评审 PPT',
            dueDate: today.add(const Duration(hours: 12)),
            notes: '$demoTag 今日待办演示项',
          ),
        ];
        for (var i = 0; i < demoReminders.length; i++) {
          await reminderRepository.createReminder(
            demoReminders[i],
            idempotencyKey:
                'demo_rem_${today.year}_${today.month}_${today.day}_$i',
          );
          remindersCreated += 1;
        }
      } else {
        remSkipped = true;
      }
    } catch (_) {
      remSkipped = true;
    }

    var memoriesCreated = 0;
    final demoMemories = [
      (
        key: 'demo_pref_gym',
        content: '$demoTag 每周二、四晚上 19:00-21:00 固定健身，严禁安排工作会议',
      ),
      (
        key: 'demo_pref_lunch',
        content: '$demoTag 中午 12:00-13:30 午休时段尽量不排会',
      ),
    ];
    for (final item in demoMemories) {
      await memoryRepository.upsertMemory(
        ExtractedMemory(
          category: MemoryCategory.preference,
          factKey: item.key,
          content: item.content,
          isPrivate: false,
        ),
      );
      memoriesCreated += 1;
    }

    var notesCreated = 0;
    if (notesRepository != null) {
      await notesRepository.addNote(
        content: '$demoTag 家里备用门禁密码提示：宠物生日后四位；客厅 WiFi 密码：Pilot2026（仅存本地，绝不上传云端）',
        tags: const ['隐私', 'Demo'],
      );
      notesCreated += 1;
    }

    return DemoSeedSummary(
      eventsAffected: eventsCreated,
      remindersAffected: remindersCreated,
      memoriesAffected: memoriesCreated,
      notesAffected: notesCreated,
      calendarSkipped: calSkipped,
      reminderSkipped: remSkipped,
    );
  }

  /// 仅清理带 `[Demo]` 标记的测试数据，100% 保留用户真实日程、提醒、私密备忘与记忆。
  static Future<DemoSeedSummary> clear({
    required CalendarRepository calendarRepository,
    required ReminderRepository reminderRepository,
    required LocalMemoryRepository memoryRepository,
    LocalNotesRepository? notesRepository,
    DateTime? now,
  }) async {
    final base = now ?? DateTime.now();
    final today = DateTime(base.year, base.month, base.day);

    var eventsDeleted = 0;
    try {
      final calPerm = await calendarRepository.getPermissionStatus();
      if (calPerm.isGranted) {
        final list = await calendarRepository.listEvents(
          start: today.subtract(const Duration(days: 2)),
          end: today.add(const Duration(days: 3)),
        );
        for (final ev in list) {
          if (ev.title.contains(demoTag) ||
              (ev.notes?.contains(demoTag) ?? false)) {
            await calendarRepository.deleteEvent(ev.eventId);
            eventsDeleted += 1;
          }
        }
      }
    } catch (_) {}

    var remindersDeleted = 0;
    try {
      final remPerm = await reminderRepository.getPermissionStatus();
      if (remPerm.isGranted) {
        final list = await reminderRepository.listReminders(
          includeCompleted: true,
        );
        for (final rem in list) {
          if (rem.title.contains(demoTag) ||
              (rem.notes?.contains(demoTag) ?? false)) {
            await reminderRepository.deleteReminder(rem.reminderId);
            remindersDeleted += 1;
          }
        }
      }
    } catch (_) {}

    var memoriesDeleted = 0;
    final memories = await memoryRepository.listMemories(includePrivate: true);
    for (final mem in memories) {
      if (mem.content.contains(demoTag) ||
          mem.factKey.startsWith('demo_pref_')) {
        await memoryRepository.deleteMemory(mem.id);
        memoriesDeleted += 1;
      }
    }

    var notesDeleted = 0;
    if (notesRepository != null) {
      final notes = await notesRepository.listNotes();
      for (final note in notes) {
        if (note.content.contains(demoTag)) {
          await notesRepository.deleteNote(note.id);
          notesDeleted += 1;
        }
      }
    }

    return DemoSeedSummary(
      eventsAffected: eventsDeleted,
      remindersAffected: remindersDeleted,
      memoriesAffected: memoriesDeleted,
      notesAffected: notesDeleted,
    );
  }
}
