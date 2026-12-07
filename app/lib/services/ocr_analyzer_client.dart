import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../config/app_config.dart';
import '../models/chat_event.dart';
import '../models/local_model_info.dart';
import '../models/user_memory.dart';
import 'chat_engine.dart';
import 'hybrid_router.dart';

/// 截图 OCR 语义理解结构化输出（由端侧 Qwen 或云端 /api/v1/ocr/analyze 产出）。
class OcrSemanticResult {
  const OcrSemanticResult({
    required this.source,
    required this.title,
    this.start,
    this.end,
    this.location,
    this.summary,
    this.advice,
    this.memoryCandidates = const [],
  });

  /// `local_llm` | `cloud_llm`
  final String source;
  final String title;
  final DateTime? start;
  final DateTime? end;
  final String? location;
  final String? summary;
  final String? advice;
  final List<ExtractedMemory> memoryCandidates;
}

/// 端云分级截图语义理解接口（策略 A）：
/// 1. 隐私内容 / 仅本地模式：100% 锁端侧（0 网络请求）；
/// 2. 非隐私内容：若端侧 GGUF 已下载优先走端侧；未下载且在线时本地 PII 脱敏后走 `/api/v1/ocr/analyze`。
abstract interface class OcrSemanticAnalyzer {
  Future<OcrSemanticResult?> analyze({
    required String rawOcrText,
    required DateTime now,
    required InferenceMode mode,
    required bool localModelReady,
    required List<String> memoryContext,
    required List<({DateTime start, DateTime end})> busySlots,
    bool forceCloudIfAllowed = false,
  });
}

class HybridOcrSemanticAnalyzer implements OcrSemanticAnalyzer {
  HybridOcrSemanticAnalyzer({
    required this.localEngine,
    String? baseUrl,
    http.Client Function()? clientFactory,
    this.cloudTimeout = const Duration(seconds: 15),
  }) : _baseUrl = baseUrl ?? AppConfig.apiBaseUrl,
       _clientFactory = clientFactory ?? http.Client.new;

  final ChatEngine localEngine;
  final String _baseUrl;
  final http.Client Function() _clientFactory;
  final Duration cloudTimeout;

  @override
  Future<OcrSemanticResult?> analyze({
    required String rawOcrText,
    required DateTime now,
    required InferenceMode mode,
    required bool localModelReady,
    required List<String> memoryContext,
    required List<({DateTime start, DateTime end})> busySlots,
    bool forceCloudIfAllowed = false,
  }) async {
    final trimmed = rawOcrText.trim();
    if (trimmed.isEmpty) return null;

    final isPrivate = HybridRouter.isPrivacySensitive(trimmed);

    // 规则 1：隐私命中或仅本地隐私模式 → 严格 0 网络请求，仅在端侧模型就绪时走端侧推理
    if (isPrivate || mode == InferenceMode.localOnly) {
      if (!localModelReady) return null;
      return _analyzeWithLocalLlm(
        ocrText: trimmed,
        now: now,
        memoryContext: memoryContext,
        forcePrivateMemories: true,
      );
    }

    // 规则 2（策略 A）：非隐私内容，若端侧模型已就绪且未显式要求云端增强，优先本地零出端理解
    if (localModelReady && !forceCloudIfAllowed) {
      final localRes = await _analyzeWithLocalLlm(
        ocrText: trimmed,
        now: now,
        memoryContext: memoryContext,
        forcePrivateMemories: false,
      );
      if (localRes != null) return localRes;
    }

    // 规则 3：非隐私 + 端云协同/优先云端 → 本地 PII 二次打码脱敏后仅传纯文本至 /api/v1/ocr/analyze
    return _analyzeWithCloud(
      ocrText: HybridRouter.maskPiiForCloud(trimmed),
      now: now,
      memoryContext: memoryContext,
      busySlots: busySlots,
    );
  }

  Future<OcrSemanticResult?> _analyzeWithLocalLlm({
    required String ocrText,
    required DateTime now,
    required List<String> memoryContext,
    required bool forcePrivateMemories,
  }) async {
    final prompt =
        '请理解下面手机截图的离线 OCR 文本（忽略顶部状态栏时间和信号），仅输出 JSON：\n'
        '{"title":"事件标题","start_iso":"YYYY-MM-DDTHH:MM:SS或null","end_iso":"YYYY-MM-DDTHH:MM:SS或null",'
        '"location":"地点","summary":"一句话说明截图意思","advice":"简短行前建议"}\n'
        '当前时间：${now.toIso8601String()}\n'
        '截图文本：\n$ocrText';

    final handle = localEngine.sendMessage(
      userId: AppConfig.defaultUserId,
      threadId: 'ocr_local_${now.millisecondsSinceEpoch}',
      message: prompt,
      memoryContext: memoryContext,
    );

    final buf = StringBuffer();
    try {
      await for (final ev in handle.stream.timeout(const Duration(seconds: 25))) {
        if (ev is DeltaEvent) {
          buf.write(ev.text);
        } else if (ev is ErrorEvent) {
          return null;
        }
      }
    } catch (_) {
      unawaited(handle.cancel());
      return null;
    }

    return _parseStructuredJson(
      buf.toString(),
      source: 'local_llm',
      forcePrivate: forcePrivateMemories,
    );
  }

  Future<OcrSemanticResult?> _analyzeWithCloud({
    required String ocrText,
    required DateTime now,
    required List<String> memoryContext,
    required List<({DateTime start, DateTime end})> busySlots,
  }) async {
    final client = _clientFactory();
    try {
      final resp = await client
          .post(
            Uri.parse('$_baseUrl/api/v1/ocr/analyze'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'ocr_text': ocrText,
              'now_iso': now.toIso8601String(),
              'memory_context': memoryContext,
              'busy_slots': [
                for (final s in busySlots)
                  {
                    'start_iso': s.start.toIso8601String(),
                    'end_iso': s.end.toIso8601String(),
                  },
              ],
            }),
          )
          .timeout(cloudTimeout);
      if (resp.statusCode != 200) return null;
      return _parseStructuredJson(
        utf8.decode(resp.bodyBytes),
        source: 'cloud_llm',
        forcePrivate: false,
      );
    } catch (_) {
      return null;
    } finally {
      client.close();
    }
  }

  static OcrSemanticResult? _parseStructuredJson(
    String raw, {
    required String source,
    required bool forcePrivate,
  }) {
    final fenced = RegExp(
      r'```(?:json)?\s*(\{[\s\S]*?\})\s*```',
      caseSensitive: false,
    ).firstMatch(raw);
    String? candidate = fenced?.group(1);
    if (candidate == null) {
      final start = raw.indexOf('{');
      final end = raw.lastIndexOf('}');
      if (start >= 0 && end > start) {
        candidate = raw.substring(start, end + 1);
      }
    }
    if (candidate == null) return null;

    try {
      final decoded = jsonDecode(candidate);
      if (decoded is! Map<String, dynamic>) return null;
      final title = decoded['title']?.toString().trim() ?? '';
      if (title.isEmpty) return null;

      final startDt = DateTime.tryParse(decoded['start_iso']?.toString() ?? '');
      final endDt = DateTime.tryParse(decoded['end_iso']?.toString() ?? '');
      final rawMemories = decoded['memory_candidates'];
      final candidates = <ExtractedMemory>[];
      if (rawMemories is List) {
        for (final item in rawMemories) {
          if (item is Map) {
            final content = item['content']?.toString().trim() ?? '';
            if (content.isEmpty) continue;
            final cat = UserMemory.parseCategory(
              item['category']?.toString() ?? 'fact',
            );
            final priv =
                forcePrivate ||
                item['is_private'] == true ||
                HybridRouter.isPrivacySensitive(content);
            candidates.add(
              ExtractedMemory(
                category: cat,
                factKey: 'ocr_${cat.name}_${_fnv1a(content)}',
                content: content,
                isPrivate: priv,
              ),
            );
          }
        }
      }

      return OcrSemanticResult(
        source: source,
        title: title,
        start: startDt,
        end: (startDt != null && endDt != null && endDt.isAfter(startDt))
            ? endDt
            : startDt?.add(const Duration(hours: 1)),
        location: decoded['location']?.toString().trim(),
        summary: decoded['summary']?.toString().trim(),
        advice: decoded['advice']?.toString().trim(),
        memoryCandidates: candidates,
      );
    } catch (_) {
      return null;
    }
  }

  static String _fnv1a(String input) {
    var hash = 0x811c9dc5;
    for (final unit in input.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0x7fffffff;
    }
    return hash.toRadixString(16);
  }
}

class FakeOcrSemanticAnalyzer implements OcrSemanticAnalyzer {
  FakeOcrSemanticAnalyzer({this.nextResult});

  OcrSemanticResult? nextResult;
  int callCount = 0;

  @override
  Future<OcrSemanticResult?> analyze({
    required String rawOcrText,
    required DateTime now,
    required InferenceMode mode,
    required bool localModelReady,
    required List<String> memoryContext,
    required List<({DateTime start, DateTime end})> busySlots,
    bool forceCloudIfAllowed = false,
  }) async {
    callCount += 1;
    return nextResult;
  }
}
