import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pocket_pilot/models/chat_event.dart';
import 'package:pocket_pilot/pages/home_chat_page.dart';
import 'package:pocket_pilot/providers/calendar_provider.dart';
import 'package:pocket_pilot/providers/chat_provider.dart';
import 'package:pocket_pilot/providers/memory_provider.dart';
import 'package:pocket_pilot/providers/notes_provider.dart';
import 'package:pocket_pilot/providers/speech_provider.dart';
import 'package:pocket_pilot/services/calendar_repository.dart';
import 'package:pocket_pilot/services/chat_engine.dart';
import 'package:pocket_pilot/services/speech_repository.dart';
import 'package:pocket_pilot/storage/local_memory_store.dart';
import 'package:pocket_pilot/storage/local_notes_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TestSpeechRepository implements SpeechRepository {
  _TestSpeechRepository({
    this.permission = SpeechPermissionStatus.granted,
  });

  SpeechPermissionStatus permission;
  final StreamController<SpeechEvent> controller =
      StreamController<SpeechEvent>.broadcast();

  bool? lastPreferOnDevice;
  bool? lastRequireOnDeviceOnly;
  List<String> lastContextualStrings = const [];
  int startCount = 0;
  int stopCount = 0;
  int cancelCount = 0;
  int openSettingsCount = 0;

  @override
  Stream<SpeechEvent> get events => controller.stream;

  @override
  Future<SpeechPermissionStatus> getPermissionStatus() async => permission;

  @override
  Future<SpeechPermissionStatus> requestPermission() async => permission;

  @override
  Future<bool> openSystemSettings() async {
    openSettingsCount += 1;
    return true;
  }

  @override
  Future<SpeechStartResult> startListening({
    String locale = 'zh-CN',
    bool preferOnDevice = true,
    bool requireOnDeviceOnly = false,
    List<String> contextualStrings = const [],
  }) async {
    startCount += 1;
    lastPreferOnDevice = preferOnDevice;
    lastRequireOnDeviceOnly = requireOnDeviceOnly;
    lastContextualStrings = contextualStrings;
    if (permission != SpeechPermissionStatus.granted) {
      throw const SpeechException('PERMISSION_DENIED', '未授予麦克风或语音识别权限。');
    }
    controller.add(
      SpeechEvent.status(
        state: 'listening',
        onDevice: preferOnDevice || requireOnDeviceOnly,
      ),
    );
    return SpeechStartResult(
      started: true,
      onDevice: preferOnDevice || requireOnDeviceOnly,
    );
  }

  @override
  Future<void> stopListening() async {
    stopCount += 1;
    controller.add(const SpeechEvent.status(state: 'idle', onDevice: true));
  }

  @override
  Future<void> cancelListening() async {
    cancelCount += 1;
    controller.add(const SpeechEvent.status(state: 'idle', onDevice: true));
  }
}

class _InstantChatEngine implements ChatEngine {
  final List<String> sentMessages = [];

  @override
  ChatStreamHandle sendMessage({
    required String userId,
    required String threadId,
    required String message,
    List<String> memoryContext = const [],
  }) {
    sentMessages.add(message);
    return ChatStreamHandle(
      stream: Stream<SseEvent>.fromIterable([
        const DeltaEvent(eventId: 1, runId: 'r1', text: '收到'),
        const DoneEvent(
          eventId: 2,
          runId: 'r1',
          source: 'cloud',
          latencyMs: 10,
          promptTokens: 3,
          completionTokens: 2,
        ),
      ]),
      cancel: () async {},
    );
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('M5c iOS 原生语音听写边界测试', () {
    test('localOnly 模式强制要求端侧离线语音识别（requireOnDeviceOnly=true）', () async {
      final repo = _TestSpeechRepository(
        permission: SpeechPermissionStatus.granted,
      );
      final container = ProviderContainer(
        overrides: [
          speechRepositoryProvider.overrideWithValue(repo),
        ],
      );
      addTearDown(container.dispose);

      await container
          .read(speechProvider.notifier)
          .toggleListening(requireOnDeviceOnly: true);

      expect(repo.startCount, 1);
      expect(repo.lastPreferOnDevice, isTrue);
      expect(repo.lastRequireOnDeviceOnly, isTrue);
      expect(repo.lastContextualStrings, contains('Antigravity'));
      expect(repo.lastContextualStrings, contains('美刀'));
      expect(container.read(speechProvider).isListening, isTrue);

      repo.controller.add(const SpeechEvent.partial('明天上午九点'));
      await Future<void>.delayed(Duration.zero);
      expect(container.read(speechProvider).partialText, '明天上午九点');

      await container.read(speechProvider.notifier).cancelListening();
      expect(repo.cancelCount, 1);
      expect(container.read(speechProvider).isListening, isFalse);
      expect(container.read(speechProvider).partialText, isEmpty);
    });

    test('端云协同模式放开苹果云端增强识别，并自动纠偏常见口语同音错词', () async {
      final repo = _TestSpeechRepository(
        permission: SpeechPermissionStatus.granted,
      );
      final container = ProviderContainer(
        overrides: [
          speechRepositoryProvider.overrideWithValue(repo),
        ],
      );
      addTearDown(container.dispose);

      await container
          .read(speechProvider.notifier)
          .toggleListening(requireOnDeviceOnly: false);

      expect(repo.lastPreferOnDevice, isFalse);
      expect(repo.lastRequireOnDeviceOnly, isFalse);
      expect(repo.lastContextualStrings, isNotEmpty);

      repo.controller.add(
        const SpeechEvent.finalResult('订阅 NT gravity 花了 20米刀'),
      );
      await Future<void>.delayed(Duration.zero);
      expect(
        container.read(speechProvider).finalText,
        '订阅 Antigravity 花了 20美刀',
      );
    });

    testWidgets('HomeChatPage 语音流式转写确认后直接发送，拒权时展示系统设置引导', (
      tester,
    ) async {
      final repo = _TestSpeechRepository(
        permission: SpeechPermissionStatus.granted,
      );
      final fakeChatEngine = _InstantChatEngine();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            speechRepositoryProvider.overrideWithValue(repo),
            chatEngineProvider.overrideWithValue(fakeChatEngine),
            calendarRepositoryProvider.overrideWithValue(
              InMemoryCalendarRepository(),
            ),
            notesRepositoryProvider.overrideWithValue(InMemoryNotesStore()),
            memoryRepositoryProvider.overrideWithValue(InMemoryMemoryStore()),
          ],
          child: const MaterialApp(home: HomeChatPage()),
        ),
      );
      await tester.pumpAndSettle();

      // 点击麦克风按钮开始听写
      await tester.tap(find.byTooltip('语音输入'));
      await tester.pump();
      expect(repo.startCount, 1);

      // 推送实时 partial 文本与音量分贝
      repo.controller.add(const SpeechEvent.level(0.75));
      repo.controller.add(const SpeechEvent.partial('明早九点提醒我带体检报告'));
      await tester.pump();
      expect(find.textContaining('明早九点提醒我带体检报告'), findsWidgets);

      // 推送 final 结果 -> 直接发送消息并清空输入框
      repo.controller.add(const SpeechEvent.finalResult('明早九点提醒我带体检报告'));
      await tester.pumpAndSettle();

      expect(fakeChatEngine.sentMessages, ['明早九点提醒我带体检报告']);
      final textField = tester.widget<TextField>(find.byType(TextField).first);
      expect(textField.controller?.text, isEmpty);

      // 切换为拒权并再次点击语音按钮 -> 出现去系统设置引导，不崩溃
      repo.permission = SpeechPermissionStatus.denied;
      await tester.tap(find.byTooltip('语音输入'));
      await tester.pump();

      expect(find.textContaining('麦克风'), findsWidgets);
      expect(find.text('去设置'), findsOneWidget);
      await tester.tap(find.text('去设置'));
      await tester.pump();
      expect(repo.openSettingsCount, 1);
    });

    testWidgets('HomeChatPage 在 localOnly 模式下自动以 requireOnDeviceOnly=true 启动语音', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({'pp_inference_mode': 'localOnly'});
      final repo = _TestSpeechRepository(
        permission: SpeechPermissionStatus.granted,
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            speechRepositoryProvider.overrideWithValue(repo),
            calendarRepositoryProvider.overrideWithValue(
              InMemoryCalendarRepository(),
            ),
            notesRepositoryProvider.overrideWithValue(InMemoryNotesStore()),
            memoryRepositoryProvider.overrideWithValue(InMemoryMemoryStore()),
          ],
          child: const MaterialApp(home: HomeChatPage()),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('语音输入'));
      await tester.pump();
      expect(repo.startCount, 1);
      expect(repo.lastRequireOnDeviceOnly, isTrue);
    });
  });
}
