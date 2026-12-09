import '../models/financial_profile.dart';
import '../models/ledger_entry.dart';
import '../models/shot_memory.dart';
import '../models/user_memory.dart';
import '../storage/local_ledger_store.dart';
import '../storage/local_memory_store.dart';
import '../storage/local_notes_store.dart';
import '../storage/local_shots_store.dart';

/// M9c · 一键 Demo 剧本注入/清理回执。
class DemoSeedSummary {
  const DemoSeedSummary({
    required this.ledgerEntriesAffected,
    required this.shotsAffected,
    required this.memoriesAffected,
    this.notesAffected = 0,
  });

  final int ledgerEntriesAffected;
  final int shotsAffected;
  final int memoriesAffected;
  final int notesAffected;
}

/// M9c · 一键 Demo 沙箱（30 秒复现「截忆 + 记账 + 端云脱敏预算校验」，带 `isDemo` / `[Demo]` 隔离标记，清理不误伤真实数据）。
class DemoScenarioSeeder {
  const DemoScenarioSeeder._();

  static const String demoTag = '[Demo]';

  /// 一键高光演示指令（端云脱敏协同）：采集脱敏预算区间 + 杭州攻略截忆 → LangGraph 确定性财务校验 → 审批落地。
  static const String highlightBudgetPrompt =
      '结合我现在的资金状况和截的杭州攻略，帮我规划一个不超预算的周末出行方案';

  /// 一键高光演示指令（纯端侧隐私）：命中 L1 隐私红线，本地检索私密记忆与截忆，0 字节上传云端。
  static const String highlightPrivacyPrompt = '帮我查下招商银行卡备用金余额和门禁密码';

  static Future<DemoSeedSummary> seed({
    required LocalLedgerRepository ledgerRepository,
    required LocalShotsRepository shotsRepository,
    required LocalMemoryRepository memoryRepository,
    LocalNotesRepository? notesRepository,
    DateTime? now,
  }) async {
    await clear(
      ledgerRepository: ledgerRepository,
      shotsRepository: shotsRepository,
      memoryRepository: memoryRepository,
      notesRepository: notesRepository,
    );

    final base = now ?? DateTime.now();
    await ledgerRepository.saveFinancialProfile(
      FinancialProfile(
        monthlyBudget: 6000.0,
        availableSavings: 28000.0,
        fixedMonthlyExpense: 2200.0,
        savingsGoal: 2000.0,
        categoryBudgets: const {
          '餐饮': 1800.0,
          '交通': 600.0,
          '购物': 1200.0,
          '娱乐': 800.0,
          '旅行': 1200.0,
        },
        updatedAt: base,
      ),
    );

    final demoEntries = [
      LedgerEntry(
        type: LedgerEntryType.expense,
        amount: 2200.0,
        merchant: '自如房租水电',
        category: '居住',
        occurredAt: DateTime(base.year, base.month, 2, 10, 0),
        address: '静安区新闸路',
        note: '月度固定支出',
        source: LedgerEntrySource.demo,
        isDemo: true,
        createdAt: base,
      ),
      LedgerEntry(
        type: LedgerEntryType.expense,
        amount: 1480.0,
        merchant: '日常餐饮外卖汇总',
        category: '餐饮',
        occurredAt: DateTime(base.year, base.month, 5, 19, 30),
        note: '本月工作日午餐与咖啡',
        source: LedgerEntrySource.demo,
        isDemo: true,
        createdAt: base,
      ),
      LedgerEntry(
        type: LedgerEntryType.expense,
        amount: 620.0,
        merchant: '优衣库冬季外套',
        category: '购物',
        occurredAt: DateTime(base.year, base.month, 7, 15, 20),
        address: '南京西路旗舰店',
        source: LedgerEntrySource.demo,
        isDemo: true,
        createdAt: base,
      ),
      LedgerEntry(
        type: LedgerEntryType.expense,
        amount: 142.0,
        merchant: '滴滴出行 + 地铁通勤',
        category: '交通',
        occurredAt: DateTime(base.year, base.month, 8, 9, 10),
        source: LedgerEntrySource.demo,
        isDemo: true,
        createdAt: base,
      ),
      LedgerEntry(
        type: LedgerEntryType.expense,
        amount: 38.0,
        merchant: '星巴克咖啡(静安寺店)',
        category: '餐饮',
        occurredAt: base.subtract(const Duration(hours: 2)),
        address: '南京西路1601号',
        source: LedgerEntrySource.demo,
        isDemo: true,
        createdAt: base,
      ),
    ];

    var ledgerCount = 0;
    for (final e in demoEntries) {
      await ledgerRepository.addEntry(e);
      ledgerCount += 1;
    }

    final demoShots = [
      ShotMemory(
        assetId: 'DEMO_SHOT_GUIDE_HZ',
        ocrText: '小红书杭州周末两日游攻略\n西湖骑行路线 + 龙井村人均80咖啡馆 + 青旅民宿480元/晚',
        summary: '小红书杭州周末两日游攻略 · 西湖骑行与民宿',
        category: ShotCategory.guide,
        tags: const ['攻略', '旅游', '咖啡'],
        capturedAt: base.subtract(const Duration(days: 1)),
        isDemo: true,
      ),
      ShotMemory(
        assetId: 'DEMO_SHOT_RECEIPT_SBUX',
        ocrText: '微信支付\n付款成功\n商户名称: 星巴克咖啡(静安寺店)\n地址: 南京西路1601号\n实付 ¥38.00',
        summary: '星巴克咖啡(静安寺店) · 实付 ¥38.00',
        category: ShotCategory.receipt,
        tags: const ['小票账单', '咖啡'],
        capturedAt: base.subtract(const Duration(hours: 2)),
        isDemo: true,
      ),
      ShotMemory(
        assetId: 'DEMO_SHOT_VOUCHER_SF',
        ocrText: '顺丰速运取件码 88-2-104\n丰巢快递柜 3号柜\n有效期至明日 21:00',
        summary: '顺丰速运取件码 88-2-104',
        category: ShotCategory.voucher,
        tags: const ['凭证', '快递'],
        capturedAt: base.subtract(const Duration(hours: 5)),
        isDemo: true,
      ),
      ShotMemory(
        assetId: 'DEMO_SHOT_VOUCHER_MBP',
        ocrText: 'AppleCare+ 电子保修凭证\nMacBook Pro 14\n保修截止: 2027-08-15',
        summary: 'AppleCare+ MacBook Pro 保修凭证',
        category: ShotCategory.voucher,
        tags: const ['凭证', '保修'],
        capturedAt: base.subtract(const Duration(days: 3)),
        isDemo: true,
      ),
    ];

    var shotsCount = 0;
    for (final s in demoShots) {
      await shotsRepository.upsertShot(s);
      shotsCount += 1;
    }

    final demoMemories = [
      const ExtractedMemory(
        category: MemoryCategory.preference,
        factKey: 'demo_travel_style',
        content: '$demoTag 偏好高性价比轻出行，住宿预算希望控制在每晚 500 元以内。',
        isPrivate: false,
      ),
      const ExtractedMemory(
        category: MemoryCategory.fact,
        factKey: 'demo_private_bank_reserve',
        content: '$demoTag 招商银行储蓄卡尾号 8812 留有应急备用金 28,000 元，仅限本地查阅。',
        isPrivate: true,
      ),
    ];

    var memCount = 0;
    for (final m in demoMemories) {
      await memoryRepository.upsertMemory(m);
      memCount += 1;
    }

    var noteCount = 0;
    if (notesRepository != null) {
      await notesRepository.addNote(
        content: '$demoTag 家里门禁密码 8842#，客厅 WiFi 密码 Pocket2026!（仅本地可见）',
        tags: const [demoTag, '隐私', '门禁'],
      );
      noteCount = 1;
    }

    return DemoSeedSummary(
      ledgerEntriesAffected: ledgerCount,
      shotsAffected: shotsCount,
      memoriesAffected: memCount,
      notesAffected: noteCount,
    );
  }

  static Future<DemoSeedSummary> clear({
    required LocalLedgerRepository ledgerRepository,
    required LocalShotsRepository shotsRepository,
    required LocalMemoryRepository memoryRepository,
    LocalNotesRepository? notesRepository,
  }) async {
    await ledgerRepository.deleteDemoEntries();
    await shotsRepository.deleteDemoShots();

    var memCount = 0;
    final memories = await memoryRepository.listMemories(includePrivate: true);
    for (final m in memories) {
      if (m.content.contains(demoTag) || m.factKey.startsWith('demo_')) {
        await memoryRepository.deleteMemory(m.id);
        memCount += 1;
      }
    }

    var noteCount = 0;
    if (notesRepository != null) {
      final notes = await notesRepository.listNotes();
      for (final n in notes) {
        if (n.content.contains(demoTag) || n.tags.contains(demoTag)) {
          await notesRepository.deleteNote(n.id);
          noteCount += 1;
        }
      }
    }

    return DemoSeedSummary(
      ledgerEntriesAffected: 0,
      shotsAffected: 0,
      memoriesAffected: memCount,
      notesAffected: noteCount,
    );
  }
}
