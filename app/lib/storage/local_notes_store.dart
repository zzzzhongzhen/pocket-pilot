import 'dart:typed_data';

import 'package:sqflite/sqflite.dart';

import '../models/private_note.dart';
import '../services/vector_codec.dart';
import 'local_memory_store.dart';

/// 本地隐私备忘仓库抽象（支持 SQLite 向量 BLOB 缓存回填）。
abstract interface class LocalNotesRepository {
  Future<List<PrivateNote>> listNotes({String query = ''});
  Future<PrivateNote> addNote({required String content, List<String> tags = const []});
  Future<void> updateEmbedding(int id, Float32List vector, String modelId);
  Future<void> deleteNote(int id);
}

/// 基于 sqflite 的本地 SQLite 实现，数据严格留在手机沙盒内。
class SqfliteLocalNotesStore implements LocalNotesRepository {
  Database? _db;

  Future<Database> _open() async {
    if (_db != null && _db!.isOpen) {
      return _db!;
    }
    _db = await openPocketPilotLocalDb();
    return _db!;
  }

  @override
  Future<List<PrivateNote>> listNotes({String query = ''}) async {
    final db = await _open();
    final trimmed = query.trim();
    final rows = trimmed.isEmpty
        ? await db.query('private_notes', orderBy: 'updated_at DESC')
        : await db.query(
            'private_notes',
            where: 'content LIKE ? OR tags LIKE ?',
            whereArgs: ['%$trimmed%', '%$trimmed%'],
            orderBy: 'updated_at DESC',
          );
    return rows.map(PrivateNote.fromDbMap).toList();
  }

  @override
  Future<PrivateNote> addNote({
    required String content,
    List<String> tags = const [],
  }) async {
    final db = await _open();
    final now = DateTime.now();
    final normalizedTags = tags
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    final id = await db.insert('private_notes', {
      'content': content.trim(),
      'tags': normalizedTags.join(','),
      'created_at': now.millisecondsSinceEpoch,
      'updated_at': now.millisecondsSinceEpoch,
    });
    return PrivateNote(
      id: id,
      content: content.trim(),
      tags: normalizedTags,
      createdAt: now,
      updatedAt: now,
    );
  }

  @override
  Future<void> updateEmbedding(int id, Float32List vector, String modelId) async {
    final db = await _open();
    await db.update(
      'private_notes',
      {
        'embedding': VectorCodec.encode(vector),
        'embedding_model': modelId,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  @override
  Future<void> deleteNote(int id) async {
    final db = await _open();
    await db.delete('private_notes', where: 'id = ?', whereArgs: [id]);
  }
}

/// 纯内存实现：供单元测试零 IO 验证备忘增删查逻辑。
class InMemoryNotesStore implements LocalNotesRepository {
  final List<PrivateNote> _items = [];
  int _seq = 0;

  @override
  Future<List<PrivateNote>> listNotes({String query = ''}) async {
    final q = query.trim().toLowerCase();
    final filtered = q.isEmpty
        ? List<PrivateNote>.from(_items)
        : _items
              .where(
                (n) =>
                    n.content.toLowerCase().contains(q) ||
                    n.tags.any((t) => t.toLowerCase().contains(q)),
              )
              .toList();
    filtered.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return filtered;
  }

  @override
  Future<PrivateNote> addNote({
    required String content,
    List<String> tags = const [],
  }) async {
    _seq += 1;
    final now = DateTime.now();
    final note = PrivateNote(
      id: _seq,
      content: content.trim(),
      tags: tags,
      createdAt: now,
      updatedAt: now,
    );
    _items.add(note);
    return note;
  }

  @override
  Future<void> updateEmbedding(int id, Float32List vector, String modelId) async {
    final idx = _items.indexWhere((n) => n.id == id);
    if (idx < 0) return;
    _items[idx] = _items[idx].copyWith(
      embedding: Float32List.fromList(vector),
      embeddingModel: modelId,
    );
  }

  @override
  Future<void> deleteNote(int id) async {
    _items.removeWhere((n) => n.id == id);
  }
}
