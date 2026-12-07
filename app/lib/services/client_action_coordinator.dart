import 'dart:async';

import '../models/calendar_event.dart';
import '../models/chat_event.dart';
import 'calendar_repository.dart';
import 'free_slot_calculator.dart';

/// 客户端原生动作执行回包（供提交到 `POST /api/v1/runs/{run_id}/resume`）。
class ClientActionOutcome {
  const ClientActionOutcome({
    required this.approved,
    required this.status,
    required this.result,
  });

  final bool approved;
  final String status;
  final Map<String, Object?> result;
}

/// M4b/M4c 客户端工具协调器：
/// - M4b：自动静默执行只读脱敏工具（`get_calendar_free_slots`），带超时保护与零标题泄漏保证；
/// - M4c 将在此基础上扩展审批写工具与本地幂等防重。
class ClientActionCoordinator {
  ClientActionCoordinator({
    required this.calendarRepository,
    this.clientToolTimeout = const Duration(seconds: 8),
  });

  final CalendarRepository calendarRepository;
  final Duration clientToolTimeout;

  Future<ClientActionOutcome> executeReadOnlyTool(
    ActionRequiredEvent event,
  ) async {
    if (event.tool != 'get_calendar_free_slots') {
      return const ClientActionOutcome(
        approved: false,
        status: 'error',
        result: {'message': '未知的只读客户端工具'},
      );
    }

    try {
      final perm = await calendarRepository
          .getPermissionStatus()
          .timeout(clientToolTimeout);
      if (perm == CalendarPermissionStatus.unsupported) {
        return const ClientActionOutcome(
          approved: false,
          status: 'unsupported_platform',
          result: {},
        );
      }
      if (!perm.isGranted) {
        return const ClientActionOutcome(
          approved: false,
          status: 'permission_denied',
          result: {},
        );
      }

      final now = DateTime.now();
      final startDate =
          _parseDate(event.args['start_date']?.toString()) ??
          DateTime(now.year, now.month, now.day);
      final endDate =
          _parseDate(event.args['end_date']?.toString()) ??
          startDate.add(const Duration(days: 1));
      final winStart = _parseHm(event.args['window_start']?.toString(), 9, 0);
      final winEnd = _parseHm(event.args['window_end']?.toString(), 21, 0);
      final minMins = (event.args['min_duration_minutes'] as num?)?.toInt() ?? 30;

      final events = await calendarRepository
          .listEvents(
            start: DateTime(startDate.year, startDate.month, startDate.day),
            end: DateTime(endDate.year, endDate.month, endDate.day, 23, 59, 59),
          )
          .timeout(clientToolTimeout);

      final report = FreeSlotCalculator.compute(
        events: events,
        startDate: startDate,
        endDate: endDate,
        windowStartHour: winStart.hour,
        windowStartMinute: winStart.minute,
        windowEndHour: winEnd.hour,
        windowEndMinute: winEnd.minute,
        minDurationMinutes: minMins,
      );

      return ClientActionOutcome(
        approved: true,
        status: 'ok',
        result: report.toSanitizedJson(),
      );
    } on TimeoutException {
      return const ClientActionOutcome(
        approved: false,
        status: 'timeout',
        result: {},
      );
    } on NativeActionException catch (e) {
      if (e.code == 'PERMISSION_DENIED') {
        return const ClientActionOutcome(
          approved: false,
          status: 'permission_denied',
          result: {},
        );
      }
      if (e.code == 'UNSUPPORTED_PLATFORM') {
        return const ClientActionOutcome(
          approved: false,
          status: 'unsupported_platform',
          result: {},
        );
      }
      return ClientActionOutcome(
        approved: false,
        status: 'error',
        result: {'message': e.message},
      );
    } catch (e) {
      return ClientActionOutcome(
        approved: false,
        status: 'error',
        result: {'message': '$e'},
      );
    }
  }

  static DateTime? _parseDate(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final parsed = DateTime.tryParse(raw.trim());
    if (parsed == null) return null;
    return DateTime(parsed.year, parsed.month, parsed.day);
  }

  static ({int hour, int minute}) _parseHm(
    String? raw,
    int fallbackHour,
    int fallbackMinute,
  ) {
    if (raw == null || !raw.contains(':')) {
      return (hour: fallbackHour, minute: fallbackMinute);
    }
    final parts = raw.split(':');
    final h = int.tryParse(parts[0].trim()) ?? fallbackHour;
    final m = parts.length > 1
        ? (int.tryParse(parts[1].trim()) ?? fallbackMinute)
        : fallbackMinute;
    return (hour: h.clamp(0, 23), minute: m.clamp(0, 59));
  }
}
