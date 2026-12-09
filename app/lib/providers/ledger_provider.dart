import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/financial_profile.dart';
import '../models/ledger_entry.dart';
import '../storage/local_ledger_store.dart';

enum BudgetHealthStatus { healthy, warning, over }

class LedgerState {
  const LedgerState({
    this.entries = const [],
    required this.profile,
    required this.selectedMonth,
    this.selectedCategory = '全部',
    this.isLoading = false,
    this.errorMessage,
  });

  factory LedgerState.initial() {
    final now = DateTime.now();
    return LedgerState(
      profile: FinancialProfile.defaults(now: now),
      selectedMonth: DateTime(now.year, now.month, 1),
    );
  }

  final List<LedgerEntry> entries;
  final FinancialProfile profile;
  final DateTime selectedMonth;
  final String selectedCategory;
  final bool isLoading;
  final String? errorMessage;

  List<LedgerEntry> get filteredEntries {
    if (selectedCategory == '全部') return entries;
    return entries.where((e) => e.category == selectedCategory).toList();
  }

  double get totalExpenseThisMonth => entries
      .where((e) => e.type == LedgerEntryType.expense)
      .fold(0.0, (sum, e) => sum + e.amount);

  double get totalIncomeThisMonth => entries
      .where((e) => e.type == LedgerEntryType.income)
      .fold(0.0, (sum, e) => sum + e.amount);

  double get todayExpense {
    final now = DateTime.now();
    return entries
        .where(
          (e) =>
              e.type == LedgerEntryType.expense &&
              e.occurredAt.year == now.year &&
              e.occurredAt.month == now.month &&
              e.occurredAt.day == now.day,
        )
        .fold(0.0, (sum, e) => sum + e.amount);
  }

  double get remainingBudget => profile.monthlyBudget - totalExpenseThisMonth;

  double get budgetUsedRatio {
    if (profile.monthlyBudget <= 0) return 0.0;
    return (totalExpenseThisMonth / profile.monthlyBudget).clamp(0.0, 2.0);
  }

  BudgetHealthStatus get budgetHealthStatus {
    if (remainingBudget < 0) return BudgetHealthStatus.over;
    if (budgetUsedRatio >= 0.8) return BudgetHealthStatus.warning;
    return BudgetHealthStatus.healthy;
  }

  /// 本月剩余每天可支配安全消费额度。
  double get dailySafeSpend {
    final now = DateTime.now();
    final nextMonth = DateTime(selectedMonth.year, selectedMonth.month + 1, 1);
    final totalDays = nextMonth
        .difference(DateTime(selectedMonth.year, selectedMonth.month, 1))
        .inDays;
    final remainingDays =
        (now.year == selectedMonth.year && now.month == selectedMonth.month)
        ? math.max(1, totalDays - now.day + 1)
        : totalDays;
    return math.max(0.0, remainingBudget / remainingDays);
  }

  Map<String, double> get expenseByCategory {
    final map = <String, double>{};
    for (final e in entries) {
      if (e.type != LedgerEntryType.expense) continue;
      map[e.category] = (map[e.category] ?? 0.0) + e.amount;
    }
    return map;
  }

  LedgerState copyWith({
    List<LedgerEntry>? entries,
    FinancialProfile? profile,
    DateTime? selectedMonth,
    String? selectedCategory,
    bool? isLoading,
    String? errorMessage,
  }) {
    return LedgerState(
      entries: entries ?? this.entries,
      profile: profile ?? this.profile,
      selectedMonth: selectedMonth ?? this.selectedMonth,
      selectedCategory: selectedCategory ?? this.selectedCategory,
      isLoading: isLoading ?? this.isLoading,
      errorMessage: errorMessage,
    );
  }
}

final localLedgerRepositoryProvider = Provider<LocalLedgerRepository>((ref) {
  return SqfliteLocalLedgerStore();
});

final ledgerProvider = StateNotifierProvider<LedgerNotifier, LedgerState>((
  ref,
) {
  return LedgerNotifier(ref.watch(localLedgerRepositoryProvider))..load();
});

class LedgerNotifier extends StateNotifier<LedgerState> {
  LedgerNotifier(this._repo) : super(LedgerState.initial());

  final LocalLedgerRepository _repo;

  Future<void> load() async {
    state = state.copyWith(isLoading: true, errorMessage: null);
    try {
      final profile = await _repo.getFinancialProfile();
      final entries = await _repo.listEntries(month: state.selectedMonth);
      state = state.copyWith(
        profile: profile,
        entries: entries,
        isLoading: false,
      );
    } catch (err) {
      state = state.copyWith(isLoading: false, errorMessage: err.toString());
    }
  }

  Future<LedgerEntry> saveEntry(LedgerEntry entry) async {
    final saved = entry.id == null
        ? await _repo.addEntry(entry)
        : await _repo.updateEntry(entry);
    await load();
    return saved;
  }

  Future<void> deleteEntry(int id) async {
    await _repo.deleteEntry(id);
    await load();
  }

  Future<void> saveProfile(FinancialProfile profile) async {
    await _repo.saveFinancialProfile(profile);
    await load();
  }

  void setCategoryFilter(String category) {
    state = state.copyWith(selectedCategory: category);
  }

  Future<void> selectMonth(DateTime month) async {
    state = state.copyWith(selectedMonth: DateTime(month.year, month.month, 1));
    await load();
  }

  Future<LedgerEntry?> findDuplicateCandidate({
    required double amount,
    required String merchant,
    required DateTime occurredAt,
  }) {
    return _repo.findDuplicateCandidate(
      amount: amount,
      merchant: merchant,
      occurredAt: occurredAt,
    );
  }
}
