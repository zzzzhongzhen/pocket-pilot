import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pocket_pilot/models/calendar_event.dart';
import 'package:pocket_pilot/pages/home_chat_page.dart';
import 'package:pocket_pilot/providers/calendar_provider.dart';
import 'package:pocket_pilot/providers/chat_provider.dart';
import 'package:pocket_pilot/providers/notes_provider.dart';
import 'package:pocket_pilot/services/calendar_repository.dart';
import 'package:pocket_pilot/services/ocr_repository.dart';
import 'package:pocket_pilot/services/ocr_schedule_parser.dart';
import 'package:pocket_pilot/services/sse_chat_client.dart';
import 'package:pocket_pilot/storage/local_notes_store.dart';

void main() {
  group('M4d Offline Screenshot OCR Hard Boundaries', () {
    test('OcrScheduleParser parses structured Chinese appointment text accurately', () {
      final result = OcrScheduleParser.parse(
        '深圳市南山区人民医院预约成功\n'
        '就诊时间：2026-12-10 09:30\n'
        '地点：门诊楼3楼口腔科\n'
        '请携带社保卡与既往病历',
        now: DateTime(2026, 12, 7, 10, 0),
      );

      expect(result.isDegraded, isFalse);
      expect(result.title, contains('人民医院'));
      expect(result.start, DateTime(2026, 12, 10, 9, 30));
      expect(result.location, contains('口腔科'));
    });

    test('OcrScheduleParser degrades malformed/garbled OCR text into editable draft', () {
      final result = OcrScheduleParser.parse(
        '###\$\$\$ 乱码截断 25:99 ???',
        now: DateTime(2026, 12, 7, 10, 0),
      );

      expect(result.isDegraded, isTrue);
      expect(result.degradedReason, isNotNull);
      expect(result.title, isNotEmpty);
      expect(result.end.isAfter(result.start), isTrue);
    });

    testWidgets(
      'full screenshot OCR -> parse -> calendar save makes ZERO network requests (intercepting HTTP client)',
      (WidgetTester tester) async {
        var networkCalls = 0;
        http.Client interceptingClientFactory() => MockClient((request) async {
          networkCalls += 1;
          fail('M4d 隐私红线违例：离线截图 OCR 全流程严禁发起网络请求，实际请求了 ${request.url}');
        });

        final calRepo = InMemoryCalendarRepository(
          initialPermission: CalendarPermissionStatus.granted,
        );
        final ocrRepo = FakeOcrRepository(
          nextResult: const OcrResult(
            cancelled: false,
            text: '微信群聊：明天下午3点半在海岸城星巴克和老张碰方案\n带社保卡复印件',
            lineCount: 2,
            confidence: 0.94,
          ),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              calendarRepositoryProvider.overrideWithValue(calRepo),
              notesRepositoryProvider.overrideWithValue(InMemoryNotesStore()),
              ocrRepositoryProvider.overrideWithValue(ocrRepo),
              chatEngineProvider.overrideWithValue(
                SseChatClient(
                  baseUrl: 'http://forbidden.local',
                  clientFactory: interceptingClientFactory,
                ),
              ),
            ],
            child: const MaterialApp(home: HomeChatPage()),
          ),
        );
        await tester.pumpAndSettle();

        // 点击输入框左侧的离线截图识别按钮
        await tester.tap(find.byTooltip('离线截图识别'));
        await tester.pumpAndSettle();

        expect(find.textContaining('离线截图解析'), findsOneWidget);
        expect(networkCalls, 0);

        // 点击【写入日历】落盘系统日历，验证全程 0 网络请求
        await tester.tap(find.text('写入日历'));
        await tester.pumpAndSettle();

        expect(calRepo.createCallCount, 1);
        expect(find.text('已写入系统日历'), findsOneWidget);
        expect(networkCalls, 0);
      },
    );

    testWidgets(
      'malformed OCR degrades into manually editable card and saves user-edited title offline',
      (WidgetTester tester) async {
        var networkCalls = 0;
        final calRepo = InMemoryCalendarRepository(
          initialPermission: CalendarPermissionStatus.granted,
        );
        final ocrRepo = FakeOcrRepository(
          nextResult: const OcrResult(
            cancelled: false,
            text: '@@@ 残缺识别 99:99 ###',
            lineCount: 1,
            confidence: 0.21,
          ),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              calendarRepositoryProvider.overrideWithValue(calRepo),
              notesRepositoryProvider.overrideWithValue(InMemoryNotesStore()),
              ocrRepositoryProvider.overrideWithValue(ocrRepo),
              chatEngineProvider.overrideWithValue(
                SseChatClient(
                  baseUrl: 'http://forbidden.local',
                  clientFactory: () => MockClient((request) async {
                    networkCalls += 1;
                    fail('禁止网络请求');
                  }),
                ),
              ),
            ],
            child: const MaterialApp(home: HomeChatPage()),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byTooltip('离线截图识别'));
        await tester.pumpAndSettle();

        // 应展示降级手动编辑提示与可编辑标题输入框
        expect(find.textContaining('已降级为手动编辑'), findsOneWidget);
        final titleField = find.byKey(const Key('ocr_draft_title_field'));
        expect(titleField, findsOneWidget);

        await tester.enterText(titleField, '手动修正后的牙科预约');
        await tester.pumpAndSettle();

        await tester.tap(find.text('写入日历'));
        await tester.pumpAndSettle();

        final saved = await calRepo.listEvents(
          start: DateTime.now().subtract(const Duration(days: 1)),
          end: DateTime.now().add(const Duration(days: 7)),
        );
        expect(saved, hasLength(1));
        expect(saved.single.title, '手动修正后的牙科预约');
        expect(networkCalls, 0);
      },
    );
  });
}
