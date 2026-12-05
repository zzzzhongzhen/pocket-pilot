import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pocket_pilot/models/chat_event.dart';
import 'package:pocket_pilot/services/sse_chat_client.dart';

void main() {
  group('SseFrameParser.parse', () {
    test('parses 6 standard SSE event types in a single sticky chunk', () async {
      const raw =
          'id: 1\n'
          'event: status\n'
          'data: {"run_id":"run_1","payload":{"stage":"thinking"}}\n\n'
          'id: 2\n'
          'event: tool_start\n'
          'data: {"run_id":"run_1","payload":{"tool":"get_weather","args":{"city":"深圳"}}}\n\n'
          'id: 3\n'
          'event: tool_end\n'
          'data: {"run_id":"run_1","payload":{"tool":"get_weather","result":"深圳24°C"}}\n\n'
          'id: 4\n'
          'event: delta\n'
          'data: {"run_id":"run_1","payload":{"text":"深圳今日晴"}}\n\n'
          'id: 5\n'
          'event: error\n'
          'data: {"run_id":"run_1","payload":{"code":"TIMEOUT","message":"超时"}}\n\n'
          'id: 6\n'
          'event: done\n'
          'data: {"run_id":"run_1","payload":{"source":"cloud","latency_ms":1200,"usage":{"prompt_tokens":10,"completion_tokens":5}}}\n\n';

      final events = await SseFrameParser.parse(
        Stream.value(utf8.encode(raw)),
      ).toList();

      expect(events, hasLength(6));
      expect(events[0], isA<StatusEvent>());
      expect((events[0] as StatusEvent).stage, 'thinking');
      expect((events[1] as ToolStartEvent).tool, 'get_weather');
      expect((events[2] as ToolEndEvent).result, '深圳24°C');
      expect((events[3] as DeltaEvent).text, '深圳今日晴');
      expect((events[4] as ErrorEvent).code, 'TIMEOUT');
      final done = events[5] as DoneEvent;
      expect(done.source, 'cloud');
      expect(done.latencyMs, 1200);
      expect(done.promptTokens, 10);
      expect(done.completionTokens, 5);
    });

    test('handles multi-byte Chinese UTF-8 split mid-character across chunks', () async {
      // 故意把完整 SSE 字节流切成每 2 字节一小片（中文 UTF-8 占 3 字节，必被从中间劈开）
      const raw =
          'id: 1\r\n'
          'event: delta\r\n'
          'data: {"run_id":"run_zh","payload":{"text":"深圳当前气温24度，适合出行！"}}\r\n'
          '\r\n';
      final allBytes = utf8.encode(raw);
      final chunks = <List<int>>[];
      for (var i = 0; i < allBytes.length; i += 2) {
        final end = (i + 2 < allBytes.length) ? i + 2 : allBytes.length;
        chunks.add(allBytes.sublist(i, end));
      }

      final events = await SseFrameParser.parse(
        Stream.fromIterable(chunks),
      ).toList();

      expect(events, hasLength(1));
      final delta = events.single as DeltaEvent;
      expect(delta.eventId, 1);
      expect(delta.runId, 'run_zh');
      expect(delta.text, '深圳当前气温24度，适合出行！');
    });

    test('ignores heartbeat comments and flushes trailing frame without blank line', () async {
      const raw =
          ': ping\n'
          'id: 2\n'
          'event: delta\n'
          'data: {"run_id":"run_2","payload":{"text":"尾帧无空行"}}';

      final events = await SseFrameParser.parse(
        Stream.value(utf8.encode(raw)),
      ).toList();

      expect(events, hasLength(1));
      expect((events.single as DeltaEvent).text, '尾帧无空行');
    });
  });
}
