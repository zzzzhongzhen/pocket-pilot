import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pocket_pilot/models/chat_event.dart';
import 'package:pocket_pilot/models/financial_profile.dart';
import 'package:pocket_pilot/models/ledger_entry.dart';
import 'package:pocket_pilot/models/shot_memory.dart';
import 'package:pocket_pilot/pages/main_shell_page.dart';
import 'package:pocket_pilot/providers/ledger_provider.dart';
import 'package:pocket_pilot/providers/memory_provider.dart';
import 'package:pocket_pilot/providers/notes_provider.dart';
import 'package:pocket_pilot/providers/shots_provider.dart';
import 'package:pocket_pilot/services/calendar_repository.dart';
import 'package:pocket_pilot/services/client_action_coordinator.dart';
import 'package:pocket_pilot/services/demo_scenario_seeder.dart';
import 'package:pocket_pilot/storage/local_ledger_store.dart';
import 'package:pocket_pilot/storage/local_memory_store.dart';
import 'package:pocket_pilot/storage/local_notes_store.dart';
import 'package:pocket_pilot/storage/local_shots_store.dart';
import 'package:pocket_pilot/theme/app_theme.dart';
import 'package:pocket_pilot/widgets/budget_action_plan_card.dart';

void main() {
  group('M9c MainShellPage 3-Tab & Google White Theme', () {
    testWidgets('uses pure white Google theme and switches across 3 tabs', (
      tester,
    ) async {
      final theme = AppTheme.light();
      expect(theme.scaffoldBackgroundColor, Colors.white);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            localLedgerRepositoryProvider.overrideWithValue(
              InMemoryLedgerStore(),
            ),
            localShotsRepositoryProvider.overrideWithValue(
              InMemoryShotsStore(),
            ),
            notesRepositoryProvider.overrideWithValue(InMemoryNotesStore()),
            memoryRepositoryProvider.overrideWithValue(InMemoryMemoryStore()),
          ],
          child: MaterialApp(
            theme: theme,
            home: const MainShellPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('助手'), findsOneWidget);
      expect(find.text('记忆库'), findsOneWidget);
      expect(find.text('清单'), findsOneWidget);

      await tester.tap(find.text('记忆库'));
      await tester.pumpAndSettle();
      expect(find.text('同步 iOS 截屏相册'), findsOneWidget);

      await tester.tap(find.text('清单'));
      await tester.pumpAndSettle();
      expect(find.text('拍小票 / 截图记账'), findsOneWidget);
    });
  });

  group('M9c ClientActionCoordinator & BudgetActionPlanCard', () {
    test('redacts raw savings, merchant names, and addresses before cloud upload', () async {
      final ledger = InMemoryLedgerStore(
        initialProfile: FinancialProfile.defaults().copyWith(
          monthlyBudget: 6000.0,
          availableSavings: 88888.0,
        ),
      );
      await ledger.addEntry(
        LedgerEntry(
          type: LedgerEntryType.expense,
          amount: 1200.0,
          merchant: '私密诊所VIP',
          address: '静安区私密门牌100号',
          category: '医疗',
          occurredAt: DateTime.now(),
          createdAt: DateTime.now(),
        ),
      );
      final shots = InMemoryShotsStore();
      await shots.upsertShot(
        ShotMemory(
          ocrText: '小红书杭州攻略 13812345678',
          summary: '杭州两日游攻略 13812345678',
          category: ShotCategory.guide,
          capturedAt: DateTime.now(),
        ),
      );

      final coordinator = ClientActionCoordinator(
        calendarRepository: MethodChannelCalendarRepository(),
        ledgerRepository: ledger,
        shotsRepository: shots,
      );

      final outcome = await coordinator.executeReadOnlyTool(
        const ActionRequiredEvent(
          eventId: 1,
          runId: 'r1',
          actionId: 'a1',
          idempotencyKey: 'k1',
          kind: ActionRequiredKind.clientTool,
          riskLevel: 'read_only',
          tool: 'get_sanitized_financial_and_shots_context',
          args: {'topic': '周末出行'},
          summary: '采集脱敏预算',
        ),
      );

      expect(outcome.status, 'ok');
      expect(outcome.result['remaining_budget_cny'], 4800.0);
      final encoded = outcome.result.toString();
      expect(encoded.contains('88888'), isFalse);
      expect(encoded.contains('私密诊所VIP'), isFalse);
      expect(encoded.contains('静安区私密门牌100号'), isFalse);
      expect(encoded.contains('13812345678'), isFalse);
      expect(encoded.contains('[PHONE]'), isTrue);
    });

    testWidgets('BudgetActionPlanCard renders verify badges and returns selected actions on approve', (
      tester,
    ) async {
      Set<String>? approvedIds;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: BudgetActionPlanCard(
              args: const {
                'title': '杭州轻预算两日游',
                'total_cost': 980.0,
                'remaining_after': 540.0,
                'items': [
                  {'name': '高铁往返', 'category': '交通', 'cost': 146.0},
                  {'name': '西湖民宿', 'category': '旅行', 'cost': 480.0},
                ],
                'actions': [
                  {
                    'action_id': 'act_budget_1',
                    'kind': 'reserve_budget',
                    'title': '预留杭州出行预算 ¥980',
                  },
                ],
                'alternative_tip': '用民宿替代五星酒店省 ¥1,120',
                'verify_report': {
                  'passed': true,
                  'badges': ['分项加总一致 (¥980)', '预算不超支 (余 ¥540)'],
                },
              },
              onApprove: (ids) => approvedIds = ids,
              onReject: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('杭州轻预算两日游'), findsOneWidget);
      expect(find.textContaining('分项加总一致'), findsOneWidget);
      expect(find.textContaining('预算不超支'), findsOneWidget);

      await tester.tap(find.byKey(const Key('budget_plan_approve_btn')));
      await tester.pumpAndSettle();
      expect(approvedIds, contains('act_budget_1'));
    });
  });

  group('M9c DemoScenarioSeeder', () {
    test('seeds and clears demo ledger entries, shots, memories, and notes idempotently', () async {
      final ledger = InMemoryLedgerStore();
      final shots = InMemoryShotsStore();
      final memories = InMemoryMemoryStore();
      final notes = InMemoryNotesStore();

      final s1 = await DemoScenarioSeeder.seed(
        ledgerRepository: ledger,
        shotsRepository: shots,
        memoryRepository: memories,
        notesRepository: notes,
      );
      expect(s1.ledgerEntriesAffected, 5);
      expect(s1.shotsAffected, 4);
      expect(s1.memoriesAffected, 2);
      expect(s1.notesAffected, 1);

      await DemoScenarioSeeder.seed(
        ledgerRepository: ledger,
        shotsRepository: shots,
        memoryRepository: memories,
        notesRepository: notes,
      );
      expect((await ledger.listEntries()).length, 5);
      expect((await shots.listShots()).length, 4);

      await DemoScenarioSeeder.clear(
        ledgerRepository: ledger,
        shotsRepository: shots,
        memoryRepository: memories,
        notesRepository: notes,
      );
      expect(await ledger.listEntries(), isEmpty);
      expect(await shots.listShots(), isEmpty);
    });
  });
}
