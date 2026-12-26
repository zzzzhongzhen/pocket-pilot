import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pocket_pilot/models/chat_event.dart';
import 'package:pocket_pilot/models/reminder_item.dart';
import 'package:pocket_pilot/pages/home_chat_page.dart';
import 'package:pocket_pilot/providers/calendar_provider.dart';
import 'package:pocket_pilot/providers/chat_provider.dart';
import 'package:pocket_pilot/providers/ledger_provider.dart';
import 'package:pocket_pilot/providers/memory_provider.dart';
import 'package:pocket_pilot/providers/notes_provider.dart';
import 'package:pocket_pilot/providers/reminder_provider.dart';
import 'package:pocket_pilot/providers/shots_provider.dart';
import 'package:pocket_pilot/providers/speech_provider.dart';
import 'package:pocket_pilot/storage/local_ledger_store.dart';
import 'package:pocket_pilot/storage/local_shots_store.dart';
import 'package:pocket_pilot/services/brief_weather_client.dart';
import 'package:pocket_pilot/services/calendar_repository.dart';
import 'package:pocket_pilot/services/chat_engine.dart';
import 'package:pocket_pilot/services/morning_brief_analyzer.dart';
import 'package:pocket_pilot/services/multi_action_parser.dart';
import 'package:pocket_pilot/services/reminder_repository.dart';
import 'package:pocket_pilot/services/speech_repository.dart';
import 'package:pocket_pilot/storage/local_memory_store.dart';
import 'package:pocket_pilot/storage/local_notes_store.dart';
import 'package:pocket_pilot/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MultiActionFakeEngine implements ChatEngine {
  @override
  ChatStreamHandle sendMessage({
    required String userId,
    required String threadId,
    required String message,
    List<String> memoryContext = const [],
  }) {
    const reply = '''
已为你把这句话拆解成日程、提前提醒和长期记忆，确认后可一键全部落地。
```json
{
  "action": "multi_action",
  "summary": "1 个日程 + 1 条提前提醒 + 1 条长期记忆",
  "calendar_events": [
    {
      "title": "和老张吃饭",
      "start_iso": "2026-12-08T19:00:00",
      "end_iso": "2026-12-08T20:30:00",
      "location": "南山"
    }
  ],
  "reminders": [
    {
      "title": "提前半小时带合同",
      "due_iso": "2026-12-08T18:30:00",
      "notes": "约老张吃饭前"
    }
  ],
  "memories": [
    {
      "category": "contact",
      "content": "老张喜欢喝美式咖啡",
      "is_private": false
    }
  ]
}
```
''';
    return ChatStreamHandle(
      stream: Stream<SseEvent>.fromIterable(const [
        DeltaEvent(eventId: 1, runId: 'r_m6c', text: reply),
        DoneEvent(
          eventId: 2,
          runId: 'r_m6c',
          source: 'cloud',
          latencyMs: 650,
          promptTokens: 60,
          completionTokens: 45,
        ),
      ]),
      cancel: () async {},
    );
  }
}

class _IdleSpeechRepo implements SpeechRepository {
  @override
  Stream<SpeechEvent> get events => const Stream<SpeechEvent>.empty();

  @override
  Future<SpeechPermissionStatus> getPermissionStatus() async =>
      SpeechPermissionStatus.granted;

  @override
  Future<SpeechPermissionStatus> requestPermission() async =>
      SpeechPermissionStatus.granted;

  @override
  Future<bool> openSystemSettings() async => true;

  @override
  Future<SpeechStartResult> startListening({
    String locale = 'zh-CN',
    bool preferOnDevice = true,
    bool requireOnDeviceOnly = false,
    List<String> contextualStrings = const [],
  }) async => const SpeechStartResult(started: true, onDevice: true);

  @override
  Future<void> stopListening() async {}

  @override
  Future<void> cancelListening() async {}
}

class _StubWeather implements BriefWeatherClient {
  @override
  Future<DailyWeatherSnapshot?> fetchDailyWeather({String city = '深圳'}) async =>
      null;

  @override
  Future<WeatherFetchResult> fetchDailyWeatherResult({
    String city = '深圳',
  }) async => const WeatherFetchResult(failureReason: 'offline');
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({'pp_inference_mode': 'auto'});
  });

  group('M6c 三大跨孤岛复合行动场景验证', () {
    test('MultiActionParser 本地确定性拆解多意图复合句（日程 + 提前提醒 + 偏好记忆）', () {
      final bundle = MultiActionParser.tryParseFromUserText(
        '明天晚上7点约老张在南山吃饭，提前半小时提醒我带合同，顺便记一下老张喜欢喝美式咖啡',
        now: DateTime(2026, 12, 7, 10, 0),
      );

      expect(bundle, isNotNull);
      expect(bundle!.calendarEvents.length, 1);
      expect(bundle.calendarEvents.first.start.hour, 19);
      expect(bundle.reminders.length, 1);
      expect(bundle.reminders.first.title, contains('带合同'));
      expect(bundle.reminders.first.dueDate?.hour, 18);
      expect(bundle.reminders.first.dueDate?.minute, 30);
      expect(bundle.memories.length, 1);
      expect(bundle.memories.first.content, contains('美式咖啡'));
    });

    testWidgets('场景 1：多意图组合行动卡隐藏原始 JSON，并支持一键同时写入日历、提醒事项与长期记忆', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(430 * 2, 932 * 2);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);

      final calRepo = InMemoryCalendarRepository();
      final remRepo = InMemoryReminderRepository();
      final memStore = InMemoryMemoryStore();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            chatEngineProvider.overrideWithValue(_MultiActionFakeEngine()),
            calendarRepositoryProvider.overrideWithValue(calRepo),
            reminderRepositoryProvider.overrideWithValue(remRepo),
            memoryRepositoryProvider.overrideWithValue(memStore),
            notesRepositoryProvider.overrideWithValue(InMemoryNotesStore()),
            speechRepositoryProvider.overrideWithValue(_IdleSpeechRepo()),
            briefWeatherClientProvider.overrideWithValue(_StubWeather()),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const HomeChatPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byType(TextField).first,
        '明天晚上7点约老张在南山吃饭，提前半小时提醒我带合同，顺便记一下他喜欢喝美式咖啡',
      );
      await tester.tap(find.text('发送'));
      await tester.pumpAndSettle();

      // 原始 JSON 代码块已被去工程化净化隐藏
      expect(find.textContaining('"multi_action"'), findsNothing);
      // 组合行动卡清晰渲染三项内容
      expect(find.textContaining('和老张吃饭'), findsWidgets);
      expect(find.textContaining('提前半小时带合同'), findsWidgets);
      expect(find.textContaining('老张喜欢喝美式咖啡'), findsWidgets);

      // 点一次「一键全部落地」同时写入三端
      await tester.ensureVisible(find.text('一键全部落地'));
      await tester.tap(find.text('一键全部落地'));
      await tester.pumpAndSettle();

      expect(calRepo.createCallCount, 1);
      expect(remRepo.createCallCount, 1);
      final memories = await memStore.listMemories();
      expect(memories.any((m) => m.content.contains('美式咖啡')), isTrue);
      expect(find.textContaining('已全部落地'), findsOneWidget);
    });

    testWidgets('场景 3：今日排雷简报聚合过期提醒事项，并支持在简报卡内一键顺延明天', (tester) async {
      tester.view.physicalSize = const Size(430 * 2, 932 * 2);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);

      final overdueDate = DateTime.now().subtract(const Duration(days: 2));
      final remRepo = InMemoryReminderRepository(
        seedItems: [
          ReminderItem(
            reminderId: 'rem_overdue_1',
            title: '预约口腔洗牙',
            dueDate: overdueDate,
            notes: '半年复查',
          ),
        ],
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            calendarRepositoryProvider.overrideWithValue(
              InMemoryCalendarRepository(),
            ),
            reminderRepositoryProvider.overrideWithValue(remRepo),
            memoryRepositoryProvider.overrideWithValue(InMemoryMemoryStore()),
            notesRepositoryProvider.overrideWithValue(InMemoryNotesStore()),
            speechRepositoryProvider.overrideWithValue(_IdleSpeechRepo()),
            briefWeatherClientProvider.overrideWithValue(_StubWeather()),
            localLedgerRepositoryProvider.overrideWithValue(InMemoryLedgerStore()),
            localShotsRepositoryProvider.overrideWithValue(InMemoryShotsStore()),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const HomeChatPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final container = ProviderScope.containerOf(
        tester.element(find.byType(HomeChatPage)),
      );
      await tester.runAsync(() async {
        await container.read(reminderProvider.notifier).refresh();
        await container.read(chatProvider.notifier).generateMorningBrief();
      });
      await tester.pumpAndSettle();

      expect(find.textContaining('预约口腔洗牙'), findsOneWidget);
      expect(find.text('顺延明天'), findsOneWidget);

      await tester.tap(find.text('顺延明天'));
      await tester.pumpAndSettle();

      expect(remRepo.snoozeCallCount, 1);
    });
  });
}
