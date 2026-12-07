import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/calendar_event.dart';
import '../services/calendar_repository.dart';

final calendarRepositoryProvider = Provider<CalendarRepository>(
  (ref) => MethodChannelCalendarRepository(),
);

class CalendarState {
  const CalendarState({
    this.permissionStatus = CalendarPermissionStatus.notDetermined,
    this.events = const [],
    this.isLoading = false,
    this.errorMessage,
  });

  final CalendarPermissionStatus permissionStatus;
  final List<CalendarEventItem> events;
  final bool isLoading;
  final String? errorMessage;

  bool get needsSettingsGuidance => permissionStatus.needsSettingsGuidance;

  CalendarState copyWith({
    CalendarPermissionStatus? permissionStatus,
    List<CalendarEventItem>? events,
    bool? isLoading,
    String? errorMessage,
    bool clearError = false,
  }) {
    return CalendarState(
      permissionStatus: permissionStatus ?? this.permissionStatus,
      events: events ?? this.events,
      isLoading: isLoading ?? this.isLoading,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    );
  }
}

class CalendarNotifier extends Notifier<CalendarState> {
  @override
  CalendarState build() {
    Future<void>.microtask(refresh);
    return const CalendarState(isLoading: true);
  }

  Future<void> refresh() async {
    final repo = ref.read(calendarRepositoryProvider);
    state = state.copyWith(isLoading: true, clearError: true);
    try {
      final status = await repo.getPermissionStatus();
      if (!status.isGranted) {
        state = state.copyWith(
          permissionStatus: status,
          events: const [],
          isLoading: false,
          clearError: true,
        );
        return;
      }
      final now = DateTime.now();
      final start = DateTime(now.year, now.month, now.day);
      final end = start.add(const Duration(days: 7));
      final items = await repo.listEvents(start: start, end: end);
      state = state.copyWith(
        permissionStatus: status,
        events: items,
        isLoading: false,
        clearError: true,
      );
    } on NativeActionException catch (e) {
      if (e.code == 'PERMISSION_DENIED') {
        state = state.copyWith(
          permissionStatus: CalendarPermissionStatus.denied,
          events: const [],
          isLoading: false,
          clearError: true,
        );
        return;
      }
      state = state.copyWith(isLoading: false, errorMessage: e.message);
    } catch (e) {
      state = state.copyWith(isLoading: false, errorMessage: '读取日历失败：$e');
    }
  }

  Future<void> requestPermissionAndRefresh() async {
    final repo = ref.read(calendarRepositoryProvider);
    final status = await repo.requestPermission();
    state = state.copyWith(permissionStatus: status, clearError: true);
    if (status.isGranted) {
      await refresh();
    }
  }

  Future<bool> openSystemSettings() {
    return ref.read(calendarRepositoryProvider).openAppSettings();
  }

  Future<CalendarEventItem?> createEvent(
    CalendarEventDraft draft, {
    String? idempotencyKey,
  }) async {
    final repo = ref.read(calendarRepositoryProvider);
    try {
      final created = await repo.createEvent(
        draft,
        idempotencyKey: idempotencyKey,
      );
      await refresh();
      return created;
    } on NativeActionException catch (e) {
      state = state.copyWith(errorMessage: e.message);
      return null;
    }
  }

  Future<void> deleteEvent(String eventId) async {
    final repo = ref.read(calendarRepositoryProvider);
    try {
      await repo.deleteEvent(eventId);
      await refresh();
    } on NativeActionException catch (e) {
      state = state.copyWith(errorMessage: e.message);
    }
  }
}

final calendarProvider = NotifierProvider<CalendarNotifier, CalendarState>(
  CalendarNotifier.new,
);
