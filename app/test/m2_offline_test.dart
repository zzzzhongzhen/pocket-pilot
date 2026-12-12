import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pocket_pilot/models/chat_event.dart';
import 'package:pocket_pilot/models/local_model_info.dart';
import 'package:pocket_pilot/models/private_note.dart';
import 'package:pocket_pilot/services/local_llm_bridge.dart';
import 'package:pocket_pilot/services/local_llm_chat_engine.dart';
import 'package:pocket_pilot/services/model_download_service.dart';
import 'package:pocket_pilot/storage/local_notes_store.dart';

class _FakeLocalLlmBridge implements LocalLlmBridge {
  final _controller = StreamController<NativeLlmEvent>.broadcast();
  String? loadedPath;
  String? stoppedRunId;

  @override
  Stream<NativeLlmEvent> get events => _controller.stream;

  @override
  Future<void> loadModel({
    required String modelPath,
    int nCtx = 2048,
    int nThreads = 4,
  }) async {
    loadedPath = modelPath;
  }

  @override
  Future<void> unloadModel() async {
    loadedPath = null;
  }

  @override
  Future<void> startGeneration({
    required String runId,
    required String prompt,
    int maxTokens = 512,
    double temperature = 0.45,
    double topP = 0.90,
    int topK = 40,
    double minP = 0.05,
    double repeatPenalty = 1.12,
    String? grammar,
  }) async {
    Future<void>.microtask(() {
      _controller.add(NativeLlmEvent(type: 'token', runId: runId, text: '已记下！\n'));
      _controller.add(
        NativeLlmEvent(
          type: 'token',
          runId: runId,
          text: '```json\n{"action":"save_note","content":"社保卡在书房第二个抽屉","tags":["证件"]}\n```',
        ),
      );
      _controller.add(
        NativeLlmEvent(
          type: 'done',
          runId: runId,
          latencyMs: 320,
          completionTokens: 24,
        ),
      );
    });
  }

  @override
  Future<void> stopGeneration({required String runId}) async {
    stoppedRunId = runId;
  }

  @override
  Future<void> loadEmbeddingModel({
    required String modelPath,
    int nCtx = 512,
    int nThreads = 4,
  }) async {}

  @override
  Future<void> unloadEmbeddingModel() async {}

  @override
  Future<Float32List?> embedText(String text) async => null;

  Future<void> dispose() => _controller.close();
}

void main() {
  group('M2 Offline Engine & Privacy Redline', () {
    test('ADR-1A: emits MODEL_NOT_DOWNLOADED when local model is missing', () async {
      final bridge = _FakeLocalLlmBridge();
      addTearDown(bridge.dispose);

      final engine = LocalLlmChatEngine(
        bridge: bridge,
        activeModelResolver: () =>
            const LocalModelRecord(spec: LocalModelCatalog.qwen25_1_5b),
      );

      final handle = engine.sendMessage(
        userId: 'u1',
        threadId: 't1',
        message: '记下社保卡位置',
      );
      final events = await handle.stream.toList();

      expect(events, hasLength(1));
      final err = events.single as ErrorEvent;
      expect(err.code, 'MODEL_NOT_DOWNLOADED');
      expect(bridge.loadedPath, isNull);
    });

    test('streams local tokens and extracts NoteDraft (ADR-2A)', () async {
      final bridge = _FakeLocalLlmBridge();
      addTearDown(bridge.dispose);

      final engine = LocalLlmChatEngine(
        bridge: bridge,
        activeModelResolver: () => const LocalModelRecord(
          spec: LocalModelCatalog.qwen25_1_5b,
          status: ModelDownloadStatus.ready,
          localPath: '/tmp/qwen.gguf',
        ),
      );

      final handle = engine.sendMessage(
        userId: 'u1',
        threadId: 't1',
        message: '记下社保卡在书房第二个抽屉',
      );
      final events = await handle.stream.toList();

      expect(bridge.loadedPath, '/tmp/qwen.gguf');
      expect(events.first, isA<StatusEvent>());
      final deltas = events.whereType<DeltaEvent>().map((e) => e.text).join();
      final done = events.last as DoneEvent;
      expect(done.source, 'local');
      expect(done.latencyMs, 320);

      final draft = NoteDraft.tryExtractFromText(deltas);
      expect(draft, isNotNull);
      expect(draft!.content, '社保卡在书房第二个抽屉');
      expect(draft.tags, ['证件']);
    });
  });

  group('M2 Local Notes Store & Atomic Model Download', () {
    test('InMemoryNotesStore supports add, search and delete', () async {
      final store = InMemoryNotesStore();
      final n1 = await store.addNote(content: '社保卡在书房第二个抽屉', tags: ['证件']);
      await store.addNote(content: '老张喜欢喝手冲咖啡', tags: ['偏好']);

      final searchHit = await store.listNotes(query: '社保卡');
      expect(searchHit, hasLength(1));
      expect(searchHit.single.id, n1.id);

      await store.deleteNote(n1.id);
      final all = await store.listNotes();
      expect(all, hasLength(1));
      expect(all.single.content, contains('咖啡'));
    });

    test('ModelDownloadService downloads via .part and atomically renames', () async {
      final tempDir = await Directory.systemTemp.createTemp('pp_model_test_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final service = ModelDownloadService(
        baseDirProvider: () async => tempDir,
        clientFactory: () => MockClient.streaming((request, bodyStream) async {
          final bytes = List<int>.filled(1024, 42);
          return http.StreamedResponse(
            Stream.value(bytes),
            200,
            contentLength: bytes.length,
          );
        }),
      );

      var lastReceived = 0;
      final savedPath = await service.downloadModel(
        LocalModelCatalog.qwen25_1_5b,
        onProgress: (received, total) => lastReceived = received,
      );

      expect(lastReceived, 1024);
      expect(await File(savedPath).exists(), isTrue);
      expect(await File('$savedPath.part').exists(), isFalse);

      final info = await service.inspectLocalModel(LocalModelCatalog.qwen25_1_5b);
      expect(info?.sizeBytes, 1024);

      await service.deleteModel(LocalModelCatalog.qwen25_1_5b);
      expect(await File(savedPath).exists(), isFalse);
    });

    test('ModelDownloadService resumes via HTTP Range after mid-stream failure', () async {
      final tempDir = await Directory.systemTemp.createTemp('pp_resume_test_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final fullPayload = List<int>.generate(1024, (i) => i % 256);
      var attempt = 0;
      String? capturedRangeHeader;

      final service = ModelDownloadService(
        baseDirProvider: () async => tempDir,
        clientFactory: () => MockClient.streaming((request, bodyStream) async {
          attempt += 1;
          if (attempt == 1) {
            // 第一次下载：吐出前 512 字节后模拟网络断流
            final controller = StreamController<List<int>>();
            controller.add(fullPayload.sublist(0, 512));
            controller.addError(const SocketException('Connection reset by peer'));
            unawaited(controller.close());
            return http.StreamedResponse(
              controller.stream,
              200,
              contentLength: fullPayload.length,
            );
          }

          // 第二次下载：必须带上 Range: bytes=512- 并返回 206 Partial Content
          capturedRangeHeader = request.headers['Range'];
          final remaining = fullPayload.sublist(512);
          return http.StreamedResponse(
            Stream.value(remaining),
            206,
            contentLength: remaining.length,
          );
        }),
      );

      // 第 1 次应报错，但保留 512 字节的 .part 断点
      await expectLater(
        service.downloadModel(
          LocalModelCatalog.qwen25_1_5b,
          onProgress: (_, _) {},
        ),
        throwsA(isA<SocketException>()),
      );
      expect(await service.inspectPartialBytes(LocalModelCatalog.qwen25_1_5b), 512);

      // 第 2 次应自动续传，拼出完整 1024 字节且内容与原始一致
      final savedPath = await service.downloadModel(
        LocalModelCatalog.qwen25_1_5b,
        onProgress: (_, _) {},
      );
      expect(capturedRangeHeader, 'bytes=512-');
      expect(await File(savedPath).readAsBytes(), fullPayload);
      expect(await service.inspectPartialBytes(LocalModelCatalog.qwen25_1_5b), 0);
    });
  });
}
