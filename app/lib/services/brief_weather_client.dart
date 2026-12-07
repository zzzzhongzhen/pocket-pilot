import 'dart:convert';

import 'package:http/http.dart' as http;

import '../config/app_config.dart';
import 'morning_brief_analyzer.dart';

/// M4e 晨间简报天气获取接口（离线或后端不可用时返回 null，优雅降级不阻断本地排雷）。
abstract interface class BriefWeatherClient {
  Future<DailyWeatherSnapshot?> fetchDailyWeather({String city = '深圳'});
}

class HttpBriefWeatherClient implements BriefWeatherClient {
  HttpBriefWeatherClient({
    String? baseUrl,
    http.Client Function()? clientFactory,
    this.timeout = const Duration(seconds: 5),
  }) : _baseUrl = baseUrl ?? AppConfig.apiBaseUrl,
       _clientFactory = clientFactory ?? http.Client.new;

  final String _baseUrl;
  final http.Client Function() _clientFactory;
  final Duration timeout;

  @override
  Future<DailyWeatherSnapshot?> fetchDailyWeather({String city = '深圳'}) async {
    final client = _clientFactory();
    try {
      final uri = Uri.parse(
        '$_baseUrl/api/v1/brief/weather',
      ).replace(queryParameters: {'city': city});
      final resp = await client.get(uri).timeout(timeout);
      if (resp.statusCode != 200) return null;
      final decoded = jsonDecode(resp.body);
      if (decoded is! Map<String, dynamic>) return null;
      return DailyWeatherSnapshot.fromJson(decoded);
    } catch (_) {
      return null;
    } finally {
      client.close();
    }
  }
}

class FakeBriefWeatherClient implements BriefWeatherClient {
  FakeBriefWeatherClient({this.snapshot});

  DailyWeatherSnapshot? snapshot;

  @override
  Future<DailyWeatherSnapshot?> fetchDailyWeather({String city = '深圳'}) async =>
      snapshot;
}
