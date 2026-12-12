import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pocket_pilot/models/chat_event.dart';
import 'package:pocket_pilot/models/local_model_info.dart';
import 'package:pocket_pilot/providers/calendar_provider.dart';
import 'package:pocket_pilot/providers/chat_provider.dart';
import 'package:pocket_pilot/providers/ledger_provider.dart';
import 'package:pocket_pilot/providers/memory_provider.dart';
import 'package:pocket_pilot/providers/notes_provider.dart';
import 'package:pocket_pilot/providers/reminder_provider.dart';
import 'package:pocket_pilot/providers/settings_provider.dart';
import 'package:pocket_pilot/services/calendar_repository.dart';
import 'package:pocket_pilot/services/chat_engine.dart';
import 'package:pocket_pilot/services/local_intent_extractor.dart';
import 'package:pocket_pilot/services/local_llm_bridge.dart';
import 'package:pocket_pilot/services/reminder_repository.dart';
import 'package:pocket_pilot/storage/local_ledger_store.dart';
import 'package:pocket_pilot/storage/local_memory_store.dart';
import 'package:pocket_pilot/storage/local_notes_store.dart';

class _FakeGbnfBridge implements LocalLlmBridge {
  final _ctrl = StreamController<NativeLlmEvent>.broadcast();
  String? lastGrammar;
  String? lastPrompt;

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
    lastPrompt = prompt;
    lastGrammar = grammar;
    Future<void>.microtask(() {
      _ctrl.add(
        NativeLlmEvent(
          type: 'delta',
          runId: runId,
          text:
              '{"intent":"add_reminder","title":"完成简历改写","time":"明天 07:00","amount":0,"category":"其他"}',
        ),
      );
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
      final reminders = await reminderRepo.listReminders();
      expect(reminders.length, 1);
      expect(reminders.first.title, '完成简历改写');

      final assistantMsg = container.read(chatProvider).messages.last;
      expect(assistantMsg.text, contains('已为你创建系统提醒事项'));
      expect(assistantMsg.text, contains('完成简历改写'));
    });
  });
}
