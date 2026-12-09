/// M9a · 收支记录类型（支出 / 收入）。
enum LedgerEntryType {
  expense,
  income;

  String get wireValue => name;

  String get label => switch (this) {
    LedgerEntryType.expense => '支出',
    LedgerEntryType.income => '收入',
  };

  static LedgerEntryType fromWire(String? raw) {
    return raw == 'income' ? LedgerEntryType.income : LedgerEntryType.expense;
  }
}

/// M9a · 记账来源。
enum LedgerEntrySource {
  camera,
  screenshot,
  manual,
  demo;

  String get wireValue => name;

  String get label => switch (this) {
    LedgerEntrySource.camera => '拍小票',
    LedgerEntrySource.screenshot => '截忆联动',
    LedgerEntrySource.manual => '手动记一笔',
    LedgerEntrySource.demo => '演示数据',
  };

  static LedgerEntrySource fromWire(String? raw) {
    return switch (raw) {
      'camera' => LedgerEntrySource.camera,
      'screenshot' => LedgerEntrySource.screenshot,
      'demo' => LedgerEntrySource.demo,
      _ => LedgerEntrySource.manual,
    };
  }
}

/// M9a · 本地加密账本条目。
class LedgerEntry {
  const LedgerEntry({
    this.id,
    required this.type,
    required this.amount,
    required this.merchant,
    required this.category,
    required this.occurredAt,
    this.address = '',
    this.note = '',
    this.screenshotId,
    this.source = LedgerEntrySource.manual,
    this.isDemo = false,
    required this.createdAt,
  });

  static const List<String> defaultExpenseCategories = [
    '餐饮',
    '交通',
    '购物',
    '娱乐',
    '旅行',
    '居住',
    '医疗',
    '其他',
  ];

  static const List<String> defaultIncomeCategories = [
    '工资',
    '副业',
    '报销',
    '理财',
    '其他',
  ];

  final int? id;
  final LedgerEntryType type;
  final double amount;
  final String merchant;
  final String category;
  final DateTime occurredAt;
  final String address;
  final String note;
  final int? screenshotId;
  final LedgerEntrySource source;
  final bool isDemo;
  final DateTime createdAt;

  LedgerEntry copyWith({
    int? id,
    LedgerEntryType? type,
    double? amount,
    String? merchant,
    String? category,
    DateTime? occurredAt,
    String? address,
    String? note,
    int? screenshotId,
    LedgerEntrySource? source,
    bool? isDemo,
    DateTime? createdAt,
  }) {
    return LedgerEntry(
      id: id ?? this.id,
      type: type ?? this.type,
      amount: amount ?? this.amount,
      merchant: merchant ?? this.merchant,
      category: category ?? this.category,
      occurredAt: occurredAt ?? this.occurredAt,
      address: address ?? this.address,
      note: note ?? this.note,
      screenshotId: screenshotId ?? this.screenshotId,
      source: source ?? this.source,
      isDemo: isDemo ?? this.isDemo,
      createdAt: createdAt ?? this.createdAt,
    );
  }

  Map<String, Object?> toDbMap() {
    return {
      if (id != null) 'id': id,
      'type': type.wireValue,
      'amount': amount,
      'merchant': merchant,
      'category': category,
      'occurred_at': occurredAt.millisecondsSinceEpoch,
      'address': address,
      'note': note,
      'screenshot_id': screenshotId,
      'source': source.wireValue,
      'is_demo': isDemo ? 1 : 0,
      'created_at': createdAt.millisecondsSinceEpoch,
    };
  }

  factory LedgerEntry.fromDbMap(Map<String, Object?> map) {
    return LedgerEntry(
      id: map['id'] as int?,
      type: LedgerEntryType.fromWire(map['type'] as String?),
      amount: (map['amount'] as num?)?.toDouble() ?? 0.0,
      merchant: (map['merchant'] as String?) ?? '',
      category: (map['category'] as String?) ?? '其他',
      occurredAt: DateTime.fromMillisecondsSinceEpoch(
        (map['occurred_at'] as int?) ?? 0,
      ),
      address: (map['address'] as String?) ?? '',
      note: (map['note'] as String?) ?? '',
      screenshotId: map['screenshot_id'] as int?,
      source: LedgerEntrySource.fromWire(map['source'] as String?),
      isDemo: ((map['is_demo'] as int?) ?? 0) == 1,
      createdAt: DateTime.fromMillisecondsSinceEpoch(
        (map['created_at'] as int?) ?? 0,
      ),
    );
  }
}
