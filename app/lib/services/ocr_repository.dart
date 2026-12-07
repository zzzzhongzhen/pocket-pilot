import 'package:flutter/services.dart';

import '../models/calendar_event.dart';

/// 离线截图 OCR 返回结果（严格仅含纯文本，物理不包含原图字节或路径）。
class OcrResult {
  const OcrResult({
    required this.cancelled,
    required this.text,
    this.lineCount = 0,
    this.confidence = 0.0,
  });

  final bool cancelled;
  final String text;
  final int lineCount;
  final double confidence;
}

/// 端侧离线 OCR 抽象接口：
/// - iOS 走 Apple Vision (`VNRecognizeTextRequest`) + `PHPickerViewController`；
/// - 单元测试走 [FakeOcrRepository]；
/// - 全流程 100% 离线，严禁上传原图至任何网络请求。
abstract interface class OcrRepository {
  Future<OcrResult> pickAndRecognizeText({
    List<String> languages = const ['zh-Hans', 'zh-Hant', 'en-US'],
  });
}

class MethodChannelOcrRepository implements OcrRepository {
  MethodChannelOcrRepository({MethodChannel? methodChannel})
    : _channel =
          methodChannel ?? const MethodChannel('com.pocketpilot/native_actions');

  final MethodChannel _channel;

  @override
  Future<OcrResult> pickAndRecognizeText({
    List<String> languages = const ['zh-Hans', 'zh-Hant', 'en-US'],
  }) async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'pickAndRecognizeText',
        {'languages': languages},
      );
      if (raw == null) {
        return const OcrResult(cancelled: true, text: '');
      }
      final map = Map<String, Object?>.from(raw);
      return OcrResult(
        cancelled: map['cancelled'] == true,
        text: map['text']?.toString() ?? '',
        lineCount: (map['lineCount'] as num?)?.toInt() ?? 0,
        confidence: (map['confidence'] as num?)?.toDouble() ?? 0.0,
      );
    } on MissingPluginException {
      throw const NativeActionException(
        'UNSUPPORTED_PLATFORM',
        '当前平台暂不支持离线截图 OCR（本期仅支持 iOS Vision）。',
      );
    } on PlatformException catch (e) {
      throw NativeActionException(
        e.code.isNotEmpty ? e.code : 'OCR_FAILED',
        e.message ?? '离线截图识别失败。',
      );
    }
  }
}

class FakeOcrRepository implements OcrRepository {
  FakeOcrRepository({required this.nextResult});

  OcrResult nextResult;

  @override
  Future<OcrResult> pickAndRecognizeText({
    List<String> languages = const ['zh-Hans', 'zh-Hant', 'en-US'],
  }) async {
    return nextResult;
  }
}
