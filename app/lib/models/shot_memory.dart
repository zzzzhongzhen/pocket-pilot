import 'dart:typed_data';

import '../services/vector_codec.dart';

/// M9b · 截忆分类枚举。
enum ShotCategory {
  receipt,
  guide,
  voucher,
  chatNote,
  other;

  String get wireValue => name;

  String get label => switch (this) {
    ShotCategory.receipt => '小票账单',
    ShotCategory.guide => '攻略种草',
    ShotCategory.voucher => '证件凭证',
    ShotCategory.chatNote => '聊天备忘',
    ShotCategory.other => '其他',
  };

  static ShotCategory fromWire(String? raw) {
    return switch (raw) {
      'receipt' => ShotCategory.receipt,
      'guide' => ShotCategory.guide,
      'voucher' => ShotCategory.voucher,
      'chatNote' => ShotCategory.chatNote,
      _ => ShotCategory.other,
    };
  }
}

/// M9b · 「截忆」本地截图语义记忆实体（原图留本地，向量缓存于 SQLite）。
class ShotMemory {
  const ShotMemory({
    this.id,
    this.assetId,
    this.imagePath = '',
    required this.ocrText,
    required this.summary,
    required this.category,
    this.tags = const [],
    required this.capturedAt,
    this.linkedLedgerId,
    this.embedding,
    this.embeddingModel,
    this.isDemo = false,
  });

  final int? id;
  final String? assetId;
  final String imagePath;
  final String ocrText;
  final String summary;
  final ShotCategory category;
  final List<String> tags;
  final DateTime capturedAt;
  final int? linkedLedgerId;
  final Float32List? embedding;
  final String? embeddingModel;
  final bool isDemo;

  ShotMemory copyWith({
    int? id,
    String? assetId,
    String? imagePath,
    String? ocrText,
    String? summary,
    ShotCategory? category,
    List<String>? tags,
    DateTime? capturedAt,
    int? linkedLedgerId,
    Float32List? embedding,
    String? embeddingModel,
    bool? isDemo,
  }) {
    return ShotMemory(
      id: id ?? this.id,
      assetId: assetId ?? this.assetId,
      imagePath: imagePath ?? this.imagePath,
      ocrText: ocrText ?? this.ocrText,
      summary: summary ?? this.summary,
      category: category ?? this.category,
      tags: tags ?? this.tags,
      capturedAt: capturedAt ?? this.capturedAt,
      linkedLedgerId: linkedLedgerId ?? this.linkedLedgerId,
      embedding: embedding ?? this.embedding,
      embeddingModel: embeddingModel ?? this.embeddingModel,
      isDemo: isDemo ?? this.isDemo,
    );
  }

  Map<String, Object?> toDbMap() {
    return {
      if (id != null) 'id': id,
      'asset_id': assetId,
      'image_path': imagePath,
      'ocr_text': ocrText,
      'summary': summary,
      'category': category.wireValue,
      'tags': tags.join(','),
      'captured_at': capturedAt.millisecondsSinceEpoch,
      'linked_ledger_id': linkedLedgerId,
      if (embedding != null) 'embedding': VectorCodec.encode(embedding!),
      if (embeddingModel != null) 'embedding_model': embeddingModel,
      'is_demo': isDemo ? 1 : 0,
    };
  }

  factory ShotMemory.fromDbMap(Map<String, Object?> map) {
    final rawTags = (map['tags'] as String?) ?? '';
    final rawBlob = map['embedding'] as Uint8List?;
    return ShotMemory(
      id: map['id'] as int?,
      assetId: map['asset_id'] as String?,
      imagePath: (map['image_path'] as String?) ?? '',
      ocrText: (map['ocr_text'] as String?) ?? '',
      summary: (map['summary'] as String?) ?? '',
      category: ShotCategory.fromWire(map['category'] as String?),
      tags: rawTags
          .split(',')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList(),
      capturedAt: DateTime.fromMillisecondsSinceEpoch(
        (map['captured_at'] as int?) ?? 0,
      ),
      linkedLedgerId: map['linked_ledger_id'] as int?,
      embedding: rawBlob != null ? VectorCodec.decode(rawBlob) : null,
      embeddingModel: map['embedding_model'] as String?,
      isDemo: ((map['is_demo'] as int?) ?? 0) == 1,
    );
  }
}
