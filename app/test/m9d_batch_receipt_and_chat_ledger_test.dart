import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pocket_pilot/models/chat_event.dart';
import 'package:pocket_pilot/models/ledger_entry.dart';
import 'package:pocket_pilot/models/shot_memory.dart';
import 'package:pocket_pilot/pages/ledger_page.dart';
import 'package:pocket_pilot/pages/shots_vault_page.dart';
import 'package:pocket_pilot/providers/calendar_provider.dart';
import 'package:pocket_pilot/providers/chat_provider.dart';
import 'package:pocket_pilot/providers/ledger_provider.dart';
import 'package:pocket_pilot/providers/memory_provider.dart';
import 'package:pocket_pilot/providers/notes_provider.dart';
import 'package:pocket_pilot/providers/reminder_provider.dart';
import 'package:pocket_pilot/providers/shots_provider.dart';
import 'package:pocket_pilot/services/calendar_repository.dart';
import 'package:pocket_pilot/services/chat_engine.dart';
import 'package:pocket_pilot/services/hybrid_router.dart';
import 'package:pocket_pilot/services/ocr_repository.dart';
import 'package:pocket_pilot/services/receipt_ocr_parser.dart';
import 'package:pocket_pilot/services/reminder_repository.dart';
import 'package:pocket_pilot/services/shot_classifier_service.dart';
import 'package:pocket_pilot/storage/local_ledger_store.dart';
import 'package:pocket_pilot/storage/local_memory_store.dart';
import 'package:pocket_pilot/storage/local_notes_store.dart';
import 'package:pocket_pilot/storage/local_shots_store.dart';
import 'package:pocket_pilot/theme/app_theme.dart';

class _FakeMultiBillOcrRepository implements OcrRepository {
  @override
  Future<OcrResult> pickAndRecognizeText({
    List<String> languages = const ['zh-Hans', 'en-US'],
  }) async {
    return const OcrResult(
      cancelled: false,
      text: '''
账单
月支出 ¥128.50 收入 ¥500.00
美团外卖-麻辣烫
-28.50
今天 12:30
滴滴出行
-19.00
今天 09:15
公司报销到账
+500.00
昨天 18:00
''',
      lineCount: 11,
      confidence: 0.95,
    );
  }

  @override
  Future<ScreenshotBatchResult> fetchRecentScreenshots({
    int limit = 15,
    DateTime? since,
  }) async {
    return const ScreenshotBatchResult(granted: true, items: []);
  }

  @override
  Future<List<OcrResult>> pickMultipleAndRecognizeText({
    int maxCount = 5,
    List<String> languages = const ['zh-Hans', 'zh-Hant', 'en-US'],
  }) async => const [];

  @override
  Future<OcrResult> capturePhotoAndRecognizeText({
    List<String> languages = const ['zh-Hans', 'zh-Hant', 'en-US'],
  }) async => const OcrResult(cancelled: true, text: '');
}

class _RejectCallChatEngine implements ChatEngine {
  bool called = false;

  @override
  ChatStreamHandle sendMessage({
    required String userId,
    required String threadId,
    required String message,
    List<String> memoryContext = const [],
  }) {
    called = true;
    return ChatStreamHandle(
      stream: const Stream<SseEvent>.empty(),
      cancel: () async {},
    );
  }
}

void main() {
  group('M9d Batch Bill Screenshot & Chat Quick Ledger', () {
    test('parseBatch extracts multiple transactions and skips summary row', () async {
      final parser = ReceiptOcrParser();
      const ocrText = '''
全部账单
总支出 ¥82.50 总收入 ¥500.00
瑞幸咖啡
-18.00
12-10 08:40
盒马鲜生买菜
-64.50
12-10 17:20
公司报销退款
+500.00
12-09 16:00
''';
      final items = await parser.parseBatch(
        ocrText,
        now: DateTime(2026, 12, 10, 18, 0),
      );
      expect(items.length, 3);

      expect(items[0].merchant, '瑞幸咖啡');
      expect(items[0].amount, 18.0);
      expect(items[0].type, LedgerEntryType.expense);
      expect(items[0].category, '餐饮');

      expect(items[1].merchant, '盒马鲜生买菜');
      expect(items[1].amount, 64.5);
      expect(items[1].type, LedgerEntryType.expense);
      expect(items[1].category, '餐饮');

      expect(items[2].merchant, '公司报销退款');
      expect(items[2].amount, 500.0);
      expect(items[2].type, LedgerEntryType.income);
      expect(items[2].category, '报销');
    });

    test('tryParseNaturalLedger parses expense sentence and skips questions', () {
      final parser = ReceiptOcrParser();
      final hit = parser.tryParseNaturalLedger(
        '今天花了20块钱买菜',
        now: DateTime(2026, 12, 10, 20, 0),
      );
      expect(hit, isNotNull);
      expect(hit!.type, LedgerEntryType.expense);
      expect(hit.amount, 20.0);
      expect(hit.merchant, '买菜');
      expect(hit.category, '餐饮');

      final question = parser.tryParseNaturalLedger('今天买菜花了多少钱？');
      expect(question, isNull);
    });

    test('tryParseNaturalLedgers splits multi-expense sentence accurately and skips mixed intents', () {
      final parser = ReceiptOcrParser();
      final items = parser.tryParseNaturalLedgers(
        '今天吃饭花了120然后买苹果花了20',
        now: DateTime(2026, 12, 18, 20, 10),
      );
      expect(items, hasLength(2));
      expect(items[0].merchant, '吃饭');
      expect(items[0].amount, 120.0);
      expect(items[0].category, '餐饮');
      expect(items[1].merchant, '买苹果');
      expect(items[1].amount, 20.0);

      // 单笔入口对多笔句必须返回 null，绝不静默吞掉第二笔
      expect(
        parser.tryParseNaturalLedger('今天吃饭花了120然后买苹果花了20'),
        isNull,
      );

      // 混合“记账 + 提醒”交给多意图拆解管线，不被纯记账快路径误吞
      expect(
        parser.tryParseNaturalLedgers('今天吃饭花了120，明天7点提醒我改简历'),
        isEmpty,
      );
    });

    testWidgets('LedgerPage batch scan sheet lets user uncheck one and save others', (
      tester,
    ) async {
      final store = InMemoryLedgerStore();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            localLedgerRepositoryProvider.overrideWithValue(store),
            ocrRepositoryProvider.overrideWithValue(
              _FakeMultiBillOcrRepository(),
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const LedgerPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('scan_receipt_btn')));
      await tester.pumpAndSettle();

      expect(find.text('识别到多条账单记录'), findsOneWidget);
      expect(find.text('美团外卖-麻辣烫'), findsOneWidget);
      expect(find.text('滴滴出行'), findsOneWidget);
      expect(find.text('公司报销到账'), findsOneWidget);

      // 取消勾选第二条（滴滴出行）
      final checkboxes = find.byType(Checkbox);
      expect(checkboxes, findsNWidgets(3));
      await tester.tap(checkboxes.at(1));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('batch_confirm_save_btn')));
      await tester.pumpAndSettle();

      final saved = await store.listEntries();
      expect(saved.length, 2);
      expect(saved.any((e) => e.merchant == '美团外卖-麻辣烫'), isTrue);
      expect(saved.any((e) => e.merchant == '公司报销到账'), isTrue);
      expect(saved.any((e) => e.merchant == '滴滴出行'), isFalse);
    });

    test('ChatNotifier records natural expense directly to ledger, not private notes', () async {
      final ledgerStore = InMemoryLedgerStore();
      final notesStore = InMemoryNotesStore();
      final memoryStore = InMemoryMemoryStore();
      final fakeEngine = _RejectCallChatEngine();

      final container = ProviderContainer(
        overrides: [
          localLedgerRepositoryProvider.overrideWithValue(ledgerStore),
          notesRepositoryProvider.overrideWithValue(notesStore),
          memoryRepositoryProvider.overrideWithValue(memoryStore),
          calendarRepositoryProvider.overrideWithValue(
            InMemoryCalendarRepository(),
          ),
          reminderRepositoryProvider.overrideWithValue(
            InMemoryReminderRepository(),
          ),
          chatEngineProvider.overrideWithValue(fakeEngine),
        ],
      );
      addTearDown(container.dispose);

      await container.read(ledgerProvider.notifier).load();
      await container.read(chatProvider.notifier).sendMessage('今天花了20块钱买菜');

      expect(fakeEngine.called, isFalse);

      final notes = await notesStore.listNotes();
      expect(notes, isEmpty);

      final messages = container.read(chatProvider).messages;
      final assistantMsg = messages.last;
      expect(assistantMsg.noteDraft, isNull);
      final bundle = assistantMsg.unifiedDraftBundle;
      expect(bundle, isNotNull);
      expect(bundle!.drafts, hasLength(1));
      expect(bundle.drafts.first.amount, 20.0);
      expect(bundle.drafts.first.title, '买菜');
      expect(bundle.drafts.first.category, '餐饮');

      // 用户点击草稿卡确认后真正入账
      await container
          .read(chatProvider.notifier)
          .commitUnifiedDrafts(assistantMsg.id, bundle.drafts);

      final entries = await ledgerStore.listEntries();
      expect(entries.length, 1);
      expect(entries.first.amount, 20.0);
      expect(entries.first.merchant, '买菜');
      expect(entries.first.category, '餐饮');
    });

    test('HybridRouter routes travel + budget advice query to cloud', () {
      const router = HybridRouter();
      final decision = router.route(
        '我明天要去旅游给一些资金方面的建议',
        isOffline: false,
        localModelReady: true,
      );
      expect(decision.target, RouteTarget.cloud);
      expect(decision.ruleLayer, 'L2-complexity');
    });

    test('ShotClassifierService classifies car warranty & subscription and detects quick actions', () {
      const classifier = ShotClassifierService();
      final carCls = classifier.classify('汉EV 您的爱车即将出保，请及时续保');
      expect(carCls.category, ShotCategory.voucher);

      final subCls = classifier.classify('Google One 升级即可享更多访问权限，可随时取消订阅');
      expect(subCls.category, ShotCategory.voucher);

      final shot = ShotMemory(
        id: 1,
        ocrText: 'Google One 可随时取消订阅',
        summary: 'Google One',
        category: ShotCategory.voucher,
        capturedAt: DateTime(2026, 12, 10),
      );
      expect(
        ShotClassifierService.detectQuickAction(shot),
        ShotQuickAction.createReminder,
      );
    });

    testWidgets('ShotsVaultPage renders insights banner and quick reminder button', (
      tester,
    ) async {
      final shotsStore = InMemoryShotsStore();
      await shotsStore.upsertShot(
        ShotMemory(
          ocrText: '您的爱车汉EV即将出保，请预约检查',
          summary: '汉EV 即将出保',
          category: ShotCategory.voucher,
          capturedAt: DateTime(2026, 12, 10, 10, 0),
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            localShotsRepositoryProvider.overrideWithValue(shotsStore),
            localLedgerRepositoryProvider.overrideWithValue(
              InMemoryLedgerStore(),
            ),
            reminderRepositoryProvider.overrideWithValue(
              InMemoryReminderRepository(),
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: ShotsVaultPage(
              onAskAssistantWithShot: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('shots_insights_banner')), findsOneWidget);
      expect(find.textContaining('1 条到期/订阅可设提醒'), findsOneWidget);
      expect(find.text('设为提醒'), findsOneWidget);
      expect(find.text('问助手'), findsOneWidget);

      await tester.tap(find.text('设为提醒'));
      await tester.pumpAndSettle();

      expect(find.textContaining('已加入系统提醒事项'), findsOneWidget);
    });
  });
}
