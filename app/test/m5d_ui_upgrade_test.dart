import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pocket_pilot/pages/home_chat_page.dart';
import 'package:pocket_pilot/pages/settings_page.dart';
import 'package:pocket_pilot/providers/calendar_provider.dart';
import 'package:pocket_pilot/providers/memory_provider.dart';
import 'package:pocket_pilot/providers/notes_provider.dart';
import 'package:pocket_pilot/providers/settings_provider.dart';
import 'package:pocket_pilot/providers/speech_provider.dart';
import 'package:pocket_pilot/services/calendar_repository.dart';
import 'package:pocket_pilot/services/speech_repository.dart';
import 'package:pocket_pilot/providers/ledger_provider.dart';
import 'package:pocket_pilot/providers/shots_provider.dart';
import 'package:pocket_pilot/storage/local_ledger_store.dart';
import 'package:pocket_pilot/storage/local_memory_store.dart';
import 'package:pocket_pilot/storage/local_notes_store.dart';
import 'package:pocket_pilot/storage/local_shots_store.dart';
import 'package:pocket_pilot/theme/app_theme.dart';
import 'package:pocket_pilot/widgets/markdown_message_text.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({'pp_inference_mode': 'auto'});
  });

  group('M5d UI 界面与交互升级验证', () {
    testWidgets('MarkdownMessageText 正确渲染标题、加粗、列表与代码块', (tester) async {
      const sample = '''
## 今日建议
- 携带 **折叠伞** 与 `体检报告`
- 避开 14:30 冲突会议

```json
{"action": "save_note", "content": "带体检报告"}
```
''';

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: const Scaffold(
            body: Padding(
              padding: EdgeInsets.all(16),
              child: MarkdownMessageText(data: sample),
            ),
          ),
        ),
      );

      expect(find.text('今日建议'), findsOneWidget);
      expect(find.textContaining('折叠伞'), findsOneWidget);
      // 原始 ** 语法标记不应裸露
      expect(find.textContaining('**折叠伞**'), findsNothing);
      expect(find.textContaining('"save_note"'), findsOneWidget);
    });

    testWidgets('HomeChatPage 展示 4 张欢迎快捷卡片且支持顶部模式胶囊快切（深浅双主题无溢出）', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390 * 2, 844 * 2);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            speechRepositoryProvider.overrideWithValue(_IdleSpeechRepo()),
            calendarRepositoryProvider.overrideWithValue(
              InMemoryCalendarRepository(),
            ),
            notesRepositoryProvider.overrideWithValue(InMemoryNotesStore()),
            memoryRepositoryProvider.overrideWithValue(InMemoryMemoryStore()),
            localLedgerRepositoryProvider.overrideWithValue(InMemoryLedgerStore()),
            localShotsRepositoryProvider.overrideWithValue(InMemoryShotsStore()),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            darkTheme: AppTheme.dark(),
            themeMode: ThemeMode.dark,
            home: const HomeChatPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 验证 4 张快捷场景卡片
      expect(find.text('同步截屏相册'), findsOneWidget);
      expect(find.text('拍小票记账'), findsOneWidget);
      expect(find.text('语音记一笔'), findsOneWidget);
      expect(find.text('记一条私密备忘'), findsOneWidget);

      // 点击「记一条私密备忘」快捷卡片预填输入框
      await tester.tap(find.text('记一条私密备忘'));
      await tester.pump();
      final textField = tester.widget<TextField>(find.byType(TextField).first);
      expect(textField.controller?.text, contains('帮我记一下'));

      // 点击顶部模式胶囊弹出模式快切 BottomSheet 并切换到仅本地隐私模式
      await tester.tap(find.byKey(const Key('mode_switcher_pill')));
      await tester.pumpAndSettle();
      expect(find.text('切换推理模式'), findsOneWidget);

      await tester.tap(find.text('仅本地隐私模式'));
      await tester.pumpAndSettle();

      final container = ProviderScope.containerOf(
        tester.element(find.byType(HomeChatPage)),
      );
      expect(
        container.read(settingsProvider).inferenceMode.name,
        'localOnly',
      );
    });

    testWidgets('SettingsPage 展示端侧质量基准自检卡片与双系统权限检查', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            speechRepositoryProvider.overrideWithValue(_IdleSpeechRepo()),
            calendarRepositoryProvider.overrideWithValue(
              InMemoryCalendarRepository(),
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const SettingsPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.drag(find.byType(ListView), const Offset(0, -600));
      await tester.pumpAndSettle();

      expect(find.textContaining('语音识别与麦克风'), findsOneWidget);
      expect(find.textContaining('端侧质量基准自检'), findsOneWidget);
    });
  });
}
