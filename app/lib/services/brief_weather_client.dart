import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../config/app_config.dart';
import 'morning_brief_analyzer.dart';

/// 天气获取结果（区分成功快照与精确失败原因，避免把后端连不通/超时误报为“离线”）。
class WeatherFetchResult {
  const WeatherFetchResult({
    this.snapshot,
    this.failureReason,
    this.usedDirectFallback = false,
  });

  final DailyWeatherSnapshot? snapshot;
  final String? failureReason;
  final bool usedDirectFallback;
}

/// M4e 晨间简报天气获取接口。
abstract interface class BriefWeatherClient {
  Future<DailyWeatherSnapshot?> fetchDailyWeather({String city = '深圳'});

  Future<WeatherFetchResult> fetchDailyWeatherResult({String city = '深圳'});
}

class HttpBriefWeatherClient implements BriefWeatherClient {
  HttpBriefWeatherClient({
    String? baseUrl,
    http.Client Function()? clientFactory,
    this.timeout = const Duration(seconds: 10),
    this.enableOpenMeteoDirectFallback = true,
  }) : _baseUrl = baseUrl ?? AppConfig.apiBaseUrl,
       _clientFactory = clientFactory ?? http.Client.new;

  final String _baseUrl;
  final http.Client Function() _clientFactory;
  final Duration timeout;
  final bool enableOpenMeteoDirectFallback;

  static const Map<String, ({double lat, double lon})> _cityCoords = {
    '北京': (lat: 39.9042, lon: 116.4074),
    '上海': (lat: 31.2304, lon: 121.4737),
    '深圳': (lat: 22.5431, lon: 114.0579),
    '广州': (lat: 23.1291, lon: 113.2644),
    '杭州': (lat: 30.2741, lon: 120.1551),
  };

  @override
  Future<DailyWeatherSnapshot?> fetchDailyWeather({String city = '深圳'}) async {
    final res = await fetchDailyWeatherResult(city: city);
    return res.snapshot;
  }

  @override
  Future<WeatherFetchResult> fetchDailyWeatherResult({
    String city = '深圳',
  }) async {
    // 1. 优先请求本地/云端 FastAPI 后端 /api/v1/brief/weather
    final backendRes = await _fetchFromBackend(city);
    if (backendRes.snapshot != null) return backendRes;

    // 2. 若真机未配局域网 IP（默认连 127.0.0.1）或后端暂不可达，自动直连免 Key 的 Open-Meteo HTTPS 兜底
    if (enableOpenMeteoDirectFallback && _cityCoords.containsKey(city)) {
      final directRes = await _fetchDirectFromOpenMeteo(city);
      if (directRes.snapshot != null) return directRes;
      return directRes;
    }

    return backendRes;
  }

  Future<WeatherFetchResult> _fetchFromBackend(String city) async {
    final client = _clientFactory();
    try {
      final uri = Uri.parse(
        '$_baseUrl/api/v1/brief/weather',
      ).replace(queryParameters: {'city': city});
      final resp = await client.get(uri).timeout(timeout);
      if (resp.statusCode != 200) {
        return WeatherFetchResult(
          failureReason: '天气接口返回异常 (${resp.statusCode})',
        );
      }
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      if (decoded is! Map<String, dynamic>) {
        return const WeatherFetchResult(failureReason: '天气数据解析失败');
      }
      return WeatherFetchResult(snapshot: DailyWeatherSnapshot.fromJson(decoded));
    } on TimeoutException {
      return const WeatherFetchResult(failureReason: '天气服务响应超时');
    } catch (_) {
      return const WeatherFetchResult(failureReason: '离线或暂无法连接天气服务');
    } finally {
      client.close();
    }
  }

  Future<WeatherFetchResult> _fetchDirectFromOpenMeteo(String city) async {
    final coords = _cityCoords[city]!;
    final client = _clientFactory();
    try {
      final uri = Uri.parse(
        'https://api.open-meteo.com/v1/forecast'
        '?latitude=${coords.lat}&longitude=${coords.lon}'
        '&current_weather=true'
        '&daily=weathercode,temperature_2m_max,temperature_2m_min,'
        'precipitation_probability_max,precipitation_sum'
        '&timezone=Asia%2FShanghai&forecast_days=1',
      );
      final resp = await client.get(uri).timeout(timeout);
      if (resp.statusCode != 200) {
        return WeatherFetchResult(
          failureReason: '气象服务暂时不可用 (${resp.statusCode})',
        );
      }
      final payload = jsonDecode(utf8.decode(resp.bodyBytes));
      if (payload is! Map<String, dynamic>) {
        return const WeatherFetchResult(failureReason: '气象数据格式异常');
      }
      final current = payload['current_weather'] is Map
          ? Map<String, dynamic>.from(payload['current_weather'] as Map)
          : <String, dynamic>{};
      final daily = payload['daily'] is Map
          ? Map<String, dynamic>.from(payload['daily'] as Map)
          : <String, dynamic>{};

      double firstNum(String key, double fallback) {
        final list = daily[key];
        if (list is List && list.isNotEmpty && list.first is num) {
          return (list.first as num).toDouble();
        }
        return fallback;
      }

      int firstInt(String key, int fallback) {
        final list = daily[key];
        if (list is List && list.isNotEmpty && list.first is num) {
          return (list.first as num).toInt();
        }
        return fallback;
      }

      final times = daily['time'];
      final dateStr = (times is List && times.isNotEmpty)
          ? times.first.toString()
          : DateTime.now().toIso8601String().substring(0, 10);
      final currentTemp =
          (current['temperature'] as num?)?.toDouble() ??
          firstNum('temperature_2m_max', 20.0);

      return WeatherFetchResult(
        usedDirectFallback: true,
        snapshot: DailyWeatherSnapshot(
          city: city,
          date: dateStr,
          currentTempC: currentTemp,
          tempMinC: firstNum('temperature_2m_min', currentTemp),
          tempMaxC: firstNum('temperature_2m_max', currentTemp),
          weatherCode: firstInt(
            'weathercode',
            (current['weathercode'] as num?)?.toInt() ?? 0,
          ),
          precipitationProbabilityMax: firstInt(
            'precipitation_probability_max',
            0,
          ),
          precipitationSumMm: firstNum('precipitation_sum', 0.0),
          windSpeedKmh: (current['windspeed'] as num?)?.toDouble() ?? 0.0,
        ),
      );
    } on TimeoutException {
      return const WeatherFetchResult(failureReason: '天气服务响应超时');
    } catch (_) {
      return const WeatherFetchResult(failureReason: '离线暂无法获取天气');
    } finally {
      client.close();
    }
  }
}

class FakeBriefWeatherClient implements BriefWeatherClient {
  FakeBriefWeatherClient({this.snapshot, this.failureReason});

  DailyWeatherSnapshot? snapshot;
  String? failureReason;

  @override
  Future<DailyWeatherSnapshot?> fetchDailyWeather({String city = '深圳'}) async =>
      snapshot;

  @override
  Future<WeatherFetchResult> fetchDailyWeatherResult({
    String city = '深圳',
  }) async => WeatherFetchResult(
    snapshot: snapshot,
    failureReason: snapshot == null
        ? (failureReason ?? '离线暂无法获取天气')
        : null,
  );
}
