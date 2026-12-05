import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pocket_pilot/main.dart';
import 'package:pocket_pilot/models/chat_event.dart';
import 'package:pocket_pilot/providers/chat_provider.dart';
import 'package:pocket_pilot/services/chat_engine.dart';

class _FakeChatEngine implements ChatEngine {
  @override
  ChatStreamHandle sendMessage({
    required String userId,
    required String threadId,
    required String message,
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
}
