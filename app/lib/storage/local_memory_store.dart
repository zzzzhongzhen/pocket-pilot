import 'dart:convert';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../models/user_memory.dart';
import '../services/vector_codec.dart';

/// 本地长期记忆仓库抽象（支持原子 upsert 冲突去重更新、搜索、编辑、删除与向量缓存回填）。
abstract interface class LocalMemoryRepository {
  Future<List<UserMemory>> listMemories({String query = '', bool includePrivate = true});
  Future<UserMemory> upsertMemory(ExtractedMemory candidate);
  Future<void> updateMemoryContent(int id, String newContent);
  Future<void> updateEmbedding(int id, Float32List vector, String modelId);
  Future<void> deleteMemory(int id);
}

/// 全局单例本地 SQLite 打开管理器：防止备忘与记忆仓库并发 `openDatabase` 竞态。
class PocketPilotLocalDb {
  PocketPilotLocalDb._();

  static Future<Database>? _opening;

  static Future<Database> open() {
    final existing = _opening;
    if (existing != null) {
      return existing.then((db) => db.isOpen ? db : _reopen());
    }
    return _reopen();
  }

  static Future<Database> _reopen() {
    final future = _openInternal().catchError((Object err, StackTrace st) {
      _opening = null;
      Error.throwWithStackTrace(err, st);
    });
    _opening = future;
    return future;
  }

  static Future<Database> _openInternal() async {
    final dbDir = await getDatabasesPath();
    final dbPath = p.join(dbDir, 'pocket_pilot_local.db');
    return openDatabase(
      dbPath,
      version: 5,
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE IF NOT EXISTS private_notes (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            content TEXT NOT NULL,
            tags TEXT NOT NULL DEFAULT '',
            created_at INTEGER NOT NULL,
            updated_at INTEGER NOT NULL,
            embedding BLOB,
            embedding_model TEXT
          )
        ''');
        await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_private_notes_updated_at '
          'ON private_notes(updated_at DESC)',
        );
        await _createMemoriesTable(db);
        await _createExecutedActionsTable(db);
        await _createM9LedgerAndShotsTables(db);
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await _createMemoriesTable(db);
        }
        if (oldVersion < 3) {
          await _addColumnIfMissing(db, 'private_notes', 'embedding', 'BLOB');
          await _addColumnIfMissing(
            db,
            'private_notes',
            'embedding_model',
            'TEXT',
          );
          await _addColumnIfMissing(db, 'user_memories', 'embedding', 'BLOB');
          await _addColumnIfMissing(
            db,
            'user_memories',
            'embedding_model',
            'TEXT',
          );
        }
        if (oldVersion < 4) {
          await _createExecutedActionsTable(db);
        }
        if (oldVersion < 5) {
          await _createM9LedgerAndShotsTables(db);
        }
      },
    );
  }
}

Future<Database> openPocketPilotLocalDb() => PocketPilotLocalDb.open();

Future<void> _addColumnIfMissing(
  Database db,
  String table,
  String column,
  String definition,
) async {
  final info = await db.rawQuery('PRAGMA table_info($table)');
  final exists = info.any((row) => row['name'] == column);
  if (!exists) {
    await db.execute('ALTER TABLE $table ADD COLUMN $column $definition');
  }
}

Future<void> _createMemoriesTable(Database db) async {
  await db.execute('''
    CREATE TABLE IF NOT EXISTS user_memories (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      category TEXT NOT NULL,
      fact_key TEXT NOT NULL,
      content TEXT NOT NULL,
      is_private INTEGER NOT NULL DEFAULT 0,
      updated_at INTEGER NOT NULL,
      embedding BLOB,
      embedding_model TEXT
    )
  ''');
  await db.execute(
    'CREATE UNIQUE INDEX IF NOT EXISTS idx_user_memories_key '
    'ON user_memories(category, fact_key)',
  );
}

Future<void> _createExecutedActionsTable(Database db) async {
  await db.execute('''
    CREATE TABLE IF NOT EXISTS executed_client_actions (
      idempotency_key TEXT PRIMARY KEY,
      action_id TEXT NOT NULL,
      tool TEXT NOT NULL,
      status TEXT NOT NULL,
      result_json TEXT NOT NULL,
      created_at INTEGER NOT NULL
    )
  ''');
}

Future<void> _createM9LedgerAndShotsTables(Database db) async {
  await db.execute('''
    CREATE TABLE IF NOT EXISTS ledger_entries (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      type TEXT NOT NULL,
      amount REAL NOT NULL,
      merchant TEXT NOT NULL,
      category TEXT NOT NULL,
      occurred_at INTEGER NOT NULL,
      address TEXT NOT NULL DEFAULT '',
      note TEXT NOT NULL DEFAULT '',
      screenshot_id INTEGER,
      source TEXT NOT NULL DEFAULT 'manual',
      is_demo INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL
    )
  ''');
  await db.execute(
    'CREATE INDEX IF NOT EXISTS idx_ledger_occurred_at '
    'ON ledger_entries(occurred_at DESC)',
  );
  await db.execute('''
    CREATE TABLE IF NOT EXISTS financial_profile (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      monthly_budget REAL NOT NULL,
      available_savings REAL NOT NULL,
      fixed_monthly_expense REAL NOT NULL,
      savings_goal REAL NOT NULL,
      category_budgets_json TEXT NOT NULL DEFAULT '{}',
      updated_at INTEGER NOT NULL
    )
  ''');
  await db.execute('''
    CREATE TABLE IF NOT EXISTS shot_memories (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      asset_id TEXT,
      image_path TEXT NOT NULL DEFAULT '',
      ocr_text TEXT NOT NULL,
      summary TEXT NOT NULL,
      category TEXT NOT NULL,
      tags TEXT NOT NULL DEFAULT '',
      captured_at INTEGER NOT NULL,
      linked_ledger_id INTEGER,
      embedding BLOB,
      embedding_model TEXT,
      is_demo INTEGER NOT NULL DEFAULT 0
    )
  ''');
  await db.execute(
    'CREATE UNIQUE INDEX IF NOT EXISTS idx_shot_memories_asset_id '
    'ON shot_memories(asset_id) WHERE asset_id IS NOT NULL',
  );
  await db.execute(
    'CREATE INDEX IF NOT EXISTS idx_shot_memories_captured_at '
    'ON shot_memories(captured_at DESC)',
  );
}

/// M4c 本地幂等执行记录：防止双击确认或弱网重放导致二次改删原生日历。
class ExecutedClientActionRecord {
  const ExecutedClientActionRecord({
    required this.idempotencyKey,
    required this.actionId,
    required this.tool,
    required this.status,
    required this.result,
  });

  final String idempotencyKey;
  final String actionId;
  final String tool;
  final String status;
  final Map<String, Object?> result;
}

abstract interface class ClientActionIdempotencyStore {
  Future<ExecutedClientActionRecord?> get(String idempotencyKey);
  Future<void> save(ExecutedClientActionRecord record);
}

class SqfliteClientActionIdempotencyStore
    implements ClientActionIdempotencyStore {
  @override
  Future<ExecutedClientActionRecord?> get(String idempotencyKey) async {
    final db = await PocketPilotLocalDb.open();
    final rows = await db.query(
      'executed_client_actions',
      where: 'idempotency_key = ?',
      whereArgs: [idempotencyKey],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    final rawJson = (row['result_json'] as String?) ?? '{}';
    final decoded = jsonDecode(rawJson);
    final resultMap = decoded is Map
        ? Map<String, Object?>.from(decoded)
        : <String, Object?>{};
    return ExecutedClientActionRecord(
      idempotencyKey: row['idempotency_key'] as String,
      actionId: row['action_id'] as String,
      tool: row['tool'] as String,
      status: row['status'] as String,
      result: resultMap,
    );
  }

  @override
  Future<void> save(ExecutedClientActionRecord record) async {
    final db = await PocketPilotLocalDb.open();
    await db.insert(
      'executed_client_actions',
      {
        'idempotency_key': record.idempotencyKey,
        'action_id': record.actionId,
        'tool': record.tool,
        'status': record.status,
        'result_json': jsonEncode(record.result),
        'created_at': DateTime.now().millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }
}

class InMemoryClientActionIdempotencyStore
    implements ClientActionIdempotencyStore {
  final Map<String, ExecutedClientActionRecord> _records = {};

  @override
  Future<ExecutedClientActionRecord?> get(String idempotencyKey) async =>
      _records[idempotencyKey];

  @override
  Future<void> save(ExecutedClientActionRecord record) async {
    _records.putIfAbsent(record.idempotencyKey, () => record);
  }
}

class SqfliteLocalMemoryStore implements LocalMemoryRepository {
  static const Map<String, String> _zhCategoryToEnum = {
    '地点': 'residence',
    '偏好': 'preference',
    '习惯': 'habit',
    '人际': 'contact',
    '事实': 'fact',
  };

  @override
  Future<List<UserMemory>> listMemories({
    String query = '',
    bool includePrivate = true,
  }) async {
    final db = await PocketPilotLocalDb.open();
    final trimmed = query.trim();
    final whereParts = <String>[];
    final whereArgs = <Object?>[];

    if (!includePrivate) {
      whereParts.add('is_private = 0');
    }
    if (trimmed.isNotEmpty) {
      final matchedCategories = _zhCategoryToEnum.entries
          .where((e) => e.key.contains(trimmed) || trimmed.contains(e.key))
          .map((e) => e.value)
          .toList();
      if (matchedCategories.isEmpty) {
        whereParts.add('(content LIKE ? OR category LIKE ?)');
        whereArgs.addAll(['%$trimmed%', '%$trimmed%']);
      } else {
        final placeholders = List.filled(matchedCategories.length, '?').join(',');
        whereParts.add('(content LIKE ? OR category LIKE ? OR category IN ($placeholders))');
        whereArgs.addAll(['%$trimmed%', '%$trimmed%', ...matchedCategories]);
      }
    }

    final rows = await db.query(
      'user_memories',
      where: whereParts.isEmpty ? null : whereParts.join(' AND '),
      whereArgs: whereArgs.isEmpty ? null : whereArgs,
      orderBy: 'updated_at DESC',
    );
    return rows.map(UserMemory.fromDbMap).toList();
  }

  @override
  Future<UserMemory> upsertMemory(ExtractedMemory candidate) async {
    final db = await PocketPilotLocalDb.open();
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final trimmedContent = candidate.content.trim();
    final privInt = candidate.isPrivate ? 1 : 0;

    // 原子 ON CONFLICT upsert + 隐私单调不降级（MAX(old, new)）+ 内容变化时自动清空旧向量缓存
    await db.rawInsert(
      '''
      INSERT INTO user_memories (category, fact_key, content, is_private, updated_at)
      VALUES (?, ?, ?, ?, ?)
      ON CONFLICT(category, fact_key) DO UPDATE SET
        content = excluded.content,
        is_private = MAX(user_memories.is_private, excluded.is_private),
        updated_at = excluded.updated_at,
        embedding = CASE
          WHEN user_memories.content = excluded.content THEN user_memories.embedding
          ELSE NULL
        END,
        embedding_model = CASE
          WHEN user_memories.content = excluded.content THEN user_memories.embedding_model
          ELSE NULL
        END
      ''',
      [candidate.category.name, candidate.factKey, trimmedContent, privInt, nowMs],
    );

    final rows = await db.query(
      'user_memories',
      where: 'category = ? AND fact_key = ?',
      whereArgs: [candidate.category.name, candidate.factKey],
      limit: 1,
    );
    return UserMemory.fromDbMap(rows.first);
  }

  @override
  Future<void> updateMemoryContent(int id, String newContent) async {
    final db = await PocketPilotLocalDb.open();
    await db.update(
      'user_memories',
      {
        'content': newContent.trim(),
        'updated_at': DateTime.now().millisecondsSinceEpoch,
        'embedding': null,
        'embedding_model': null,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  @override
  Future<void> updateEmbedding(int id, Float32List vector, String modelId) async {
    final db = await PocketPilotLocalDb.open();
    await db.update(
      'user_memories',
      {
        'embedding': VectorCodec.encode(vector),
        'embedding_model': modelId,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  @override
  Future<void> deleteMemory(int id) async {
    final db = await PocketPilotLocalDb.open();
    await db.delete('user_memories', where: 'id = ?', whereArgs: [id]);
  }
}

/// 纯内存实现：供单元测试与 M3 40 题自动化评测集零 IO 运行。
class InMemoryMemoryStore implements LocalMemoryRepository {
  final List<UserMemory> _items = [];
  int _seq = 0;

  @override
  Future<List<UserMemory>> listMemories({
    String query = '',
    bool includePrivate = true,
  }) async {
    final q = query.trim().toLowerCase();
    final filtered = _items.where((m) {
      if (!includePrivate && m.isPrivate) return false;
      if (q.isEmpty) return true;
      return m.content.toLowerCase().contains(q) ||
          m.categoryLabel.contains(q) ||
          m.category.name.toLowerCase().contains(q);
    }).toList();
    filtered.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return filtered;
  }

  @override
  Future<UserMemory> upsertMemory(ExtractedMemory candidate) async {
    final now = DateTime.now();
    final idx = _items.indexWhere(
      (m) => m.category == candidate.category && m.factKey == candidate.factKey,
    );
    if (idx >= 0) {
      final old = _items[idx];
      final trimmed = candidate.content.trim();
      final unchanged = old.content == trimmed;
      // 隐私单调不降级：已标记隐私的记忆绝不被自动抽取覆盖回公开；内容变更时清空旧向量缓存
      final updated = UserMemory(
        id: old.id,
        category: candidate.category,
        factKey: candidate.factKey,
        content: trimmed,
        isPrivate: old.isPrivate || candidate.isPrivate,
        updatedAt: now,
        embedding: unchanged ? old.embedding : null,
        embeddingModel: unchanged ? old.embeddingModel : null,
      );
      _items[idx] = updated;
      return updated;
    }
    _seq += 1;
    final created = UserMemory(
      id: _seq,
      category: candidate.category,
      factKey: candidate.factKey,
      content: candidate.content.trim(),
      isPrivate: candidate.isPrivate,
      updatedAt: now,
    );
    _items.add(created);
    return created;
  }

  @override
  Future<void> updateMemoryContent(int id, String newContent) async {
    final idx = _items.indexWhere((m) => m.id == id);
    if (idx < 0) return;
    final old = _items[idx];
    _items[idx] = UserMemory(
      id: old.id,
      category: old.category,
      factKey: old.factKey,
      content: newContent.trim(),
      isPrivate: old.isPrivate,
      updatedAt: DateTime.now(),
    );
  }

  @override
  Future<void> updateEmbedding(int id, Float32List vector, String modelId) async {
    final idx = _items.indexWhere((m) => m.id == id);
    if (idx < 0) return;
    _items[idx] = _items[idx].copyWith(
      embedding: Float32List.fromList(vector),
      embeddingModel: modelId,
    );
  }

  @override
  Future<void> deleteMemory(int id) async {
    _items.removeWhere((m) => m.id == id);
  }
}
