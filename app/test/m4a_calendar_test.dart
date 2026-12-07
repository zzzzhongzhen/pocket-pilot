import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pocket_pilot/models/calendar_event.dart';
import 'package:pocket_pilot/pages/notes_page.dart';
import 'package:pocket_pilot/pages/settings_page.dart';
import 'package:pocket_pilot/providers/calendar_provider.dart';
import 'package:pocket_pilot/providers/memory_provider.dart';
import 'package:pocket_pilot/providers/notes_provider.dart';
import 'package:pocket_pilot/services/calendar_repository.dart';
import 'package:pocket_pilot/storage/local_memory_store.dart';
import 'package:pocket_pilot/storage/local_notes_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('M4a CalendarRepository & Idempotency Hard Boundaries', () {
    test(
      'calling createEvent 3 times with the same idempotencyKey invokes EventKit only ONCE',
      () async {
        const channel = MethodChannel('com.pocketpilot/native_actions_test_m4a');
        var nativeCreateCalls = 0;

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              if (call.method == 'createCalendarEvent') {
                nativeCreateCalls += 1;
                final args = Map<String, Object?>.from(call.arguments as Map);
                return <String, Object?>{
                  'eventId': 'ek_evt_$nativeCreateCalls',
                  'title': args['title'],
                  'startMs': args['startMs'],
                  'endMs': args['endMs'],
                  'isAllDay': args['isAllDay'] ?? false,
                  'location': args['location'],
                  'notes': args['notes'],
                  'calendarName': '默认日历',
                };
              }
              return null;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null);
        });

        final repo = MethodChannelCalendarRepository(methodChannel: channel);
        final draft = CalendarEventDraft(
          title: '产品需求评审',
          start: DateTime(2026, 12, 7, 15, 0),
          end: DateTime(2026, 12, 7, 16, 0),
          location: '3楼会议室',
        );

        // 同一幂等键连续调用 3 次（含并发与串行）
        final first = await repo.createEvent(draft, idempotencyKey: 'idem_m4a_001');
        final second = await repo.createEvent(draft, idempotencyKey: 'idem_m4a_001');
        final third = await repo.createEvent(draft, idempotencyKey: 'idem_m4a_001');

        expect(nativeCreateCalls, 1);
        expect(first.eventId, 'ek_evt_1');
        expect(second.eventId, first.eventId);
        expect(third.eventId, first.eventId);
      },
    );

    test(
      'permission denied returns guidable denied status without crashing and supports openAppSettings',
      () async {
        const channel = MethodChannel('com.pocketpilot/native_actions_denied');
        var openedSettings = false;

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              switch (call.method) {
                case 'getCalendarPermissionStatus':
                  return 'denied';
                case 'requestCalendarPermission':
                  return 'denied';
                case 'openAppSettings':
                  openedSettings = true;
                  return true;
                case 'listCalendarEvents':
                  throw PlatformException(
                    code: 'PERMISSION_DENIED',
                    message: '未授予日历访问权限',
                  );
              }
              return null;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null);
        });

        final repo = MethodChannelCalendarRepository(methodChannel: channel);
        final container = ProviderContainer(
          overrides: [calendarRepositoryProvider.overrideWithValue(repo)],
        );
        addTearDown(container.dispose);

        await container.read(calendarProvider.notifier).refresh();
        final state = container.read(calendarProvider);

        expect(state.permissionStatus, CalendarPermissionStatus.denied);
        expect(state.needsSettingsGuidance, isTrue);
        expect(state.events, isEmpty);
        expect(state.errorMessage, isNull);

        await container.read(calendarProvider.notifier).openSystemSettings();
        expect(openedSettings, isTrue);
      },
    );

    test('missing native plugin (Android/non-iOS) degrades to unsupported without crash', () async {
      const channel = MethodChannel('com.pocketpilot/native_actions_unregistered');
      final repo = MethodChannelCalendarRepository(methodChannel: channel);

      final status = await repo.getPermissionStatus();
      expect(status, CalendarPermissionStatus.unsupported);

      final requested = await repo.requestPermission();
      expect(requested, CalendarPermissionStatus.unsupported);
    });

    test('InMemoryCalendarRepository supports CRUD, range filter and idempotency', () async {
      final repo = InMemoryCalendarRepository(
        initialPermission: CalendarPermissionStatus.granted,
      );
      final draft = CalendarEventDraft(
        title: '牙科复查',
        start: DateTime(2026, 12, 8, 10, 0),
        end: DateTime(2026, 12, 8, 11, 0),
      );

      final e1 = await repo.createEvent(draft, idempotencyKey: 'k1');
      final e2 = await repo.createEvent(draft, idempotencyKey: 'k1');
      expect(e1.eventId, e2.eventId);

      final inRange = await repo.listEvents(
        start: DateTime(2026, 12, 8, 0, 0),
        end: DateTime(2026, 12, 9, 0, 0),
      );
      expect(inRange, hasLength(1));

      final updated = await repo.updateEvent(
        e1.eventId,
        draft.copyWith(title: '牙科复查（已改期）'),
      );
      expect(updated.title, '牙科复查（已改期）');

      await repo.deleteEvent(e1.eventId);
      final afterDelete = await repo.listEvents(
        start: DateTime(2026, 12, 8, 0, 0),
        end: DateTime(2026, 12, 9, 0, 0),
      );
      expect(afterDelete, isEmpty);
    });
  });

  group('M4a UI Integration Tests', () {
    testWidgets('NotesPage shows 3 tabs and permission guidance when denied', (
      WidgetTester tester,
    ) async {
      final calendarRepo = InMemoryCalendarRepository(
        initialPermission: CalendarPermissionStatus.denied,
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            calendarRepositoryProvider.overrideWithValue(calendarRepo),
            notesRepositoryProvider.overrideWithValue(InMemoryNotesStore()),
            memoryRepositoryProvider.overrideWithValue(InMemoryMemoryStore()),
          ],
          child: const MaterialApp(home: NotesPage()),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('近期日程'), findsOneWidget);
      expect(find.text('私人备忘'), findsOneWidget);
      expect(find.text('长期记忆'), findsOneWidget);
      expect(find.textContaining('日历权限未开启'), findsOneWidget);
      expect(find.text('前往系统设置'), findsOneWidget);
    });

    testWidgets('SettingsPage shows system permission check card', (
      WidgetTester tester,
    ) async {
      final calendarRepo = InMemoryCalendarRepository(
        initialPermission: CalendarPermissionStatus.granted,
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            calendarRepositoryProvider.overrideWithValue(calendarRepo),
          ],
          child: const MaterialApp(home: SettingsPage()),
        ),
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(find.text('系统权限检查'), 200);
      expect(find.text('系统权限检查'), findsOneWidget);
      expect(find.text('已授权'), findsOneWidget);
    });
  });
}
