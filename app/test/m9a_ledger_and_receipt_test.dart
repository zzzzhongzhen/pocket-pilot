import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pocket_pilot/models/financial_profile.dart';
import 'package:pocket_pilot/models/ledger_entry.dart';
import 'package:pocket_pilot/pages/ledger_page.dart';
import 'package:pocket_pilot/providers/chat_provider.dart';
import 'package:pocket_pilot/providers/ledger_provider.dart';
import 'package:pocket_pilot/services/ocr_repository.dart';
import 'package:pocket_pilot/services/receipt_ocr_parser.dart';
import 'package:pocket_pilot/storage/local_ledger_store.dart';
import 'package:pocket_pilot/theme/app_theme.dart';

void main() {
  group('M9a ReceiptOcrParser & InMemoryLedgerStore', () {
    test('extracts amount, merchant, datetime, address, and category from receipt OCR', () async {
      final parser = ReceiptOcrParser();
      const ocrText = '''
星巴克咖啡(静安寺店)
地址: 南京西路1601号越洋广场1层
交易时间: 2026-12-09 14:22
美式咖啡 大杯 ¥38.00
实付: ¥38.00
''';
      final result = await parser.parse(ocrText);
      expect(result.isReceiptLike, isTrue);
      expect(result.amount, 38.0);
      expect(result.merchant, contains('星巴克'));
      expect(result.address, contains('南京西路'));
      expect(result.category, '餐饮');
      expect(result.occurredAt.year, 2026);
      expect(result.occurredAt.month, 12);
      expect(result.occurredAt.day, 9);
    });

    test('detects duplicate booking within 15 minutes for same amount and merchant', () async {
      final store = InMemoryLedgerStore();
      final t = DateTime(2026, 12, 9, 14, 22);
      await store.addEntry(
        LedgerEntry(
          type: LedgerEntryType.expense,
          amount: 38.0,
          merchant: '星巴克咖啡',
          category: '餐饮',
          occurredAt: t,
          createdAt: t,
        ),
      );

      final dup = await store.findDuplicateCandidate(
        amount: 38.0,
        merchant: '星巴克',
        occurredAt: t.add(const Duration(minutes: 5)),
      );
      expect(dup, isNotNull);
      expect(dup!.amount, 38.0);

      final nonDup = await store.findDuplicateCandidate(
        amount: 42.0,
        merchant: '星巴克',
        occurredAt: t,
      );
      expect(nonDup, isNull);
    });
  });

  group('M9a LedgerPage widget flow', () {
    testWidgets('scans receipt OCR, pre-fills editable sheet, allows editing and saves entry', (
      tester,
    ) async {
      final store = InMemoryLedgerStore(
        initialProfile: FinancialProfile.defaults(
          now: DateTime(2026, 12, 10),
        ).copyWith(monthlyBudget: 5000.0),
      );
      final fakeOcr = FakeOcrRepository(
        nextResult: const OcrResult(
          cancelled: false,
          text: '微信支付\n付款成功\n商户名称: 滴滴出行\n位置: 静安区北京西路\n2026-12-10 09:15\n实付 ¥46.50',
          lineCount: 6,
          confidence: 0.94,
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            localLedgerRepositoryProvider.overrideWithValue(store),
            ocrRepositoryProvider.overrideWithValue(fakeOcr),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const LedgerPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('¥5000.00'), findsOneWidget);

      await tester.tap(find.byKey(const Key('scan_receipt_btn')));
      await tester.pumpAndSettle();

      // Verify pre-filled fields from OCR
      expect(find.text('小票识别入账'), findsOneWidget);
      expect(find.text('46.50'), findsOneWidget);
      expect(find.text('滴滴出行'), findsOneWidget);

      // User edits amount before saving
      await tester.enterText(
        find.byKey(const Key('ledger_amount_field')),
        '50.00',
      );
      await tester.tap(find.byKey(const Key('ledger_save_button')));
      await tester.pumpAndSettle();

      expect(find.text('¥4950.00'), findsOneWidget);
      expect(find.text('-¥50.00'), findsOneWidget);
      expect(find.text('滴滴出行'), findsOneWidget);
    });

    testWidgets('supports manual booking via editor sheet', (tester) async {
      final store = InMemoryLedgerStore();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            localLedgerRepositoryProvider.overrideWithValue(store),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const LedgerPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('manual_book_btn')));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('ledger_amount_field')),
        '128.00',
      );
      await tester.enterText(
        find.byKey(const Key('ledger_merchant_field')),
        '盒马鲜生',
      );
      await tester.tap(find.byKey(const Key('ledger_save_button')));
      await tester.pumpAndSettle();

      expect(find.text('-¥128.00'), findsOneWidget);
      expect(find.text('盒马鲜生'), findsOneWidget);
    });
  });
}
