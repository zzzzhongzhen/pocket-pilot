import 'dart:async';

import 'package:flutter/services.dart';

/// 语音识别 + 麦克风双重系统权限状态。
enum SpeechPermissionStatus {
  granted,
  notDetermined,
  denied,
  restricted,
  unsupported;

  bool get isGranted => this == SpeechPermissionStatus.granted;

  bool get needsSettingsGuidance =>
      this == SpeechPermissionStatus.denied ||
      this == SpeechPermissionStatus.restricted;

  String get displayLabel => switch (this) {
    SpeechPermissionStatus.granted => '已授权（支持语音听写）',
    SpeechPermissionStatus.notDetermined => '尚未请求授权',
    SpeechPermissionStatus.denied => '已拒绝，请在系统设置中开启麦克风与语音识别权限',
    SpeechPermissionStatus.restricted => '受系统策略限制，无法使用语音识别',
    SpeechPermissionStatus.unsupported => '当前平台暂不支持原生语音听写（仅 iOS）',
  };

  static SpeechPermissionStatus fromRaw(String? raw) => switch (raw) {
    'granted' => SpeechPermissionStatus.granted,
    'notDetermined' => SpeechPermissionStatus.notDetermined,
    'denied' => SpeechPermissionStatus.denied,
    'restricted' => SpeechPermissionStatus.restricted,
    _ => SpeechPermissionStatus.unsupported,
  };
}

class SpeechException implements Exception {
  const SpeechException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'SpeechException($code): $message';
}

class SpeechStartResult {
  const SpeechStartResult({
    required this.started,
    required this.onDevice,
  });

  final bool started;
  final bool onDevice;
}

enum SpeechEventType { status, level, partial, finalResult, error }

/// 来自原生 `com.pocketpilot/speech_stream` 的实时听写事件。
class SpeechEvent {
  const SpeechEvent._({
    required this.type,
    this.state,
    this.onDevice = false,
    this.level = 0.0,
    this.text = '',
    this.code,
    this.message,
  });

  const SpeechEvent.status({
    required String state,
    bool onDevice = false,
  }) : this._(
         type: SpeechEventType.status,
         state: state,
         onDevice: onDevice,
       );

  const SpeechEvent.level(double level)
      : this._(type: SpeechEventType.level, level: level);

  const SpeechEvent.partial(String text)
      : this._(type: SpeechEventType.partial, text: text);

  const SpeechEvent.finalResult(String text)
      : this._(type: SpeechEventType.finalResult, text: text);

  const SpeechEvent.error({
    required String code,
    required String message,
  }) : this._(
         type: SpeechEventType.error,
         code: code,
         message: message,
       );

  final SpeechEventType type;
  final String? state;
  final bool onDevice;
  final double level;
  final String text;
  final String? code;
  final String? message;

  static SpeechEvent? fromRaw(Object? raw) {
    if (raw is! Map) return null;
    final map = Map<String, Object?>.from(raw);
    final type = map['type']?.toString() ?? '';
    return switch (type) {
      'status' => SpeechEvent.status(
        state: map['state']?.toString() ?? 'idle',
        onDevice: map['onDevice'] == true,
      ),
      'level' => SpeechEvent.level(
        ((map['level'] as num?)?.toDouble() ?? 0.0).clamp(0.0, 1.0),
      ),
      'partial' => SpeechEvent.partial(map['text']?.toString() ?? ''),
      'final' => SpeechEvent.finalResult(map['text']?.toString() ?? ''),
      'error' => SpeechEvent.error(
        code: map['code']?.toString() ?? 'SPEECH_ERROR',
        message: map['message']?.toString() ?? '语音识别中断，请重试。',
      ),
      _ => null,
    };
  }
}

/// 跨端语音听写仓库抽象（隔离 iOS Speech/AVAudioEngine 原生桥接）。
abstract interface class SpeechRepository {
  Stream<SpeechEvent> get events;

  Future<SpeechPermissionStatus> getPermissionStatus();

  Future<SpeechPermissionStatus> requestPermission();

  Future<bool> openSystemSettings();

  Future<SpeechStartResult> startListening({
    String locale = 'zh-CN',
    bool preferOnDevice = true,
    bool requireOnDeviceOnly = false,
    List<String> contextualStrings = const [],
  });

  Future<void> stopListening();

  Future<void> cancelListening();
}

/// 真实 MethodChannel + EventChannel 实现（对齐 `docs/milestones/M5-体验升级与质量评测/API.md`）。
class MethodChannelSpeechRepository implements SpeechRepository {
  MethodChannelSpeechRepository({
    MethodChannel? methodChannel,
    EventChannel? eventChannel,
  }) : _methodChannel =
           methodChannel ?? const MethodChannel('com.pocketpilot/native_actions'),
       _eventChannel =
           eventChannel ?? const EventChannel('com.pocketpilot/speech_stream');

  final MethodChannel _methodChannel;
  final EventChannel _eventChannel;
  Stream<SpeechEvent>? _cachedEvents;

  @override
  Stream<SpeechEvent> get events {
    _cachedEvents ??= _eventChannel
        .receiveBroadcastStream()
        .map(SpeechEvent.fromRaw)
        .where((e) => e != null)
        .cast<SpeechEvent>()
        .handleError((Object _) {
          // 非 iOS 平台或未注册 EventChannel 时静默忽略
        });
    return _cachedEvents!;
  }

  @override
  Future<SpeechPermissionStatus> getPermissionStatus() async {
    try {
      final raw = await _methodChannel.invokeMethod<String>(
        'getSpeechPermissionStatus',
      );
      return SpeechPermissionStatus.fromRaw(raw);
    } on MissingPluginException {
      return SpeechPermissionStatus.unsupported;
    } on PlatformException {
      return SpeechPermissionStatus.unsupported;
    }
  }

  @override
  Future<SpeechPermissionStatus> requestPermission() async {
    try {
      final raw = await _methodChannel.invokeMethod<String>(
        'requestSpeechPermission',
      );
      return SpeechPermissionStatus.fromRaw(raw);
    } on MissingPluginException {
      return SpeechPermissionStatus.unsupported;
    } on PlatformException {
      return SpeechPermissionStatus.denied;
    }
  }

  @override
  Future<bool> openSystemSettings() async {
    try {
      final ok = await _methodChannel.invokeMethod<bool>('openAppSettings');
      return ok == true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<SpeechStartResult> startListening({
    String locale = 'zh-CN',
    bool preferOnDevice = true,
    bool requireOnDeviceOnly = false,
    List<String> contextualStrings = const [],
  }) async {
    try {
      final raw = await _methodChannel.invokeMethod<Map<Object?, Object?>>(
        'startSpeechListening',
        {
          'locale': locale,
          'preferOnDevice': preferOnDevice,
          'requireOnDeviceOnly': requireOnDeviceOnly,
          'contextualStrings': contextualStrings,
        },
      );
      final map = raw == null
          ? const <String, Object?>{}
          : Map<String, Object?>.from(raw);
      return SpeechStartResult(
        started: map['started'] == true,
        onDevice: map['onDevice'] == true,
      );
    } on MissingPluginException {
      throw const SpeechException(
        'UNSUPPORTED_PLATFORM',
        '当前平台暂不支持原生语音听写（仅 iOS 真机支持）。',
      );
    } on PlatformException catch (e) {
      throw SpeechException(
        e.code.isNotEmpty ? e.code : 'SPEECH_START_FAILED',
        e.message ?? '无法启动语音听写，请检查麦克风权限。',
      );
    }
  }

  @override
  Future<void> stopListening() async {
    try {
      await _methodChannel.invokeMethod<void>('stopSpeechListening');
    } on MissingPluginException {
      // 忽略
    }
  }

  @override
  Future<void> cancelListening() async {
    try {
      await _methodChannel.invokeMethod<void>('cancelSpeechListening');
    } on MissingPluginException {
      // 忽略
    }
  }
}
