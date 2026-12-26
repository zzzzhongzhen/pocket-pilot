import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/speech_repository.dart';
import 'ledger_provider.dart';

/// 预置高频中英混说热词表：通过 iOS `SFSpeechAudioBufferRecognitionRequest.contextualStrings`
/// 提升常用币种、开发工具与高频消费词的解码权重。
const List<String> defaultSpeechContextualStrings = [
  '美刀',
  '美元',
  '人民币',
  '港币',
  '日元',
  '欧元',
  'Antigravity',
  'PocketPilot',
  'Cursor',
  'Claude',
  'Gemini',
  'ChatGPT',
  'OpenAI',
  'GitHub',
  'Flutter',
  'LangGraph',
  'Python',
  'Swift',
  'Xcode',
  '瑞幸',
  '星巴克',
  '霸王茶姬',
  '美团',
  '滴滴',
  '高德',
  '盒马',
  '山姆',
  '京东',
  '拼多多',
];

/// 针对常见中英混说口语同音误认做高安全性的轻量后置纠偏（不伤正常句子）。
String normalizeSpeechTranscript(String raw) {
  var text = raw.trim();
  if (text.isEmpty) return text;
  text = text.replaceAllMapped(
    RegExp(r'(\d+(?:\.\d+)?)\s*米刀'),
    (m) => '${m.group(1)}美刀',
  );
  text = text.replaceAll(
    RegExp(r'\bNT\s*gravity\b', caseSensitive: false),
    'Antigravity',
  );
  text = text.replaceAll(
    RegExp(r'\banti\s+gravity\b', caseSensitive: false),
    'Antigravity',
  );
  return text;
}

final speechRepositoryProvider = Provider<SpeechRepository>(
  (ref) => MethodChannelSpeechRepository(),
);

class SpeechState {
  const SpeechState({
    this.permissionStatus = SpeechPermissionStatus.notDetermined,
    this.isListening = false,
    this.isOnDevice = true,
    this.partialText = '',
    this.finalText = '',
    this.finalSeq = 0,
    this.level = 0.0,
    this.errorMessage,
    this.needsSettingsGuidance = false,
  });

  final SpeechPermissionStatus permissionStatus;
  final bool isListening;
  final bool isOnDevice;
  final String partialText;
  final String finalText;

  /// 每次收到新的最终识别结果自增，供 UI 精准消费并填入输入框而不重复触发。
  final int finalSeq;
  final double level;
  final String? errorMessage;
  final bool needsSettingsGuidance;

  SpeechState copyWith({
    SpeechPermissionStatus? permissionStatus,
    bool? isListening,
    bool? isOnDevice,
    String? partialText,
    String? finalText,
    int? finalSeq,
    double? level,
    String? errorMessage,
    bool clearError = false,
    bool? needsSettingsGuidance,
  }) {
    return SpeechState(
      permissionStatus: permissionStatus ?? this.permissionStatus,
      isListening: isListening ?? this.isListening,
      isOnDevice: isOnDevice ?? this.isOnDevice,
      partialText: partialText ?? this.partialText,
      finalText: finalText ?? this.finalText,
      finalSeq: finalSeq ?? this.finalSeq,
      level: level ?? this.level,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      needsSettingsGuidance:
          needsSettingsGuidance ?? this.needsSettingsGuidance,
    );
  }
}

class SpeechNotifier extends Notifier<SpeechState> {
  StreamSubscription<SpeechEvent>? _sub;

  @override
  SpeechState build() {
    ref.onDispose(() {
      unawaited(_sub?.cancel());
    });
    // 懒查询权限：避免首屏冷启动时抢占主线程发起原生 MethodChannel 调用
    return const SpeechState();
  }

  SpeechRepository get _repo => ref.read(speechRepositoryProvider);

  void _ensureSubscribed() {
    _sub ??= _repo.events.listen(_handleEvent);
  }

  void _handleEvent(SpeechEvent ev) {
    switch (ev.type) {
      case SpeechEventType.status:
        final listening = ev.state == 'listening';
        state = state.copyWith(
          isListening: listening,
          isOnDevice: ev.onDevice,
          level: listening ? state.level : 0.0,
        );
      case SpeechEventType.level:
        if (state.isListening) {
          state = state.copyWith(level: ev.level);
        }
      case SpeechEventType.partial:
        state = state.copyWith(
          partialText: normalizeSpeechTranscript(ev.text),
          clearError: true,
        );
      case SpeechEventType.finalResult:
        final trimmed = normalizeSpeechTranscript(ev.text);
        state = state.copyWith(
          isListening: false,
          level: 0.0,
          partialText: '',
          finalText: trimmed,
          finalSeq: trimmed.isNotEmpty ? state.finalSeq + 1 : state.finalSeq,
          clearError: true,
        );
      case SpeechEventType.error:
        final denied = ev.code == 'PERMISSION_DENIED';
        state = state.copyWith(
          isListening: false,
          level: 0.0,
          errorMessage: ev.message ?? '语音识别异常，请重试。',
          needsSettingsGuidance: denied,
        );
    }
  }

  Future<void> refreshPermission() async {
    final status = await _repo.getPermissionStatus();
    state = state.copyWith(
      permissionStatus: status,
      needsSettingsGuidance: status.needsSettingsGuidance,
    );
  }

  Future<SpeechPermissionStatus> requestPermission() async {
    final status = await _repo.requestPermission();
    state = state.copyWith(
      permissionStatus: status,
      needsSettingsGuidance: status.needsSettingsGuidance,
      clearError: status.isGranted,
    );
    return status;
  }

  Future<void> openSystemSettings() async {
    await _repo.openSystemSettings();
  }

  void clearError() {
    state = state.copyWith(clearError: true, needsSettingsGuidance: false);
  }

  /// 一键开始或停止语音听写；在 `requireOnDeviceOnly=true` 时严格禁止回退云端语音识别。
  Future<void> toggleListening({
    bool requireOnDeviceOnly = false,
  }) async {
    if (state.isListening) {
      await stopListening();
      return;
    }

    var perm = await _repo.getPermissionStatus();
    if (perm == SpeechPermissionStatus.notDetermined) {
      perm = await _repo.requestPermission();
    }
    state = state.copyWith(
      permissionStatus: perm,
      needsSettingsGuidance: perm.needsSettingsGuidance,
    );

    if (perm == SpeechPermissionStatus.unsupported) {
      state = state.copyWith(
        errorMessage: perm.displayLabel,
        needsSettingsGuidance: false,
      );
      return;
    }

    if (!perm.isGranted) {
      state = state.copyWith(
        errorMessage: '未开启麦克风或语音识别权限，请前往系统设置允许 PocketPilot 访问。',
        needsSettingsGuidance: true,
      );
      return;
    }

    _ensureSubscribed();
    state = state.copyWith(
      partialText: '',
      level: 0.0,
      clearError: true,
      needsSettingsGuidance: false,
    );

    try {
      final hotwords = _buildContextualStrings();
      final res = await _repo.startListening(
        locale: 'zh-CN',
        // 仅「仅本地隐私模式」强制离线；端云协同/优先云端放开苹果云端增强识别（中英混说更准）
        preferOnDevice: requireOnDeviceOnly,
        requireOnDeviceOnly: requireOnDeviceOnly,
        contextualStrings: hotwords,
      );
      state = state.copyWith(
        isListening: res.started,
        isOnDevice: res.onDevice,
      );
    } on SpeechException catch (e) {
      state = state.copyWith(
        isListening: false,
        errorMessage: e.message,
        needsSettingsGuidance: e.code == 'PERMISSION_DENIED',
      );
    } catch (e) {
      state = state.copyWith(
        isListening: false,
        errorMessage: '启动语音听写失败：$e',
      );
    }
  }

  Future<void> stopListening() async {
    final fallbackPartial = state.partialText.trim();
    await _repo.stopListening();
    // 若原生停止后立即归 idle 且未另发 final，把最后的 partial 回填给用户防丢失
    if (fallbackPartial.isNotEmpty && state.isListening) {
      state = state.copyWith(
        isListening: false,
        level: 0.0,
        partialText: '',
        finalText: fallbackPartial,
        finalSeq: state.finalSeq + 1,
      );
    } else {
      state = state.copyWith(isListening: false, level: 0.0);
    }
  }

  Future<void> cancelListening() async {
    await _repo.cancelListening();
    state = state.copyWith(
      isListening: false,
      level: 0.0,
      partialText: '',
      clearError: true,
    );
  }

  /// 汇总内置中英热词与用户近期账本商户名（去重、限 40 条），喂给 iOS Speech 解码器偏置权重。
  List<String> _buildContextualStrings() {
    final seen = <String>{};
    final result = <String>[];
    for (final w in defaultSpeechContextualStrings) {
      if (seen.add(w)) result.add(w);
    }
    try {
      final entries = ref.read(ledgerProvider).entries;
      for (final e in entries) {
        final m = e.merchant.trim();
        if (m.length >= 2 && m.length <= 20 && seen.add(m)) {
          result.add(m);
          if (result.length >= 40) break;
        }
      }
    } catch (_) {
      // 单测未挂载 ledgerProvider 时仅使用默认热词表
    }
    return result;
  }
}

final speechProvider = NotifierProvider<SpeechNotifier, SpeechState>(
  SpeechNotifier.new,
);
