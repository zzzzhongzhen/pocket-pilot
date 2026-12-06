import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../models/private_note.dart';

/// 本地隐私备忘仓库抽象（便于测试与后续 M4 扩展 FTS5 / 本地向量检索）。
abstract interface class LocalNotesRepository {
  Future<List<PrivateNote>> listNotes({String query = ''});
  Future<PrivateNote> addNote({required String content, List<String> tags = const []});
  Future<void> deleteNote(int id);
}

/// 基于 sqflite 的本地 SQLite 实现，数据严格留在手机沙盒内。
class SqfliteLocalNotesStore implements LocalNotesRepository {
  Database? _db;

  Future<Database> _open() async {
    if (_db != null && _db!.isOpen) {
      return _db!;
    }
    final dbDir = await getDatabasesPath();
    final dbPath = p.join(dbDir, 'pocket_pilot_local.db');
    _db = await openDatabase(
      dbPath,
      version: 1,
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE IF NOT EXISTS private_notes (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            content TEXT NOT NULL,
            tags TEXT NOT NULL DEFAULT '',
            created_at INTEGER NOT NULL,
            updated_at INTEGER NOT NULL
          )
        ''');
        await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_private_notes_updated_at '
          'ON private_notes(updated_at DESC)',
        );
      },
    );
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
    final id = await db.insert('private_notes', {
      'content': content.trim(),
      'tags': tags.map((e) => e.trim()).where((e) => e.isNotEmpty).join(','),
      'created_at': now.millisecondsSinceEpoch,
      'updated_at': now.millisecondsSinceEpoch,
    });
    return PrivateNote(
      id: id,
      content: content.trim(),
      tags: tags,
      createdAt: now,
      updatedAt: now,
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
  Future<void> deleteNote(int id) async {
    _items.removeWhere((n) => n.id == id);
  }
}
