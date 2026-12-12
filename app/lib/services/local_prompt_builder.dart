import 'dart:convert';

/// 端侧多轮对话的轻量历史轮次。
class ChatHistoryTurn {
  const ChatHistoryTurn({
    required this.role,
    required this.content,
  });

  /// `'user'` 或 `'assistant'`
  final String role;
  final String content;
}

/// Byte-Level BPE 多字节 UTF-8 流式拼接解码器。
///
/// Qwen2.5 等模型使用 Byte-Level BPE，单个中文字符或 Emoji 常被拆分为
/// 多个连续 token 的半截 UTF-8 字节；直接按单 token 解码会丢字或产生乱码。
/// 本解码器在遇到不完整 UTF-8 尾序列时暂存剩余字节，待下一 token 到达后完整输出。
class Utf8StreamByteDecoder {
  final List<int> _pending = <int>[];

  /// 追加一段来自底层分词器的原始字节，返回当前所有已闭合的合法 UTF-8 文本。
  String addBytes(List<int> bytes) {
    if (bytes.isEmpty) return '';
    _pending.addAll(bytes);

    final validLen = _findValidPrefixLength(_pending);
    if (validLen == 0) {
      return '';
    }
    final ready = _pending.sublist(0, validLen);
    _pending.removeRange(0, validLen);
    return utf8.decode(ready, allowMalformed: true);
  }

  /// 生成结束时刷出残留字节（若有）。
  String flush() {
    if (_pending.isEmpty) return '';
    final rest = List<int>.from(_pending);
    _pending.clear();
    return utf8.decode(rest, allowMalformed: true);
  }

  void reset() {
    _pending.clear();
  }

  /// 计算末尾最多 3 字节内是否存在尚未闭合的多字节 UTF-8 起始字节。
  static int _findValidPrefixLength(List<int> bytes) {
    final n = bytes.length;
    if (n == 0) return 0;

    // 最多向前检查 3 字节（UTF-8 最长字符为 4 字节）
    final startCheck = (n - 3).clamp(0, n - 1);
    for (var i = n - 1; i >= startCheck; i--) {
      final b = bytes[i];
      // 续字节 10xxxxxx，继续往前找引导字节
      if ((b & 0xC0) == 0x80) {
        continue;
      }
      // ASCII 0xxxxxxx，完整
      if ((b & 0x80) == 0x00) {
        return n;
      }
      // 2/3/4 字节引导头
      final expectedLen = _expectedUtf8Length(b);
      if (expectedLen == 0) {
        // 非法首字节，不阻塞后续流，交由 allowMalformed 处理
        return n;
      }
      final available = n - i;
      if (available < expectedLen) {
        return i;
      }
      return n;
    }
    // 末尾连续 3 个续字节说明前方超出 4 字节或畸形，不无限缓冲
    return n;
  }

  static int _expectedUtf8Length(int leadByte) {
    if ((leadByte & 0xE0) == 0xC0) return 2;
    if ((leadByte & 0xF0) == 0xE0) return 3;
    if ((leadByte & 0xF8) == 0xF0) return 4;
    return 0;
  }
}

/// M5a 端侧 Qwen2.5 ChatML Prompt 构造器：
/// - 注入当前本地日期与星期，消除端侧时间盲区；
/// - 裁剪最近 3 轮对话历史并控制字符预算，防止撑爆 `nCtx=2048`；
/// - 针对 1.5B/3B 小模型精简指令，显著降低误吐 `save_note` JSON 与复读概率。
class LocalPromptBuilder {
  const LocalPromptBuilder._();

  static const int maxHistoryTurns = 3; // 最多 3 轮（6 条消息）
  static const int maxSingleTurnChars = 240;
  static const int maxTotalHistoryChars = 900;

  static const String _baseSystemPrompt = '''
你是 PocketPilot 端侧离线私人管家，全程使用自然、简洁的中文回答。
规则：
1. 直接回答用户问题，不复述题目，不编造未在本地记忆或对话中出现过的事实。
2. 仅当用户明确要求“记下/记录/备忘/存一下”某条私人信息（如证件位置、密码提示、事项）时，才在简短确认后附带 JSON 代码块：
```json
{"action": "save_note", "content": "要记住的具体内容", "tags": ["标签"]}
```
3. 消费/收支记账（如“今天花了20元买菜”）、问答、闲聊、查备忘或给建议时，严禁输出 save_note JSON 代码块。
''';

  static String formatNow(DateTime now) {
    const weekdays = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
    final wd = weekdays[(now.weekday - 1).clamp(0, 6)];
    String pad2(int v) => v.toString().padLeft(2, '0');
    return '${now.year}-${pad2(now.month)}-${pad2(now.day)} $wd '
        '${pad2(now.hour)}:${pad2(now.minute)}';
  }

  static List<ChatHistoryTurn> trimHistory(List<ChatHistoryTurn> history) {
    final cleaned = <ChatHistoryTurn>[];
    for (final turn in history) {
      final text = turn.content.trim();
      if (text.isEmpty) continue;
      if (turn.role != 'user' && turn.role != 'assistant') continue;
      final clipped = text.length > maxSingleTurnChars
          ? '${text.substring(0, maxSingleTurnChars)}…'
          : text;
      cleaned.add(ChatHistoryTurn(role: turn.role, content: clipped));
    }

    // 最多保留最近 maxHistoryTurns * 2 条消息
    final maxItems = maxHistoryTurns * 2;
    final tail = cleaned.length > maxItems
        ? cleaned.sublist(cleaned.length - maxItems)
        : cleaned;

    // 从最新往前累计字符预算，保证最新上下文优先保留
    final selectedReversed = <ChatHistoryTurn>[];
    var totalChars = 0;
    for (var i = tail.length - 1; i >= 0; i--) {
      final item = tail[i];
      if (selectedReversed.isNotEmpty &&
          totalChars + item.content.length > maxTotalHistoryChars) {
        break;
      }
      selectedReversed.add(item);
      totalChars += item.content.length;
    }
    return selectedReversed.reversed.toList(growable: false);
  }

  static String buildChatMlPrompt({
    required String userMessage,
    List<String> memoryContext = const [],
    List<ChatHistoryTurn> history = const [],
    DateTime? now,
  }) {
    final currentTime = formatNow(now ?? DateTime.now());
    final memoryBlock = memoryContext.isEmpty
        ? ''
        : '\n以下是用户手机本地检索到的相关备忘与长期记忆（仅本地可见，优先参考）：\n'
              '${memoryContext.map((m) => '- $m').join('\n')}\n';

    final sb = StringBuffer()
      ..write('<|im_start|>system\n')
      ..write(_baseSystemPrompt)
      ..write('当前本地时间：$currentTime\n')
      ..write(memoryBlock)
      ..write('<|im_end|>\n');

    final trimmedHistory = trimHistory(history);
    for (final turn in trimmedHistory) {
      sb
        ..write('<|im_start|>${turn.role}\n')
        ..write(turn.content)
        ..write('<|im_end|>\n');
    }

    sb
      ..write('<|im_start|>user\n')
      ..write(userMessage.trim())
      ..write('<|im_end|>\n')
      ..write('<|im_start|>assistant\n');
    return sb.toString();
  }
}
