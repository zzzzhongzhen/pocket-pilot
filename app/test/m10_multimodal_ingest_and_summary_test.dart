import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pocket_pilot/models/shot_memory.dart';
import 'package:pocket_pilot/models/unified_action_draft.dart';
import 'package:pocket_pilot/pages/home_chat_page.dart';
import 'package:pocket_pilot/pages/shots_vault_page.dart';
import 'package:pocket_pilot/providers/calendar_provider.dart';
import 'package:pocket_pilot/providers/chat_provider.dart';
import 'package:pocket_pilot/providers/ledger_provider.dart';
import 'package:pocket_pilot/providers/memory_provider.dart';
import 'package:pocket_pilot/providers/notes_provider.dart';
import 'package:pocket_pilot/providers/reminder_provider.dart';
import 'package:pocket_pilot/providers/shots_provider.dart';
import 'package:pocket_pilot/services/calendar_repository.dart';
import 'package:pocket_pilot/services/ingest_analyzer_client.dart';
import 'package:pocket_pilot/services/ocr_repository.dart';
import 'package:pocket_pilot/services/reminder_repository.dart';
import 'package:pocket_pilot/storage/local_ledger_store.dart';
import 'package:pocket_pilot/storage/local_memory_store.dart';
import 'package:pocket_pilot/storage/local_notes_store.dart';
import 'package:pocket_pilot/storage/local_shots_store.dart';
import 'package:pocket_pilot/theme/app_theme.dart';

class _FakeIngestAnalyzerClient implements IngestAnalyzerClient {
  List<String> lastTexts = const [];

  @override
  Future<IngestAnalysisBundle> analyze({
    required List<String> texts,
    String userPrompt = '',
    bool forceLocalOnly = false,
    DateTime? now,
  }) async {
    lastTexts = texts;
    return IngestAnalysisBundle(
      relation: texts.length > 1
          ? IngestRelation.merged
          : IngestRelation.single,
      relationReason: texts.length > 1
          ? '两张截图为同一差旅行程，已自动合并并拆解四类草稿'
          : '已识别为可执行草稿，请编辑确认后保存',
      summary: '已识别 ${texts.length} 份输入，生成 4 类可编辑草稿',
      drafts: [
        const UnifiedActionDraft(
          id: 'd_ledger',
          kind: UnifiedActionKind.ledger,
          title: '高铁+酒店消费',
          amount: 500.0,
          category: '旅行',
        ),
        UnifiedActionDraft(
          id: 'd_cal',
          kind: UnifiedActionKind.calendar,
          title: '杭州出差行程',
          startTime: DateTime(2026, 12, 19, 9, 0),
          endTime: DateTime(2026, 12, 19, 18, 0),
          location: '杭州东站',
        ),
        UnifiedActionDraft(
          id: 'd_rem',
          kind: UnifiedActionKind.reminder,
          title: '带好身份证与充电器',
          startTime: DateTime(2026, 12, 18, 20, 0),
        ),
        const UnifiedActionDraft(
          id: 'd_note',
          kind: UnifiedActionKind.note,
          title: '酒店入住订单号',
          notes: '订单号 H20261219',
        ),
      ],
    );
  }

  @override
  Future<ShotsSummaryResult> summarizeShots({
    required String query,
    required List<ShotMemory> shots,
    bool forceLocalOnly = false,
  }) async {
    return const ShotsSummaryResult(
      answer: '汉EV 即将出保需预约续保 [截图#1]，Google One 订阅每月自动扣费 ¥148 [截图#2]。',
      highlights: [
        '车险维保：汉EV 即将出保 [截图#1]',
        '订阅管理：Google One ¥148/月 [截图#2]',
      ],
    );
  }
}

void main() {
  group('M10 Multimodal Ingest, Unified Drafts & Shots Summarize', () {
    testWidgets('HomeChatPage plus menu multi-image preview -> merged analysis -> edit & commit 4 kinds', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390 * 2, 1100 * 2);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      final ledgerStore = InMemoryLedgerStore();
      final calRepo = InMemoryCalendarRepository();
      final remRepo = InMemoryReminderRepository();
      final notesStore = InMemoryNotesStore();
      final fakeClient = _FakeIngestAnalyzerClient();
      final fakeOcr = FakeOcrRepository(
        nextResult: const OcrResult(
          cancelled: false,
          text: '单图小票 ¥38',
          imagePath: '/tmp/fake_single.jpg',
        ),
        nextMultipleResults: const [
          OcrResult(
            cancelled: false,
            text: '高铁票 12-19 09:00 上海虹桥-杭州东 ¥73',
            imagePath: '/tmp/fake_ticket.jpg',
          ),
          OcrResult(
            cancelled: false,
            text: '亚朵酒店 12-19 入住 订单号H20261219 实付¥427',
            imagePath: '/tmp/fake_hotel.jpg',
          ),
        ],
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ocrRepositoryProvider.overrideWithValue(fakeOcr),
            ingestAnalyzerClientProvider.overrideWithValue(fakeClient),
            localLedgerRepositoryProvider.overrideWithValue(ledgerStore),
            calendarRepositoryProvider.overrideWithValue(calRepo),
            reminderRepositoryProvider.overrideWithValue(remRepo),
            notesRepositoryProvider.overrideWithValue(notesStore),
            memoryRepositoryProvider.overrideWithValue(InMemoryMemoryStore()),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const HomeChatPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. 点击 + 号 -> 选择相册多图
      await tester.tap(find.byKey(const Key('composer_plus_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('plus_menu_gallery')));
      await tester.pumpAndSettle();

      // 确认先展示横向多图预览条
      expect(find.byKey(const Key('composer_attachment_preview')), findsOneWidget);
      expect(find.text('图片 1'), findsOneWidget);
      expect(find.text('图片 2'), findsOneWidget);

      // 点击发送 -> 触发多图关联分析，同时图片显示在对话列表的用户气泡中
      await tester.tap(find.text('发送'));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('message_image_gallery')), findsOneWidget);
      expect(fakeClient.lastTexts.length, 2);
      expect(find.text('多图关联合并'), findsOneWidget);
      expect(find.byKey(const Key('unified_draft_commit_btn')), findsOneWidget);

      // 2. 现场编辑第一条记账金额从 500 改为 600 并点击确认添加
      await tester.enterText(
        find.byKey(const Key('unified_draft_amount_0')),
        '600.00',
      );
      await tester.ensureVisible(
        find.byKey(const Key('unified_draft_commit_btn')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('unified_draft_commit_btn')));
      await tester.pumpAndSettle();

      // 3. 验证四类目标全部落库
      final entries = await ledgerStore.listEntries();
      expect(entries.length, 1);
      expect(entries.first.amount, 600.0);

      final events = await calRepo.listEvents(
        start: DateTime(2026, 12, 1),
        end: DateTime(2026, 12, 31),
      );
      expect(events.any((e) => e.title == '杭州出差行程'), isTrue);

      final rems = await remRepo.listReminders();
      expect(rems.any((r) => r.title == '带好身份证与充电器'), isTrue);

      final notes = await notesStore.listNotes();
      expect(notes.any((n) => n.content.contains('H20261219')), isTrue);
    });

    testWidgets('HomeChatPage plus menu camera capture sends immediately to AI', (
      tester,
    ) async {
      final fakeClient = _FakeIngestAnalyzerClient();
      final fakeOcr = FakeOcrRepository(
        nextResult: const OcrResult(
          cancelled: false,
          text: '星巴克咖啡 实付 ¥38.00',
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ocrRepositoryProvider.overrideWithValue(fakeOcr),
            ingestAnalyzerClientProvider.overrideWithValue(fakeClient),
            localLedgerRepositoryProvider.overrideWithValue(InMemoryLedgerStore()),
            calendarRepositoryProvider.overrideWithValue(
              InMemoryCalendarRepository(),
            ),
            reminderRepositoryProvider.overrideWithValue(
              InMemoryReminderRepository(),
            ),
            notesRepositoryProvider.overrideWithValue(InMemoryNotesStore()),
            memoryRepositoryProvider.overrideWithValue(InMemoryMemoryStore()),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const HomeChatPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('composer_plus_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('plus_menu_camera')));
      await tester.pumpAndSettle();

      // 拍照确认后直接触发语义理解并展示可编辑草稿卡，无需再点发送
      expect(fakeClient.lastTexts, ['星巴克咖啡 实付 ¥38.00']);
      expect(find.byKey(const Key('unified_draft_commit_btn')), findsOneWidget);
    });

    testWidgets('ShotsVaultPage AI summarize aggregates messy screenshots with citations', (
      tester,
    ) async {
      final shotsStore = InMemoryShotsStore();
      await shotsStore.upsertShot(
        ShotMemory(
          ocrText: '您的爱车汉EV即将出保，请预约续保',
          summary: '汉EV 即将出保',
          category: ShotCategory.voucher,
          capturedAt: DateTime(2026, 12, 10),
        ),
      );
      await shotsStore.upsertShot(
        ShotMemory(
          ocrText: 'Google One 会员续费 ¥148',
          summary: 'Google One 订阅',
          category: ShotCategory.voucher,
          capturedAt: DateTime(2026, 12, 11),
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            localShotsRepositoryProvider.overrideWithValue(shotsStore),
            ingestAnalyzerClientProvider.overrideWithValue(
              _FakeIngestAnalyzerClient(),
            ),
            localLedgerRepositoryProvider.overrideWithValue(InMemoryLedgerStore()),
            reminderRepositoryProvider.overrideWithValue(
              InMemoryReminderRepository(),
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const ShotsVaultPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('shots_ai_summarize_btn')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('shots_summary_card')), findsOneWidget);
      expect(find.text('跨截图 AI 归纳结论'), findsOneWidget);
      expect(find.textContaining('[截图#1]'), findsWidgets);
    });
  });
}
