import 'dart:convert';

/// 与后端 `docs/milestones/M1-云端流式通车/API.md` 严格 1:1 对应的 6 类结构化 SSE 事件。
/// 使用 Dart 3 `sealed class`（≈ Swift 带关联值的 enum），让 switch 在编译期做穷尽检查。
sealed class SseEvent {
  const SseEvent({required this.eventId, required this.runId});

  final int eventId;
  final String runId;

  /// 将单帧 SSE 的 `id` / `event` / `data` 字段解析为强类型事件对象。
  /// 遇到空数据、非法 JSON 或未知事件类型时返回 null（调用方安全忽略）。
  static SseEvent? fromFrame({
    required String id,
    required String event,
    required String data,
  }) {
    if (event.isEmpty || data.isEmpty) {
      return null;
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(data);
    } on FormatException {
      return null;
    }
    if (decoded is! Map<String, dynamic>) {
      return null;
    }

    final eventId = int.tryParse(id.trim()) ?? 0;
    final runId = decoded['run_id']?.toString() ?? '';
    final rawPayload = decoded['payload'];
    final payload = rawPayload is Map<String, dynamic>
        ? rawPayload
        : <String, dynamic>{};

    return switch (event.trim()) {
      'status' => StatusEvent(
        eventId: eventId,
        runId: runId,
        stage: payload['stage']?.toString() ?? 'thinking',
      ),
      'plan_update' => _parsePlanUpdate(
        eventId: eventId,
        runId: runId,
        payload: payload,
      ),
      'tool_start' => ToolStartEvent(
        eventId: eventId,
        runId: runId,
        tool: payload['tool']?.toString() ?? 'unknown',
        args: payload['args'] is Map<String, dynamic>
            ? payload['args'] as Map<String, dynamic>
            : <String, dynamic>{},
      ),
      'tool_end' => ToolEndEvent(
        eventId: eventId,
        runId: runId,
        tool: payload['tool']?.toString() ?? 'unknown',
        result: payload['result']?.toString() ?? '',
      ),
      'delta' => DeltaEvent(
        eventId: eventId,
        runId: runId,
        text: payload['text']?.toString() ?? '',
      ),
      'action_required' => _parseActionRequired(
        eventId: eventId,
        runId: runId,
        payload: payload,
      ),
      'error' => ErrorEvent(
        eventId: eventId,
        runId: runId,
        code: payload['code']?.toString() ?? 'INTERNAL',
        message: payload['message']?.toString() ?? '服务开小差了，请稍后重试。',
      ),
      'done' => _parseDone(eventId: eventId, runId: runId, payload: payload),
      _ => null,
    };
  }

  static PlanUpdateEvent _parsePlanUpdate({
    required int eventId,
    required String runId,
    required Map<String, dynamic> payload,
  }) {
    final rawSteps = payload['steps'];
    final steps = <AgentPlanStep>[];
    if (rawSteps is List) {
      for (final item in rawSteps) {
        if (item is Map) {
          final map = Map<String, dynamic>.from(item);
          steps.add(
            AgentPlanStep(
              id: map['id']?.toString() ?? '',
              title: map['title']?.toString() ?? '',
              domain: map['domain']?.toString() ?? 'cloud',
              status: map['status']?.toString() ?? 'pending',
              detail: map['detail']?.toString() ?? '',
              latencyMs: (map['latency_ms'] as num?)?.toInt(),
            ),
          );
        }
      }
    }
    return PlanUpdateEvent(
      eventId: eventId,
      runId: runId,
      goal: payload['goal']?.toString() ?? '',
      steps: steps,
    );
  }

  static ActionRequiredEvent _parseActionRequired({
    required int eventId,
    required String runId,
    required Map<String, dynamic> payload,
  }) {
    final rawKind = payload['kind']?.toString() ?? 'client_tool_request';
    final kind = switch (rawKind) {
      'approval' => ActionRequiredKind.approval,
      'batch_reschedule_approval' => ActionRequiredKind.batchRescheduleApproval,
      _ => ActionRequiredKind.clientTool,
    };
    return ActionRequiredEvent(
      eventId: eventId,
      runId: runId,
      actionId: payload['action_id']?.toString() ?? '',
      kind: kind,
      riskLevel: payload['risk_level']?.toString() ?? 'read_only',
      tool: payload['tool']?.toString() ?? 'unknown',
      idempotencyKey: payload['idempotency_key']?.toString() ?? '',
      summary: payload['summary']?.toString() ?? '',
      args: payload['args'] is Map<String, dynamic>
          ? payload['args'] as Map<String, dynamic>
          : <String, dynamic>{},
    );
  }

  static DoneEvent _parseDone({
    required int eventId,
    required String runId,
    required Map<String, dynamic> payload,
  }) {
    final usage = payload['usage'];
    final usageMap = usage is Map<String, dynamic>
        ? usage
        : <String, dynamic>{};
    return DoneEvent(
      eventId: eventId,
      runId: runId,
      source: payload['source']?.toString() ?? 'cloud',
      latencyMs: (payload['latency_ms'] as num?)?.toInt() ?? 0,
      promptTokens: (usageMap['prompt_tokens'] as num?)?.toInt() ?? 0,
      completionTokens: (usageMap['completion_tokens'] as num?)?.toInt() ?? 0,
    );
  }
}

final class StatusEvent extends SseEvent {
  const StatusEvent({
    required super.eventId,
    required super.runId,
    required this.stage,
  });

  final String stage;
}

final class ToolStartEvent extends SseEvent {
  const ToolStartEvent({
    required super.eventId,
    required super.runId,
    required this.tool,
    required this.args,
  });

  final String tool;
  final Map<String, dynamic> args;
}

final class ToolEndEvent extends SseEvent {
  const ToolEndEvent({
    required super.eventId,
    required super.runId,
    required this.tool,
    required this.result,
  });

  final String tool;
  final String result;
}

final class DeltaEvent extends SseEvent {
  const DeltaEvent({
    required super.eventId,
    required super.runId,
    required this.text,
  });

  final String text;
}

final class ErrorEvent extends SseEvent {
  const ErrorEvent({
    required super.eventId,
    required super.runId,
    required this.code,
    required this.message,
  });

  final String code;
  final String message;
}

final class DoneEvent extends SseEvent {
  const DoneEvent({
    required super.eventId,
    required super.runId,
    required this.source,
    required this.latencyMs,
    required this.promptTokens,
    required this.completionTokens,
    this.ttftMs,
    this.tokensPerSecond,
  });

  final String source;
  final int latencyMs;
  final int promptTokens;
  final int completionTokens;
  final int? ttftMs;
  final double? tokensPerSecond;
}

/// M7：Agent 多步规划轨迹的单步状态。
class AgentPlanStep {
  const AgentPlanStep({
    required this.id,
    required this.title,
    required this.domain,
    required this.status,
    this.detail = '',
    this.latencyMs,
  });

  final String id;
  final String title;

  /// `cloud` / `edge` / `verify` / `approval`
  final String domain;

  /// `pending` / `running` / `done` / `failed`
  final String status;
  final String detail;
  final int? latencyMs;
}

/// M7 新增：服务端推送的实时规划步骤更新事件。
final class PlanUpdateEvent extends SseEvent {
  const PlanUpdateEvent({
    required super.eventId,
    required super.runId,
    required this.goal,
    required this.steps,
  });

  final String goal;
  final List<AgentPlanStep> steps;
}

/// M4/M7 新增：服务端 LangGraph interrupt 挂起后向客户端发出的动作请求类别。
enum ActionRequiredKind {
  /// M4b/M7：只读客户端工具（如空闲时段/日程快照，静默执行无需弹窗打扰）。
  clientTool,

  /// M4c：单条涉及修改/删除/写入系统日历或提醒的操作，必须弹窗等待用户明确审批。
  approval,

  /// M7：批量重排 Before/After 时间轴审批卡，经确定性校验器验算后一键批准执行。
  batchRescheduleApproval,
}

/// M4 增量扩展到 `sealed class SseEvent` 的第 7 类事件。
final class ActionRequiredEvent extends SseEvent {
  const ActionRequiredEvent({
    required super.eventId,
    required super.runId,
    required this.actionId,
    required this.kind,
    required this.riskLevel,
    required this.tool,
    required this.idempotencyKey,
    required this.summary,
    required this.args,
  });

  final String actionId;
  final ActionRequiredKind kind;
  final String riskLevel;
  final String tool;
  final String idempotencyKey;
  final String summary;
  final Map<String, dynamic> args;
}
