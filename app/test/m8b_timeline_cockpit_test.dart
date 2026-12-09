import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pocket_pilot/models/calendar_event.dart';
import 'package:pocket_pilot/services/morning_brief_analyzer.dart';
import 'package:pocket_pilot/widgets/today_timeline_strip.dart';

void main() {
  group('M8b TodayTimelineStrip Cockpit', () {
    testWidgets('冲突日程高亮撞车红标，点击「一键消冲突」触发重排回调', (tester) async {
      var resolveTapped = false;
      final ev1 = CalendarEventItem(
        eventId: 'e1',
        title: '[Demo] 需求评审',
        start: DateTime(2026, 12, 9, 14, 30),
        end: DateTime(2026, 12, 9, 16, 0),
      );
      final ev2 = CalendarEventItem(
        eventId: 'e2',
        title: '[Demo] 客户方案同步',
        start: DateTime(2026, 12, 9, 15, 30),
        end: DateTime(2026, 12, 9, 16, 30),
      );
      final conflicts = CalendarConflictDetector.detect([ev1, ev2]).conflicts;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TodayTimelineStrip(
              events: [ev1, ev2],
              conflicts: conflicts,
              onResolveConflicts: () => resolveTapped = true,
            ),
          ),
        ),
      );

      expect(find.text('今日时间轴'), findsOneWidget);
      expect(find.text('1 处撞车'), findsOneWidget);
      expect(find.text('撞车'), findsNWidgets(2));
      expect(find.text('一键消冲突'), findsOneWidget);

      await tester.tap(find.text('一键消冲突'));
      await tester.pumpAndSettle();
      expect(resolveTapped, isTrue);
    });

    testWidgets('0 冲突时展示绿色「✓ 0 冲突」徽章且不显示消冲突按钮', (tester) async {
      final ev1 = CalendarEventItem(
        eventId: 'e1',
        title: '晨会',
        start: DateTime(2026, 12, 9, 10, 0),
        end: DateTime(2026, 12, 9, 10, 30),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TodayTimelineStrip(
              events: [ev1],
              conflicts: const [],
              onResolveConflicts: () {},
            ),
          ),
        ),
      );

      expect(find.text('✓ 0 冲突'), findsOneWidget);
      expect(find.text('一键消冲突'), findsNothing);
    });
  });
}
