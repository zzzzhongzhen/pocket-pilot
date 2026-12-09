import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pocket_pilot/models/chat_event.dart';
import 'package:pocket_pilot/models/routing_audit.dart';
import 'package:pocket_pilot/models/user_memory.dart';
import 'package:pocket_pilot/services/chat_engine.dart';
import 'package:pocket_pilot/services/hybrid_router.dart';
import 'package:pocket_pilot/services/hybrid_router_engine.dart';
import 'package:pocket_pilot/services/offline_hybrid_rag.dart';
import 'package:pocket_pilot/storage/local_memory_store.dart';
import 'package:pocket_pilot/storage/local_notes_store.dart';
import 'package:pocket_pilot/widgets/routing_inspector_sheet.dart';

class _StubEngine implements ChatEngine {
  _StubEngine(this.sourceLabel);

  final String sourceLabel;
  List<String> receivedMemory = const [];

  @override
  ChatStreamHandle sendMessage({
    required String userId,
    required String threadId,
    required String message,
    List<String> memoryContext = const [],
  }) {
    receivedMemory = List.of(memoryContext);
    return ChatStreamHandle(
      stream: Stream.fromIterable([
        DeltaEvent(eventId: 1, runId: 'r1', text: 'ok:$sourceLabel'),
        DoneEvent(
          eventId: 2,
          runId: 'r1',
          source: sourceLabel,
          latencyMs: 12,
          promptTokens: 5,
          completionTokens: 5,
        ),
      ]),
      cancel: () async {},
    );
  }
}

void main() {
  group('M8a HybridRouter & RoutingAuditRecord', () {
    test('隐私问句走 L1-privacy 端侧 0 字节外发，冲突重排自动走云端并精准统计拦截私密条数', () async {
      final notesRepo = InMemoryNotesStore();
      await notesRepo.addNote(
        content: '家里门禁密码提示：宠物生日',
        tags: const ['隐私'],
      );
      final memRepo = InMemoryMemoryStore();
      await memRepo.upsertMemory(
        const ExtractedMemory(
          category: MemoryCategory.preference,
          factKey: 'pref_gym',
          content: '每周二晚上 19:00-21:00 固定健身',
          isPrivate: false,
        ),
      );
      await memRepo.upsertMemory(
        const ExtractedMemory(
          category: MemoryCategory.fact,
          factKey: 'priv_card',
          content: '银行卡尾号 8888 密码提示',
          isPrivate: true,
        ),
      );

      final cloud = _StubEngine('cloud');
      final local = _StubEngine('local');
      final engine = HybridRouterEngine(
        router: const HybridRouter(),
        ragService: OfflineHybridRagService(),
        cloudEngine: cloud,
        localEngine: local,
        notesRepository: notesRepo,
        memoryRepository: memRepo,
        localModelReadyResolver: () => true,
      );

      // 1. 隐私问题：必须锁端侧，0 字节上传云端
      final h1 = engine.sendMessage(
        userId: 'u',
        threadId: 't1',
        message: '帮我查下家里门禁和 WiFi 密码',
      );
      await h1.stream.drain<void>();
      final audit1 = await h1.routingAuditFuture!;
      expect(audit1.isLocal, isTrue);
      expect(audit1.ruleLayer, 'L1-privacy');
      expect(audit1.privacyLocked, isTrue);
      expect(audit1.uploadedMemorySnippets, isEmpty);

      // 2. 预算与出行规划问题：必须自动走云端，且物理拦截 1 条私密备忘 + 1 条私密记忆
      final h2 = engine.sendMessage(
        userId: 'u',
        threadId: 't2',
        message: '结合我现在的预算和截的杭州攻略，帮我规划一个省钱的周末出行方案，注意避开周二健身',
      );
      await h2.stream.drain<void>();
      final audit2 = await h2.routingAuditFuture!;
      expect(audit2.isLocal, isFalse);
      expect(audit2.blockedPrivateNotesCount, 1);
      expect(audit2.blockedPrivateMemoriesCount, 1);
      expect(audit2.totalBlockedPrivateCount, 2);
      expect(
        cloud.receivedMemory.any((s) => s.contains('银行卡') || s.contains('门禁')),
        isFalse,
      );
    });
  });

  group('M8a RoutingBadgeChip & Inspector Sheet', () {
    testWidgets('点击端云分流徽章弹出端云路由与隐私透视镜', (tester) async {
      const audit = RoutingAuditRecord(
        target: RouteTarget.cloud,
        ruleLayer: 'L2-complexity',
        reason: '复杂多步规划与深度推理，路由至云端协同',
        latencyUs: 240,
        complexityScore: 0.85,
        blockedPrivateNotesCount: 2,
        blockedPrivateMemoriesCount: 1,
        uploadedMemorySnippets: ['每周二晚 19:00-21:00 固定健身'],
        ragBackend: 'bge-small-zh-v1.5 神经向量',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => RoutingBadgeChip(
                audit: audit,
                onTap: () => showRoutingInspectorSheet(context, audit: audit),
              ),
            ),
          ),
        ),
      );

      expect(find.text('云端协同 · 已拦截 3 条私密'), findsOneWidget);
      await tester.tap(find.text('云端协同 · 已拦截 3 条私密'));
      await tester.pumpAndSettle();

      expect(find.text('端云路由与隐私透视镜'), findsOneWidget);
      expect(find.text('已拦截本地私密备忘 2 条 · 私密记忆 1 条'), findsOneWidget);
      expect(find.text('• 每周二晚 19:00-21:00 固定健身'), findsOneWidget);
    });
  });
}
