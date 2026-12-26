import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pocket_pilot/models/chat_event.dart';
import 'package:pocket_pilot/models/local_model_info.dart';
import 'package:pocket_pilot/models/unified_action_draft.dart';
import 'package:pocket_pilot/providers/calendar_provider.dart';
import 'package:pocket_pilot/providers/chat_provider.dart';
import 'package:pocket_pilot/providers/ledger_provider.dart';
import 'package:pocket_pilot/providers/memory_provider.dart';
import 'package:pocket_pilot/providers/notes_provider.dart';
import 'package:pocket_pilot/providers/reminder_provider.dart';
import 'package:pocket_pilot/providers/settings_provider.dart';
import 'package:pocket_pilot/services/calendar_repository.dart';
import 'package:pocket_pilot/services/chat_engine.dart';
import 'package:pocket_pilot/services/ingest_analyzer_client.dart';
import 'package:pocket_pilot/services/local_intent_extractor.dart';
import 'package:pocket_pilot/services/local_llm_bridge.dart';
import 'package:pocket_pilot/services/reminder_repository.dart';
import 'package:pocket_pilot/storage/local_ledger_store.dart';
import 'package:pocket_pilot/storage/local_memory_store.dart';
import 'package:pocket_pilot/storage/local_notes_store.dart';

class _FakeGbnfBridge implements LocalLlmBridge {
  _FakeGbnfBridge({this.responsePayload});

  final String? responsePayload;
  final _ctrl = StreamController<NativeLlmEvent>.broadcast();
  String? lastGrammar;
  String? lastPrompt;
  int generationCount = 0;

  @override
  Stream<NativeLlmEvent> get events => _ctrl.stream;

  @override
  Future<void> loadModel({
    required String modelPath,
    int nCtx = 2048,
    int nThreads = 4,
  }) async {}

  @override
  Future<void> unloadModel() async {}

  @override
  Future<void> loadEmbeddingModel({
    required String modelPath,
    int nCtx = 512,
    int nThreads = 4,
  }) async {}

  @override
  Future<void> unloadEmbeddingModel() async {}

  @override
  Future<Float32List?> embedText(String text) async => null;

  @override
  Future<void> stopGeneration({required String runId}) async {}

  @override
  Future<void> startGeneration({
    required String runId,
    required String prompt,
    int maxTokens = 512,
    double temperature = 0.45,
    double topP = 0.90,
    int topK = 40,
    double minP = 0.05,
    double repeatPenalty = 1.12,
    String? grammar,
  }) async {
    generationCount += 1;
    lastPrompt = prompt;
    lastGrammar = grammar;
    final payload =
        responsePayload ??
        (grammar == LocalIntentExtractor.draftsGbnfGrammar
            ? '{"mode":"drafts","drafts":[{"kind":"reminder","title":"完成简历改写","amount":0,"ledger_type":"expense","category":"其他","time":"明天 07:00","location":""}]}'
            : '{"intent":"add_reminder","title":"完成简历改写","time":"明天 07:00","amount":0,"category":"其他"}');
    Future<void>.microtask(() {
      _ctrl.add(NativeLlmEvent(type: 'delta', runId: runId, text: payload));
      _ctrl.add(NativeLlmEvent(type: 'done', runId: runId));
    });
  }
}

class _FixedSettingsNotifier extends SettingsNotifier {
  _FixedSettingsNotifier(this._initial);
  final SettingsState _initial;

  @override
  SettingsState build() => _initial;
}

class _RejectChatEngine implements ChatEngine {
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
  group('M9f Local GBNF Grammar Intent Extraction', () {
    test('LocalIntentExtractor passes GBNF grammar and parses add_reminder JSON', () async {
      final bridge = _FakeGbnfBridge();
      final extractor = LocalIntentExtractor(bridge);
      final now = DateTime(2026, 12, 12, 10, 0);

      final res = await extractor.extract('明天7点前必须完成简历改写', now: now);
      expect(bridge.lastGrammar, LocalIntentExtractor.intentGbnfGrammar);
      expect(res, isNotNull);
      expect(res!.intent, LocalExtractedIntentKind.addReminder);
      expect(res.title, '完成简历改写');
      expect(res.dueDate, DateTime(2026, 12, 13, 7, 0));
    });

    test('ChatNotifier executes add_reminder from GBNF without falling back to chat echo', () async {
      final bridge = _FakeGbnfBridge();
      final reminderRepo = InMemoryReminderRepository();
      final rejectEngine = _RejectChatEngine();

      final activeModel = const LocalModelRecord(
        spec: LocalModelSpec(
          id: 'qwen2.5-1.5b',
          displayName: 'Qwen2.5 1.5B',
          fileName: 'qwen.gguf',
          downloadUrl: '',
          estimatedBytes: 100,
          nCtx: 2048,
          badge: '1.5B',
          description: 'test',
        ),
        status: ModelDownloadStatus.ready,
        localPath: '/tmp/qwen.gguf',
      );

      final container = ProviderContainer(
        overrides: [
          settingsProvider.overrideWith(
            () => _FixedSettingsNotifier(
              SettingsState(
                inferenceMode: InferenceMode.localOnly,
                selectedModelId: activeModel.spec.id,
                models: {activeModel.spec.id: activeModel},
              ),
            ),
          ),
          localLlmBridgeProvider.overrideWithValue(bridge),
          reminderRepositoryProvider.overrideWithValue(reminderRepo),
          calendarRepositoryProvider.overrideWithValue(
            InMemoryCalendarRepository(),
          ),
          localLedgerRepositoryProvider.overrideWithValue(InMemoryLedgerStore()),
          notesRepositoryProvider.overrideWithValue(InMemoryNotesStore()),
          memoryRepositoryProvider.overrideWithValue(InMemoryMemoryStore()),
          chatEngineProvider.overrideWithValue(rejectEngine),
        ],
      );
      addTearDown(container.dispose);

      await container.read(reminderProvider.notifier).refresh();

      await container.read(chatProvider.notifier).sendMessage('明天7点前必须完成简历改写');

      expect(rejectEngine.called, isFalse);
      expect(bridge.lastGrammar, LocalIntentExtractor.draftsGbnfGrammar);

      // M11 统一先弹出可编辑草稿卡，用户确认后再真正写入系统提醒
      expect(await reminderRepo.listReminders(), isEmpty);
      final assistantMsg = container.read(chatProvider).messages.last;
      final bundle = assistantMsg.unifiedDraftBundle;
      expect(bundle, isNotNull);
      expect(bundle!.drafts, hasLength(1));
      expect(bundle.drafts.first.kind, UnifiedActionKind.reminder);
      expect(bundle.drafts.first.title, '完成简历改写');

      await container
          .read(chatProvider.notifier)
          .commitUnifiedDrafts(assistantMsg.id, bundle.drafts);

      final reminders = await reminderRepo.listReminders();
      expect(reminders.length, 1);
      expect(reminders.first.title, '完成简历改写');
    });

    test('M11 array GBNF splits multi-expense + mixed intents without regex hijacking', () async {
      final bridge = _FakeGbnfBridge(
        responsePayload:
            '{"mode":"drafts","drafts":['
            '{"kind":"ledger","title":"吃饭","amount":120,"ledger_type":"expense","category":"餐饮","time":"今天","location":""},'
            '{"kind":"ledger","title":"买苹果","amount":20,"ledger_type":"expense","category":"购物","time":"今天","location":""},'
            '{"kind":"reminder","title":"带伞","amount":0,"ledger_type":"expense","category":"其他","time":"明天 08:00","location":""},'
            '{"kind":"ledger","title":"无效零元","amount":0,"ledger_type":"expense","category":"其他","time":"今天","location":""}'
            ']}',
      );
      final ledgerStore = InMemoryLedgerStore();
      final reminderRepo = InMemoryReminderRepository();
      final rejectEngine = _RejectChatEngine();

      final activeModel = const LocalModelRecord(
        spec: LocalModelSpec(
          id: 'qwen2.5-1.5b',
          displayName: 'Qwen2.5 1.5B',
          fileName: 'qwen.gguf',
          downloadUrl: '',
          estimatedBytes: 100,
          nCtx: 2048,
          badge: '1.5B',
          description: 'test',
        ),
        status: ModelDownloadStatus.ready,
        localPath: '/tmp/qwen.gguf',
      );

      final container = ProviderContainer(
        overrides: [
          settingsProvider.overrideWith(
            () => _FixedSettingsNotifier(
              SettingsState(
                inferenceMode: InferenceMode.localOnly,
                selectedModelId: activeModel.spec.id,
                models: {activeModel.spec.id: activeModel},
              ),
            ),
          ),
          localLlmBridgeProvider.overrideWithValue(bridge),
          reminderRepositoryProvider.overrideWithValue(reminderRepo),
          calendarRepositoryProvider.overrideWithValue(
            InMemoryCalendarRepository(),
          ),
          localLedgerRepositoryProvider.overrideWithValue(ledgerStore),
          notesRepositoryProvider.overrideWithValue(InMemoryNotesStore()),
          memoryRepositoryProvider.overrideWithValue(InMemoryMemoryStore()),
          chatEngineProvider.overrideWithValue(rejectEngine),
        ],
      );
      addTearDown(container.dispose);

      await container.read(ledgerProvider.notifier).load();
      await container
          .read(chatProvider.notifier)
          .sendMessage('今天吃饭花了120然后买苹果花了20顺便明天8点提醒我带伞');

      // 必须真正调用端侧数组 GBNF，而不是被正则抢跑
      expect(bridge.generationCount, 1);
      expect(bridge.lastGrammar, LocalIntentExtractor.draftsGbnfGrammar);
      expect(rejectEngine.called, isFalse);

      final msg = container.read(chatProvider).messages.last;
      final bundle = msg.unifiedDraftBundle;
      expect(bundle, isNotNull);
      // 自动过滤掉 amount <= 0 的无效记账，保留 2 笔账单 + 1 条提醒
      expect(bundle!.drafts, hasLength(3));
      expect(bundle.drafts[0].title, '吃饭');
      expect(bundle.drafts[0].amount, 120.0);
      expect(bundle.drafts[1].title, '买苹果');
      expect(bundle.drafts[1].amount, 20.0);
      expect(bundle.drafts[2].kind, UnifiedActionKind.reminder);
      expect(bundle.drafts[2].title, '带伞');

      // 确认提交后全部落库
      await container
          .read(chatProvider.notifier)
          .commitUnifiedDrafts(msg.id, bundle.drafts);

      final entries = await ledgerStore.listEntries();
      expect(entries, hasLength(2));
      final reminders = await reminderRepo.listReminders();
      expect(reminders, hasLength(1));
      expect(reminders.first.title, '带伞');
    });

    test('M11 HttpIngestAnalyzerClient uses local array GBNF for offline non-receipt OCR', () async {
      var gbnfCalled = false;
      final client = HttpIngestAnalyzerClient(
        localDraftExtractor: (text, {now, isOcrBatch = false}) async {
          gbnfCalled = true;
          expect(isOcrBatch, isTrue);
          return LocalDraftExtractionResult(
            mode: LocalDraftExtractionMode.drafts,
            drafts: const [
              UnifiedActionDraft(
                id: 'gbnf_0',
                kind: UnifiedActionKind.ledger,
                title: '瑞幸咖啡',
                amount: 19.9,
                category: '餐饮',
              ),
              UnifiedActionDraft(
                id: 'gbnf_1',
                kind: UnifiedActionKind.reminder,
                title: '取快递',
              ),
            ],
          );
        },
      );

      final bundle = await client.analyze(
        texts: const ['刚刚喝了杯瑞幸19.9，下班记得顺路去驿站取快递'],
        forceLocalOnly: true,
      );

      expect(gbnfCalled, isTrue);
      expect(bundle.drafts, hasLength(2));
      expect(bundle.relationReason, contains('数组 GBNF'));
    });

    test('M11 mode=chat and question guard skip draft card cleanly', () {
      expect(LocalIntentExtractor.shouldSkipDraftExtraction('最近睡不好怎么办？'), isTrue);
      expect(LocalIntentExtractor.shouldSkipDraftExtraction('买不买这个耳机'), isTrue);
      expect(
        LocalIntentExtractor.shouldSkipDraftExtraction('今天吃饭花了120然后买苹果花了20'),
        isFalse,
      );

      final chatRes = LocalIntentExtractor.parseDraftsJsonOutput(
        '{"mode":"chat","drafts":[]}',
      );
      expect(chatRes, isNotNull);
      expect(chatRes!.mode, LocalDraftExtractionMode.chat);
      expect(chatRes.hasActionableDrafts, isFalse);
    });
  });
}
