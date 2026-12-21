import '../web_rust_weather_gate_stub.dart'
    if (dart.library.js_interop) '../web_rust_weather_gate_web.dart';
import 'source_http_client.dart';

import 'dart:async';

import 'api_json_decoder.dart';

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'native_weather_hourly_decoder.dart';
import 'native_weather_hourly_owner.dart';
import 'web_source_proxy.dart';

// Domestic forecast wall-clock values use Beijing time, not the device zone.
const chinaWeatherOffset = Duration(hours: 8);

class ChinaWeatherHour {
  ChinaWeatherHour(this.time, Map<String, dynamic> raw)
    : raw = Map.unmodifiable(raw);

  final DateTime time;
  final Map<String, dynamic> raw;
  String get weatherCode => raw['ja']?.toString() ?? '';
  String get temperature => raw['jb']?.toString() ?? '';
  String get windScaleCode => raw['jc']?.toString() ?? '';
  String get windDirectionCode => raw['jd']?.toString() ?? '';
}

class ChinaWeatherMinuteRain {
  const ChinaWeatherMinuteRain({
    required this.headline,
    required this.points,
    this.phenomenon = '',
    this.updatedAt = '',
  });

  final String headline;
  final List<({int minute, double intensity})> points;
  final String phenomenon;
  final String updatedAt;

  bool get hasRain => points.any((p) => p.intensity > 0);
}

DateTime? _minuteRainTime(String value) {
  final match = RegExp(
    r'^(\d{4})-(\d{2})-(\d{2}) (\d{2}):(\d{2})(?::(\d{2}))?$',
  ).firstMatch(value.trim());
  if (match == null) return null;
  final y = int.parse(match[1]!);
  final mo = int.parse(match[2]!);
  final d = int.parse(match[3]!);
  final h = int.parse(match[4]!);
  final mi = int.parse(match[5]!);
  final s = match[6] == null ? 0 : int.parse(match[6]!);
  final dt = DateTime.utc(y, mo, d, h, mi, s);
  return dt.year == y &&
          dt.month == mo &&
          dt.day == d &&
          dt.hour == h &&
          dt.minute == mi &&
          dt.second == s
      ? dt
      : null;
}

ChinaWeatherMinuteRain? parseChinaWeatherMinuteRain(Object source) {
  final rawText = switch (source) {
    String() => source,
    List<int>() => utf8.decode(source, allowMalformed: true),
    _ => throw ArgumentError.value(
      source,
      'source',
      'Expected String or UTF-8 bytes',
    ),
  };
  final decoded = jsonDecode(rawText);
  if (decoded is! Map) {
    throw const FormatException('Invalid minute rain payload');
  }
  final status = decoded['status'];
  if (status != true && status?.toString().toLowerCase() != 'true') {
    return null;
  }
  final headline = (decoded['msg']?.toString() ?? '').trim();
  final rawValues = decoded['values'];
  if (headline.isEmpty || rawValues is! List || rawValues.isEmpty) {
    return null;
  }
  final rawTimes = decoded['times'];
  final hasMatchingTimes =
      rawTimes is List && rawTimes.length == rawValues.length;
  final firstTime = hasMatchingTimes
      ? _minuteRainTime(rawTimes.first?.toString() ?? '')
      : null;
  final points = <({int minute, double intensity})>[];
  for (var i = 0; i < rawValues.length; i++) {
    final item = rawValues[i];
    final value = item is num
        ? item.toDouble()
        : double.tryParse(item?.toString() ?? '');
    if (value == null || !value.isFinite) continue;
    int minute = i * 5;
    if (firstTime != null) {
      final t = _minuteRainTime(rawTimes[i]?.toString() ?? '');
      if (t != null) minute = t.difference(firstTime).inMinutes;
    }
    if (minute < 0 || minute > 120) continue;
    points.add((minute: minute, intensity: value.clamp(0.0, 1.0)));
  }
  if (points.isEmpty) return null;
  return ChinaWeatherMinuteRain(
    headline: headline,
    points: List.unmodifiable(points),
    phenomenon: (decoded['ph']?.toString() ?? '').trim(),
    updatedAt: (decoded['uptime']?.toString() ?? '').trim(),
  );
}

class ChinaWeatherHourlyState {
  const ChinaWeatherHourlyState({
    this.areaId = '',
    this.areaName = '',
    this.hours = const [],
    this.loading = false,
    this.failed = false,
    this.current,
    this.currentLoading = false,
    this.outlook,
    this.minuteRain,
  });

  final String areaId;
  final String areaName;
  final List<ChinaWeatherHour> hours;
  final bool loading;
  final bool failed;
  final ChinaWeatherCurrent? current;
  final bool currentLoading;
  final ChinaWeatherOutlook? outlook;
  final ChinaWeatherMinuteRain? minuteRain;
}

class ChinaWeatherCurrent {
  ChinaWeatherCurrent(Map<String, dynamic> raw) : raw = Map.unmodifiable(raw);

  final Map<String, dynamic> raw;
  String get weather => raw['weather']?.toString() ?? '';
  String get weatherCode => raw['weathercode']?.toString() ?? '';
  String get cityName => raw['cityname']?.toString() ?? '';
  String get date => raw['date']?.toString() ?? '';
  String get time => raw['time']?.toString() ?? '';
}

ChinaWeatherCurrent parseChinaWeatherCurrent(Object source, String areaId) {
  final raw = chinaWeatherJsonVariable(source, 'dataSK');
  if (raw['city']?.toString() != areaId ||
      raw['weather'] is! String ||
      (raw['weather'] as String).trim().isEmpty) {
    throw const FormatException('Invalid current weather');
  }
  return ChinaWeatherCurrent(raw);
}

// Extract one JSON assignment without executing any remote JavaScript.
Map<String, dynamic> chinaWeatherJsonVariable(Object source, String name) {
  final value = chinaWeatherJsonValue(source, name);
  if (value is! Map) throw FormatException('Expected JSON object: $name');
  return Map<String, dynamic>.from(value);
}

Object? chinaWeatherJsonValue(Object source, String name) => switch (source) {
  String() => decodeApiJsonEnvelope(source, JsonWireEnvelope.assignment, name),
  List<int>() => decodeApiJsonEnvelopeBytes(
    source,
    JsonWireEnvelope.assignment,
    name,
  ),
  _ => throw ArgumentError.value(
    source,
    'source',
    'Expected String or UTF-8 bytes',
  ),
};

List<ChinaWeatherHour> parseChinaWeatherHours(Object source) {
  final rows = chinaWeatherJsonVariable(source, 'fc1h_24')['jh'];
  if (rows is! List || rows.isEmpty) {
    throw const FormatException('Missing hourly forecast');
  }
  final result = <ChinaWeatherHour>[];
  for (final row in rows) {
    if (row is! Map) throw const FormatException('Invalid forecast row');
    final raw = Map<String, dynamic>.from(row);
    final stamp = raw['jf']?.toString() ?? '';
    if (!RegExp(r'^\d{12}$').hasMatch(stamp)) {
      throw const FormatException('Invalid forecast timestamp');
    }
    final parts = [
      int.parse(stamp.substring(0, 4)),
      for (var i = 4; i < 12; i += 2) int.parse(stamp.substring(i, i + 2)),
    ];
    final wall = DateTime.utc(parts[0], parts[1], parts[2], parts[3], parts[4]);
    if (wall.year != parts[0] ||
        wall.month != parts[1] ||
        wall.day != parts[2] ||
        wall.hour != parts[3] ||
        wall.minute != parts[4]) {
      throw const FormatException('Invalid forecast date');
    }
    final instant = wall.subtract(chinaWeatherOffset);
    if (result.isNotEmpty &&
        instant.difference(result.last.time) != const Duration(hours: 1)) {
      throw const FormatException('Forecast is not hourly');
    }
    result.add(ChinaWeatherHour(instant, raw));
  }
  return List.unmodifiable(result);
}

DateTime? _weatherDate(String value) {
  if (!RegExp(r'^\d{8}$').hasMatch(value)) return null;
  final year = int.parse(value.substring(0, 4));
  final month = int.parse(value.substring(4, 6));
  final day = int.parse(value.substring(6));
  final date = DateTime.utc(year, month, day);
  return date.year == year && date.month == month && date.day == day
      ? date
      : null;
}

double? chinaWeatherTemperature(String value) {
  final number = double.tryParse(value);
  return number != null && number.isFinite && number.abs() < 100
      ? number
      : null;
}

class ChinaWeatherDay {
  ChinaWeatherDay(this.date, Map<String, dynamic> raw)
    : raw = Map.unmodifiable(raw);

  // Calendar date in Beijing time, represented without the device timezone.
  final DateTime date;
  final Map<String, dynamic> raw;
  String get high => raw['003']?.toString() ?? '';
  String get low => raw['004']?.toString() ?? '';
  String get dayCode => raw['001']?.toString() ?? '';
  String get nightCode => raw['002']?.toString() ?? '';
  String get sunrise => _clock(raw['014']);
  String get sunset => _clock(raw['015']);

  String _clock(Object? value) {
    final text = value?.toString() ?? '';
    return RegExp(r'^(?:[01]\d|2[0-3]):[0-5]\d$').hasMatch(text) ? text : '';
  }
}

class ChinaWeatherIndex {
  ChinaWeatherIndex(Map<String, dynamic> raw) : raw = Map.unmodifiable(raw);
  final Map<String, dynamic> raw;
  String get code => raw['i1']?.toString() ?? '';
  String get name => raw['i2']?.toString() ?? '';
  String get level => raw['i4']?.toString() ?? '';
  String get description => raw['i5']?.toString() ?? '';
}

class ChinaWeatherOutlook {
  const ChinaWeatherOutlook({
    required this.days,
    required this.indices,
    this.indexDate,
  });
  final List<ChinaWeatherDay> days;
  final List<ChinaWeatherIndex> indices;
  final DateTime? indexDate;

  DateTime _localDay(DateTime instant) {
    final wall = instant.toUtc().add(chinaWeatherOffset);
    return DateTime.utc(wall.year, wall.month, wall.day);
  }

  List<ChinaWeatherDay> upcoming(DateTime now) => days
      .where((day) => !day.date.isBefore(_localDay(now)))
      .take(15)
      .toList(growable: false);

  ChinaWeatherDay? today(DateTime now) {
    for (final day in days) {
      if (day.date == _localDay(now)) return day;
    }
    return null;
  }

  List<ChinaWeatherIndex> todayIndices(DateTime now) =>
      indexDate == _localDay(now) ? indices : const [];
}

ChinaWeatherOutlook parseChinaWeatherOutlook(Object source) {
  final rawDays = chinaWeatherJsonValue(source, 'fc40');
  if (rawDays is! List) throw const FormatException('Missing daily forecast');
  final days = <ChinaWeatherDay>[];
  for (final item in rawDays) {
    if (item is! Map) throw const FormatException('Invalid daily forecast');
    final raw = Map<String, dynamic>.from(item);
    final date = _weatherDate(raw['009']?.toString() ?? '');
    if (date == null || (days.isNotEmpty && !date.isAfter(days.last.date))) {
      throw const FormatException('Invalid daily forecast date');
    }
    days.add(ChinaWeatherDay(date, raw));
  }
  final indices = <ChinaWeatherIndex>[];
  DateTime? indexDate;
  try {
    final indexRaw = chinaWeatherJsonVariable(source, 'index3d');
    final stamp = indexRaw['i0']?.toString() ?? '';
    indexDate = stamp.length == 12 ? _weatherDate(stamp.substring(0, 8)) : null;
    if (indexDate != null && indexRaw['i'] is List) {
      for (final raw in indexRaw['i'] as List) {
        if (raw is! Map) continue;
        final item = ChinaWeatherIndex(Map<String, dynamic>.from(raw));
        if (item.code.isNotEmpty && item.level.isNotEmpty) indices.add(item);
      }
    }
  } on FormatException {
    // Daily forecast is still usable when the optional indices are unavailable.
  }
  return ChinaWeatherOutlook(
    days: List.unmodifiable(days),
    indices: List.unmodifiable(indices),
    indexDate: indexDate,
  );
}

class ChinaWeatherHourlyService {
  ChinaWeatherHourlyService({
    http.Client? client,
    DateTime Function()? now,
    bool? nativeDecodingForTest,
    bool? nativeOwnerForTest,
    bool manualNativeClockForTest = false,
  }) : _now = now ?? DateTime.now,
       _nativeDecode =
           (nativeDecodingForTest ??
               const bool.fromEnvironment('RQ_NATIVE_WEATHER_HOURLY')) &&
           NativeWeatherHourlyDecoder.supported {
    final windowsDefault = NativeWeatherHourlyOwner.windowsDefault;
    final androidDefault = NativeWeatherHourlyOwner.androidDefault;
    final useNative =
        nativeOwnerForTest ??
        (windowsDefault ||
            androidDefault ||
            (kIsWeb &&
                const bool.fromEnvironment(
                  'RQ_WEB_WEATHER_HOURLY_OWNER_CANDIDATE',
                  defaultValue: true,
                )) ||
            (!kIsWeb &&
                const bool.fromEnvironment('RQ_NATIVE_WEATHER_HOURLY_OWNER') &&
                NativeWeatherHourlyOwner.supported));
    if (useNative &&
        kIsWeb &&
        (!webRustWeatherAvailable('__rqWeatherHourlyOwnerWasm') ||
            !NativeWeatherHourlyOwner.supported)) {
      _client = client ?? createSourceHttpClient();
      _webUnavailable = true;
      state.value = const ChinaWeatherHourlyState(failed: true);
      return;
    }
    if (useNative && !NativeWeatherHourlyOwner.supported) {
      throw UnsupportedError('Rust hourly weather owner unavailable');
    }
    // Keep Windows on the established Dart OS transport. The Rust business
    // owner decides request order/timeout, not the transport implementation.
    // In particular, do not change redirect or compressed-body verification
    // by opting in to the native WinHTTP API as a side effect of ownership.
    _client =
        client ??
        (windowsDefault && useNative
            ? http.Client()
            : createSourceHttpClient());
    if (useNative) {
      try {
        _owner = NativeWeatherHourlyOwner(
          get: (uri) =>
              _client.get(sourceUri(uri), headers: sourceHeaders(_headers)),
          onSnapshot: _publishNative,
          manualClock: manualNativeClockForTest,
          testWall: now,
        );
      } catch (error) {
        if (kIsWeb) {
          _webUnavailable = true;
          state.value = const ChinaWeatherHourlyState(failed: true);
          FlutterError.reportError(
            FlutterErrorDetails(
              exception: error,
              library: 'Rust Web hourly weather',
            ),
          );
          return;
        }
        if (client == null) _client.close();
        throw StateError('Could not start Rust hourly weather owner: $error');
      }
    }
  }

  static const refreshInterval = Duration(minutes: 10);
  static const _headers = {'Referer': 'https://m.weather.com.cn/'};
  late final http.Client _client;
  final DateTime Function() _now;
  final bool _nativeDecode;
  NativeWeatherHourlyOwner? _owner;
  final state = ValueNotifier(const ChinaWeatherHourlyState());
  Timer? _timer;
  (double, double)? _location;
  DateTime? _loadedAt;
  int _generation = 0;
  bool _disposed = false;
  bool _webUnavailable = false;
  int? _activeRequest;

  Future<void> startForLocation(double lat, double lng) async {
    if (_webUnavailable) return;
    if (_disposed) return;
    if (_owner case final owner?) return owner.start(lat, lng);
    if (!lat.isFinite || !lng.isFinite || lat.abs() > 90 || lng.abs() > 180) {
      pause(clear: true);
      return;
    }
    if (_location != (lat, lng)) {
      _generation++;
      _location = (lat, lng);
      _loadedAt = null;
      state.value = const ChinaWeatherHourlyState();
    }
    _timer ??= Timer.periodic(refreshInterval, (_) => unawaited(refresh()));
    if (_loadedAt == null || _now().difference(_loadedAt!) >= refreshInterval) {
      await refresh();
    }
  }

  Future<Uint8List> _get(Uri uri) async {
    final response = await _client
        .get(sourceUri(uri), headers: sourceHeaders(_headers))
        .timeout(const Duration(seconds: 15));
    if (response.statusCode != 200) {
      throw StateError('HTTP ${response.statusCode}');
    }
    return response.bodyBytes;
  }

  (String, String) _station(Uint8List bytes) {
    if (_nativeDecode) {
      final row = NativeWeatherHourlyDecoder.parse(1, bytes) as Map;
      return (row['areaId'] as String, row['areaName'] as String);
    }
    final payload = decodeApiJsonEnvelopeBytes(
      bytes,
      JsonWireEnvelope.jsonpTight,
      'getData',
    );
    if (payload['status'] != 'success') {
      throw const FormatException('Station lookup failed');
    }
    final station = payload['data']['station'];
    final areaId = station['areaid']?.toString() ?? '';
    final areaName = station['namecn']?.toString() ?? '';
    if (!RegExp(r'^101\d{6}$').hasMatch(areaId) || areaName.isEmpty) {
      throw const FormatException('Unsupported forecast area');
    }
    return (areaId, areaName);
  }

  static DateTime _utc(Object? value) =>
      DateTime.fromMillisecondsSinceEpoch(value as int, isUtc: true);
  static Map<String, dynamic> _raw(Object? value) =>
      Map<String, dynamic>.from(value as Map);

  static List<ChinaWeatherHour> _hoursModel(Object? value) =>
      List.unmodifiable([
        for (final row in (value as List).cast<Map>())
          ChinaWeatherHour(_utc(row['timeMs']), _raw(row['raw'])),
      ]);

  static ChinaWeatherOutlook _outlookModel(Object? source) {
    final value = source as Map;
    return ChinaWeatherOutlook(
      days: List.unmodifiable([
        for (final day in (value['days'] as List).cast<Map>())
          ChinaWeatherDay(_utc(day['dateMs']), _raw(day['raw'])),
      ]),
      indices: List.unmodifiable([
        for (final index in value['indices'] as List)
          ChinaWeatherIndex(_raw(index)),
      ]),
      indexDate: value['indexDateMs'] == null
          ? null
          : _utc(value['indexDateMs']),
    );
  }

  static ChinaWeatherCurrent _currentModel(Object? value) =>
      ChinaWeatherCurrent(_raw(value));

  static ChinaWeatherMinuteRain _rainModel(Object? source) {
    final value = source as Map;
    return ChinaWeatherMinuteRain(
      headline: value['headline'] as String,
      phenomenon: value['phenomenon'] as String,
      updatedAt: value['updatedAt'] as String,
      points: List.unmodifiable([
        for (final point in (value['points'] as List).cast<List>())
          (minute: point[0] as int, intensity: (point[1] as num).toDouble()),
      ]),
    );
  }

  List<ChinaWeatherHour> _hours(Uint8List bytes) => _nativeDecode
      ? _hoursModel(NativeWeatherHourlyDecoder.parse(2, bytes))
      : parseChinaWeatherHours(bytes);

  ChinaWeatherOutlook _outlook(Uint8List bytes) => _nativeDecode
      ? _outlookModel(NativeWeatherHourlyDecoder.parse(3, bytes))
      : parseChinaWeatherOutlook(bytes);

  ChinaWeatherCurrent _observation(Uint8List bytes, String areaId) =>
      _nativeDecode
      ? _currentModel(NativeWeatherHourlyDecoder.parse(4, bytes, areaId))
      : parseChinaWeatherCurrent(bytes, areaId);

  ChinaWeatherMinuteRain? _rain(Uint8List bytes) {
    if (!_nativeDecode) return parseChinaWeatherMinuteRain(bytes);
    final value = NativeWeatherHourlyDecoder.parse(5, bytes);
    return value == null ? null : _rainModel(value);
  }

  final _presentationModels = <String, (int, Object)>{};
  T? _model<T extends Object>(
    Map<String, dynamic> wire,
    String key,
    T Function(Object?) make,
  ) {
    final field = wire[key] as List?;
    if (field == null) {
      _presentationModels.remove(key);
      return null;
    }
    final id = field[0] as int;
    final previous = _presentationModels[key];
    if (previous != null && previous.$1 == id) return previous.$2 as T;
    final model = make(field[1]);
    _presentationModels[key] = (id, model);
    return model;
  }

  void _publishNative(Map<String, dynamic> wire) {
    if (wire['type'] == 'reset') {
      _presentationModels.clear();
      state.value = const ChinaWeatherHourlyState();
      return;
    }
    state.value = ChinaWeatherHourlyState(
      areaId: wire['areaId'] as String,
      areaName: wire['areaName'] as String,
      hours: _model(wire, 'hours', _hoursModel) ?? const [],
      loading: wire['loading'] as bool,
      failed: wire['failed'] as bool,
      current: _model(wire, 'current', _currentModel),
      currentLoading: wire['currentLoading'] as bool,
      outlook: _model(wire, 'outlook', _outlookModel),
      minuteRain: _model(wire, 'rain', _rainModel),
    );
  }

  @visibleForTesting
  bool get usesNativeOwnerForTest => _owner != null;

  @visibleForTesting
  void advanceNativeOwnerForTest(int elapsedMs) =>
      _owner!.advanceForTest(elapsedMs);

  Future<void> refresh() async {
    if (_webUnavailable) return;
    if (_owner case final owner?) return owner.refresh();
    final location = _location;
    final generation = _generation;
    if (_disposed ||
        _timer == null ||
        location == null ||
        _activeRequest == generation) {
      return;
    }
    _activeRequest = generation;
    final previous = state.value;
    state.value = ChinaWeatherHourlyState(
      areaId: previous.areaId,
      areaName: previous.areaName,
      hours: previous.hours,
      loading: true,
      current: previous.current,
      currentLoading: true,
      outlook: previous.outlook,
      minuteRain: previous.minuteRain,
    );
    bool current() => !_disposed && generation == _generation && _timer != null;
    try {
      var areaId = previous.areaId;
      var areaName = previous.areaName;
      if (areaId.isEmpty) {
        final text = await _get(
          Uri.https('d4.weather.com.cn', '/geong/v1/api', {
            'params': jsonEncode({
              'method': 'stationinfo',
              'lat': location.$1,
              'lng': location.$2,
              'callback': 'getData',
            }),
          }),
        );
        if (!current()) return;
        (areaId, areaName) = _station(text);
      }
      final text = await _get(
        Uri.https('d1.weather.com.cn', '/wap_40d/$areaId.html'),
      );
      if (!current()) return;
      final hours = _hours(text);
      ChinaWeatherOutlook? outlook;
      try {
        outlook = _outlook(text);
      } on FormatException catch (error) {
        debugPrint('[ChinaWeatherOutlook] $error');
      }
      if (!hours.last.time.isAfter(_now().toUtc())) {
        throw const FormatException('Hourly forecast expired');
      }
      _loadedAt = _now();
      state.value = ChinaWeatherHourlyState(
        areaId: areaId,
        areaName: areaName,
        hours: hours,
        currentLoading: true,
        outlook: outlook,
        minuteRain: previous.minuteRain,
      );
      // The same official page loads dataSK separately from its hourly forecast.
      // A failed observation must not discard the successfully loaded forecast.
      ChinaWeatherCurrent? observation;
      try {
        final currentText = await _get(
          Uri.https('d1.weather.com.cn', '/sk_2d/$areaId.html'),
        );
        if (!current()) return;
        observation = _observation(currentText, areaId);
        state.value = ChinaWeatherHourlyState(
          areaId: areaId,
          areaName: areaName,
          hours: hours,
          current: observation,
          outlook: outlook,
          minuteRain: previous.minuteRain,
        );
      } catch (error) {
        if (!current()) return;
        debugPrint('[ChinaWeatherCurrent] $error');
        state.value = ChinaWeatherHourlyState(
          areaId: areaId,
          areaName: areaName,
          hours: hours,
          outlook: outlook,
          minuteRain: previous.minuteRain,
        );
      }
      // Official China Weather 2-hour minute-level precipitation nowcast.
      // Failures are non-fatal and must never discard hourly or current data.
      try {
        final rainBytes = await _get(
          Uri.https('d3.weather.com.cn', '/webgis_rain_new/webgis/minute', {
            'lat': location.$1.toStringAsFixed(4),
            'lon': location.$2.toStringAsFixed(4),
          }),
        );
        if (!current()) return;
        final minuteRain = _rain(rainBytes);
        state.value = ChinaWeatherHourlyState(
          areaId: areaId,
          areaName: areaName,
          hours: hours,
          current: observation,
          outlook: outlook,
          minuteRain: minuteRain,
        );
      } catch (error) {
        if (!current()) return;
        debugPrint('[ChinaWeatherMinuteRain] $error');
      }
    } catch (error) {
      if (!current()) return;
      debugPrint('[ChinaWeatherHourly] $error');
      state.value = ChinaWeatherHourlyState(
        areaId: previous.areaId,
        areaName: previous.areaName,
        hours: previous.hours,
        failed: true,
        outlook: previous.outlook,
        minuteRain: previous.minuteRain,
      );
    } finally {
      if (_activeRequest == generation) _activeRequest = null;
    }
  }

  void pause({bool clear = false}) {
    if (_webUnavailable) return;
    if (_owner case final owner?) {
      owner.pause(clear);
      return;
    }
    _timer?.cancel();
    _timer = null;
    _generation++;
    if (clear && !_disposed) {
      _location = null;
      _loadedAt = null;
      state.value = const ChinaWeatherHourlyState();
    }
  }

  void dispose() {
    _disposed = true;
    if (_owner case final owner?) {
      owner.dispose();
      _owner = null;
      _presentationModels.clear();
    } else {
      pause();
    }
    _client.close();
    state.dispose();
  }
}
