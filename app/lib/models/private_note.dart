import 'dart:convert';
import 'dart:typed_data';

import '../services/vector_codec.dart';

/// 本地隐私备忘实体（仅存手机本地 SQLite，严禁上传云端）。
class PrivateNote {
  const PrivateNote({
    required this.id,
    required this.content,
    required this.tags,
    required this.createdAt,
    required this.updatedAt,
    this.embedding,
    this.embeddingModel,
  });

  final int id;
  final String content;
  final List<String> tags;
  final DateTime createdAt;
  final DateTime updatedAt;
  final Float32List? embedding;
  final String? embeddingModel;

  PrivateNote copyWith({
    Float32List? embedding,
    String? embeddingModel,
  }) {
    return PrivateNote(
      id: id,
      content: content,
      tags: tags,
      createdAt: createdAt,
      updatedAt: updatedAt,
      embedding: embedding ?? this.embedding,
      embeddingModel: embeddingModel ?? this.embeddingModel,
    );
  }

  Map<String, Object?> toDbMap() {
    return {
      'id': id,
      'content': content,
      'tags': tags.join(','),
      'created_at': createdAt.millisecondsSinceEpoch,
      'updated_at': updatedAt.millisecondsSinceEpoch,
      'embedding': embedding == null ? null : VectorCodec.encode(embedding!),
      'embedding_model': embeddingModel,
    };
  }

  static PrivateNote fromDbMap(Map<String, Object?> map) {
    final rawTags = (map['tags'] as String?) ?? '';
    final tags = rawTags
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    return PrivateNote(
      id: (map['id'] as num).toInt(),
      content: (map['content'] as String?) ?? '',
      tags: tags,
      createdAt: DateTime.fromMillisecondsSinceEpoch(
        (map['created_at'] as num).toInt(),
      ),
      updatedAt: DateTime.fromMillisecondsSinceEpoch(
        (map['updated_at'] as num).toInt(),
      ),
      embedding: VectorCodec.decode(map['embedding']),
      embeddingModel: map['embedding_model'] as String?,
    );
  }
}

/// 对话中由端侧模型提取出的「存入私人备忘」确认草稿（ADR-2A）。
class NoteDraft {
  const NoteDraft({
    required this.content,
    this.tags = const [],
    this.isSaved = false,
  });

  final String content;
  final List<String> tags;
  final bool isSaved;

  NoteDraft copyWith({bool? isSaved}) {
    return NoteDraft(
      content: content,
      tags: tags,
      isSaved: isSaved ?? this.isSaved,
    );
  }

  /// 从模型回复文本中提取 `{"action": "save_note", "content": "...", "tags": [...]}` 块。
  /// 兼容带 ```json ... ``` 代码块或裸 JSON；解析失败安全返回 null，不影响正常回复展示。
  static NoteDraft? tryExtractFromText(String text) {
    final fenced = RegExp(
      r'```(?:json)?\s*(\{[\s\S]*?\})\s*```',
      caseSensitive: false,
    ).firstMatch(text);

    final candidate = fenced?.group(1) ?? _extractBareJson(text);
    if (candidate == null) return null;

    try {
      final decoded = jsonDecode(candidate);
      if (decoded is! Map<String, dynamic>) return null;
      if (decoded['action']?.toString() != 'save_note') return null;
      final content = decoded['content']?.toString().trim() ?? '';
      if (content.isEmpty) return null;
      final rawTags = decoded['tags'];
      final tags = rawTags is List
          ? rawTags.map((e) => e.toString().trim()).where((e) => e.isNotEmpty).toList()
          : <String>[];
      return NoteDraft(content: content, tags: tags);
    } on FormatException {
      return null;
    }
  }

  static String? _extractBareJson(String text) {
    final start = text.indexOf('{');
    final end = text.lastIndexOf('}');
    if (start < 0 || end <= start) return null;
    final slice = text.substring(start, end + 1);
    if (!slice.contains('"save_note"')) return null;
    return slice;
  }
}
