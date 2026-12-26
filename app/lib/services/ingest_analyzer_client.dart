import 'dart:convert';

import 'package:http/http.dart' as http;

import '../config/app_config.dart';
import '../models/ledger_entry.dart';
import '../models/shot_memory.dart';
import '../models/unified_action_draft.dart';
import 'hybrid_router.dart';
import 'local_intent_extractor.dart';
import 'ocr_schedule_parser.dart';
import 'receipt_ocr_parser.dart';

typedef LocalGbnfDraftExtractorFn =
    Future<LocalDraftExtractionResult?> Function(
      String text, {
      DateTime? now,
      bool isOcrBatch,
    });

class ShotsSummaryResult {
  const ShotsSummaryResult({
    required this.answer,
    required this.highlights,
  });

  final String answer;
  final List<String> highlights;
}

abstract interface class IngestAnalyzerClient {
  Future<IngestAnalysisBundle> analyze({
    required List<String> texts,
    String userPrompt = '',
    bool forceLocalOnly = false,
    DateTime? now,
  });

  Future<ShotsSummaryResult> summarizeShots({
    required String query,
    required List<ShotMemory> shots,
    bool forceLocalOnly = false,
  });
}

/// M10b/M11 · 多模态/多图关联分析客户端：
/// - 联网且非隐私锁定时调用 `/api/v1/ingest/analyze`（外发前脱敏，严禁传原图）；
/// - 离线、隐私或云端不可达时：优先使用端侧 Qwen2.5 + 数组 GBNF 语义拆解（标准账单长截图保留确定性表格解析），
///   端侧模型未就绪时再降级至本地确定性规则兜底。
class HttpIngestAnalyzerClient implements IngestAnalyzerClient {
  HttpIngestAnalyzerClient({
    String? baseUrl,
    http.Client? httpClient,
    this.localDraftExtractor,
  }) : _baseUrl = (baseUrl ?? AppConfig.apiBaseUrl).replaceAll(RegExp(r'/$'), ''),
       _client = httpClient ?? http.Client();

  final String _baseUrl;
  final http.Client _client;
  final LocalGbnfDraftExtractorFn? localDraftExtractor;

  @override
  Future<IngestAnalysisBundle> analyze({
    required List<String> texts,
    String userPrompt = '',
    bool forceLocalOnly = false,
    DateTime? now,
  }) async {
    final refNow = now ?? DateTime.now();
    final cleaned = texts.map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    if (cleaned.isEmpty && userPrompt.trim().isNotEmpty) {
      cleaned.add(userPrompt.trim());
    }
    if (cleaned.isEmpty) {
      return const IngestAnalysisBundle(
        relation: IngestRelation.single,
        relationReason: '未检测到有效文本内容',
        summary: '空白输入',
        drafts: [],
      );
    }

    final hasHardPrivacy =
        cleaned.any(HybridRouter.isPrivacySensitive) ||
        HybridRouter.isPrivacySensitive(userPrompt);

    if (!forceLocalOnly && !hasHardPrivacy) {
      try {
        final maskedTexts = cleaned.map(HybridRouter.maskPiiForCloud).toList();
        final maskedPrompt = HybridRouter.maskPiiForCloud(userPrompt);
        final uri = Uri.parse('$_baseUrl/api/v1/ingest/analyze');
        final resp = await _client
            .post(
              uri,
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({
                'texts': maskedTexts,
                'user_prompt': maskedPrompt,
                'now_iso': refNow.toIso8601String(),
              }),
            )
            .timeout(const Duration(seconds: 10));
        if (resp.statusCode == 200) {
          final decoded = jsonDecode(resp.body);
          if (decoded is Map) {
            final bundle = IngestAnalysisBundle.fromJson(
              Map<String, Object?>.from(decoded),
            );
            if (bundle.drafts.isNotEmpty) {
              return bundle;
            }
          }
        }
      } catch (_) {
        // 云端不可达或超时时静默降级为端侧模型/规则拆解
      }
    }

    if (localDraftExtractor != null) {
      final gbnfBundle = await _tryLocalGbnfAnalyze(
        texts: cleaned,
        userPrompt: userPrompt,
        now: refNow,
      );
      if (gbnfBundle != null && gbnfBundle.drafts.isNotEmpty) {
        return gbnfBundle;
      }
    }

    return localFallbackAnalyze(
      texts: cleaned,
      userPrompt: userPrompt,
      now: refNow,
    );
  }

  Future<IngestAnalysisBundle?> _tryLocalGbnfAnalyze({
    required List<String> texts,
    required String userPrompt,
    required DateTime now,
  }) async {
    final extractor = localDraftExtractor;
    if (extractor == null) return null;

    final receiptParser = ReceiptOcrParser();
    final drafts = <UnifiedActionDraft>[];
    final nonReceiptSegments = <String>[];

    for (var i = 0; i < texts.length; i++) {
      final raw = texts[i];
      if (ReceiptOcrParser.isReceiptOrPaymentText(raw)) {
        final batch = await receiptParser.parseBatch(raw, now: now);
        for (final item in batch) {
          drafts.add(
            UnifiedActionDraft(
              id: 'local_rcpt_${i}_${drafts.length}',
              kind: UnifiedActionKind.ledger,
              title: item.merchant,
              amount: item.amount,
              category: item.category,
              isIncome: item.type == LedgerEntryType.income,
              startTime: item.occurredAt,
              location: item.address,
              notes: item.note,
              sourceIndices: [i + 1],
            ),
          );
        }
      } else {
        nonReceiptSegments.add(
          texts.length > 1 ? '[素材#${i + 1}]\n$raw' : raw,
        );
      }
    }

    if (nonReceiptSegments.isNotEmpty) {
      final combined = [
        if (userPrompt.trim().isNotEmpty) '用户补充：${userPrompt.trim()}',
        ...nonReceiptSegments,
      ].join('\n\n');
      final clipped =
          combined.length > 1200 ? combined.substring(0, 1200) : combined;
      try {
        final extracted = await extractor(
          clipped,
          now: now,
          isOcrBatch: true,
        );
        if (extracted != null && extracted.hasActionableDrafts) {
          for (final d in extracted.drafts) {
            drafts.add(
              UnifiedActionDraft(
                id: 'local_gbnf_${drafts.length}',
                kind: d.kind,
                title: d.title,
                amount: d.amount,
                category: d.category,
                isIncome: d.isIncome,
                startTime: d.startTime,
                endTime: d.endTime,
                location: d.location,
                notes: d.notes,
                sourceIndices: const [1],
              ),
            );
          }
        }
      } catch (_) {
        // 端侧推理失败时由外层兜底规则接管
      }
    }

    if (drafts.isEmpty) return null;
    return IngestAnalysisBundle(
      relation: texts.length <= 1
          ? IngestRelation.single
          : IngestRelation.separate,
      relationReason: '端侧 Qwen + 数组 GBNF 离线语义拆解（可编辑后确认入库）',
      summary: '端侧模型已为你拆解出 ${drafts.length} 条可编辑记录，确认后一键入库：',
      drafts: drafts,
    );
  }

  static Future<IngestAnalysisBundle> localFallbackAnalyze({
    required List<String> texts,
    String userPrompt = '',
    DateTime? now,
  }) async {
    final refNow = now ?? DateTime.now();
    final receiptParser = ReceiptOcrParser();
    final drafts = <UnifiedActionDraft>[];

    for (var i = 0; i < texts.length; i++) {
      final raw = texts[i];
      if (ReceiptOcrParser.isReceiptOrPaymentText(raw)) {
        final batch = await receiptParser.parseBatch(raw, now: refNow);
        for (final item in batch) {
          drafts.add(
            UnifiedActionDraft(
              id: 'local_${i}_${drafts.length}',
              kind: UnifiedActionKind.ledger,
              title: item.merchant,
              amount: item.amount,
              category: item.category,
              isIncome: item.type == LedgerEntryType.income,
              startTime: item.occurredAt,
              location: item.address,
              notes: item.note,
              sourceIndices: [i + 1],
            ),
          );
        }
        continue;
      }

      final sched = OcrScheduleParser.parse(raw, now: refNow);
      if (!sched.isDegraded) {
        final isReminder = RegExp(r'提醒|必须|截止|到期|出保|续费|取件码').hasMatch(raw);
        drafts.add(
          UnifiedActionDraft(
            id: 'local_${i}_${drafts.length}',
            kind: isReminder
                ? UnifiedActionKind.reminder
                : UnifiedActionKind.calendar,
            title: sched.title,
            startTime: sched.start,
            endTime: sched.end,
            location: sched.location ?? '',
            notes: raw,
            sourceIndices: [i + 1],
          ),
        );
      } else {
        final firstLine = raw.split('\n').first.trim();
        drafts.add(
          UnifiedActionDraft(
            id: 'local_${i}_${drafts.length}',
            kind: UnifiedActionKind.note,
            title: firstLine.length > 36
                ? '${firstLine.substring(0, 36)}…'
                : firstLine,
            notes: raw,
            sourceIndices: [i + 1],
          ),
        );
      }
    }

    final relation = texts.length <= 1
        ? IngestRelation.single
        : IngestRelation.separate;
    return IngestAnalysisBundle(
      relation: relation,
      relationReason: texts.length <= 1
          ? '端侧离线结构化解析（可随时编辑后保存）'
          : '端侧离线拆解为 ${drafts.length} 条独立待确认草稿',
      summary: '已整理 ${drafts.length} 条可执行记录',
      drafts: drafts,
    );
  }

  @override
  Future<ShotsSummaryResult> summarizeShots({
    required String query,
    required List<ShotMemory> shots,
    bool forceLocalOnly = false,
  }) async {
    if (shots.isEmpty) {
      return const ShotsSummaryResult(answer: '当前没有可归纳的截图记忆。', highlights: []);
    }
    final hasPrivacy = shots.any((s) => HybridRouter.isPrivacySensitive(s.ocrText));
    if (!forceLocalOnly && !hasPrivacy) {
      try {
        final uri = Uri.parse('$_baseUrl/api/v1/shots/summarize');
        final payload = {
          'query': HybridRouter.maskPiiForCloud(query),
          'items': [
            for (var i = 0; i < shots.take(15).length; i++)
              {
                'index': i + 1,
                'captured_date':
                    '${shots[i].capturedAt.year}-${shots[i].capturedAt.month.toString().padLeft(2, '0')}-${shots[i].capturedAt.day.toString().padLeft(2, '0')}',
                'summary': shots[i].summary,
                'ocr_text': HybridRouter.maskPiiForCloud(shots[i].ocrText),
              },
          ],
        };
        final resp = await _client
            .post(
              uri,
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode(payload),
            )
            .timeout(const Duration(seconds: 10));
        if (resp.statusCode == 200) {
          final decoded = jsonDecode(resp.body);
          if (decoded is Map) {
            return ShotsSummaryResult(
              answer: decoded['answer']?.toString() ?? '',
              highlights: [
                for (final h in (decoded['highlights'] as List<Object?>? ?? const []))
                  h.toString(),
              ],
            );
          }
        }
      } catch (_) {}
    }
    final top = shots.take(5).toList();
    return ShotsSummaryResult(
      answer: '共检索到 ${shots.length} 条相关截图，已为你离线提炼核心条目：',
      highlights: [
        for (var i = 0; i < top.length; i++)
          '${top[i].summary} [截图#${i + 1}]',
      ],
    );
  }
}
