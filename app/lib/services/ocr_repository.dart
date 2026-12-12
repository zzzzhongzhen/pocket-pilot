import 'package:flutter/services.dart';

import '../models/calendar_event.dart';

/// 离线截图 OCR 返回结果（严格仅含纯文本，物理不包含原图字节或路径）。
class OcrResult {
  const OcrResult({
    required this.cancelled,
    required this.text,
    this.lineCount = 0,
    this.confidence = 0.0,
    this.imagePath = '',
  });

  final bool cancelled;
  final String text;
  final int lineCount;
  final double confidence;
  final String imagePath;
}

/// M9b · 从 iOS 截屏相册离线提取的单条截图 OCR 载体。
class RawScreenshotItem {
  const RawScreenshotItem({
    required this.assetId,
    required this.capturedAt,
    required this.ocrText,
    this.thumbnailPath = '',
  });

  final String assetId;
  final DateTime capturedAt;
  final String ocrText;
  final String thumbnailPath;
}

class ScreenshotBatchResult {
  const ScreenshotBatchResult({
    required this.granted,
    required this.items,
  });

  final bool granted;
  final List<RawScreenshotItem> items;
}

/// 端侧离线 OCR 抽象接口：
/// - iOS 走 Apple Vision (`VNRecognizeTextRequest`) + `PHPickerViewController` / `PHAssetCollection`；
/// - 单元测试走 [FakeOcrRepository]；
/// - 全流程 100% 离线，严禁上传原图至任何网络请求。
abstract interface class OcrRepository {
  Future<OcrResult> pickAndRecognizeText({
    List<String> languages = const ['zh-Hans', 'zh-Hant', 'en-US'],
  });

  Future<List<OcrResult>> pickMultipleAndRecognizeText({
    int maxCount = 5,
    List<String> languages = const ['zh-Hans', 'zh-Hant', 'en-US'],
  });

  Future<OcrResult> capturePhotoAndRecognizeText({
    List<String> languages = const ['zh-Hans', 'zh-Hant', 'en-US'],
  });

  Future<ScreenshotBatchResult> fetchRecentScreenshots({
    int limit = 15,
    DateTime? since,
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
        imagePath: map['thumbnailPath']?.toString() ?? '',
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

  @override
  Future<List<OcrResult>> pickMultipleAndRecognizeText({
    int maxCount = 5,
    List<String> languages = const ['zh-Hans', 'zh-Hant', 'en-US'],
  }) async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'pickMultipleAndRecognizeText',
        {'maxCount': maxCount, 'languages': languages},
      );
      if (raw == null || raw['cancelled'] == true) return const [];
      final list = (raw['items'] as List<Object?>?) ?? const [];
      return [
        for (final entry in list)
          if (entry is Map)
            OcrResult(
              cancelled: false,
              text: entry['text']?.toString() ?? '',
              lineCount: (entry['lineCount'] as num?)?.toInt() ?? 0,
              confidence: (entry['confidence'] as num?)?.toDouble() ?? 0.0,
              imagePath: entry['thumbnailPath']?.toString() ?? '',
            ),
      ];
    } on MissingPluginException {
      throw const NativeActionException(
        'UNSUPPORTED_PLATFORM',
        '当前平台暂不支持离线多图 OCR。',
      );
    } on PlatformException catch (e) {
      throw NativeActionException(
        e.code.isNotEmpty ? e.code : 'OCR_FAILED',
        e.message ?? '多图离线识别失败。',
      );
    }
  }

  @override
  Future<OcrResult> capturePhotoAndRecognizeText({
    List<String> languages = const ['zh-Hans', 'zh-Hant', 'en-US'],
  }) async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'capturePhotoAndRecognizeText',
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
        imagePath: map['thumbnailPath']?.toString() ?? '',
      );
    } on MissingPluginException {
      throw const NativeActionException(
        'UNSUPPORTED_PLATFORM',
        '当前平台暂不支持相机拍照识别。',
      );
    } on PlatformException catch (e) {
      throw NativeActionException(
        e.code.isNotEmpty ? e.code : 'CAMERA_FAILED',
        e.message ?? '拍照识别失败。',
      );
    }
  }

  @override
  Future<ScreenshotBatchResult> fetchRecentScreenshots({
    int limit = 15,
    DateTime? since,
  }) async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'fetchRecentScreenshots',
        {
          'limit': limit,
          if (since != null) 'sinceEpochMs': since.millisecondsSinceEpoch,
        },
      );
      if (raw == null) {
        return const ScreenshotBatchResult(granted: false, items: []);
      }
      final map = Map<String, Object?>.from(raw);
      final granted = map['granted'] == true;
      final rawItems = (map['items'] as List<Object?>?) ?? const [];
      final items = rawItems.whereType<Map<Object?, Object?>>().map((itemRaw) {
        final item = Map<String, Object?>.from(itemRaw);
        return RawScreenshotItem(
          assetId: item['assetId']?.toString() ?? '',
          capturedAt: DateTime.fromMillisecondsSinceEpoch(
            (item['capturedAtMs'] as num?)?.toInt() ??
                DateTime.now().millisecondsSinceEpoch,
          ),
          ocrText: item['ocrText']?.toString() ?? '',
          thumbnailPath: item['thumbnailPath']?.toString() ?? '',
        );
      }).toList();
      return ScreenshotBatchResult(granted: granted, items: items);
    } on MissingPluginException {
      return const ScreenshotBatchResult(granted: false, items: []);
    } on PlatformException catch (e) {
      throw NativeActionException(
        e.code.isNotEmpty ? e.code : 'SCREENSHOT_SYNC_FAILED',
        e.message ?? '读取系统截屏相册失败。',
      );
    }
  }
}

class FakeOcrRepository implements OcrRepository {
  FakeOcrRepository({
    required this.nextResult,
    this.nextMultipleResults,
    this.nextBatch = const ScreenshotBatchResult(granted: true, items: []),
  });

  OcrResult nextResult;
  List<OcrResult>? nextMultipleResults;
  ScreenshotBatchResult nextBatch;

  @override
  Future<OcrResult> pickAndRecognizeText({
    List<String> languages = const ['zh-Hans', 'zh-Hant', 'en-US'],
  }) async {
    return nextResult;
  }

  @override
  Future<List<OcrResult>> pickMultipleAndRecognizeText({
    int maxCount = 5,
    List<String> languages = const ['zh-Hans', 'zh-Hant', 'en-US'],
  }) async {
    if (nextMultipleResults != null) return nextMultipleResults!;
    return nextResult.cancelled ? const [] : [nextResult];
  }

  @override
  Future<OcrResult> capturePhotoAndRecognizeText({
    List<String> languages = const ['zh-Hans', 'zh-Hant', 'en-US'],
  }) async {
    return nextResult;
  }

  @override
  Future<ScreenshotBatchResult> fetchRecentScreenshots({
    int limit = 15,
    DateTime? since,
  }) async {
    return nextBatch;
  }
}
