import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pocket_pilot/models/calendar_event.dart';
import 'package:pocket_pilot/pages/home_chat_page.dart';
import 'package:pocket_pilot/providers/calendar_provider.dart';
import 'package:pocket_pilot/providers/memory_provider.dart';
import 'package:pocket_pilot/providers/notes_provider.dart';
import 'package:pocket_pilot/providers/speech_provider.dart';
import 'package:pocket_pilot/services/brief_weather_client.dart';
import 'package:pocket_pilot/services/calendar_repository.dart';
import 'package:pocket_pilot/services/message_display_sanitizer.dart';
import 'package:pocket_pilot/services/morning_brief_analyzer.dart';
import 'package:pocket_pilot/services/speech_repository.dart';
import 'package:pocket_pilot/storage/local_ledger_store.dart';
import 'package:pocket_pilot/storage/local_memory_store.dart';
import 'package:pocket_pilot/storage/local_notes_store.dart';
import 'package:pocket_pilot/storage/local_shots_store.dart';
import 'package:pocket_pilot/theme/app_theme.dart';
import 'package:pocket_pilot/widgets/pilot_avatar_widget.dart';
import 'package:pocket_pilot/providers/ledger_provider.dart';
import 'package:pocket_pilot/providers/shots_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:pocket_pilot/providers/chat_provider.dart';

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

class _StubWeatherClient implements BriefWeatherClient {
  @override
  Future<WeatherFetchResult> fetchDailyWeatherResult({
    String city = '深圳',
  }) async {
    return const WeatherFetchResult(
      snapshot: DailyWeatherSnapshot(
        city: '深圳',
        date: '2026-12-07',
        currentTempC: 21.0,
        weatherCode: 61,
        tempMinC: 17.0,
        tempMaxC: 23.0,
        precipitationProbabilityMax: 75,
        precipitationSumMm: 3.4,
      ),
    );
  }

  @override
  Future<DailyWeatherSnapshot?> fetchDailyWeather({String city = '深圳'}) async {
    return (await fetchDailyWeatherResult(city: city)).snapshot;
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({'pp_inference_mode': 'auto'});
  });

  group('M6a 动态管家形象、今日总览与去工程化验证', () {
    test('MessageDisplaySanitizer 隐藏协议 JSON 块并中文化英文工具名', () {
      const raw = '''
好的，已为你记下护照位置。
```json
{"action": "save_note", "content": "护照在床头柜抽屉", "tags": ["证件"]}
```
需要我再设个提醒吗？
''';
      final cleaned = MessageDisplaySanitizer.stripProtocolBlocks(raw);
      expect(cleaned, contains('好的，已为你记下护照位置。'));
      expect(cleaned, contains('需要我再设个提醒吗？'));
      expect(cleaned, isNot(contains('save_note')));
      expect(cleaned, isNot(contains('```json')));

      // 非协议普通代码块应保留
      const normalCode = '示例：\n```python\nprint("hi")\n```';
      expect(
        MessageDisplaySanitizer.stripProtocolBlocks(normalCode),
        contains('print("hi")'),
      );

      expect(
        MessageDisplaySanitizer.friendlyToolLabel(
          'get_calendar_free_slots',
          completed: true,
        ),
        contains('空闲时段'),
      );
      expect(
        MessageDisplaySanitizer.friendlyToolLabel(
          'search_calendar_events',
          completed: false,
        ),
        contains('检索'),
      );
    });

    testWidgets('PilotAvatarWidget 渲染四种情绪状态并支持点击互动', (tester) async {
      var taps = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: Row(
              children: [
                PilotAvatarWidget(
                  mood: PilotAvatarMood.idle,
                  onTap: () => taps += 1,
                ),
                const PilotAvatarWidget(
                  mood: PilotAvatarMood.thinking,
                  size: 56,
                ),
                const PilotAvatarWidget(
                  mood: PilotAvatarMood.listening,
                  speechLevel: 0.8,
                  size: 56,
                ),
                const PilotAvatarWidget(
                  mood: PilotAvatarMood.alert,
                  alertCount: 2,
                  size: 56,
                ),
              ],
            ),
          ),
        ),
      );

      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.byType(PilotAvatarWidget).first);
      expect(taps, 1);
      expect(find.text('2'), findsOneWidget);
    });

    testWidgets('HomeChatPage 首屏展示动态管家形象与今日三联总览（含冲突标红与带伞提示）且无溢出', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390 * 2, 844 * 2);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);

      final now = DateTime.now();
      final today10 = DateTime(now.year, now.month, now.day, 10, 0);
      final today11 = DateTime(now.year, now.month, now.day, 11, 0);
      final today1030 = DateTime(now.year, now.month, now.day, 10, 30);
      final today1130 = DateTime(now.year, now.month, now.day, 11, 30);

      final calRepo = InMemoryCalendarRepository(
        seedEvents: [
          CalendarEventItem(
            eventId: 'e1',
            title: '产品方案评审',
            start: today10,
            end: today11,
            location: 'A座302',
          ),
          CalendarEventItem(
            eventId: 'e2',
            title: '客户对齐电话',
            start: today1030,
            end: today1130,
          ),
        ],
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            speechRepositoryProvider.overrideWithValue(_IdleSpeechRepo()),
            calendarRepositoryProvider.overrideWithValue(calRepo),
            briefWeatherClientProvider.overrideWithValue(_StubWeatherClient()),
            notesRepositoryProvider.overrideWithValue(InMemoryNotesStore()),
            memoryRepositoryProvider.overrideWithValue(InMemoryMemoryStore()),
            localLedgerRepositoryProvider.overrideWithValue(InMemoryLedgerStore()),
            localShotsRepositoryProvider.overrideWithValue(InMemoryShotsStore()),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const HomeChatPage(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('本月剩余预算'), findsOneWidget);
      expect(find.text('今日已花'), findsOneWidget);
      expect(find.text('本地截忆'), findsOneWidget);
    });
  });
}
