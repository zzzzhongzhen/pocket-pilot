import 'dart:async';

import '../models/calendar_event.dart';
import '../models/chat_event.dart';
import '../models/ledger_entry.dart';
import '../models/reminder_item.dart';
import '../storage/local_ledger_store.dart';
import '../storage/local_memory_store.dart';
import '../storage/local_shots_store.dart';
import 'calendar_repository.dart';
import 'free_slot_calculator.dart';
import 'hybrid_router.dart';
import 'reminder_repository.dart';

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
/// - M4c：在用户明确点击【确认执行】后执行日历增/改/删，并结合持久化幂等表保证至多执行 1 次。
class ClientActionCoordinator {
  ClientActionCoordinator({
    required this.calendarRepository,
    this.reminderRepository,
    this.ledgerRepository,
    this.shotsRepository,
    ClientActionIdempotencyStore? idempotencyStore,
    this.clientToolTimeout = const Duration(seconds: 8),
  }) : _idempotencyStore =
           idempotencyStore ?? InMemoryClientActionIdempotencyStore();

  final CalendarRepository calendarRepository;
  final ReminderRepository? reminderRepository;
  final LocalLedgerRepository? ledgerRepository;
  final LocalShotsRepository? shotsRepository;
  final ClientActionIdempotencyStore _idempotencyStore;
  final Duration clientToolTimeout;
  final Map<String, Future<ClientActionOutcome>> _inFlightApprovals = {};

  Future<ClientActionOutcome> executeReadOnlyTool(
    ActionRequiredEvent event,
  ) async {
    if (event.tool == 'get_sanitized_financial_and_shots_context') {
      return _collectSanitizedFinancialAndShotsContext();
    }
    if (event.tool != 'get_calendar_free_slots' &&
        event.tool != 'search_calendar_events') {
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
          startDate.add(
            Duration(days: event.tool == 'search_calendar_events' ? 7 : 1),
          );

      final events = await calendarRepository
          .listEvents(
            start: DateTime(startDate.year, startDate.month, startDate.day),
            end: DateTime(endDate.year, endDate.month, endDate.day, 23, 59, 59),
          )
          .timeout(clientToolTimeout);

      if (event.tool == 'get_schedule_and_tasks_snapshot') {
        final includeReminders = event.args['include_overdue_reminders'] != false;
        final reminderPayloads = <Map<String, Object?>>[];
        if (includeReminders && reminderRepository != null) {
          try {
            final remPerm = await reminderRepository!
                .getPermissionStatus()
                .timeout(const Duration(seconds: 2));
            if (remPerm.isGranted) {
              final allRems = await reminderRepository!
                  .listReminders(includeCompleted: false)
                  .timeout(const Duration(seconds: 3));
              final nowTime = DateTime.now();
              for (final rem in allRems.take(20)) {
                final due = rem.dueDate;
                final isOverdue = due != null && due.isBefore(nowTime);
                reminderPayloads.add({
                  'id': rem.reminderId,
                  'title': rem.title,
                  'due_iso': due?.toIso8601String() ?? '',
                  'is_overdue': isOverdue,
                });
              }
            }
          } catch (_) {
            // 提醒事项采集失败不阻断日历快照
          }
        }
        return ClientActionOutcome(
          approved: true,
          status: 'ok',
          result: {
            'timezone': 'Asia/Shanghai',
            'events': [
              for (final ev in events.take(30))
                {
                  'event_id': ev.eventId,
                  'title': ev.title,
                  'start_iso': ev.start.toIso8601String(),
                  'end_iso': ev.end.toIso8601String(),
                  'location': ev.location ?? '',
                },
            ],
            'reminders': reminderPayloads,
          },
        );
      }

      if (event.tool == 'search_calendar_events') {
        final query = (event.args['query']?.toString() ?? '').trim().toLowerCase();
        final matched = events.where((e) {
          if (query.isEmpty) return true;
          return e.title.toLowerCase().contains(query) ||
              (e.location?.toLowerCase().contains(query) ?? false);
        }).take(10);
        return ClientActionOutcome(
          approved: true,
          status: 'ok',
          result: {
            'matches': [
              for (final m in matched)
                {
                  'event_id': m.eventId,
                  'title': m.title,
                  'start_iso': m.start.toIso8601String(),
                  'end_iso': m.end.toIso8601String(),
                  'location': m.location ?? '',
                },
            ],
          },
        );
      }

      final winStart = _parseHm(event.args['window_start']?.toString(), 9, 0);
      final winEnd = _parseHm(event.args['window_end']?.toString(), 21, 0);
      final minMins = (event.args['min_duration_minutes'] as num?)?.toInt() ?? 30;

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

  /// M4c/M7b：执行高危审批决策（拒绝=0次原生调用；批准=查本地幂等表保证至多执行 1 次原生写/改/删或批量重排）。
  Future<ClientActionOutcome> executeApprovalDecision(
    ActionRequiredEvent event, {
    required bool approved,
    Set<String>? selectedOpIds,
  }) async {
    if (!approved) {
      return const ClientActionOutcome(
        approved: false,
        status: 'cancelled',
        result: {},
      );
    }

    final key = event.idempotencyKey.trim();
    if (key.isNotEmpty) {
      final inFlight = _inFlightApprovals[key];
      if (inFlight != null) return inFlight;

      final existing = await _idempotencyStore.get(key);
      if (existing != null) {
        return ClientActionOutcome(
          approved: true,
          status: existing.status,
          result: existing.result,
        );
      }
    }

    final future = _executeApprovedMutation(
      event,
      key,
      selectedOpIds: selectedOpIds,
    );
    if (key.isNotEmpty) {
      _inFlightApprovals[key] = future;
    }
    try {
      return await future;
    } finally {
      if (key.isNotEmpty) {
        _inFlightApprovals.remove(key);
      }
    }
  }

  Future<ClientActionOutcome> _executeApprovedMutation(
    ActionRequiredEvent event,
    String idemKey, {
    Set<String>? selectedOpIds,
  }) async {
    try {
      // M6b：写入系统提醒事项独立校验 Reminders 权限
      if (event.tool == 'create_reminder') {
        final remRepo = reminderRepository;
        if (remRepo == null) {
          return const ClientActionOutcome(
            approved: true,
            status: 'unsupported_platform',
            result: {},
          );
        }
        final remPerm = await remRepo.getPermissionStatus();
        if (remPerm == ReminderPermissionStatus.unsupported) {
          return const ClientActionOutcome(
            approved: true,
            status: 'unsupported_platform',
            result: {},
          );
        }
        if (!remPerm.isGranted) {
          return const ClientActionOutcome(
            approved: true,
            status: 'permission_denied',
            result: {},
          );
        }
        final title = event.args['title']?.toString().trim() ?? '';
        if (title.isEmpty) {
          return const ClientActionOutcome(
            approved: true,
            status: 'error',
            result: {'message': '提醒事项标题不能为空'},
          );
        }
        final dueIso = event.args['due_iso']?.toString() ?? '';
        final created = await remRepo.createReminder(
          ReminderDraft(
            title: title,
            dueDate: dueIso.isNotEmpty ? DateTime.tryParse(dueIso) : null,
            notes: event.args['notes']?.toString(),
          ),
          idempotencyKey: idemKey.isNotEmpty
              ? idemKey
              : 'rem_${title.hashCode}_${DateTime.now().millisecondsSinceEpoch}',
        );
        final payload = <String, Object?>{
          'created': true,
          'reminder_id': created.reminderId,
        };
        if (idemKey.isNotEmpty) {
          await _idempotencyStore.save(
            ExecutedClientActionRecord(
              idempotencyKey: idemKey,
              actionId: event.actionId,
              tool: event.tool,
              status: 'ok',
              result: payload,
            ),
          );
        }
        return ClientActionOutcome(
          approved: true,
          status: 'ok',
          result: payload,
        );
      }

      if (event.tool == 'propose_budget_action_plan') {
        final rawActions =
            (event.args['actions'] as List<Object?>?) ?? const [];
        var executedCount = 0;
        for (var i = 0; i < rawActions.length; i++) {
          final raw = rawActions[i];
          if (raw is! Map) continue;
          final action = Map<String, Object?>.from(raw);
          final actId = action['action_id']?.toString() ?? 'act_$i';
          if (selectedOpIds != null && !selectedOpIds.contains(actId)) {
            continue;
          }
          final kind = action['kind']?.toString() ?? '';
          final title = action['title']?.toString().trim() ?? '预算行动项';
          if (kind == 'reserve_budget' && ledgerRepository != null) {
            final amt = (action['amount'] as num?)?.toDouble() ?? 0.0;
            if (amt > 0) {
              await ledgerRepository!.addEntry(
                LedgerEntry(
                  type: LedgerEntryType.expense,
                  amount: amt,
                  merchant: title,
                  category: action['category']?.toString() ?? '旅行',
                  occurredAt: DateTime.now(),
                  note: 'AI 预算方案预留',
                  source: LedgerEntrySource.manual,
                  createdAt: DateTime.now(),
                ),
              );
              executedCount += 1;
            }
          } else if (kind == 'create_reminder' && reminderRepository != null) {
            final rPerm = await reminderRepository!.getPermissionStatus();
            if (rPerm.isGranted) {
              final dueIso = action['due_iso']?.toString() ?? '';
              await reminderRepository!.createReminder(
                ReminderDraft(
                  title: title,
                  dueDate: dueIso.isNotEmpty
                      ? DateTime.tryParse(dueIso)
                      : null,
                  notes: action['notes']?.toString(),
                ),
                idempotencyKey: '${idemKey}_$actId',
              );
              executedCount += 1;
            }
          } else if (kind == 'create_calendar_event') {
            final cPerm = await calendarRepository.getPermissionStatus();
            if (cPerm.isGranted) {
              final start =
                  DateTime.tryParse(action['due_iso']?.toString() ?? '') ??
                  DateTime.now().add(const Duration(days: 1));
              await calendarRepository.createEvent(
                CalendarEventDraft(
                  title: title,
                  start: start,
                  end: start.add(const Duration(hours: 2)),
                  notes: action['notes']?.toString(),
                ),
                idempotencyKey: '${idemKey}_$actId',
              );
              executedCount += 1;
            }
          }
        }
        final payload = <String, Object?>{
          'executed_count': executedCount,
          'status': 'ok',
        };
        if (idemKey.isNotEmpty) {
          await _idempotencyStore.save(
            ExecutedClientActionRecord(
              idempotencyKey: idemKey,
              actionId: event.actionId,
              tool: event.tool,
              status: 'ok',
              result: payload,
            ),
          );
        }
        return ClientActionOutcome(
          approved: true,
          status: 'ok',
          result: payload,
        );
      }

      final perm = await calendarRepository.getPermissionStatus();
      if (perm == CalendarPermissionStatus.unsupported) {
        return const ClientActionOutcome(
          approved: true,
          status: 'unsupported_platform',
          result: {},
        );
      }
      if (!perm.isGranted) {
        return const ClientActionOutcome(
          approved: true,
          status: 'permission_denied',
          result: {},
        );
      }

      late final Map<String, Object?> payload;
      switch (event.tool) {
        case 'delete_calendar_event':
          final eventId = event.args['event_id']?.toString() ?? '';
          if (eventId.isEmpty) {
            return const ClientActionOutcome(
              approved: true,
              status: 'error',
              result: {'message': '缺少待删除的 event_id'},
            );
          }
          await calendarRepository.deleteEvent(eventId);
          payload = {'deleted': true, 'event_id': eventId};

        case 'update_calendar_event':
          final eventId = event.args['event_id']?.toString() ?? '';
          final after = event.args['after'] is Map
              ? Map<String, Object?>.from(event.args['after'] as Map)
              : Map<String, Object?>.from(event.args);
          final draft = _parseDraft(after);
          if (eventId.isEmpty || draft == null) {
            return const ClientActionOutcome(
              approved: true,
              status: 'error',
              result: {'message': '修改日程参数不完整'},
            );
          }
          final updated = await calendarRepository.updateEvent(eventId, draft);
          payload = {'updated': true, 'event_id': updated.eventId};

        case 'create_calendar_event':
          final draft = _parseDraft(event.args);
          if (draft == null) {
            return const ClientActionOutcome(
              approved: true,
              status: 'error',
              result: {'message': '创建日程参数不完整'},
            );
          }
          final created = await calendarRepository.createEvent(
            draft,
            idempotencyKey: idemKey.isNotEmpty ? idemKey : null,
          );
          payload = {'created': true, 'event_id': created.eventId};

        default:
          return ClientActionOutcome(
            approved: true,
            status: 'error',
            result: {'message': '不支持的审批工具：${event.tool}'},
          );
      }

      if (idemKey.isNotEmpty) {
        await _idempotencyStore.save(
          ExecutedClientActionRecord(
            idempotencyKey: idemKey,
            actionId: event.actionId,
            tool: event.tool,
            status: 'ok',
            result: payload,
          ),
        );
      }

      return ClientActionOutcome(approved: true, status: 'ok', result: payload);
    } on NativeActionException catch (e) {
      if (e.code == 'PERMISSION_DENIED') {
        return const ClientActionOutcome(
          approved: true,
          status: 'permission_denied',
          result: {},
        );
      }
      if (e.code == 'UNSUPPORTED_PLATFORM') {
        return const ClientActionOutcome(
          approved: true,
          status: 'unsupported_platform',
          result: {},
        );
      }
      return ClientActionOutcome(
        approved: true,
        status: 'error',
        result: {'message': e.message},
      );
    } catch (e) {
      return ClientActionOutcome(
        approved: true,
        status: 'error',
        result: {'message': '$e'},
      );
    }
  }

  Future<ClientActionOutcome> _collectSanitizedFinancialAndShotsContext() async {
    try {
      final now = DateTime.now();
      final monthStart = DateTime(now.year, now.month, 1);
      final profile = ledgerRepository != null
          ? await ledgerRepository!.getFinancialProfile()
          : null;
      final entries = ledgerRepository != null
          ? await ledgerRepository!.listEntries(month: monthStart)
          : const <LedgerEntry>[];
      final shots = shotsRepository != null
          ? await shotsRepository!.listShots()
          : const [];

      final totalExpense = entries
          .where((e) => e.type == LedgerEntryType.expense)
          .fold(0.0, (s, e) => s + e.amount);
      final monthlyBudget = profile?.monthlyBudget ?? 6000.0;
      final remaining = (monthlyBudget - totalExpense).clamp(0.0, 999999.0);

      final ratios = <String, double>{};
      if (totalExpense > 0) {
        final byCat = <String, double>{};
        for (final e in entries) {
          if (e.type != LedgerEntryType.expense) continue;
          byCat[e.category] = (byCat[e.category] ?? 0.0) + e.amount;
        }
        for (final entry in byCat.entries) {
          ratios[entry.key] = double.parse(
            (entry.value / totalExpense).toStringAsFixed(2),
          );
        }
      }

      final sanitizedShots = shots.take(5).map((s) {
        return {
          'title': HybridRouter.maskPiiForCloud(s.summary),
          'category': s.category.wireValue,
          'estimated_cost': 0.0,
          'tags': s.tags,
        };
      }).toList();

      return ClientActionOutcome(
        approved: true,
        status: 'ok',
        result: {
          'budget_tier': remaining >= 2000
              ? 'healthy'
              : (remaining >= 800 ? 'moderate' : 'tight'),
          'remaining_budget_cny': remaining,
          'monthly_budget_cny': monthlyBudget,
          'emergency_floor_cny': 300.0,
          'savings_goal_cny': profile?.savingsGoal ?? 2000.0,
          'top_expense_ratios': ratios,
          'sanitized_shots': sanitizedShots,
        },
      );
    } catch (e) {
      return ClientActionOutcome(
        approved: false,
        status: 'error',
        result: {'message': '$e'},
      );
    }
  }

  static CalendarEventDraft? _parseDraft(Map<String, Object?> map) {
    final title = map['title']?.toString().trim() ?? '';
    final start = DateTime.tryParse(map['start_iso']?.toString() ?? '');
    final end = DateTime.tryParse(map['end_iso']?.toString() ?? '');
    if (title.isEmpty || start == null) return null;
    final safeEnd = (end != null && end.isAfter(start))
        ? end
        : start.add(const Duration(hours: 1));
    return CalendarEventDraft(
      title: title,
      start: start,
      end: safeEnd,
      isAllDay: map['is_all_day'] == true,
      location: map['location']?.toString(),
      notes: map['notes']?.toString(),
    );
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
