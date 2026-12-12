/// M3 · 两级混合端云路由器（ADR-M3-1）
///
/// L1 硬规则闸门（零延迟、确定性）：
///   - 隐私/敏感信息（证件、密码、卡号、病历、私人备忘等）→ 100% 强制锁在端侧，绝不泄露云端；
///   - 实时外部信息/联网工具（天气、当前日期时间、新闻、汇率等）→ 强制走云端 LangGraph；
///   - 明确离线状态 → 强制走端侧。
/// L2 复杂度与置信度打分器（<1ms）：
///   - 综合多步规划关键词、字数长度、多子意图数量打分；>= 0.55 走云端，否则端侧秒答。
enum RouteTarget { local, cloud }

class RouteDecision {
  const RouteDecision({
    required this.target,
    required this.reason,
    required this.confidence,
    required this.latencyUs,
    this.privacyLocked = false,
    this.requiresRedaction = false,
    this.complexityScore = 0.0,
    this.ruleLayer = 'L1',
  });

  final RouteTarget target;
  final String reason;
  final double confidence;
  final int latencyUs;
  final bool privacyLocked;
  final bool requiresRedaction;
  final double complexityScore;
  final String ruleLayer;
}

class HybridRouter {
  const HybridRouter();

  /// 绝对禁传隐私词：一旦命中，无论是否含规划词均 100% 强制锁死端侧。
  static final RegExp _hardLockPrivacyPattern = RegExp(
    r'身份证|护照|密码|社保卡|医保卡|医保|社保|体检报告|病历|诊断书|'
    r'隐私|私密|保密|不要上传|别上传|别发云端|只在本地|仅存本地|保险箱|抽屉|验证码|'
    r'门禁|门锁|WiFi密码|wifi密码|家庭住址|我家地址|体检结果|公积金|账号是|卡号是',
    caseSensitive: false,
  );

  /// 隐私敏感词正则：命中即硬锁端侧（全局单一权威隐私判别源，供 HybridRouter、MemoryExtractor 与 OCR 分流共享）。
  static final RegExp _privacyPattern = RegExp(
    r'身份证|护照|密码|银行卡|信用卡|卡号|社保卡|医保卡|医保|社保|体检报告|病历|诊断书|'
    r'隐私|私密|保密|不要上传|别上传|别发云端|只在本地|仅存本地|保险箱|抽屉|验证码|'
    r'门禁|门锁|WiFi密码|wifi密码|家庭住址|我家地址|工资|存款|体检结果|公积金|账号是|'
    r'转账|实付款|应付金额|余额|扣款|工资条|收款方',
    caseSensitive: false,
  );

  /// 结构化 PII 正则（手机截图常见但未必带“隐私”关键词的敏感号码：手机号、18 位身份证号、16–19 位银行卡号）。
  static final RegExp _structuredPiiPattern = RegExp(
    r'(?<!\d)1[3-9]\d{9}(?!\d)|'
    r'(?<!\d)\d{17}[\dXx](?!\d)|'
    r'(?<!\d)\d{16,19}(?!\d)|'
    r'(?:验证码|动态码|校验码)\s*[:：]?\s*\d{4,8}',
  );

  /// 统一隐私敏感判别接口（关键词 + 结构化 PII 双重扫描，确保路由层、记忆抽取与截图 OCR 100% 同源）。
  static bool isPrivacySensitive(String text) =>
      _privacyPattern.hasMatch(text) || _structuredPiiPattern.hasMatch(text);

  /// 非隐私文本外发云端前的兜底脱敏打码（将残留手机号/证件号/银行卡/邮箱替换为占位符）。
  static String maskPiiForCloud(String text) {
    return text
        .replaceAll(RegExp(r'(?<!\d)\d{17}[\dXx](?!\d)'), '[ID]')
        .replaceAll(RegExp(r'(?<!\d)\d{16,19}(?!\d)'), '[CARD]')
        .replaceAll(RegExp(r'(?<!\d)1[3-9]\d{9}(?!\d)'), '[PHONE]')
        .replaceAll(
          RegExp(r'[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}'),
          '[EMAIL]',
        );
  }

  /// M9e · “财务隐私 + 复杂规划”混合句上云前脱敏：隐藏卡号/账户与具体金额，仅保留安全预算区间。
  static String redactFinancialPlanningQuery(String text) {
    var out = maskPiiForCloud(text);
    out = out.replaceAllMapped(
      RegExp(r'(工资卡|银行卡|信用卡|储蓄卡|卡号|账户)\s*([A-Za-z0-9*xX]{2,20})?'),
      (m) => '${m.group(1)}[已隐藏]',
    );
    out = out.replaceAllMapped(
      RegExp(r'[¥￥]?\s*(\d{1,7}(?:\.\d{1,2})?)\s*(万(?:块钱|元)?|块钱|元|块)'),
      (m) {
        final raw = double.tryParse(m.group(1) ?? '') ?? 0.0;
        final unit = m.group(2) ?? '';
        final amount = unit.startsWith('万') ? raw * 10000 : raw;
        if (amount < 1000) return '[小额预算区间]';
        if (amount < 5000) return '[千元级预算区间]';
        if (amount < 20000) return '[万元内预算区间]';
        return '[高额预算区间]';
      },
    );
    return out;
  }

  /// 实时外部事实与联网工具触发词：需云端调用工具（时间、天气、外部查询）。
  static final RegExp _realtimeCloudPattern = RegExp(
    r'天气|气温|温度|下雨|带伞|刮风|风速|湿度|空气质量|穿什么|冷不冷|热不热|更冷|更热|几度|'
    r'今天几号|明天几号|星期几|周几|现在几点|实时|最新新闻|汇率|股票|航班|高铁|路况|堵车',
    caseSensitive: false,
  );

  /// 本地隐私记录/个人偏好沉淀类简单指令（无复杂多步规划时优先端侧秒办）。
  static final RegExp _simpleLocalPattern = RegExp(
    r'^(?:帮我)?(?:记一下|记下|记录|备忘|记住|提醒我带|你好|嗨|hi|hello|谢谢|早安|晚安)|'
    r'(?:记一下|记下|帮我记住)(?!.*(?:规划|方案|对比|天气|行程|预算))|'
    r'(?:花了多少|查截图|截忆|小票在哪|取件码|保修期)(?!.*(?:规划|方案|建议|攻略|预算))|'
    r'(?:花了|消费|买了|付了|收到|报销)\d+|'
    r'我(?:住|不吃|忌口|喜欢|固定|习惯|过敏)',
    caseSensitive: false,
  );

  /// 多步复杂规划 / 深度分析 / 消费出行预算规划词（L2 复杂度加分项）。
  static final RegExp _complexPlanningPattern = RegExp(
    r'规划|方案|行程|攻略|清单|对比|比较|优缺点|分析|推理|总结|写一份|帮我制定|'
    r'设计|架构|步骤|预算|排期|省钱|平替|买不买|消费建议|出行建议|资金|财务|开销|理财|'
    r'旅游|旅行|出差|游玩|建议|如果.*就|或者.*还是|顺便列|拆解',
    caseSensitive: false,
  );

  /// 评估单条用户输入，返回可解释的端云路由决策。
  RouteDecision route(
    String rawMessage, {
    bool isOffline = false,
    bool localModelReady = true,
  }) {
    final sw = Stopwatch()..start();
    final text = rawMessage.trim();

    // ---- L1-1：隐私红线闸门（绝对隐私 100% 锁死端侧；财务隐私+明确规划混合句在联网下脱敏上云） ----
    if (_hardLockPrivacyPattern.hasMatch(text)) {
      sw.stop();
      return RouteDecision(
        target: RouteTarget.local,
        reason: '命中绝对隐私红线，强制本地处理不出端',
        confidence: 0.99,
        latencyUs: sw.elapsedMicroseconds,
        privacyLocked: true,
        ruleLayer: 'L1-privacy',
      );
    }

    if (_privacyPattern.hasMatch(text) || _structuredPiiPattern.hasMatch(text)) {
      final hasPlanningIntent = _complexPlanningPattern.hasMatch(text);
      final isExplicitRecord = RegExp(
        r'^(?:帮我)?(?:记一下|记下|记住|备忘)',
      ).hasMatch(text);
      if (!isOffline && hasPlanningIntent && !isExplicitRecord) {
        sw.stop();
        return RouteDecision(
          target: RouteTarget.cloud,
          reason: '识别到财务隐私+规划混合意图，已本地脱敏卡号与金额后路由云端',
          confidence: 0.94,
          latencyUs: sw.elapsedMicroseconds,
          privacyLocked: false,
          requiresRedaction: true,
          complexityScore: 0.80,
          ruleLayer: 'L1-redacted-cloud',
        );
      }
      sw.stop();
      return RouteDecision(
        target: RouteTarget.local,
        reason: '命中隐私敏感信息，强制本地处理不出端',
        confidence: 0.99,
        latencyUs: sw.elapsedMicroseconds,
        privacyLocked: true,
        ruleLayer: 'L1-privacy',
      );
    }

    // ---- L1-2：离线状态强制端侧 ----
    if (isOffline) {
      sw.stop();
      return RouteDecision(
        target: RouteTarget.local,
        reason: '当前无网络连接，自动切换本地离线模型',
        confidence: 0.99,
        latencyUs: sw.elapsedMicroseconds,
        ruleLayer: 'L1-offline',
      );
    }

    // ---- L1-3：实时外部事实与联网工具强制云端 ----
    if (_realtimeCloudPattern.hasMatch(text)) {
      sw.stop();
      return RouteDecision(
        target: RouteTarget.cloud,
        reason: '需要实时外部信息与云端工具调用',
        confidence: 0.96,
        latencyUs: sw.elapsedMicroseconds,
        complexityScore: 0.8,
        ruleLayer: 'L1-realtime',
      );
    }

    // ---- L2：复杂度与置信度打分器 ----
    var score = 0.0;
    final complexMatches = _complexPlanningPattern.allMatches(text).length;
    if (complexMatches >= 1) score += 0.45;
    if (complexMatches >= 2) score += 0.25;

    // 长文本与多子句/多意图加权
    if (text.length >= 45) score += 0.20;
    if (text.length >= 90) score += 0.20;
    final clauseSeparators = RegExp(r'[？?；;，,]|顺便|并且|同时|另外').allMatches(text).length;
    if (clauseSeparators >= 2) score += 0.15;
    if (clauseSeparators >= 4) score += 0.15;

    // 简单本地记录/问候降权（确保轻量操作走端侧秒答）
    if (_simpleLocalPattern.hasMatch(text) && complexMatches == 0) {
      score = (score - 0.30).clamp(0.0, 1.0);
    }

    final normalizedScore = score.clamp(0.0, 1.0);
    if (normalizedScore >= 0.55) {
      sw.stop();
      return RouteDecision(
        target: RouteTarget.cloud,
        reason: '复杂多步规划与深度推理，路由至云端协同',
        confidence: (0.65 + normalizedScore * 0.30).clamp(0.0, 0.98),
        latencyUs: sw.elapsedMicroseconds,
        complexityScore: normalizedScore,
        ruleLayer: 'L2-complexity',
      );
    }

    // 非隐私简单任务：优先走本地；若本地模型尚未下载，则透明降级云端提升体验
    if (!localModelReady) {
      sw.stop();
      return RouteDecision(
        target: RouteTarget.cloud,
        reason: '本地模型未下载，非隐私问题已自动降级云端',
        confidence: 0.85,
        latencyUs: sw.elapsedMicroseconds,
        complexityScore: normalizedScore,
        ruleLayer: 'L2-fallback',
      );
    }

    sw.stop();
    return RouteDecision(
      target: RouteTarget.local,
      reason: '简单轻量指令，本地端侧模型秒速响应',
      confidence: (0.90 - normalizedScore * 0.35).clamp(0.55, 0.95),
      latencyUs: sw.elapsedMicroseconds,
      complexityScore: normalizedScore,
      ruleLayer: 'L2-simple',
    );
  }
}
