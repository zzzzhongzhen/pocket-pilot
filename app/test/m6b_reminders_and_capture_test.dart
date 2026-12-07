import 'package:flutter_test/flutter_test.dart';
import 'package:pocket_pilot/models/calendar_event.dart';
import 'package:pocket_pilot/models/chat_event.dart';
import 'package:pocket_pilot/models/reminder_item.dart';
import 'package:pocket_pilot/services/calendar_repository.dart';
import 'package:pocket_pilot/services/client_action_coordinator.dart';
import 'package:pocket_pilot/services/clipboard_intent_detector.dart';
import 'package:pocket_pilot/services/deep_link_service.dart';
import 'package:pocket_pilot/services/reminder_repository.dart';

void main() {
  group('M6b 提醒事项、低摩擦入口与本地日历检索验证', () {
    test('InMemoryReminderRepository 完整支持增删改完成与一键顺延', () async {
      final repo = InMemoryReminderRepository();
      final created = await repo.createReminder(
        ReminderDraft(
          title: '预约洗牙',
          dueDate: DateTime(2026, 12, 6, 10, 0),
          notes: '带上医保卡',
        ),
        idempotencyKey: 'rem_key_1',
      );
      // 同一幂等键重复调用 3 次只创建 1 条
      await repo.createReminder(
        ReminderDraft(title: '预约洗牙', dueDate: DateTime(2026, 12, 6, 10, 0)),
        idempotencyKey: 'rem_key_1',
      );
      await repo.createReminder(
        ReminderDraft(title: '预约洗牙', dueDate: DateTime(2026, 12, 6, 10, 0)),
        idempotencyKey: 'rem_key_1',
      );
      expect(repo.createCallCount, 1);

      final tomorrow = DateTime(2026, 12, 8, 10, 0);
      final snoozed = await repo.snoozeReminder(created.reminderId, tomorrow);
      expect(snoozed.dueDate, tomorrow);

      await repo.setCompleted(created.reminderId, completed: true);
      final pending = await repo.listReminders(includeCompleted: false);
      expect(pending, isEmpty);
      final all = await repo.listReminders(includeCompleted: true);
      expect(all.single.isCompleted, isTrue);
    });

    test('ClientActionCoordinator 本地检索日程匹配 eventId 且提醒写入满足 0/1/1 幂等', () async {
      final calRepo = InMemoryCalendarRepository(
        seedEvents: [
          CalendarEventItem(
            eventId: 'EK_99',
            title: '产品方案评审',
            start: DateTime(2026, 12, 8, 15, 0),
            end: DateTime(2026, 12, 8, 16, 0),
            location: 'A座302',
          ),
          CalendarEventItem(
            eventId: 'EK_100',
            title: '健身训练',
            start: DateTime(2026, 12, 8, 19, 0),
            end: DateTime(2026, 12, 8, 20, 0),
          ),
        ],
      );
      final remRepo = InMemoryReminderRepository();
      final coordinator = ClientActionCoordinator(
        calendarRepository: calRepo,
        reminderRepository: remRepo,
      );

      final searchOutcome = await coordinator.executeReadOnlyTool(
        const ActionRequiredEvent(
          eventId: 1,
          runId: 'r1',
          actionId: 'a1',
          kind: ActionRequiredKind.clientTool,
          riskLevel: 'read_only',
          tool: 'search_calendar_events',
          idempotencyKey: 'k_search',
          summary: '检索产品评审',
          args: {
            'query': '产品',
            'start_date': '2026-12-08',
            'end_date': '2026-12-09',
          },
        ),
      );

      expect(searchOutcome.status, 'ok');
      final matches = searchOutcome.result['matches'] as List<dynamic>;
      expect(matches.length, 1);
      expect((matches.first as Map)['event_id'], 'EK_99');

      const remEvent = ActionRequiredEvent(
        eventId: 2,
        runId: 'r2',
        actionId: 'a2',
        kind: ActionRequiredKind.approval,
        riskLevel: 'medium',
        tool: 'create_reminder',
        idempotencyKey: 'k_rem_once',
        summary: '写入提醒',
        args: {
          'title': '提前半小时带合同',
          'due_iso': '2026-12-10T18:30:00',
          'notes': '约老张',
        },
      );
      // 取消 = 0 次写入
      await coordinator.executeApprovalDecision(remEvent, approved: false);
      expect(remRepo.createCallCount, 0);
      // 确认 = 1 次写入；重复确认仍 = 1 次
      await coordinator.executeApprovalDecision(remEvent, approved: true);
      await coordinator.executeApprovalDecision(remEvent, approved: true);
      expect(remRepo.createCallCount, 1);
    });

    test('ClipboardIntentDetector 纯本地识别日程/待办通知并过滤验证码与噪音', () {
      const detector = ClipboardIntentDetector();

      final hit = detector.detect(
        '各位明天下午两点半在A座302开Q4复盘会，请带好数据表',
      );
      expect(hit, isNotNull);
      expect(hit!.summaryLabel, isNotEmpty);

      // 纯链接、极短闲聊、隐私验证码不应打扰用户
      expect(detector.detect('你好'), isNull);
      expect(detector.detect('https://example.com/abc'), isNull);
      expect(detector.detect('您的登录验证码是 849201，5分钟内有效'), isNull);
    });

    test('DeepLinkAction 准确解析 pocketpilot:// 三类快捷深链', () {
      expect(
        DeepLinkAction.parse('pocketpilot://voice')?.type,
        DeepLinkActionType.voice,
      );
      expect(
        DeepLinkAction.parse('pocketpilot://brief')?.type,
        DeepLinkActionType.brief,
      );
      final cap = DeepLinkAction.parse(
        'pocketpilot://capture?text=%E6%98%8E%E5%A4%A9%E4%B8%89%E7%82%B9%E5%BC%80%E4%BC%9A',
      );
      expect(cap?.type, DeepLinkActionType.capture);
      expect(cap?.text, '明天三点开会');
    });
  });
}
