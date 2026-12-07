import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pocket_pilot/main.dart';
import 'package:pocket_pilot/models/chat_event.dart';
import 'package:pocket_pilot/pages/notes_page.dart';
import 'package:pocket_pilot/providers/calendar_provider.dart';
import 'package:pocket_pilot/providers/chat_provider.dart';
import 'package:pocket_pilot/providers/memory_provider.dart';
import 'package:pocket_pilot/providers/notes_provider.dart';
import 'package:pocket_pilot/services/calendar_repository.dart';
import 'package:pocket_pilot/services/chat_engine.dart';
import 'package:pocket_pilot/storage/local_memory_store.dart';
import 'package:pocket_pilot/storage/local_notes_store.dart';

class _FakeChatEngine implements ChatEngine {
  @override
  ChatStreamHandle sendMessage({
    required String userId,
    required String threadId,
    required String message,
    List<String> memoryContext = const [],
  }) {
    final controller = StreamController<SseEvent>();
    Future<void>.microtask(() async {
      controller.add(
        const StatusEvent(eventId: 1, runId: 'r1', stage: 'thinking'),
      );
      controller.add(
        const ToolStartEvent(
          eventId: 2,
          runId: 'r1',
          tool: 'get_weather',
          args: {'city': '深圳'},
        ),
      );
      controller.add(
        const ToolEndEvent(
          eventId: 3,
          runId: 'r1',
          tool: 'get_weather',
          result: '深圳当前气温 24°C',
        ),
      );
      controller.add(
        const DeltaEvent(eventId: 4, runId: 'r1', text: '深圳今天24°C。'),
      );
      controller.add(
        const DoneEvent(
          eventId: 5,
          runId: 'r1',
          source: 'cloud',
          latencyMs: 1200,
          promptTokens: 20,
          completionTokens: 10,
        ),
      );
      await controller.close();
    });
    return ChatStreamHandle(
      stream: controller.stream,
      cancel: () async {
        if (!controller.isClosed) {
          await controller.close();
        }
      },
    );
  }
}

void main() {
  testWidgets('HomeChatPage sends message and renders streamed tool card & reply', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          chatEngineProvider.overrideWithValue(_FakeChatEngine()),
        ],
        child: const PocketPilotApp(),
      ),
    );

    expect(find.text('PocketPilot'), findsOneWidget);

    await tester.enterText(find.byType(TextField), '深圳天气怎么样');
    await tester.tap(find.text('发送'));
    await tester.pumpAndSettle();

    expect(find.text('深圳天气怎么样'), findsOneWidget);
    expect(find.text('已调用 get_weather'), findsOneWidget);
    expect(find.text('深圳今天24°C。'), findsOneWidget);
    expect(find.text('云端协同 · 1.2s'), findsOneWidget);
  });

  testWidgets('P0-3 regression: NotesPage dialogs open, save and close without controller crash', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          calendarRepositoryProvider.overrideWithValue(
            InMemoryCalendarRepository(),
          ),
          notesRepositoryProvider.overrideWithValue(InMemoryNotesStore()),
          memoryRepositoryProvider.overrideWithValue(InMemoryMemoryStore()),
        ],
        child: const MaterialApp(home: NotesPage(initialTabIndex: 1)),
      ),
    );
    await tester.pumpAndSettle();

    // 新增私人备忘弹窗并等待退场动画彻底结束
    await tester.tap(find.text('记一条'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, '例如：社保卡在书房第二个抽屉'),
      '护照放在保险箱',
    );
    await tester.tap(find.text('仅存本地'));
    await tester.pumpAndSettle();
    expect(find.text('护照放在保险箱'), findsOneWidget);

    // 切换到长期记忆 Tab，新增并编辑记忆
    await tester.tap(find.text('长期记忆'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('加记忆'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, '例如：不吃海鲜 / 周二四晚上固定健身'),
      '不吃香菜',
    );
    await tester.tap(find.text('保存记忆'));
    await tester.pumpAndSettle();
    expect(find.text('不吃香菜'), findsOneWidget);

    // 点击编辑记忆弹窗并保存，确保退场动画不抛 controller disposed 异常
    await tester.tap(find.text('不吃香菜'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '不吃香菜和海鲜');
    await tester.tap(find.text('更新'));
    await tester.pumpAndSettle();
    expect(find.text('不吃香菜和海鲜'), findsOneWidget);
  });
}
