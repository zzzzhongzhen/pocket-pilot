import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pocket_pilot/main.dart';
import 'package:pocket_pilot/models/calendar_event.dart';
import 'package:pocket_pilot/models/local_model_info.dart';
import 'package:pocket_pilot/pages/home_chat_page.dart';
import 'package:pocket_pilot/providers/calendar_provider.dart';
import 'package:pocket_pilot/providers/chat_provider.dart';
import 'package:pocket_pilot/providers/memory_provider.dart';
import 'package:pocket_pilot/providers/notes_provider.dart';
import 'package:pocket_pilot/providers/settings_provider.dart';
import 'package:pocket_pilot/services/brief_weather_client.dart';
import 'package:pocket_pilot/services/calendar_repository.dart';
import 'package:pocket_pilot/services/morning_brief_analyzer.dart';
import 'package:pocket_pilot/storage/local_memory_store.dart';
import 'package:pocket_pilot/storage/local_notes_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('M4e Deterministic Morning Brief & Conflict Detection Hard Boundaries', () {
    test(
      'CalendarConflictDetector: 10:00-11:00 and 11:00-12:00 touching back-to-back is NOT a conflict',
      () {
        final events = [
          CalendarEventItem(
            eventId: 'e1',
            title: '早会',
            start: DateTime(2026, 12, 7, 10, 0),
            end: DateTime(2026, 12, 7, 11, 0),
          ),
          CalendarEventItem(
            eventId: 'e2',
            title: '方案评审',
            start: DateTime(2026, 12, 7, 11, 0),
            end: DateTime(2026, 12, 7, 12, 0),
          ),
        ];

        final result = CalendarConflictDetector.detect(events);
        expect(result.conflicts, isEmpty);
        expect(result.tightTransitions, hasLength(1));
        expect(result.tightTransitions.single.gapMinutes, 0);
      },
    );

    test(
      'CalendarConflictDetector: detects true overlaps and ignores all-day events',
      () {
        final events = [
          CalendarEventItem(
            eventId: 'all_day',
            title: '全天出差标记',
            start: DateTime(2026, 12, 7, 0, 0),
            end: DateTime(2026, 12, 8, 0, 0),
            isAllDay: true,
          ),
          CalendarEventItem(
            eventId: 'm1',
            title: '产品评审',
            start: DateTime(2026, 12, 7, 14, 0),
            end: DateTime(2026, 12, 7, 15, 0),
          ),
          CalendarEventItem(
            eventId: 'm2',
            title: '技术架构对齐',
            start: DateTime(2026, 12, 7, 14, 30),
            end: DateTime(2026, 12, 7, 15, 30),
          ),
        ];

        final result = CalendarConflictDetector.detect(events);
        expect(result.conflicts, hasLength(1));
        expect(result.conflicts.single.overlapMinutes, 30);
        expect(result.conflicts.single.first.title, '产品评审');
        expect(result.conflicts.single.second.title, '技术架构对齐');
      },
    );

    test('WeatherAdvisoryRule enforces deterministic umbrella thresholds (39% vs 40%)', () {
      const dry = DailyWeatherSnapshot(
        city: '深圳',
        date: '2026-12-07',
        currentTempC: 22.0,
        tempMinC: 18.0,
        tempMaxC: 25.0,
        weatherCode: 1,
        precipitationProbabilityMax: 39,
        precipitationSumMm: 0.0,
      );
      expect(WeatherAdvisoryRule.evaluate(dry).needUmbrella, isFalse);

      const rainyByProb = DailyWeatherSnapshot(
        city: '深圳',
        date: '2026-12-07',
        currentTempC: 20.0,
        tempMinC: 17.0,
        tempMaxC: 23.0,
        weatherCode: 3,
        precipitationProbabilityMax: 40,
        precipitationSumMm: 0.0,
      );
      expect(WeatherAdvisoryRule.evaluate(rainyByProb).needUmbrella, isTrue);

      const rainyByCode = DailyWeatherSnapshot(
        city: '深圳',
        date: '2026-12-07',
        currentTempC: 19.0,
        tempMinC: 16.0,
        tempMaxC: 21.0,
        weatherCode: 61,
        precipitationProbabilityMax: 10,
        precipitationSumMm: 0.1,
      );
      expect(WeatherAdvisoryRule.evaluate(rainyByCode).needUmbrella, isTrue);
    });

    test('MorningBriefAnalyzer NEVER fabricates events when calendar is empty', () {
      final report = MorningBriefAnalyzer.analyze(
        date: DateTime(2026, 12, 7),
        events: const [],
        weather: null,
        pendingNotesCount: 0,
      );

      expect(report.events, isEmpty);
      expect(report.conflicts, isEmpty);
      expect(report.summaryText, contains('今日暂无安排的日程'));
      // 严禁出现编造的会议时间或虚构事项
      expect(report.summaryText, isNot(contains('09:00')));
      expect(report.summaryText, isNot(contains('14:00')));
      expect(report.summaryText, isNot(contains('评审')));
    });

    testWidgets('HomeChatPage Morning Brief button renders conflict red badge, umbrella badge and offline empty state', (
      WidgetTester tester,
    ) async {
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      final calRepo = InMemoryCalendarRepository(
        initialPermission: CalendarPermissionStatus.granted,
        seedEvents: [
          CalendarEventItem(
            eventId: 'c1',
            title: '项目周会',
            start: today.add(const Duration(hours: 14)),
            end: today.add(const Duration(hours: 15)),
          ),
          CalendarEventItem(
            eventId: 'c2',
            title: '客户回访',
            start: today.add(const Duration(hours: 14, minutes: 30)),
            end: today.add(const Duration(hours: 15, minutes: 30)),
          ),
        ],
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            calendarRepositoryProvider.overrideWithValue(calRepo),
            notesRepositoryProvider.overrideWithValue(InMemoryNotesStore()),
            briefWeatherClientProvider.overrideWithValue(
              FakeBriefWeatherClient(
                snapshot: const DailyWeatherSnapshot(
                  city: '深圳',
                  date: '2026-12-07',
                  currentTempC: 19.0,
                  tempMinC: 16.0,
                  tempMaxC: 22.0,
                  weatherCode: 61,
                  precipitationProbabilityMax: 70,
                  precipitationSumMm: 4.5,
                ),
              ),
            ),
          ],
          child: const MaterialApp(home: HomeChatPage()),
        ),
      );
      await tester.pumpAndSettle();

      await tester.runAsync(
        () => ProviderScope.containerOf(
          tester.element(find.byType(HomeChatPage)),
        ).read(chatProvider.notifier).generateMorningBrief(),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('今日晨间简报'), findsOneWidget);
      expect(find.textContaining('日程撞车'), findsOneWidget);
      expect(find.textContaining('重叠 30 分钟'), findsOneWidget);
      expect(find.textContaining('建议带伞'), findsOneWidget);
      expect(find.text('项目周会'), findsOneWidget);
      expect(find.text('客户回访'), findsOneWidget);
    });

    test(
      'Fix 3: HttpBriefWeatherClient falls back directly to Open-Meteo HTTPS when local backend is unreachable',
      () async {
        final requestedHosts = <String>[];
        final client = HttpBriefWeatherClient(
          baseUrl: 'http://127.0.0.1:8000',
          clientFactory: () => MockClient((req) async {
            requestedHosts.add(req.url.host);
            if (req.url.host == '127.0.0.1') {
              throw const SocketException('Connection refused');
            }
            return http.Response(
              jsonEncode({
                'current_weather': {'temperature': 23.0, 'windspeed': 8.0, 'weathercode': 61},
                'daily': {
                  'time': ['2026-12-07'],
                  'weathercode': [61],
                  'temperature_2m_min': [18.0],
                  'temperature_2m_max': [25.0],
                  'precipitation_probability_max': [55],
                  'precipitation_sum': [2.1],
                },
              }),
              200,
            );
          }),
        );

        final res = await client.fetchDailyWeatherResult(city: '深圳');
        expect(requestedHosts, ['127.0.0.1', 'api.open-meteo.com']);
        expect(res.usedDirectFallback, isTrue);
        expect(res.snapshot, isNotNull);
        expect(res.snapshot!.precipitationProbabilityMax, 55);
      },
    );

    testWidgets('Fix 3 & 4: localOnly mode skips weather fetch and tapping outside unfocuses keyboard', (
      WidgetTester tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            calendarRepositoryProvider.overrideWithValue(
              InMemoryCalendarRepository(),
            ),
            notesRepositoryProvider.overrideWithValue(InMemoryNotesStore()),
            memoryRepositoryProvider.overrideWithValue(InMemoryMemoryStore()),
          ],
          child: const PocketPilotApp(),
        ),
      );
      await tester.pumpAndSettle();

      // Fix 4: 点击输入框获取焦点后，点击空白区域自动收起键盘（失焦）
      final inputFinder = find.byType(TextField);
      await tester.tap(inputFinder);
      await tester.pump();
      expect(FocusManager.instance.primaryFocus?.hasPrimaryFocus, isTrue);

      await tester.tap(find.text('PocketPilot'));
      await tester.pump();
      expect(FocusManager.instance.primaryFocus?.context?.widget, isNot(isA<EditableText>()));

      // Fix 3: 切换仅本地隐私模式，简报不联网并明确提示模式原因
      final container = ProviderScope.containerOf(
        tester.element(find.byType(HomeChatPage)),
      );
      await tester.runAsync(
        () => container
            .read(settingsProvider.notifier)
            .setInferenceMode(InferenceMode.localOnly),
      );
      await tester.pumpAndSettle();

      await tester.runAsync(
        () => ProviderScope.containerOf(
          tester.element(find.byType(HomeChatPage)),
        ).read(chatProvider.notifier).generateMorningBrief(),
      );
      await tester.pumpAndSettle();
      expect(find.text('仅本地隐私模式 · 不联网查天气'), findsOneWidget);
    });
  });
}
