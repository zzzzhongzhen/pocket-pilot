import 'package:flutter/foundation.dart';

/// 跨平台环境配置：统一收敛 iOS 模拟器、Android 模拟器与真机局域网后端地址差异。
class AppConfig {
  const AppConfig._();

  /// 启动时可通过 `--dart-define=API_BASE_URL=http://<Mac局域网IP>:8000` 覆写。
  static const String _envBaseUrl = String.fromEnvironment('API_BASE_URL');

  static String get apiBaseUrl {
    if (_envBaseUrl.isNotEmpty) {
      return _envBaseUrl.endsWith('/')
          ? _envBaseUrl.substring(0, _envBaseUrl.length - 1)
          : _envBaseUrl;
    }
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      // Android 模拟器访问宿主机本机服务固定使用 10.0.2.2
      return 'http://10.0.2.2:8000';
    }
    return 'http://127.0.0.1:8000';
  }

  /// 默认单用户标识（M1 阶段不引入登录体系）
  static const String defaultUserId = 'u_default';
}
