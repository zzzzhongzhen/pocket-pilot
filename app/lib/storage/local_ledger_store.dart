import 'package:sqflite/sqflite.dart';

import '../models/financial_profile.dart';
import '../models/ledger_entry.dart';
import 'local_memory_store.dart';

/// M9a · 本地账本与资金画像仓库抽象。
abstract interface class LocalLedgerRepository {
  Future<List<LedgerEntry>> listEntries({
    DateTime? month,
    String? category,
    String query = '',
  });
  Future<LedgerEntry> addEntry(LedgerEntry entry);
  Future<LedgerEntry> updateEntry(LedgerEntry entry);
  Future<void> deleteEntry(int id);
  Future<void> deleteDemoEntries();
  Future<LedgerEntry?> findDuplicateCandidate({
    required double amount,
    required String merchant,
    required DateTime occurredAt,
  });
  Future<FinancialProfile> getFinancialProfile();
  Future<void> saveFinancialProfile(FinancialProfile profile);
}

/// 基于 sqflite 的本地 SQLite 账本仓库。
class SqfliteLocalLedgerStore implements LocalLedgerRepository {
  Database? _db;

  Future<Database> _open() async {
    if (_db != null && _db!.isOpen) {
      return _db!;
    }
    _db = await openPocketPilotLocalDb();
    return _db!;
  }

  @override
  Future<List<LedgerEntry>> listEntries({
    DateTime? month,
    String? category,
    String query = '',
  }) async {
    final db = await _open();
    final whereParts = <String>[];
    final whereArgs = <Object?>[];

    if (month != null) {
      final start = DateTime(month.year, month.month, 1).millisecondsSinceEpoch;
      final end = DateTime(
        month.year,
        month.month + 1,
        1,
      ).millisecondsSinceEpoch;
      whereParts.add('occurred_at >= ? AND occurred_at < ?');
      whereArgs.addAll([start, end]);
    }
    if (category != null && category.trim().isNotEmpty && category != '全部') {
      whereParts.add('category = ?');
      whereArgs.add(category.trim());
    }
    final q = query.trim();
    if (q.isNotEmpty) {
      whereParts.add('(merchant LIKE ? OR address LIKE ? OR note LIKE ?)');
      whereArgs.addAll(['%$q%', '%$q%', '%$q%']);
    }

    final rows = await db.query(
      'ledger_entries',
      where: whereParts.isEmpty ? null : whereParts.join(' AND '),
      whereArgs: whereArgs.isEmpty ? null : whereArgs,
      orderBy: 'occurred_at DESC, id DESC',
    );
    return rows.map(LedgerEntry.fromDbMap).toList();
  }

  @override
  Future<LedgerEntry> addEntry(LedgerEntry entry) async {
    final db = await _open();
    final id = await db.insert('ledger_entries', entry.toDbMap());
    return entry.copyWith(id: id);
  }

  @override
  Future<LedgerEntry> updateEntry(LedgerEntry entry) async {
    if (entry.id == null) {
      return addEntry(entry);
    }
    final db = await _open();
    await db.update(
      'ledger_entries',
      entry.toDbMap(),
      where: 'id = ?',
      whereArgs: [entry.id],
    );
    return entry;
  }

  @override
  Future<void> deleteEntry(int id) async {
    final db = await _open();
    await db.delete('ledger_entries', where: 'id = ?', whereArgs: [id]);
  }

  @override
  Future<void> deleteDemoEntries() async {
    final db = await _open();
    await db.delete('ledger_entries', where: 'is_demo = 1');
  }

  @override
  Future<LedgerEntry?> findDuplicateCandidate({
    required double amount,
    required String merchant,
    required DateTime occurredAt,
  }) async {
    final db = await _open();
    final windowStart = occurredAt
        .subtract(const Duration(minutes: 15))
        .millisecondsSinceEpoch;
    final windowEnd = occurredAt
        .add(const Duration(minutes: 15))
        .millisecondsSinceEpoch;
    final rows = await db.query(
      'ledger_entries',
      where: 'occurred_at >= ? AND occurred_at <= ? AND ABS(amount - ?) < 0.01',
      whereArgs: [windowStart, windowEnd, amount],
      limit: 5,
    );
    final candidates = rows.map(LedgerEntry.fromDbMap).toList();
    final normMerchant = merchant.trim().toLowerCase();
    for (final c in candidates) {
      if (normMerchant.isEmpty ||
          c.merchant.trim().toLowerCase().contains(normMerchant) ||
          normMerchant.contains(c.merchant.trim().toLowerCase())) {
        return c;
      }
    }
    return null;
  }

  @override
  Future<FinancialProfile> getFinancialProfile() async {
    final db = await _open();
    final rows = await db.query(
      'financial_profile',
      where: 'id = 1',
      limit: 1,
    );
    if (rows.isEmpty) {
      final defaults = FinancialProfile.defaults();
      await saveFinancialProfile(defaults);
      return defaults;
    }
    return FinancialProfile.fromDbMap(rows.first);
  }

  @override
  Future<void> saveFinancialProfile(FinancialProfile profile) async {
    final db = await _open();
    await db.insert(
      'financial_profile',
      profile.copyWith(updatedAt: DateTime.now()).toDbMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }
}

/// 纯内存账本测试替身：用于单元测试零 IO 验证。
class InMemoryLedgerStore implements LocalLedgerRepository {
  InMemoryLedgerStore({FinancialProfile? initialProfile})
    : _profile = initialProfile ?? FinancialProfile.defaults();

  final List<LedgerEntry> _items = [];
  FinancialProfile _profile;
  int _seq = 0;

  @override
  Future<List<LedgerEntry>> listEntries({
    DateTime? month,
    String? category,
    String query = '',
  }) async {
    final q = query.trim().toLowerCase();
    final result = _items.where((e) {
      if (month != null &&
          (e.occurredAt.year != month.year ||
              e.occurredAt.month != month.month)) {
        return false;
      }
      if (category != null &&
          category.isNotEmpty &&
          category != '全部' &&
          e.category != category) {
        return false;
      }
      if (q.isNotEmpty) {
        final hit =
            e.merchant.toLowerCase().contains(q) ||
            e.address.toLowerCase().contains(q) ||
            e.note.toLowerCase().contains(q);
        if (!hit) return false;
      }
      return true;
    }).toList();
    result.sort((a, b) => b.occurredAt.compareTo(a.occurredAt));
    return result;
  }

  @override
  Future<LedgerEntry> addEntry(LedgerEntry entry) async {
    _seq += 1;
    final saved = entry.copyWith(id: _seq);
    _items.add(saved);
    return saved;
  }

  @override
  Future<LedgerEntry> updateEntry(LedgerEntry entry) async {
    if (entry.id == null) return addEntry(entry);
    final idx = _items.indexWhere((e) => e.id == entry.id);
    if (idx >= 0) {
      _items[idx] = entry;
    } else {
      _items.add(entry);
    }
    return entry;
  }

  @override
  Future<void> deleteEntry(int id) async {
    _items.removeWhere((e) => e.id == id);
  }

  @override
  Future<void> deleteDemoEntries() async {
    _items.removeWhere((e) => e.isDemo);
  }

  @override
  Future<LedgerEntry?> findDuplicateCandidate({
    required double amount,
    required String merchant,
    required DateTime occurredAt,
  }) async {
    final normMerchant = merchant.trim().toLowerCase();
    for (final e in _items) {
      final diffMin = e.occurredAt.difference(occurredAt).inMinutes.abs();
      if (diffMin <= 15 && (e.amount - amount).abs() < 0.01) {
        if (normMerchant.isEmpty ||
            e.merchant.toLowerCase().contains(normMerchant) ||
            normMerchant.contains(e.merchant.toLowerCase())) {
          return e;
        }
      }
    }
    return null;
  }

  @override
  Future<FinancialProfile> getFinancialProfile() async => _profile;

  @override
  Future<void> saveFinancialProfile(FinancialProfile profile) async {
    _profile = profile.copyWith(updatedAt: DateTime.now());
  }
}
