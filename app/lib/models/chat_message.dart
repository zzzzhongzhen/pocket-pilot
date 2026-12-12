import '../services/morning_brief_analyzer.dart';
import '../services/multi_action_parser.dart';
import '../services/ocr_schedule_parser.dart';
import 'chat_event.dart';
import 'private_note.dart';
import 'routing_audit.dart';
import 'unified_action_draft.dart';

enum ChatRole { user, assistant }

enum ApprovalDecisionStatus { pending, executing, approved, cancelled }

/// M4c/M7：服务端 LangGraph interrupt 挂起后渲染在对话流中的审批卡片状态。
class PendingApprovalState {
  const PendingApprovalState({
    required this.event,
    this.decision = ApprovalDecisionStatus.pending,
    this.originalPrompt = '',
    this.executionSummary,
  });

  final ActionRequiredEvent event;
  final ApprovalDecisionStatus decision;
  final String originalPrompt;
  final String? executionSummary;

  PendingApprovalState copyWith({
    ApprovalDecisionStatus? decision,
    String? executionSummary,
  }) {
    return PendingApprovalState(
      event: event,
      decision: decision ?? this.decision,
      originalPrompt: originalPrompt,
      executionSummary: executionSummary ?? this.executionSummary,
    );
  }
}

/// 单次工具调用记录（用于对话气泡内展示工具卡片）。
class ToolCallRecord {
  const ToolCallRecord({
    required this.tool,
    required this.args,
    this.result,
    this.isCompleted = false,
  });

  final String tool;
  final Map<String, dynamic> args;
  final String? result;
  final bool isCompleted;

  ToolCallRecord copyWith({
    String? result,
    bool? isCompleted,
  }) {
    return ToolCallRecord(
      tool: tool,
      args: args,
      result: result ?? this.result,
      isCompleted: isCompleted ?? this.isCompleted,
    );
  }
}

/// 不可变消息实体，配合 Riverpod 触发精准局部刷新。
class ChatMessage {
  const ChatMessage({
    required this.id,
    required this.role,
    required this.text,
    this.toolCalls = const [],
    this.source,
    this.latencyMs,
    this.ttftMs,
    this.tokensPerSecond,
    this.isStreaming = false,
    this.isStopped = false,
    this.errorMessage,
    this.noteDraft,
    this.needsModelDownload = false,
    this.routeReason,
    this.recalledMemories = const [],
    this.pendingApproval,
    this.screenshotDraft,
    this.morningBrief,
    this.multiActionBundle,
    this.planGoal,
    this.planSteps = const [],
    this.routingAudit,
    this.unifiedDraftBundle,
    this.imagePaths = const [],
  });

  final String id;
  final ChatRole role;
  final String text;
  final List<ToolCallRecord> toolCalls;

  /// 处理来源标签：`cloud`（云端协同）或 M2 的 `local`（本地离线）。
  final String? source;
  final int? latencyMs;
  final int? ttftMs;
  final double? tokensPerSecond;
  final bool isStreaming;
  final bool isStopped;
  final String? errorMessage;

  /// ADR-2A：端侧模型提取出的「存入私人备忘」确认草稿。
  final NoteDraft? noteDraft;

  /// ADR-1A：未下载离线模型时触发对话流内下载引导卡片。
  final bool needsModelDownload;

  /// M3：端云路由决策理由（透明展示在气泡底部徽章）。
  final String? routeReason;

  /// M3：本次对话前本地离线 RAG 召回的相关记忆摘要。
  final List<String> recalledMemories;

  /// M4c：待用户审批的高危/日历写入确认卡状态。
  final PendingApprovalState? pendingApproval;

  /// M4d：离线截图 OCR 解析出的可编辑日程/备忘确认草稿。
  final ScreenshotDraftState? screenshotDraft;

  /// M4e：确定性排雷的今日晨间简报卡片。
  final MorningBriefReport? morningBrief;

  /// M6c：跨系统日历 + 提醒事项 + 长期记忆一键落地组合行动卡。
  final MultiActionBundleState? multiActionBundle;

  /// M7：多步规划与端云执行轨迹。
  final String? planGoal;
  final List<AgentPlanStep> planSteps;

  /// M8a：端云智能路由与隐私拦截审计快照。
  final RoutingAuditRecord? routingAudit;

  /// M10b：多模态/多图关联分析四合一可编辑行动草稿包。
  final IngestAnalysisBundle? unifiedDraftBundle;

  /// M10：用户发送的单张/多张本地图片缩略图路径（展示在对话气泡内，原图不出端）。
  final List<String> imagePaths;

  ChatMessage copyWith({
    String? text,
    List<ToolCallRecord>? toolCalls,
    String? source,
    int? latencyMs,
    int? ttftMs,
    double? tokensPerSecond,
    bool? isStreaming,
    bool? isStopped,
    String? errorMessage,
    NoteDraft? noteDraft,
    bool? needsModelDownload,
    String? routeReason,
    List<String>? recalledMemories,
    PendingApprovalState? pendingApproval,
    ScreenshotDraftState? screenshotDraft,
    MorningBriefReport? morningBrief,
    MultiActionBundleState? multiActionBundle,
    String? planGoal,
    List<AgentPlanStep>? planSteps,
    RoutingAuditRecord? routingAudit,
    IngestAnalysisBundle? unifiedDraftBundle,
    List<String>? imagePaths,
  }) {
    return ChatMessage(
      id: id,
      role: role,
      text: text ?? this.text,
      toolCalls: toolCalls ?? this.toolCalls,
      source: source ?? this.source,
      latencyMs: latencyMs ?? this.latencyMs,
      ttftMs: ttftMs ?? this.ttftMs,
      tokensPerSecond: tokensPerSecond ?? this.tokensPerSecond,
      isStreaming: isStreaming ?? this.isStreaming,
      isStopped: isStopped ?? this.isStopped,
      errorMessage: errorMessage ?? this.errorMessage,
      noteDraft: noteDraft ?? this.noteDraft,
      needsModelDownload: needsModelDownload ?? this.needsModelDownload,
      routeReason: routeReason ?? this.routeReason,
      recalledMemories: recalledMemories ?? this.recalledMemories,
      pendingApproval: pendingApproval ?? this.pendingApproval,
      screenshotDraft: screenshotDraft ?? this.screenshotDraft,
      morningBrief: morningBrief ?? this.morningBrief,
      multiActionBundle: multiActionBundle ?? this.multiActionBundle,
      planGoal: planGoal ?? this.planGoal,
      planSteps: planSteps ?? this.planSteps,
      routingAudit: routingAudit ?? this.routingAudit,
      unifiedDraftBundle: unifiedDraftBundle ?? this.unifiedDraftBundle,
      imagePaths: imagePaths ?? this.imagePaths,
    );
  }
}
