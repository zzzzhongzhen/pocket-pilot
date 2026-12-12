import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pocket_pilot/models/chat_event.dart';
import 'package:pocket_pilot/models/local_model_info.dart';
import 'package:pocket_pilot/models/user_memory.dart';
import 'package:pocket_pilot/services/chat_engine.dart';
import 'package:pocket_pilot/services/hybrid_router.dart';
import 'package:pocket_pilot/services/hybrid_router_engine.dart';
import 'package:pocket_pilot/services/local_llm_bridge.dart';
import 'package:pocket_pilot/services/local_llm_chat_engine.dart';
import 'package:pocket_pilot/services/local_prompt_builder.dart';
import 'package:pocket_pilot/services/offline_hybrid_rag.dart';
import 'package:pocket_pilot/storage/local_memory_store.dart';
import 'package:pocket_pilot/storage/local_notes_store.dart';

class _CapturingLocalBridge implements LocalLlmBridge {
  final StreamController<NativeLlmEvent> _controller =
      StreamController<NativeLlmEvent>.broadcast();

  String? lastPrompt;
  double? lastTemperature;
  double? lastTopP;
  int? lastTopK;
  double? lastMinP;
  double? lastRepeatPenalty;

  @override
  Stream<NativeLlmEvent> get events => _controller.stream;

  @override
  Future<void> loadModel({
    required String modelPath,
    int nCtx = 2048,
    int nThreads = 4,
  }) async {
    _controller.add(
      const NativeLlmEvent(
        type: 'status',
        runId: '',
        stage: 'loading_model',
      ),
    );
  }

  @override
  Future<void> unloadModel() async {}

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
    lastPrompt = prompt;
    lastTemperature = temperature;
    lastTopP = topP;
    lastTopK = topK;
    lastMinP = minP;
    lastRepeatPenalty = repeatPenalty;

    scheduleMicrotask(() {
      _controller.add(
        NativeLlmEvent(type: 'token', runId: runId, text: '已为你确认，'),
      );
      _controller.add(
        NativeLlmEvent(type: 'token', runId: runId, text: '护照在书房抽屉。'),
      );
      _controller.add(
        NativeLlmEvent(
          type: 'done',
          runId: runId,
          latencyMs: 820,
          ttftMs: 210,
          completionTokens: 16,
          tokensPerSecond: 26.2,
        ),
      );
    });
  }

  @override
  Future<void> stopGeneration({required String runId}) async {}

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
}

class _ForbiddenCloudEngine implements ChatEngine {
  int callCount = 0;

  @override
  ChatStreamHandle sendMessage({
    required String userId,
    required String threadId,
    required String message,
    List<String> memoryContext = const [],
  }) {
    callCount += 1;
    throw StateError('localOnly 模式严禁调用云端引擎');
  }
}

void main() {
  group('M5a 端侧推理质量根因修复验证', () {
    test('Utf8StreamByteDecoder 拆字节流式拼接中文与 Emoji 零丢字零乱码', () {
      const expected = '深圳明天有阵雨，记得带伞🌧️护照在书房抽屉！';
      final rawBytes = utf8.encode(expected);
      final decoder = Utf8StreamByteDecoder();
      final out = StringBuffer();

      // 故意按 1 字节 / 2 字节极端切分模拟 Qwen Byte-Level BPE 跨 token 拆中文
      for (var i = 0; i < rawBytes.length;) {
        final chunkSize = (i % 3 == 0) ? 1 : 2;
        final end = (i + chunkSize).clamp(0, rawBytes.length);
        out.write(decoder.addBytes(rawBytes.sublist(i, end)));
        i = end;
      }
      out.write(decoder.flush());

      expect(out.toString(), equals(expected));
      expect(out.toString().contains('\uFFFD'), isFalse);
    });

    test('LocalPromptBuilder 注入当前日期星期并裁剪最近 3 轮多轮上下文', () {
      final history = [
        for (var i = 1; i <= 5; i++) ...[
          ChatHistoryTurn(role: 'user', content: '第$i轮问题'),
          ChatHistoryTurn(
            role: 'assistant',
            content: '第$i轮回答${'很长的背景说明' * 40}',
          ),
        ],
      ];

      final prompt = LocalPromptBuilder.buildChatMlPrompt(
        userMessage: '那刚才说的那个地址在哪里？',
        memoryContext: const ['我住在深圳南山'],
        history: history,
        now: DateTime(2026, 12, 7, 21, 30),
      );

      // 注入日期与星期
      expect(prompt, contains('2026-12-07'));
      expect(prompt, contains('周一'));
      // 保留最近 3 轮（第3/4/5轮），丢弃更早的第1/2轮防爆 nCtx
      expect(prompt, isNot(contains('第1轮问题')));
      expect(prompt, isNot(contains('第2轮问题')));
      expect(prompt, contains('第3轮问题'));
      expect(prompt, contains('第5轮问题'));
      // 包含本地召回记忆与当前用户输入
      expect(prompt, contains('我住在深圳南山'));
      expect(prompt, contains('<|im_start|>user\n那刚才说的那个地址在哪里？<|im_end|>'));
    });

    test('forceLocal（localOnly 模式）启用本地离线 RAG 且绝不调用云端，同时透传多轮历史', () async {
      final notesRepo = InMemoryNotesStore();
      final memoryRepo = InMemoryMemoryStore();
      await notesRepo.addNote(
        content: '护照和社保卡放在书房第二个抽屉里',
        tags: const ['证件'],
      );
      await memoryRepo.upsertMemory(
        const ExtractedMemory(
          category: MemoryCategory.habit,
          factKey: 'fitness_schedule',
          content: '我平时周二晚上固定健身',
          isPrivate: false,
        ),
      );

      final bridge = _CapturingLocalBridge();
      final localEngine = LocalLlmChatEngine(
        bridge: bridge,
        activeModelResolver: () => const LocalModelRecord(
          spec: LocalModelCatalog.qwen25_1_5b,
          status: ModelDownloadStatus.ready,
          localPath: '/tmp/qwen25.gguf',
        ),
      );
      final cloudEngine = _ForbiddenCloudEngine();

      final hybrid = HybridRouterEngine(
        router: const HybridRouter(),
        ragService: OfflineHybridRagService(),
        cloudEngine: cloudEngine,
        localEngine: localEngine,
        notesRepository: notesRepo,
        memoryRepository: memoryRepo,
        localModelReadyResolver: () => true,
        forceLocal: true,
      );

      final handle = hybrid.sendMessageWithHistory(
        userId: 'u1',
        threadId: 't1',
        message: '我的护照放哪儿了？',
        history: const [
          ChatHistoryTurn(role: 'user', content: '明天准备去办签证'),
          ChatHistoryTurn(role: 'assistant', content: '好的，办签证通常需要携带护照。'),
        ],
      );

      final events = await handle.stream.toList();
      final recalled = await handle.recalledMemoriesFuture!;

      expect(cloudEngine.callCount, 0);
      expect(handle.routeDecision?.target, RouteTarget.local);
      expect(recalled.any((m) => m.contains('护照')), isTrue);
      expect(bridge.lastPrompt, contains('护照和社保卡放在书房第二个抽屉里'));
      expect(bridge.lastPrompt, contains('明天准备去办签证'));
      expect(bridge.lastTemperature, lessThanOrEqualTo(0.5));
      expect(bridge.lastRepeatPenalty, greaterThan(1.0));
      expect(bridge.lastTopP, lessThan(1.0));
      expect(bridge.lastTopK, greaterThan(0));

      final done = events.whereType<DoneEvent>().single;
      expect(done.source, 'local');
      expect(done.ttftMs, 210);
      expect(done.tokensPerSecond, closeTo(26.2, 0.01));
    });
  });
}
