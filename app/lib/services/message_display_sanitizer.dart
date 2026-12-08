import 'dart:convert';

/// M6a · 聊天展示去工程化净化器：
/// 1. 自动隐藏给 App 客户端消费的机器指令 JSON 代码块（如 `save_note` / `multi_action`），
///    让用户只看到自然中文回复与精致行动卡片；
/// 2. 将云端/端侧英文工具名映射为通俗易懂的中文动作描述。
class MessageDisplaySanitizer {
  const MessageDisplaySanitizer._();

  static final RegExp _fencedJsonRe = RegExp(
    r'```(?:json)?\s*(\{[\s\S]*?\})\s*```',
    caseSensitive: false,
  );

  static const Set<String> _protocolActions = {
    'save_note',
    'multi_action',
    'create_calendar_event',
    'create_reminder',
  };

  /// 剥离机器协议 JSON 代码块，保留正文与其他普通代码片段（如 Python/Dart 示例）。
  static String stripProtocolBlocks(String raw) {
    if (raw.isEmpty) return raw;
    final cleaned = raw.replaceAllMapped(_fencedJsonRe, (match) {
      final jsonBody = match.group(1) ?? '';
      try {
        final decoded = jsonDecode(jsonBody);
        if (decoded is Map<String, dynamic>) {
          final action = decoded['action']?.toString() ?? '';
          if (_protocolActions.contains(action)) {
            return '';
          }
        }
      } catch (_) {
        // 非法或普通 JSON 代码块保留展示
      }
      return match.group(0) ?? '';
    });
    return cleaned.replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
  }

  /// 将英文工具名转换为自然中文展示文案，彻底隐藏工程术语。
  static String friendlyToolLabel(String toolName, {required bool completed}) {
    final actionText = switch (toolName) {
      'get_calendar_free_slots' => '检查手机空闲时段（已脱敏）',
      'search_calendar_events' => '本地检索匹配日程',
      'get_schedule_and_tasks_snapshot' => '采集本地日程与逾期待办快照',
      'propose_reschedule_plan' => '验算并生成批量重排方案',
      'create_calendar_event' => '准备写入系统日历',
      'update_calendar_event' => '准备修改系统日历',
      'delete_calendar_event' => '准备删除系统日历',
      'create_reminder' => '准备写入系统提醒事项',
      'get_current_time' => '核对当前日期与时间',
      'get_weather' => '查询实时天气',
      _ => '执行智能动作',
    };
    return completed ? '已完成 · $actionText' : '正在$actionText…';
  }
}
