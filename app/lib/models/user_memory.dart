import 'dart:typed_data';

import '../services/hybrid_router.dart';
import '../services/vector_codec.dart';

/// 长期记忆分类。
enum MemoryCategory {
  residence,  // 居住/常去地点
  preference, // 饮食/喜好/忌口
  habit,      // 固定作息/健身习惯
  contact,    // 亲友同事偏好
  fact,       // 其他重要个人事实
}

/// 长期记忆实体（支持同 `(category, factKey)` 冲突去重更新，且带隐私标记）。
class UserMemory {
  const UserMemory({
    required this.id,
    required this.category,
    required this.factKey,
    required this.content,
    required this.isPrivate,
    required this.updatedAt,
    this.embedding,
    this.embeddingModel,
  });

  final int id;
  final MemoryCategory category;
  final String factKey;
  final String content;

  /// `true` 表示敏感记忆，仅允许本地离线 RAG 使用，严禁注入云端请求。
  final bool isPrivate;
  final DateTime updatedAt;
  final Float32List? embedding;
  final String? embeddingModel;

  UserMemory copyWith({
    Float32List? embedding,
    String? embeddingModel,
  }) {
    return UserMemory(
      id: id,
      category: category,
      factKey: factKey,
      content: content,
      isPrivate: isPrivate,
      updatedAt: updatedAt,
      embedding: embedding ?? this.embedding,
      embeddingModel: embeddingModel ?? this.embeddingModel,
    );
  }

  String get categoryLabel => switch (category) {
    MemoryCategory.residence => '地点',
    MemoryCategory.preference => '偏好',
    MemoryCategory.habit => '习惯',
    MemoryCategory.contact => '人际',
    MemoryCategory.fact => '事实',
  };

  static MemoryCategory parseCategory(String raw) {
    return MemoryCategory.values.firstWhere(
      (c) => c.name == raw,
      orElse: () => MemoryCategory.fact,
    );
  }

  static UserMemory fromDbMap(Map<String, Object?> map) {
    return UserMemory(
      id: (map['id'] as num).toInt(),
      category: parseCategory((map['category'] as String?) ?? 'fact'),
      factKey: (map['fact_key'] as String?) ?? '',
      content: (map['content'] as String?) ?? '',
      isPrivate: ((map['is_private'] as num?)?.toInt() ?? 0) == 1,
      updatedAt: DateTime.fromMillisecondsSinceEpoch(
        (map['updated_at'] as num).toInt(),
      ),
      embedding: VectorCodec.decode(map['embedding']),
      embeddingModel: map['embedding_model'] as String?,
    );
  }
}

/// 待写入/更新的记忆候选条。
class ExtractedMemory {
  const ExtractedMemory({
    required this.category,
    required this.factKey,
    required this.content,
    this.isPrivate = false,
  });

  final MemoryCategory category;
  final String factKey;
  final String content;
  final bool isPrivate;
}

/// M3 轻量长期记忆自动抽取器：
/// - 共享 [HybridRouter.isPrivacySensitive] 权威隐私判别源，杜绝隐私逃逸；
/// - 使用确定性 FNV-1a key（替代不稳定 hashCode），并防御疑问句/否定句误抽取。
class MemoryExtractor {
  const MemoryExtractor._();

  static final RegExp _questionPattern = RegExp(
    r'[?？]$|在哪|哪里|什么|几号|几点|多少|是否|吗$|呢$|怎么|如何|帮我查',
  );

  static final RegExp _nonResidencePlace = RegExp(r'酒店|宾馆|民宿|医院|旅馆|宿舍');

  static final RegExp _invalidContactSubject = RegExp(
    r'^(?:我|你|他|她|它|这|那|今天|明天|昨天|大家|平时|一般|以后|顺便|不|没|别)',
  );

  static String _stableKey(String prefix, String text) {
    var hash = 0x811c9dc5;
    for (final unit in text.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0x7fffffff;
    }
    return '${prefix}_${hash.toRadixString(16)}';
  }

  static List<ExtractedMemory> extract(
    String rawText, {
    bool forcePrivate = false,
  }) {
    final text = rawText.trim();
    if (text.isEmpty || _questionPattern.hasMatch(text)) {
      return const [];
    }

    final results = <ExtractedMemory>[];
    final isPrivate = forcePrivate || HybridRouter.isPrivacySensitive(text);

    // 1. 居住地：“我住南山 / 我住在深圳南山 / 我搬到福田了”（排除住酒店等临时场景）
    final residenceMatch = RegExp(
      r'我(?:现?在)?(?:住(?:在)?|搬到)([\u4e00-\u9fa5A-Za-z0-9]{2,12})',
    ).firstMatch(text);
    if (residenceMatch != null) {
      final place = residenceMatch.group(1)!.replaceAll(RegExp(r'了$'), '');
      if (place.isNotEmpty && !_nonResidencePlace.hasMatch(place)) {
        results.add(
          ExtractedMemory(
            category: MemoryCategory.residence,
            factKey: 'home_area',
            content: '我住在$place',
            isPrivate: isPrivate,
          ),
        );
      }
    }

    // 2. 饮食忌口/过敏：“我不吃海鲜 / 我对花生过敏 / 忌口辣”
    final dietMatch = RegExp(
      r'(?:我)?(不吃[\u4e00-\u9fa5]{1,6}|对[\u4e00-\u9fa5]{1,6}过敏|忌口[\u4e00-\u9fa5]{1,6})',
    ).firstMatch(text);
    if (dietMatch != null) {
      final phrase = dietMatch.group(1)!;
      final normalizedFood = phrase
          .replaceAll(RegExp(r'不吃|忌口|对|过敏'), '')
          .trim();
      if (normalizedFood.isNotEmpty) {
        results.add(
          ExtractedMemory(
            category: MemoryCategory.preference,
            factKey: _stableKey('diet', normalizedFood),
            content: '饮食忌口：$phrase',
            isPrivate: isPrivate,
          ),
        );
      }
    }

    // 3. 固定作息/习惯（必须包含明确周期词：每/固定/平时/一般，避免误把一次性日程当习惯）
    final habitMatch = RegExp(
      r'((?:每|平时|一般)?周[一二三四五六日天、和\s]{1,6}(?:早上|上午|中午|下午|晚上)?(?:固定|都会|一般)[\u4e00-\u9fa5]{2,10}|'
      r'每周[一二三四五六日天、和\s]{1,6}(?:早上|上午|中午|下午|晚上)?[\u4e00-\u9fa5]{2,10})',
    ).firstMatch(text);
    if (habitMatch != null) {
      final phrase = habitMatch.group(1)!.trim();
      results.add(
        ExtractedMemory(
          category: MemoryCategory.habit,
          factKey: _stableKey('habit', phrase),
          content: '固定习惯：$phrase',
          isPrivate: isPrivate,
        ),
      );
    }

    // 4. 亲友/同事偏好（排除否定句“不喜欢”和代词前缀）
    final contactMatch = RegExp(
      r'(?:^|[，,。；;\s])([老小阿][\u4e00-\u9fa5]{1,2}|[\u4e00-\u9fa5]{2,3})(?<!不|没|别)(?:喜欢|爱喝|爱吃)([\u4e00-\u9fa5A-Za-z0-9]{2,12})',
    ).firstMatch(text);
    if (contactMatch != null) {
      final person = contactMatch.group(1)!;
      final likes = contactMatch.group(2)!;
      final hasNegation = person.endsWith('不') || person.endsWith('没') || person.endsWith('别');
      if (!hasNegation && !_invalidContactSubject.hasMatch(person)) {
        results.add(
          ExtractedMemory(
            category: MemoryCategory.contact,
            factKey: 'contact_$person',
            content: '$person喜欢$likes',
            isPrivate: isPrivate,
          ),
        );
      }
    }

    return results;
  }
}
