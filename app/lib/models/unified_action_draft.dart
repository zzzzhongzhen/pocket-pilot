enum UnifiedActionKind {
  ledger,
  calendar,
  reminder,
  note;

  String get label => switch (this) {
    UnifiedActionKind.ledger => '记账',
    UnifiedActionKind.calendar => '日历',
    UnifiedActionKind.reminder => '提醒',
    UnifiedActionKind.note => '备忘',
  };

  static UnifiedActionKind fromWire(String? raw) => switch (raw) {
    'ledger' => UnifiedActionKind.ledger,
    'calendar' => UnifiedActionKind.calendar,
    'reminder' => UnifiedActionKind.reminder,
    _ => UnifiedActionKind.note,
  };
}

enum IngestRelation {
  single,
  merged,
  separate;

  String get label => switch (this) {
    IngestRelation.single => '单条解析',
    IngestRelation.merged => '多图关联合并',
    IngestRelation.separate => '各自独立建单',
  };

  static IngestRelation fromWire(String? raw) => switch (raw) {
    'merged' => IngestRelation.merged,
    'separate' => IngestRelation.separate,
    _ => IngestRelation.single,
  };
}

class UnifiedActionDraft {
  const UnifiedActionDraft({
    required this.id,
    required this.kind,
    required this.title,
    this.amount = 0.0,
    this.category = '其他',
    this.isIncome = false,
    this.startTime,
    this.endTime,
    this.location = '',
    this.notes = '',
    this.sourceIndices = const [],
    this.selected = true,
    this.isSaved = false,
  });

  final String id;
  final UnifiedActionKind kind;
  final String title;
  final double amount;
  final String category;
  final bool isIncome;
  final DateTime? startTime;
  final DateTime? endTime;
  final String location;
  final String notes;
  final List<int> sourceIndices;
  final bool selected;
  final bool isSaved;

  UnifiedActionDraft copyWith({
    UnifiedActionKind? kind,
    String? title,
    double? amount,
    String? category,
    bool? isIncome,
    DateTime? startTime,
    DateTime? endTime,
    String? location,
    String? notes,
    bool? selected,
    bool? isSaved,
  }) {
    return UnifiedActionDraft(
      id: id,
      kind: kind ?? this.kind,
      title: title ?? this.title,
      amount: amount ?? this.amount,
      category: category ?? this.category,
      isIncome: isIncome ?? this.isIncome,
      startTime: startTime ?? this.startTime,
      endTime: endTime ?? this.endTime,
      location: location ?? this.location,
      notes: notes ?? this.notes,
      sourceIndices: sourceIndices,
      selected: selected ?? this.selected,
      isSaved: isSaved ?? this.isSaved,
    );
  }

  factory UnifiedActionDraft.fromJson(Map<String, Object?> json, int index) {
    final startRaw = json['start_iso']?.toString();
    final endRaw = json['end_iso']?.toString();
    return UnifiedActionDraft(
      id: 'draft_$index',
      kind: UnifiedActionKind.fromWire(json['kind']?.toString()),
      title: json['title']?.toString() ?? '未命名记录',
      amount: (json['amount'] as num?)?.toDouble() ?? 0.0,
      category: json['category']?.toString() ?? '其他',
      isIncome: json['ledger_type']?.toString() == 'income',
      startTime: startRaw != null ? DateTime.tryParse(startRaw) : null,
      endTime: endRaw != null ? DateTime.tryParse(endRaw) : null,
      location: json['location']?.toString() ?? '',
      notes: json['notes']?.toString() ?? '',
      sourceIndices: [
        for (final x in (json['source_indices'] as List<Object?>? ?? const []))
          if (x is num) x.toInt(),
      ],
    );
  }
}

class IngestAnalysisBundle {
  const IngestAnalysisBundle({
    required this.relation,
    required this.relationReason,
    required this.summary,
    required this.drafts,
    this.isCommitted = false,
  });

  final IngestRelation relation;
  final String relationReason;
  final String summary;
  final List<UnifiedActionDraft> drafts;
  final bool isCommitted;

  IngestAnalysisBundle copyWith({
    List<UnifiedActionDraft>? drafts,
    bool? isCommitted,
  }) {
    return IngestAnalysisBundle(
      relation: relation,
      relationReason: relationReason,
      summary: summary,
      drafts: drafts ?? this.drafts,
      isCommitted: isCommitted ?? this.isCommitted,
    );
  }

  factory IngestAnalysisBundle.fromJson(Map<String, Object?> json) {
    final rawDrafts = (json['drafts'] as List<Object?>?) ?? const [];
    return IngestAnalysisBundle(
      relation: IngestRelation.fromWire(json['relation']?.toString()),
      relationReason: json['relation_reason']?.toString() ?? '',
      summary: json['summary']?.toString() ?? '',
      drafts: [
        for (var i = 0; i < rawDrafts.length; i++)
          if (rawDrafts[i] is Map)
            UnifiedActionDraft.fromJson(
              Map<String, Object?>.from(rawDrafts[i] as Map),
              i,
            ),
      ],
    );
  }
}
