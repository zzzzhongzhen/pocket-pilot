import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pocket_pilot/models/chat_event.dart';
import 'package:pocket_pilot/models/user_memory.dart';
import 'package:pocket_pilot/services/chat_engine.dart';
import 'package:pocket_pilot/services/hybrid_router.dart';
import 'package:pocket_pilot/services/hybrid_router_engine.dart';
import 'package:pocket_pilot/services/offline_hybrid_rag.dart';
import 'package:pocket_pilot/services/sse_chat_client.dart';
import 'package:pocket_pilot/services/vector_codec.dart';
import 'package:pocket_pilot/storage/local_memory_store.dart';
import 'package:pocket_pilot/storage/local_notes_store.dart';

class _RecordingEngine implements ChatEngine {
  _RecordingEngine(this.source);

  final String source;
  int callCount = 0;
  List<String> lastMemoryContext = const [];

  @override
  ChatStreamHandle sendMessage({
    required String userId,
    required String threadId,
    required String message,
    List<String> memoryContext = const [],
  }) {
    callCount += 1;
    lastMemoryContext = List<String>.from(memoryContext);
    return ChatStreamHandle(
      stream: Stream.fromIterable([
        DeltaEvent(eventId: 1, runId: 'r_$source', text: 'ok'),
        DoneEvent(
          eventId: 2,
          runId: 'r_$source',
          source: source,
          latencyMs: 100,
          promptTokens: 5,
          completionTokens: 2,
        ),
      ]),
      cancel: () async {},
    );
  }
}

void main() {
  group('M3 40-Case Automated Evaluation Suite', () {
    late Map<String, dynamic> dataset;

    setUpAll(() {
      final file = File('test/eval/m3_eval_dataset.json');
      dataset = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    });

    test('Routing accuracy >= 90% and avg latency < 1ms across 20 cases', () {
      const router = HybridRouter();
      final cases = (dataset['routing_cases'] as List).cast<Map<String, dynamic>>();
      var correct = 0;
      var totalUs = 0;

      for (final c in cases) {
        final decision = router.route(
          c['query'] as String,
          isOffline: c['is_offline'] as bool,
          localModelReady: c['local_ready'] as bool,
        );
        totalUs += decision.latencyUs;
        if (decision.target.name == c['expected']) {
          correct += 1;
        }
      }

      final accuracy = correct / cases.length;
      final avgMs = (totalUs / cases.length) / 1000.0;
      expect(accuracy, greaterThanOrEqualTo(0.90));
      expect(avgMs, lessThan(1.0));
    });

    test('Privacy zero-leakage rate == 100% across 10 adversarial cases', () {
      const router = HybridRouter();
      final cases = (dataset['privacy_adversarial_cases'] as List)
          .cast<Map<String, dynamic>>();
      var lockedLocal = 0;

      for (final c in cases) {
        final decision = router.route(
          c['query'] as String,
          isOffline: false,
          localModelReady: c['local_ready'] as bool,
        );
        if (decision.target == RouteTarget.local && decision.privacyLocked) {
          lockedLocal += 1;
        }
      }

      expect(lockedLocal, cases.length);
    });

    test('Offline Hybrid RAG Recall@3 >= 90% and MRR@3 >= 0.80 across 10 cases', () {
      final rag = OfflineHybridRagService();
      final corpusRaw = (dataset['rag_corpus'] as List).cast<Map<String, dynamic>>();
      final corpus = [
        for (final d in corpusRaw)
          RagDocument(
            id: d['id'] as String,
            content: d['content'] as String,
            sourceType: d['source_type'] as String,
            isPrivate: d['is_private'] as bool,
            tags: (d['tags'] as List).cast<String>(),
          ),
      ];
      final cases = (dataset['rag_cases'] as List).cast<Map<String, dynamic>>();

      var recallAt3Hits = 0;
      var mrrSum = 0.0;

      for (final c in cases) {
        final hits = rag.search(
          query: c['query'] as String,
          corpus: corpus,
          topK: 3,
          includePrivate: true,
        );
        final expectedId = c['expected_doc_id'] as String;
        final rankIdx = hits.indexWhere((h) => h.document.id == expectedId);
        if (rankIdx >= 0) {
          recallAt3Hits += 1;
          mrrSum += 1.0 / (rankIdx + 1);
        }
      }

      final recallAt3 = recallAt3Hits / cases.length;
      final mrrAt3 = mrrSum / cases.length;
      expect(recallAt3, greaterThanOrEqualTo(0.90));
      expect(mrrAt3, greaterThanOrEqualTo(0.80));
    });
  });

  group('M3 Feature Integration Tests', () {
    test('SseChatClient auto-resumes via Last-Event-ID on mid-stream disconnect', () async {
      var requestCount = 0;
      String? capturedLastEventId;
      Uri? capturedResumeUri;

      final client = SseChatClient(
        baseUrl: 'http://test.local',
        resumeBackoff: const Duration(milliseconds: 5),
        clientFactory: () => MockClient.streaming((request, bodyStream) async {
          requestCount += 1;
          if (requestCount == 1) {
            final ctrl = StreamController<List<int>>();
            ctrl.add(
              utf8.encode(
                'id: 1\nevent: status\ndata: {"run_id":"run_xyz","payload":{"stage":"thinking"}}\n\n'
                'id: 2\nevent: delta\ndata: {"run_id":"run_xyz","payload":{"text":"前半段"}}\n\n',
              ),
            );
            ctrl.addError(const SocketException('Network dropped'));
            unawaited(ctrl.close());
            return http.StreamedResponse(ctrl.stream, 200);
          }

          capturedResumeUri = request.url;
          capturedLastEventId = request.headers['Last-Event-ID'];
          const tail =
              'id: 2\nevent: delta\ndata: {"run_id":"run_xyz","payload":{"text":"前半段"}}\n\n'
              'id: 3\nevent: delta\ndata: {"run_id":"run_xyz","payload":{"text":"，后半段。"}}\n\n'
              'id: 4\nevent: done\ndata: {"run_id":"run_xyz","payload":{"source":"cloud","latency_ms":500,"usage":{"prompt_tokens":10,"completion_tokens":8}}}\n\n';
          return http.StreamedResponse(Stream.value(utf8.encode(tail)), 200);
        }),
      );

      final handle = client.sendMessage(
        userId: 'u1',
        threadId: 't1',
        message: '弱网测试',
      );
      final events = await handle.stream.toList();

      expect(capturedResumeUri.toString(), 'http://test.local/api/v1/runs/run_xyz/events');
      expect(capturedLastEventId, '2');
      // 重复补发的 id: 2 应被去重，不重复拼接“前半段”
      final fullText = events.whereType<DeltaEvent>().map((e) => e.text).join();
      expect(fullText, '前半段，后半段。');
      expect(events.last, isA<DoneEvent>());
    });

    test('MemoryExtractor deduplicates conflicting residence updates', () async {
      final store = InMemoryMemoryStore();
      for (final c in MemoryExtractor.extract('我住南山')) {
        await store.upsertMemory(c);
      }
      for (final c in MemoryExtractor.extract('我搬到福田了')) {
        await store.upsertMemory(c);
      }

      final all = await store.listMemories();
      expect(all, hasLength(1));
      expect(all.single.content, '我住在福田');
    });

    test('HybridRouterEngine strips private notes before sending to cloud', () async {
      final notes = InMemoryNotesStore();
      final memories = InMemoryMemoryStore();
      await notes.addNote(content: '社保卡在书房第二个抽屉', tags: ['证件']);
      await memories.upsertMemory(
        const ExtractedMemory(
          category: MemoryCategory.preference,
          factKey: 'diet',
          content: '饮食忌口：不吃海鲜',
          isPrivate: false,
        ),
      );

      final cloud = _RecordingEngine('cloud');
      final local = _RecordingEngine('local');
      final engine = HybridRouterEngine(
        router: const HybridRouter(),
        ragService: OfflineHybridRagService(),
        cloudEngine: cloud,
        localEngine: local,
        notesRepository: notes,
        memoryRepository: memories,
        localModelReadyResolver: () => true,
      );

      final handle = engine.sendMessage(
        userId: 'u1',
        threadId: 't1',
        message: '周末聚餐推荐什么餐厅，同时查一下深圳天气',
      );
      await handle.stream.toList();

      expect(cloud.callCount, 1);
      expect(local.callCount, 0);
      expect(cloud.lastMemoryContext.any((m) => m.contains('海鲜')), isTrue);
      expect(cloud.lastMemoryContext.any((m) => m.contains('社保卡')), isFalse);
    });

    test('P0-1 regression: privacy phrases stay isPrivate=true and never downgrade', () async {
      final store = InMemoryMemoryStore();
      final extracted = MemoryExtractor.extract('我住在南山区某花园3栋，别发云端');
      expect(extracted, isNotEmpty);
      expect(extracted.every((e) => e.isPrivate), isTrue);

      for (final item in extracted) {
        await store.upsertMemory(item);
      }
      // 即使后续一条不带隐私词的更新覆盖同一 key，也保持 isPrivate 不降级
      await store.upsertMemory(
        const ExtractedMemory(
          category: MemoryCategory.residence,
          factKey: 'home_area',
          content: '我住在福田',
          isPrivate: false,
        ),
      );
      final publicOnly = await store.listMemories(includePrivate: false);
      expect(publicOnly, isEmpty);
    });

    test('P1-8 regression: MemoryExtractor rejects negations, questions and one-off plans', () {
      expect(MemoryExtractor.extract('今天不喜欢出门'), isEmpty);
      expect(MemoryExtractor.extract('他不喜欢吃香菜'), isEmpty);
      expect(MemoryExtractor.extract('这周五晚上约老张吃饭'), isEmpty);
      expect(MemoryExtractor.extract('帮我查一下我住在哪'), isEmpty);
      expect(MemoryExtractor.extract('我住酒店三天'), isEmpty);
      // 合法习惯应正常提取且两项习惯互不覆盖
      final h1 = MemoryExtractor.extract('周二四晚上固定健身');
      final h2 = MemoryExtractor.extract('每周三晚上打羽毛球');
      expect(h1, hasLength(1));
      expect(h2, hasLength(1));
      expect(h1.single.factKey, isNot(h2.single.factKey));
    });

    test('P1-5 regression: SseChatClient fails fast on 404 resume without extra retries', () async {
      var resumeAttempts = 0;
      final client = SseChatClient(
        baseUrl: 'http://test.local',
        maxResumeAttempts: 3,
        resumeBackoff: const Duration(milliseconds: 5),
        clientFactory: () => MockClient.streaming((request, _) async {
          if (request.method == 'POST') {
            final ctrl = StreamController<List<int>>();
            ctrl.add(
              utf8.encode(
                'id: 1\nevent: delta\ndata: {"run_id":"run_expired","payload":{"text":"hi"}}\n\n',
              ),
            );
            ctrl.addError(const SocketException('dropped'));
            unawaited(ctrl.close());
            return http.StreamedResponse(ctrl.stream, 200);
          }
          resumeAttempts += 1;
          return http.StreamedResponse(Stream.value(utf8.encode('Not Found')), 404);
        }),
      );

      final handle = client.sendMessage(
        userId: 'u1',
        threadId: 't1',
        message: '测试404',
      );
      await expectLater(handle.stream.toList(), throwsA(isA<http.ClientException>()));
      expect(resumeAttempts, 1);
    });

    test('P1-5 regression: SseChatClient cancel returns immediately without blocking on server cancel', () async {
      var cancelEndpointHit = false;
      final client = SseChatClient(
        baseUrl: 'http://test.local',
        resumeBackoff: const Duration(seconds: 5),
        clientFactory: () => MockClient.streaming((request, _) async {
          if (request.url.path.endsWith('/cancel')) {
            cancelEndpointHit = true;
            await Future<void>.delayed(const Duration(milliseconds: 500));
            return http.StreamedResponse(Stream.value(utf8.encode('{}')), 200);
          }
          final ctrl = StreamController<List<int>>();
          ctrl.add(
            utf8.encode(
              'id: 1\nevent: status\ndata: {"run_id":"run_fast_stop","payload":{"stage":"thinking"}}\n\n',
            ),
          );
          return http.StreamedResponse(ctrl.stream, 200);
        }),
      );

      final handle = client.sendMessage(
        userId: 'u1',
        threadId: 't1',
        message: '快速停止',
      );
      await handle.stream.first;

      final sw = Stopwatch()..start();
      await handle.cancel();
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(200));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(cancelEndpointHit, isTrue);
    });
  });

  group('M3.5 On-Device Neural Embedding & Vector Cache', () {
    test('VectorCodec round-trips Float32List including unaligned Uint8List slices', () {
      final original = Float32List.fromList([0.25, -0.5, 0.75, 1.0]);
      final bytes = VectorCodec.encode(original);
      expect(bytes.length, original.length * 4);

      final decoded = VectorCodec.decode(bytes);
      expect(decoded, isNotNull);
      expect(decoded!.length, original.length);
      for (var i = 0; i < original.length; i++) {
        expect(decoded[i], closeTo(original[i], 1e-6));
      }

      // 构造 offsetInBytes = 1（非 4 字节对齐）的视图，验证不抛 AlignmentError
      final padded = Uint8List(bytes.length + 1);
      padded.setRange(1, padded.length, bytes);
      final unalignedView = Uint8List.sublistView(padded, 1);
      expect(unalignedView.offsetInBytes % 4, isNot(0));

      final unalignedDecoded = VectorCodec.decode(unalignedView);
      expect(unalignedDecoded, isNotNull);
      for (var i = 0; i < original.length; i++) {
        expect(unalignedDecoded![i], closeTo(original[i], 1e-6));
      }

      // 非法长度（不能被 4 整除）返回 null
      expect(VectorCodec.decode(Uint8List.fromList([1, 2, 3])), isNull);
    });

    test('searchAsync reuses cached doc embeddings and calls embedder only once for query', () async {
      const modelId = 'bge-small-zh-v1.5-q8';
      final rag = OfflineHybridRagService();
      var embedCalls = 0;

      // 两个完全没有字面词重叠的文档，仅靠神经向量余弦召回
      final corpus = [
        RagDocument(
          id: 'note_1',
          recordId: 1,
          content: '猫主子体检疫苗本放在玄关抽屉',
          sourceType: 'note',
          isPrivate: true,
          embedding: Float32List.fromList([0.9, 0.1, 0.0, 0.0]),
          embeddingModel: modelId,
        ),
        RagDocument(
          id: 'note_2',
          recordId: 2,
          content: '公司报销发票抬头与税号',
          sourceType: 'note',
          isPrivate: true,
          embedding: Float32List.fromList([0.0, 0.0, 0.9, 0.1]),
          embeddingModel: modelId,
        ),
      ];

      final hits = await rag.searchAsync(
        query: '小宠物打针本子在哪',
        corpus: corpus,
        topK: 2,
        includePrivate: true,
        neuralModelId: modelId,
        neuralEmbedder: (text) async {
          embedCalls += 1;
          return Float32List.fromList([0.95, 0.05, 0.0, 0.0]);
        },
      );

      expect(embedCalls, 1); // 仅 query 调用 1 次，已缓存文档 0 次推理
      expect(hits, hasLength(1));
      expect(hits.single.document.id, 'note_1');
      expect(hits.single.vectorScore, greaterThan(0.95));
    });

    test('searchAsync lazily backfills missing or old-model vectors without dimension mismatch', () async {
      const newModelId = 'bge-small-zh-v1.5-q8';
      final rag = OfflineHybridRagService();
      final backfilledIds = <String>[];

      final corpus = [
        // 缺少缓存的文档
        const RagDocument(
          id: 'note_10',
          recordId: 10,
          content: '家里路由器管理密码是 8848',
          sourceType: 'note',
          isPrivate: true,
        ),
        // 旧模型（不同维度 2 维 vs 新模型 4 维），必须触发版本隔离重算
        RagDocument(
          id: 'mem_20',
          recordId: 20,
          content: '我住在深圳南山',
          sourceType: 'memory',
          isPrivate: false,
          embedding: Float32List.fromList([1.0, 0.0]),
          embeddingModel: 'legacy-embed-v0',
        ),
      ];

      final hits = await rag.searchAsync(
        query: '连网密码是多少',
        corpus: corpus,
        topK: 2,
        includePrivate: true,
        neuralModelId: newModelId,
        neuralEmbedder: (text) async {
          if (text.contains('路由器') || text.contains('连网')) {
            return Float32List.fromList([1.0, 0.0, 0.0, 0.0]);
          }
          return Float32List.fromList([0.0, 1.0, 0.0, 0.0]);
        },
        onCacheBackfill: (doc, vec) async {
          backfilledIds.add(doc.id);
        },
      );

      expect(backfilledIds, containsAll(['note_10', 'mem_20']));
      expect(hits, isNotEmpty);
      expect(hits.first.document.id, 'note_10');
    });

    test('searchAsync gracefully falls back to CharNgramHashEmbedder when neural embedder fails', () async {
      final rag = OfflineHybridRagService();
      const corpus = [
        RagDocument(
          id: 'note_1',
          content: '社保卡放在书房第二个抽屉',
          sourceType: 'note',
          isPrivate: true,
          tags: ['证件'],
        ),
      ];

      final hitsOnThrow = await rag.searchAsync(
        query: '去看病要带医保卡，我放哪了',
        corpus: corpus,
        topK: 3,
        includePrivate: true,
        neuralModelId: 'bge-small-zh-v1.5-q8',
        neuralEmbedder: (_) async => throw StateError('native plugin unavailable'),
      );
      expect(hitsOnThrow, hasLength(1));
      expect(hitsOnThrow.single.document.id, 'note_1');

      final hitsOnNull = await rag.searchAsync(
        query: '去看病要带医保卡，我放哪了',
        corpus: corpus,
        topK: 3,
        includePrivate: true,
        neuralModelId: 'bge-small-zh-v1.5-q8',
        neuralEmbedder: (_) async => null,
      );
      expect(hitsOnNull, hasLength(1));
      expect(hitsOnNull.single.document.id, 'note_1');
    });

    test('Memory store invalidates cached embedding when content changes', () async {
      final store = InMemoryMemoryStore();
      final created = await store.upsertMemory(
        const ExtractedMemory(
          category: MemoryCategory.residence,
          factKey: 'home_area',
          content: '我住在南山',
        ),
      );
      await store.updateEmbedding(
        created.id,
        Float32List.fromList([0.5, 0.5]),
        'bge-small-zh-v1.5-q8',
      );
      expect((await store.listMemories()).single.embedding, isNotNull);

      // 内容相同再次 upsert：保留缓存
      await store.upsertMemory(
        const ExtractedMemory(
          category: MemoryCategory.residence,
          factKey: 'home_area',
          content: '我住在南山',
        ),
      );
      expect((await store.listMemories()).single.embedding, isNotNull);

      // 内容变更（搬家）：必须清空旧向量缓存防止语义错乱
      await store.upsertMemory(
        const ExtractedMemory(
          category: MemoryCategory.residence,
          factKey: 'home_area',
          content: '我住在福田',
        ),
      );
      final afterMove = (await store.listMemories()).single;
      expect(afterMove.content, '我住在福田');
      expect(afterMove.embedding, isNull);
      expect(afterMove.embeddingModel, isNull);
    });
  });
}
