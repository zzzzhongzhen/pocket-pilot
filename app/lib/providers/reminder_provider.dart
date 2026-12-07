import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/calendar_event.dart';
import '../models/reminder_item.dart';
import '../services/reminder_repository.dart';

final reminderRepositoryProvider = Provider<ReminderRepository>(
  (ref) => MethodChannelReminderRepository(),
);

class ReminderState {
  const ReminderState({
    this.permissionStatus = ReminderPermissionStatus.notDetermined,
    this.items = const [],
    this.isLoading = false,
    this.errorMessage,
  });

  final ReminderPermissionStatus permissionStatus;
  final List<ReminderItem> items;
  final bool isLoading;
  final String? errorMessage;

  List<ReminderItem> get pendingItems =>
      items.where((e) => !e.isCompleted).toList(growable: false);

  List<ReminderItem> get overdueItems =>
      items.where((e) => e.isOverdue()).toList(growable: false);

  int get pendingCount => pendingItems.length;
  int get overdueCount => overdueItems.length;

  ReminderState copyWith({
    ReminderPermissionStatus? permissionStatus,
    List<ReminderItem>? items,
    bool? isLoading,
    String? errorMessage,
    bool clearError = false,
  }) {
    return ReminderState(
      permissionStatus: permissionStatus ?? this.permissionStatus,
      items: items ?? this.items,
      isLoading: isLoading ?? this.isLoading,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    );
  }
}

class ReminderNotifier extends Notifier<ReminderState> {
  @override
  ReminderState build() {
    Future<void>.microtask(refresh);
    return const ReminderState();
  }

  ReminderRepository get _repo => ref.read(reminderRepositoryProvider);

  Future<void> refresh() async {
    state = state.copyWith(isLoading: true, clearError: true);
    try {
      final perm = await _repo.getPermissionStatus();
      if (!perm.isGranted) {
        state = state.copyWith(
          permissionStatus: perm,
          items: const [],
          isLoading: false,
        );
        return;
      }
      final list = await _repo.listReminders(includeCompleted: false);
      state = state.copyWith(
        permissionStatus: perm,
        items: list,
        isLoading: false,
      );
    } on NativeActionException catch (e) {
      state = state.copyWith(isLoading: false, errorMessage: e.message);
    } catch (e) {
      state = state.copyWith(isLoading: false, errorMessage: '读取提醒事项失败：$e');
    }
  }

  Future<ReminderPermissionStatus> requestPermissionAndRefresh() async {
    final perm = await _repo.requestPermission();
    state = state.copyWith(permissionStatus: perm);
    if (perm.isGranted) {
      await refresh();
    }
    return perm;
  }

  Future<ReminderItem?> createReminder(
    ReminderDraft draft, {
    required String idempotencyKey,
  }) async {
    var perm = state.permissionStatus;
    if (perm == ReminderPermissionStatus.notDetermined) {
      perm = await requestPermissionAndRefresh();
    }
    if (!perm.isGranted) {
      state = state.copyWith(
        errorMessage: '未开启提醒事项权限，请前往系统设置开启。',
      );
      return null;
    }
    try {
      final created = await _repo.createReminder(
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

  Future<void> toggleCompleted(String reminderId, {required bool completed}) async {
    try {
      await _repo.setCompleted(reminderId, completed: completed);
      await refresh();
    } on NativeActionException catch (e) {
      state = state.copyWith(errorMessage: e.message);
    }
  }

  Future<void> snoozeToTomorrow(String reminderId) async {
    final now = DateTime.now();
    final tomorrow9 = DateTime(now.year, now.month, now.day + 1, 9, 0);
    try {
      await _repo.snoozeReminder(reminderId, tomorrow9);
      await refresh();
    } on NativeActionException catch (e) {
      state = state.copyWith(errorMessage: e.message);
    }
  }

  Future<void> deleteReminder(String reminderId) async {
    try {
      await _repo.deleteReminder(reminderId);
      await refresh();
    } on NativeActionException catch (e) {
      state = state.copyWith(errorMessage: e.message);
    }
  }

  Future<void> openSystemSettings() async {
    await _repo.openSystemSettings();
  }
}

final reminderProvider = NotifierProvider<ReminderNotifier, ReminderState>(
  ReminderNotifier.new,
);
