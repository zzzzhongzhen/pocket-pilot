import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pocket_pilot/models/calendar_event.dart';
import 'package:pocket_pilot/models/chat_event.dart';
import 'package:pocket_pilot/services/calendar_repository.dart';
import 'package:pocket_pilot/services/client_action_coordinator.dart';
import 'package:pocket_pilot/services/free_slot_calculator.dart';

class _HangingCalendarRepo extends InMemoryCalendarRepository {
  @override
  Future<List<CalendarEventItem>> listEvents({
    required DateTime start,
    required DateTime end,
  }) async {
    await Future<void>.delayed(const Duration(seconds: 5));
    return const [];
  }
}

void main() {
  group('M4b FreeSlotCalculator & Privacy Hard Boundaries', () {
    test(
      'computes merged busy intervals complement and NEVER leaks event titles/locations/notes',
      () {
        final events = [
          CalendarEventItem(
            eventId: 'e1',
            title: '某公司机密终面',
            start: DateTime(2026, 12, 11, 10, 0),
            end: DateTime(2026, 12, 11, 11, 30),
            location: '南山科技园秘密大楼',
            notes: '带简历与薪资条',
          ),
          CalendarEventItem(
            eventId: 'e2',
            title: '牙科手术复查',
            start: DateTime(2026, 12, 11, 11, 0),
            end: DateTime(2026, 12, 11, 12, 0),
          ),
          CalendarEventItem(
            eventId: 'e3',
            title: '妈妈生日（全天不占小时槽）',
            start: DateTime(2026, 12, 11, 0, 0),
            end: DateTime(2026, 12, 12, 0, 0),
            isAllDay: true,
          ),
        ];

        final report = FreeSlotCalculator.compute(
          events: events,
          startDate: DateTime(2026, 12, 11),
          endDate: DateTime(2026, 12, 11),
          windowStartHour: 9,
          windowStartMinute: 0,
          windowEndHour: 18,
          windowEndMinute: 0,
          minDurationMinutes: 30,
        );

        expect(report.busyEventCount, 2); // 全天事件不计入小时级忙碌冲突
        expect(report.freeSlots, hasLength(2));
        expect(report.freeSlots[0].durationMinutes, 60); // 09:00-10:00
        expect(report.freeSlots[1].durationMinutes, 360); // 12:00-18:00

        // 硬性脱敏断言：序列化后的 JSON 严禁包含任何日程标题、地点、备注或 title 键
        final encoded = jsonEncode(report.toSanitizedJson());
        expect(encoded, isNot(contains('机密终面')));
        expect(encoded, isNot(contains('牙科')));
        expect(encoded, isNot(contains('南山科技园')));
        expect(encoded, isNot(contains('title')));
        expect(encoded, isNot(contains('location')));
        expect(encoded, isNot(contains('notes')));
      },
    );

    test('ActionRequiredEvent parses client_tool_request frame on sealed SseEvent', () {
      final ev = SseEvent.fromFrame(
        id: '3',
        event: 'action_required',
        data: jsonEncode({
          'run_id': 'run_123',
          'payload': {
            'action_id': 'act_1',
            'kind': 'client_tool_request',
            'risk_level': 'read_only',
            'tool': 'get_calendar_free_slots',
            'idempotency_key': 'idem_1',
            'summary': '在手机本地计算空闲时段',
            'args': {'start_date': '2026-12-11', 'end_date': '2026-12-12'},
          },
        }),
      );

      expect(ev, isA<ActionRequiredEvent>());
      final action = ev! as ActionRequiredEvent;
      expect(action.kind, ActionRequiredKind.clientTool);
      expect(action.tool, 'get_calendar_free_slots');
      expect(action.idempotencyKey, 'idem_1');
    });

    test('ClientActionCoordinator returns timeout degraded status when calendar hangs', () async {
      final coordinator = ClientActionCoordinator(
        calendarRepository: _HangingCalendarRepo(),
        clientToolTimeout: const Duration(milliseconds: 40),
      );
      const event = ActionRequiredEvent(
        eventId: 3,
        runId: 'run_t',
        actionId: 'act_t',
        kind: ActionRequiredKind.clientTool,
        riskLevel: 'read_only',
        tool: 'get_calendar_free_slots',
        idempotencyKey: 'idem_t',
        summary: '反查空闲',
        args: {'start_date': '2026-12-11', 'end_date': '2026-12-11'},
      );

      final outcome = await coordinator.executeReadOnlyTool(event);
      expect(outcome.status, 'timeout');
      expect(outcome.result.containsKey('title'), isFalse);
    });
  });
}
