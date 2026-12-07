import 'dart:async';

import 'package:flutter/services.dart';

enum DeepLinkActionType { voice, brief, capture }

/// M6b · `pocketpilot://` URL Scheme & iOS AppIntents 快捷动作实体。
class DeepLinkAction {
  const DeepLinkAction({
    required this.type,
    this.text,
  });

  final DeepLinkActionType type;
  final String? text;

  static DeepLinkAction? parse(String? rawUrl) {
    if (rawUrl == null || rawUrl.trim().isEmpty) return null;
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || uri.scheme.toLowerCase() != 'pocketpilot') return null;

    final host = uri.host.toLowerCase();
    return switch (host) {
      'voice' => const DeepLinkAction(type: DeepLinkActionType.voice),
      'brief' => const DeepLinkAction(type: DeepLinkActionType.brief),
      'capture' => DeepLinkAction(
        type: DeepLinkActionType.capture,
        text: uri.queryParameters['text']?.trim(),
      ),
      _ => null,
    };
  }
}

/// 监听来自 iOS AppIntents / 锁屏小组件 / 快捷指令共享表单的深链动作。
class DeepLinkService {
  DeepLinkService({
    MethodChannel? methodChannel,
    EventChannel? eventChannel,
  }) : _methodChannel =
           methodChannel ?? const MethodChannel('com.pocketpilot/native_actions'),
       _eventChannel =
           eventChannel ?? const EventChannel('com.pocketpilot/deep_link_stream');

  final MethodChannel _methodChannel;
  final EventChannel _eventChannel;
  Stream<DeepLinkAction>? _cachedStream;

  Future<DeepLinkAction?> consumeInitialAction() async {
    try {
      final raw = await _methodChannel.invokeMethod<String>(
        'consumeInitialDeepLink',
      );
      return DeepLinkAction.parse(raw);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  Stream<DeepLinkAction> get actions {
    _cachedStream ??= _eventChannel
        .receiveBroadcastStream()
        .map((e) => DeepLinkAction.parse(e?.toString()))
        .where((a) => a != null)
        .cast<DeepLinkAction>()
        .handleError((Object _) {});
    return _cachedStream!;
  }
}
