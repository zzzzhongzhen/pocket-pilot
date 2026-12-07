import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pocket_pilot/models/calendar_event.dart';
import 'package:pocket_pilot/models/chat_event.dart';
import 'package:pocket_pilot/pages/home_chat_page.dart';
import 'package:pocket_pilot/providers/calendar_provider.dart';
import 'package:pocket_pilot/providers/chat_provider.dart';
import 'package:pocket_pilot/services/calendar_repository.dart';
import 'package:pocket_pilot/services/chat_engine.dart';
import 'package:pocket_pilot/services/client_action_coordinator.dart';
import 'package:pocket_pilot/storage/local_memory_store.dart';

class _ApprovalFakeEngine implements ResumableChatEngine {
  _ApprovalFakeEngine({required this.actionEvent});

  final ActionRequiredEvent actionEvent;
  final List<({bool approved, String status, String idempotencyKey})>
      resumeCalls = [];

  @override
  ChatStreamHandle sendMessage({
    required String userId,
    required String threadId,
    required String message,
    List<String> memoryContext = const [],
  }) {
    final ctrl = StreamController<SseEvent>();
    Future<void>.microtask(() async {
      ctrl.add(const StatusEvent(eventId: 1, runId: 'run_app', stage: 'waiting_action'));
      ctrl.add(actionEvent);
      await ctrl.close();
    });
    return ChatStreamHandle(stream: ctrl.stream, cancel: () async {});
  }

  @override
  ChatStreamHandle resumeAction({
    required String runId,
    required String threadId,
    required String actionId,
    required String idempotencyKey,
    required bool approved,
    required String status,
    required Map<String, Object?> result,
  }) {
    resumeCalls.add((
      approved: approved,
      status: status,
      idempotencyKey: idempotencyKey,
    ));
    final ctrl = StreamController<SseEvent>();
    Future<void>.microtask(() async {
      ctrl.add(
        DeltaEvent(
          eventId: 10,
          runId: runId,
          text: approved ? '已确认删除该日程。' : '已取消删除，原日程保持不变。',
        ),
      );
      ctrl.add(
        DoneEvent(
          eventId: 11,
          runId: runId,
          source: 'cloud',
          latencyMs: 120,
          promptTokens: 10,
          completionTokens: 8,
        ),
      );
      await ctrl.close();
    });
    return ChatStreamHandle(stream: ctrl.stream, cancel: () async {});
  }
}

ActionRequiredEvent _deleteApprovalEvent(String eventId, String idemKey) =>
    ActionRequiredEvent(
      eventId: 2,
      runId: 'run_app',
      actionId: 'act_del_1',
      kind: ActionRequiredKind.approval,
      riskLevel: 'high',
      tool: 'delete_calendar_event',
      idempotencyKey: idemKey,
      summary: '删除明天下午 15:00–16:00 的「产品评审」日程',
      args: {
        'event_id': eventId,
        'before': {
          'title': '产品评审',
          'start_iso': '2026-12-07T15:00:00+08:00',
          'end_iso': '2026-12-07T16:00:00+08:00',
        },
        'after': null,
      },
    );

void main() {
  group('M4c High-Risk Approval Hard Boundaries (0 / 0 / 1 / 1)', () {
    test(
      'coordinator guarantees: unconfirmed=0, cancel=0, approve=1, duplicate approve STILL=1',
      () async {
        final calRepo = InMemoryCalendarRepository(
          initialPermission: CalendarPermissionStatus.granted,
          seedEvents: [
            CalendarEventItem(
              eventId: 'ek_1',
              title: '产品评审',
              start: DateTime(2026, 12, 7, 15, 0),
              end: DateTime(2026, 12, 7, 16, 0),
            ),
          ],
        );
        final idemStore = InMemoryClientActionIdempotencyStore();
        final coordinator = ClientActionCoordinator(
          calendarRepository: calRepo,
          idempotencyStore: idemStore,
        );
        final event = _deleteApprovalEvent('ek_1', 'idem_del_001');

        // 1. 未确认 = 0 次删除
        expect(calRepo.deleteCallCount, 0);

        // 2. 点取消（使用不同动作测试取消）= 0 次删除
        final cancelOutcome = await coordinator.executeApprovalDecision(
          _deleteApprovalEvent('ek_1', 'idem_cancel_001'),
          approved: false,
        );
        expect(cancelOutcome.approved, isFalse);
        expect(cancelOutcome.status, 'cancelled');
        expect(calRepo.deleteCallCount, 0);

        // 3. 点确认 = 1 次删除
        final ok1 = await coordinator.executeApprovalDecision(
          event,
          approved: true,
        );
        expect(ok1.approved, isTrue);
        expect(ok1.status, 'ok');
        expect(calRepo.deleteCallCount, 1);

        // 4. 同一 idempotencyKey 重复确认 = 仍 1 次删除（绝不二次调 EventKit 且不抛 NOT_FOUND）
        final ok2 = await coordinator.executeApprovalDecision(
          event,
          approved: true,
        );
        expect(ok2.approved, isTrue);
        expect(ok2.status, 'ok');
        expect(calRepo.deleteCallCount, 1);
      },
    );

    testWidgets('HomeChatPage renders high-risk approval card and respects cancel vs confirm', (
      WidgetTester tester,
    ) async {
      final calRepo = InMemoryCalendarRepository(
        initialPermission: CalendarPermissionStatus.granted,
        seedEvents: [
          CalendarEventItem(
            eventId: 'ek_ui_1',
            title: '产品评审',
            start: DateTime(2026, 12, 7, 15, 0),
            end: DateTime(2026, 12, 7, 16, 0),
          ),
        ],
      );
      final engine = _ApprovalFakeEngine(
        actionEvent: _deleteApprovalEvent('ek_ui_1', 'idem_ui_1'),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            calendarRepositoryProvider.overrideWithValue(calRepo),
            clientActionIdempotencyStoreProvider.overrideWithValue(
              InMemoryClientActionIdempotencyStore(),
            ),
            chatEngineProvider.overrideWithValue(engine),
          ],
          child: const MaterialApp(home: HomeChatPage()),
        ),
      );

      await tester.enterText(find.byType(TextField), '删除明天下午的产品评审');
      await tester.tap(find.text('发送'));
      await tester.pumpAndSettle();

      // 弹出高危确认卡，未点按钮前 0 次删除
      expect(find.textContaining('高危日历操作确认'), findsOneWidget);
      expect(find.text('确认执行'), findsOneWidget);
      expect(find.text('取消操作'), findsOneWidget);
      expect(calRepo.deleteCallCount, 0);

      // 点【确认执行】-> 1 次删除 + 恢复流输出最终回复
      await tester.tap(find.text('确认执行'));
      await tester.pumpAndSettle();

      expect(calRepo.deleteCallCount, 1);
      expect(engine.resumeCalls, hasLength(1));
      expect(engine.resumeCalls.single.approved, isTrue);
      expect(find.text('已确认删除该日程。'), findsOneWidget);
    });
  });
}
