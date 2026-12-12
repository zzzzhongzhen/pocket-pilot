import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import 'vector_codec.dart';

/// 原生端侧引擎桥接异常（带结构化错误码，便于排障定位到具体层级）。
class LocalLlmException implements Exception {
  const LocalLlmException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'LocalLlmException($code): $message';
}

/// 原生 `EventChannel` 推送的原始事件映射。
class NativeLlmEvent {
  const NativeLlmEvent({
    required this.type,
    required this.runId,
    this.stage,
    this.text,
    this.latencyMs,
    this.ttftMs,
    this.completionTokens,
    this.tokensPerSecond,
    this.code,
    this.message,
  });

  final String type;
  final String runId;
  final String? stage;
  final String? text;
  final int? latencyMs;
  final int? ttftMs;
  final int? completionTokens;
  final double? tokensPerSecond;
  final String? code;
  final String? message;

  static NativeLlmEvent? fromRaw(Object? raw) {
    if (raw is! Map) return null;
    final map = Map<String, Object?>.from(raw);
    final type = map['type']?.toString() ?? '';
    if (type.isEmpty) return null;
    return NativeLlmEvent(
      type: type,
      runId: map['runId']?.toString() ?? '',
      stage: map['stage']?.toString(),
      text: map['text']?.toString(),
      latencyMs: (map['latencyMs'] as num?)?.toInt(),
      ttftMs: (map['ttftMs'] as num?)?.toInt(),
      completionTokens: (map['completionTokens'] as num?)?.toInt(),
      tokensPerSecond: (map['tokensPerSecond'] as num?)?.toDouble(),
      code: map['code']?.toString(),
      message: map['message']?.toString(),
    );
  }
}

/// Flutter ↔ iOS/Android 原生 `llama.cpp` 桥接抽象接口。
/// 隔离原生 PlatformChannel，使单测与模拟器开发可零成本注入 Fake 实现。
abstract interface class LocalLlmBridge {
  Stream<NativeLlmEvent> get events;

  Future<void> loadModel({
    required String modelPath,
    int nCtx = 2048,
    int nThreads = 4,
  });

  Future<void> unloadModel();

  Future<void> startGeneration({
    required String runId,
    required String prompt,
    int maxTokens = 512,
    double temperature = 0.45,
    double topP = 0.90,
    int topK = 40,
    double minP = 0.05,
    double repeatPenalty = 1.12,
    String? grammar,
  });

  Future<void> stopGeneration({required String runId});

  Future<void> loadEmbeddingModel({
    required String modelPath,
    int nCtx = 512,
    int nThreads = 4,
  });

  Future<void> unloadEmbeddingModel();

  Future<Float32List?> embedText(String text);
}

/// 真实 PlatformChannel 实现（对齐 `docs/milestones/M2-端侧离线通车/API.md`）。
class MethodChannelLocalLlmBridge implements LocalLlmBridge {
  MethodChannelLocalLlmBridge({
    MethodChannel? methodChannel,
    EventChannel? eventChannel,
  }) : _methodChannel =
           methodChannel ?? const MethodChannel('com.pocketpilot/local_llm'),
       _eventChannel =
           eventChannel ?? const EventChannel('com.pocketpilot/local_llm_stream');

  final MethodChannel _methodChannel;
  final EventChannel _eventChannel;
  Stream<NativeLlmEvent>? _cachedEvents;

  @override
  Stream<NativeLlmEvent> get events {
    _cachedEvents ??= _eventChannel
        .receiveBroadcastStream()
        .map(NativeLlmEvent.fromRaw)
        .where((e) => e != null)
        .cast<NativeLlmEvent>();
    return _cachedEvents!;
  }

  @override
  Future<void> loadModel({
    required String modelPath,
    int nCtx = 2048,
    int nThreads = 4,
  }) async {
    await _invoke('loadModel', {
      'modelPath': modelPath,
      'nCtx': nCtx,
      'nThreads': nThreads,
    });
  }

  @override
  Future<void> unloadModel() async {
    await _invoke('unloadModel', const <String, Object?>{});
  }

  @override
  Future<void> startGeneration({
    required String runId,
    required String prompt,
    int maxTokens = 512,
    double temperature = 0.45,
    double topP = 0.90,
    int topK = 40,
    double minP = 0.05,
    double repeatPenalty = 1.12,
    String? grammar,
  }) async {
    await _invoke('startGeneration', {
      'runId': runId,
      'prompt': prompt,
      'maxTokens': maxTokens,
      'temperature': temperature,
      'topP': topP,
      'topK': topK,
      'minP': minP,
      'repeatPenalty': repeatPenalty,
      if (grammar != null && grammar.isNotEmpty) 'grammar': grammar,
    });
  }

  @override
  Future<void> stopGeneration({required String runId}) async {
    try {
      await _methodChannel.invokeMethod<void>('stopGeneration', {'runId': runId});
    } on MissingPluginException {
      // 忽略未注册原生插件时的停止清理
    }
  }

  @override
  Future<void> loadEmbeddingModel({
    required String modelPath,
    int nCtx = 512,
    int nThreads = 4,
  }) async {
    await _invoke('loadEmbeddingModel', {
      'modelPath': modelPath,
      'nCtx': nCtx,
      'nThreads': nThreads,
    });
  }

  @override
  Future<void> unloadEmbeddingModel() async {
    try {
      await _methodChannel.invokeMethod<void>(
        'unloadEmbeddingModel',
        const <String, Object?>{},
      );
    } on MissingPluginException {
      // 忽略未注册原生插件时的卸载清理
    }
  }

  @override
  Future<Float32List?> embedText(String text) async {
    try {
      final raw = await _methodChannel.invokeMethod<Object?>('embedText', {
        'text': text,
      });
      return VectorCodec.decode(raw);
    } on MissingPluginException {
      return null;
    } on PlatformException catch (e) {
      throw LocalLlmException(
        e.code.isNotEmpty ? e.code : 'PLATFORM_ERROR',
        e.message ?? '原生端侧 Embedding 计算失败。',
      );
    }
  }

  Future<void> _invoke(String method, Map<String, Object?> args) async {
    try {
      await _methodChannel.invokeMethod<Object?>(method, args);
    } on MissingPluginException {
      throw const LocalLlmException(
        'NATIVE_BRIDGE_NOT_READY',
        '当前平台尚未注册原生端侧推理插件（Phase 2 接入 iOS/Android llama.cpp 后生效）。',
      );
    } on PlatformException catch (e) {
      throw LocalLlmException(
        e.code.isNotEmpty ? e.code : 'PLATFORM_ERROR',
        e.message ?? '原生端侧引擎执行失败。',
      );
    }
  }
}
