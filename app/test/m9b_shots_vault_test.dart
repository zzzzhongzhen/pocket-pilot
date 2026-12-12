import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pocket_pilot/models/shot_memory.dart';
import 'package:pocket_pilot/pages/shots_vault_page.dart';
import 'package:pocket_pilot/providers/chat_provider.dart';
import 'package:pocket_pilot/providers/ledger_provider.dart';
import 'package:pocket_pilot/providers/settings_provider.dart';
import 'package:pocket_pilot/providers/shots_provider.dart';
import 'package:pocket_pilot/services/local_llm_bridge.dart';
import 'package:pocket_pilot/services/ocr_repository.dart';
import 'package:pocket_pilot/services/shot_classifier_service.dart';
import 'package:pocket_pilot/storage/local_ledger_store.dart';
import 'package:pocket_pilot/storage/local_shots_store.dart';
import 'package:pocket_pilot/theme/app_theme.dart';

void main() {
  group('M9b ShotClassifierService & InMemoryShotsStore', () {
    test('classifies receipt vs guide vs voucher accurately', () {
      const cls = ShotClassifierService();
      final receipt = cls.classify('微信支付\n付款成功\n星巴克\n实付 ¥38.00');
      expect(receipt.category, ShotCategory.receipt);
      expect(receipt.isReceipt, isTrue);

      final guide = cls.classify('小红书杭州周末攻略\n西湖边人均80咖啡馆推荐');
      expect(guide.category, ShotCategory.guide);
      expect(guide.isReceipt, isFalse);

      final voucher = cls.classify('顺丰取件码 88-2-104\n有效期至明日');
      expect(voucher.category, ShotCategory.voucher);
    });

    test('deduplicates shots by assetId on repeated sync', () async {
      final store = InMemoryShotsStore();
      await store.upsertShot(
        ShotMemory(
          assetId: 'ASSET-1',
          ocrText: '小红书上海咖啡馆攻略',
          summary: '小红书上海咖啡馆攻略',
          category: ShotCategory.guide,
          capturedAt: DateTime(2026, 12, 9),
        ),
      );
      expect(await store.existsByAssetId('ASSET-1'), isTrue);
      await store.upsertShot(
        ShotMemory(
          assetId: 'ASSET-1',
          ocrText: '小红书上海咖啡馆攻略',
          summary: '小红书上海咖啡馆攻略',
          category: ShotCategory.guide,
          capturedAt: DateTime(2026, 12, 9),
        ),
      );
      expect((await store.listShots()).length, 1);
    });
  });

  group('M9b ShotsVaultPage sync, semantic search, and receipt auto-ledger link', () {
    testWidgets('syncs screenshots, triggers receipt editor, links ledgerId, and supports search', (
      tester,
    ) async {
      final shotsStore = InMemoryShotsStore();
      final ledgerStore = InMemoryLedgerStore();
      final fakeOcr = FakeOcrRepository(
        nextResult: const OcrResult(cancelled: true, text: ''),
        nextBatch: ScreenshotBatchResult(
          granted: true,
          items: [
            RawScreenshotItem(
              assetId: 'SHOT-GUIDE-1',
              capturedAt: DateTime(2026, 12, 9, 10, 0),
              ocrText: '小红书杭州两日游攻略\n西湖骑行 + 龙井村咖啡馆',
            ),
            RawScreenshotItem(
              assetId: 'SHOT-RECEIPT-1',
              capturedAt: DateTime(2026, 12, 9, 14, 30),
              ocrText: '微信支付\n付款成功\n商户名称: Manner咖啡\n位置: 静安寺路88号\n实付 ¥25.00',
            ),
          ],
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            localShotsRepositoryProvider.overrideWithValue(shotsStore),
            localLedgerRepositoryProvider.overrideWithValue(ledgerStore),
            ocrRepositoryProvider.overrideWithValue(fakeOcr),
            localLlmBridgeProvider.overrideWithValue(_StubLlmBridge()),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const ShotsVaultPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('sync_screenshots_btn')));
      await tester.pumpAndSettle();

      // Auto-triggered editable receipt sheet for the detected receipt screenshot
      expect(find.text('小票识别入账'), findsOneWidget);
      expect(find.text('25.00'), findsOneWidget);
      await tester.tap(find.byKey(const Key('ledger_save_button')));
      await tester.pumpAndSettle();

      // Verify both shots are listed and the receipt shot is marked '已入账'
      expect(find.text('已入账'), findsOneWidget);
      expect(find.textContaining('2 张'), findsOneWidget);

      // Verify search filters to guide shot
      await tester.enterText(
        find.byKey(const Key('shots_search_field')),
        '杭州',
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('小红书杭州两日游攻略'), findsWidgets);
      expect(find.text('已入账'), findsNothing);
    });
  });
}

class _StubLlmBridge implements LocalLlmBridge {
  @override
  Stream<NativeLlmEvent> get events => const Stream.empty();

  @override
  Future<Float32List?> embedText(String text) async {
    if (text.contains('杭州')) {
      return Float32List.fromList([1.0, 0.0, 0.0, 0.0]);
    }
    return Float32List.fromList([0.0, 1.0, 0.0, 0.0]);
  }

  @override
  Future<void> loadEmbeddingModel({
    required String modelPath,
    int nCtx = 512,
    int nThreads = 4,
  }) async {}

  @override
  Future<void> loadModel({
    required String modelPath,
    int nCtx = 2048,
    int nThreads = 4,
  }) async {}

  @override
  Future<void> startGeneration({
    required String runId,
    required String prompt,
    int maxTokens = 512,
    double temperature = 0.45,
    double topP = 0.9,
    int topK = 40,
    double minP = 0.05,
    double repeatPenalty = 1.12,
    String? grammar,
  }) async {}

  @override
  Future<void> stopGeneration({required String runId}) async {}

  @override
  Future<void> unloadEmbeddingModel() async {}

  @override
  Future<void> unloadModel() async {}
}
