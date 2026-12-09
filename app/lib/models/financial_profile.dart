import 'dart:convert';
import 'dart:math' as math;

/// M9a · 本地资金画像（真实存款与开支严格留存在本地，仅脱敏区间与占比上云）。
class FinancialProfile {
  const FinancialProfile({
    required this.monthlyBudget,
    required this.availableSavings,
    required this.fixedMonthlyExpense,
    required this.savingsGoal,
    required this.categoryBudgets,
    required this.updatedAt,
  });

  factory FinancialProfile.defaults({DateTime? now}) {
    return FinancialProfile(
      monthlyBudget: 6000.0,
      availableSavings: 25000.0,
      fixedMonthlyExpense: 2200.0,
      savingsGoal: 2000.0,
      categoryBudgets: const {
        '餐饮': 1800.0,
        '交通': 600.0,
        '购物': 1200.0,
        '娱乐': 800.0,
        '旅行': 1200.0,
      },
      updatedAt: now ?? DateTime.now(),
    );
  }

  final double monthlyBudget;
  final double availableSavings;
  final double fixedMonthlyExpense;
  final double savingsGoal;
  final Map<String, double> categoryBudgets;
  final DateTime updatedAt;

  /// 扣除固定房租/水电后的可支配弹性预算。
  double get discretionaryBudget =>
      math.max(0.0, monthlyBudget - fixedMonthlyExpense);

  FinancialProfile copyWith({
    double? monthlyBudget,
    double? availableSavings,
    double? fixedMonthlyExpense,
    double? savingsGoal,
    Map<String, double>? categoryBudgets,
    DateTime? updatedAt,
  }) {
    return FinancialProfile(
      monthlyBudget: monthlyBudget ?? this.monthlyBudget,
      availableSavings: availableSavings ?? this.availableSavings,
      fixedMonthlyExpense: fixedMonthlyExpense ?? this.fixedMonthlyExpense,
      savingsGoal: savingsGoal ?? this.savingsGoal,
      categoryBudgets: categoryBudgets ?? this.categoryBudgets,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  Map<String, Object?> toDbMap() {
    return {
      'id': 1,
      'monthly_budget': monthlyBudget,
      'available_savings': availableSavings,
      'fixed_monthly_expense': fixedMonthlyExpense,
      'savings_goal': savingsGoal,
      'category_budgets_json': jsonEncode(categoryBudgets),
      'updated_at': updatedAt.millisecondsSinceEpoch,
    };
  }

  factory FinancialProfile.fromDbMap(Map<String, Object?> map) {
    final rawJson = (map['category_budgets_json'] as String?) ?? '{}';
    final decoded = jsonDecode(rawJson);
    final categoryBudgets = <String, double>{};
    if (decoded is Map) {
      for (final entry in decoded.entries) {
        final v = entry.value;
        if (v is num) {
          categoryBudgets[entry.key.toString()] = v.toDouble();
        }
      }
    }
    return FinancialProfile(
      monthlyBudget: (map['monthly_budget'] as num?)?.toDouble() ?? 6000.0,
      availableSavings:
          (map['available_savings'] as num?)?.toDouble() ?? 25000.0,
      fixedMonthlyExpense:
          (map['fixed_monthly_expense'] as num?)?.toDouble() ?? 2200.0,
      savingsGoal: (map['savings_goal'] as num?)?.toDouble() ?? 2000.0,
      categoryBudgets: categoryBudgets,
      updatedAt: DateTime.fromMillisecondsSinceEpoch(
        (map['updated_at'] as int?) ?? 0,
      ),
    );
  }
}
