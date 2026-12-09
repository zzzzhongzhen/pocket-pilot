import 'dart:typed_data';

import 'package:sqflite/sqflite.dart';

import '../models/shot_memory.dart';
import '../services/vector_codec.dart';
import 'local_memory_store.dart';

/// M9b · 「截忆」本地仓库抽象（支持 assetId 去重、账单双向绑定与 512 维向量回填）。
abstract interface class LocalShotsRepository {
  Future<List<ShotMemory>> listShots({ShotCategory? category, String query = ''});
  Future<ShotMemory> upsertShot(ShotMemory shot);
  Future<bool> existsByAssetId(String assetId);
  Future<void> linkLedgerEntry(int shotId, int ledgerId);
  Future<void> updateEmbedding(int id, Float32List vector, String modelId);
  Future<void> deleteShot(int id);
  Future<void> deleteDemoShots();
}

/// 基于 sqflite 的本地截忆仓库。
class SqfliteLocalShotsStore implements LocalShotsRepository {
  Database? _db;

  Future<Database> _open() async {
    if (_db != null && _db!.isOpen) {
      return _db!;
    }
    _db = await openPocketPilotLocalDb();
    return _db!;
  }

  @override
  Future<List<ShotMemory>> listShots({
    ShotCategory? category,
    String query = '',
  }) async {
    final db = await _open();
    final whereParts = <String>[];
    final whereArgs = <Object?>[];

    if (category != null) {
      whereParts.add('category = ?');
      whereArgs.add(category.wireValue);
    }
    final q = query.trim();
    if (q.isNotEmpty) {
      whereParts.add('(ocr_text LIKE ? OR summary LIKE ? OR tags LIKE ?)');
      whereArgs.addAll(['%$q%', '%$q%', '%$q%']);
    }

    final rows = await db.query(
      'shot_memories',
      where: whereParts.isEmpty ? null : whereParts.join(' AND '),
      whereArgs: whereArgs.isEmpty ? null : whereArgs,
      orderBy: 'captured_at DESC, id DESC',
    );
    return rows.map(ShotMemory.fromDbMap).toList();
  }

  @override
  Future<bool> existsByAssetId(String assetId) async {
    final db = await _open();
    final rows = await db.query(
      'shot_memories',
      columns: ['id'],
      where: 'asset_id = ?',
      whereArgs: [assetId],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  @override
  Future<ShotMemory> upsertShot(ShotMemory shot) async {
    final db = await _open();
    if (shot.assetId != null && shot.assetId!.isNotEmpty) {
      final existing = await db.query(
        'shot_memories',
        where: 'asset_id = ?',
        whereArgs: [shot.assetId],
        limit: 1,
      );
      if (existing.isNotEmpty) {
        final old = ShotMemory.fromDbMap(existing.first);
        final merged = shot.copyWith(
          id: old.id,
          linkedLedgerId: shot.linkedLedgerId ?? old.linkedLedgerId,
        );
        await db.update(
          'shot_memories',
          merged.toDbMap(),
          where: 'id = ?',
          whereArgs: [old.id],
        );
        return merged;
      }
    }
    final id = await db.insert('shot_memories', shot.toDbMap());
    return shot.copyWith(id: id);
  }

  @override
  Future<void> linkLedgerEntry(int shotId, int ledgerId) async {
    final db = await _open();
    await db.update(
      'shot_memories',
      {'linked_ledger_id': ledgerId},
      where: 'id = ?',
      whereArgs: [shotId],
    );
  }

  @override
  Future<void> updateEmbedding(int id, Float32List vector, String modelId) async {
    final db = await _open();
    await db.update(
      'shot_memories',
      {
        'embedding': VectorCodec.encode(vector),
        'embedding_model': modelId,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  @override
  Future<void> deleteShot(int id) async {
    final db = await _open();
    await db.delete('shot_memories', where: 'id = ?', whereArgs: [id]);
  }

  @override
  Future<void> deleteDemoShots() async {
    final db = await _open();
    await db.delete('shot_memories', where: 'is_demo = 1');
  }
}

/// 纯内存截忆测试替身：用于单元测试零 IO 验证。
class InMemoryShotsStore implements LocalShotsRepository {
  final List<ShotMemory> _items = [];
  int _seq = 0;

  @override
  Future<List<ShotMemory>> listShots({
    ShotCategory? category,
    String query = '',
  }) async {
    final q = query.trim().toLowerCase();
    final filtered = _items.where((s) {
      if (category != null && s.category != category) return false;
      if (q.isNotEmpty) {
        final hit =
            s.ocrText.toLowerCase().contains(q) ||
            s.summary.toLowerCase().contains(q) ||
            s.tags.any((t) => t.toLowerCase().contains(q));
        if (!hit) return false;
      }
      return true;
    }).toList();
    filtered.sort((a, b) => b.capturedAt.compareTo(a.capturedAt));
    return filtered;
  }

  @override
  Future<bool> existsByAssetId(String assetId) async {
    return _items.any((s) => s.assetId == assetId);
  }

  @override
  Future<ShotMemory> upsertShot(ShotMemory shot) async {
    if (shot.assetId != null && shot.assetId!.isNotEmpty) {
      final idx = _items.indexWhere((s) => s.assetId == shot.assetId);
      if (idx >= 0) {
        final merged = shot.copyWith(
          id: _items[idx].id,
          linkedLedgerId: shot.linkedLedgerId ?? _items[idx].linkedLedgerId,
        );
        _items[idx] = merged;
        return merged;
      }
    }
    _seq += 1;
    final created = shot.copyWith(id: _seq);
    _items.add(created);
    return created;
  }

  @override
  Future<void> linkLedgerEntry(int shotId, int ledgerId) async {
    final idx = _items.indexWhere((s) => s.id == shotId);
    if (idx < 0) return;
    _items[idx] = _items[idx].copyWith(linkedLedgerId: ledgerId);
  }

  @override
  Future<void> updateEmbedding(int id, Float32List vector, String modelId) async {
    final idx = _items.indexWhere((s) => s.id == id);
    if (idx < 0) return;
    _items[idx] = _items[idx].copyWith(
      embedding: Float32List.fromList(vector),
      embeddingModel: modelId,
    );
  }

  @override
  Future<void> deleteShot(int id) async {
    _items.removeWhere((s) => s.id == id);
  }

  @override
  Future<void> deleteDemoShots() async {
    _items.removeWhere((s) => s.isDemo);
  }
}
