import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';

import '../../services/sources/china_weather_hourly_service.dart';
import 'weather_temperature_path.dart';

// Official qxbm/fxbm/flbm tables in weather.com's indexTopNew.js.
const _weatherNames = {
  '00': '晴',
  '01': '多云',
  '02': '阴',
  '03': '阵雨',
  '04': '雷阵雨',
  '05': '雷阵雨伴有冰雹',
  '06': '雨夹雪',
  '07': '小雨',
  '08': '中雨',
  '09': '大雨',
  '10': '暴雨',
  '11': '大暴雨',
  '12': '特大暴雨',
  '13': '阵雪',
  '14': '小雪',
  '15': '中雪',
  '16': '大雪',
  '17': '暴雪',
  '18': '雾',
  '19': '冻雨',
  '20': '沙尘暴',
  '21': '小到中雨',
  '22': '中到大雨',
  '23': '大到暴雨',
  '24': '暴雨到大暴雨',
  '25': '大暴雨到特大暴雨',
  '26': '小到中雪',
  '27': '中到大雪',
  '28': '大到暴雪',
  '29': '浮尘',
  '30': '扬沙',
  '31': '强沙尘暴',
  '32': '浓雾',
  '49': '强浓雾',
  '53': '霾',
  '54': '中度霾',
  '55': '重度霾',
  '56': '严重霾',
  '57': '大雾',
  '58': '特强浓雾',
  '99': '无',
  '301': '雨',
  '302': '雪',
};

String chinaWeatherName(String code) =>
    _weatherNames[code] ?? (code.isEmpty ? '—' : '天气代码 $code');

const _specificRainCodes = {
  '03',
  '04',
  '05',
  '06',
  '07',
  '08',
  '09',
  '10',
  '11',
  '12',
  '19',
  '21',
  '22',
  '23',
  '24',
  '25',
};
const _specificSnowCodes = {
  '06',
  '13',
  '14',
  '15',
  '16',
  '17',
  '26',
  '27',
  '28',
};

/// Resolves generic current-weather labels ('雨'/'301', '雪'/'302') into the
/// specific official intensity (e.g. '小雨', '中雨', '大雨') using the nearest
/// hourly forecast, minute-level precipitation intensity, or today's outlook.
({String label, String code}) resolveChinaWeatherCondition(
  ChinaWeatherHourlyState state, {
  DateTime? now,
}) {
  final current = state.current;
  final rawLabel = (current?.weather ?? '').trim();
  final rawCode = (current?.weatherCode ?? '')
      .trim()
      .toLowerCase()
      .replaceFirst(RegExp(r'^[dn]'), '');
  final isGenericRain = rawCode == '301' || rawLabel == '雨';
  final isGenericSnow = rawCode == '302' || rawLabel == '雪';
  if (!isGenericRain && !isGenericSnow) {
    return (label: rawLabel, code: rawCode);
  }
  final allowed = isGenericRain ? _specificRainCodes : _specificSnowCodes;
  final instant = (now ?? DateTime.now()).toUtc();
  ChinaWeatherHour? nearest;
  Duration? bestDelta;
  for (final hour in state.hours) {
    final delta = hour.time.difference(instant).abs();
    if (delta > const Duration(hours: 2)) continue;
    if (bestDelta == null || delta < bestDelta) {
      bestDelta = delta;
      nearest = hour;
    }
  }
  if (nearest != null && allowed.contains(nearest.weatherCode)) {
    final code = nearest.weatherCode;
    return (label: chinaWeatherName(code), code: code);
  }
  if (isGenericRain) {
    final minuteRain = state.minuteRain;
    if (minuteRain != null && minuteRain.hasRain) {
      final peak = minuteRain.points
          .where((p) => p.minute <= 15)
          .fold<double>(0, (acc, p) => p.intensity > acc ? p.intensity : acc);
      final intensity = peak > 0 ? peak : minuteRain.points.first.intensity;
      final code = intensity >= 0.70
          ? '10'
          : intensity >= 0.45
          ? '09'
          : intensity >= 0.25
          ? '08'
          : '07';
      return (label: chinaWeatherName(code), code: code);
    }
  }
  final today = state.outlook?.today(instant);
  if (today != null) {
    final bjHour = instant.add(chinaWeatherOffset).hour;
    final preferNight = bjHour >= 18 || bjHour < 6;
    for (final candidate in preferNight
        ? [today.nightCode, today.dayCode]
        : [today.dayCode, today.nightCode]) {
      if (allowed.contains(candidate)) {
        return (label: chinaWeatherName(candidate), code: candidate);
      }
    }
  }
  return (label: rawLabel, code: rawCode);
}
const _windNames = [
  '微风',
  '东北风',
  '东风',
  '东南风',
  '南风',
  '西南风',
  '西风',
  '西北风',
  '北风',
  '旋转风',
];
const _windLevels = [
  '<3级',
  '3-4级',
  '4-5级',
  '5-6级',
  '6-7级',
  '7-8级',
  '8-9级',
  '9-10级',
  '10-11级',
  '11-12级',
];

class ChinaWeatherHourlyPanel extends StatefulWidget {
  const ChinaWeatherHourlyPanel({
    super.key,
    required this.state,
    this.compact = false,
    this.scrollKey,
    this.scale = 1,
    this.now,
    this.showChart = false,
    this.maxHours,
    this.showSource = true,
    this.showTopDivider = true,
  });
  final ChinaWeatherHourlyState state;
  final bool compact;
  final Key? scrollKey;
  final double scale;
  final DateTime? now;
  final bool showChart;
  final int? maxHours;
  final bool showSource;
  final bool showTopDivider;

  @override
  State<ChinaWeatherHourlyPanel> createState() =>
      _ChinaWeatherHourlyPanelState();
}

class _ChinaWeatherHourlyPanelState extends State<ChinaWeatherHourlyPanel> {
  final _scroll = ScrollController();

  @override
  void didUpdateWidget(covariant ChinaWeatherHourlyPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state.areaId != widget.state.areaId && _scroll.hasClients) {
      _scroll.jumpTo(0);
    }
  }

  @override
  void dispose() {
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  String _codeLabel(List<String> table, String value) {
    final index = int.tryParse(value);
    return index != null && index >= 0 && index < table.length
        ? table[index]
        : (value.isEmpty ? '—' : '代码 $value');
  }

  void _move(int direction) {
    if (!_scroll.hasClients) return;
    _scroll.animateTo(
      (_scroll.offset + direction * 220.0).clamp(
        0,
        _scroll.position.maxScrollExtent,
      ),
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
    );
  }

  final _focus = FocusNode();
  void _wheel(PointerSignalEvent e) {
    if (e is! PointerScrollEvent || !_scroll.hasClients) return;
    final p = _scroll.position;
    final d = e.scrollDelta.dx.abs() > e.scrollDelta.dy.abs()
        ? e.scrollDelta.dx
        : e.scrollDelta.dy;
    if ((p.pixels + d).clamp(p.minScrollExtent, p.maxScrollExtent) ==
        p.pixels) {
      return;
    }
    GestureBinding.instance.pointerSignalResolver.register(
      e,
      (_) => p.pointerScroll(d),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state, s = widget.scale;
    final now = (widget.now ?? DateTime.now()).toUtc();
    final upcoming = state.hours.where((h) => !h.time.isBefore(now));
    final maxHours = widget.maxHours;
    final hours = (maxHours == null ? upcoming : upcoming.take(maxHours))
        .toList(growable: false);
    final scaler = MediaQuery.textScalerOf(context);
    final inherited = DefaultTextStyle.of(context).style;
    final style = TextStyle(
      fontFamily: inherited.fontFamily,
      fontFamilyFallback: inherited.fontFamilyFallback,
      fontSize: 11 * s,
      color: Colors.white.withValues(alpha: .9),
      height: 1.25,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final w = (widget.compact ? 64.0 : 78.0) * s,
        h =
            (widget.compact ? 72.0 : 84.0) * s +
            (scaler.scale(11 * s) - 11 * s).clamp(0, double.infinity);
    final zone = widget.compact && !widget.showSource ? 'UTC+8' : '北京时间 UTC+8';
    return DefaultTextStyle(
      style: style,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.showTopDivider)
            Divider(color: Colors.white24, height: 16 * s),
          if (widget.compact && !widget.showSource)
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  '逐小时预报',
                  style: style.copyWith(
                    fontSize: 12 * s,
                    fontWeight: FontWeight.w600,
                    color: const Color(0xCCFFFFFF),
                  ),
                ),
                Text(
                  zone,
                  style: style.copyWith(
                    color: Color(0x99FFFFFF),
                    fontSize: 10 * s,
                  ),
                ),
              ],
            )
          else
            Wrap(
              spacing: 8,
              runSpacing: 2,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  '逐小时预报',
                  style: style.copyWith(
                    fontWeight: FontWeight.w600,
                    fontSize: 12 * s,
                    color: const Color(0xCCFFFFFF),
                  ),
                ),
                if (widget.showSource)
                  Text(
                    '中国天气网${state.areaName.isEmpty ? '' : ' · ${state.areaName}'}',
                    style: style.copyWith(color: Colors.white70),
                  ),
                Text(
                  zone,
                  style: style.copyWith(
                    color: Color(0x99FFFFFF),
                    fontSize: 11 * s,
                  ),
                ),
              ],
            ),
          if (state.failed) Text(hours.isEmpty ? '逐小时预报暂不可用' : '更新失败，显示上次预报'),
          if (hours.isEmpty && !state.failed)
            Text(state.loading ? '正在获取逐小时预报...' : '暂无有效逐小时预报'),
          if (hours.isNotEmpty)
            Padding(
              padding: EdgeInsets.only(top: (widget.compact ? 8 : 12) * s),
              child: Focus(
                focusNode: _focus,
                onKeyEvent: (_, event) {
                  if (event is KeyUpEvent) return KeyEventResult.ignored;
                  if (event.logicalKey == LogicalKeyboardKey.arrowLeft ||
                      event.logicalKey == LogicalKeyboardKey.arrowRight) {
                    _move(
                      event.logicalKey == LogicalKeyboardKey.arrowRight
                          ? 1
                          : -1,
                    );
                    return KeyEventResult.handled;
                  }
                  return KeyEventResult.ignored;
                },
                child: Listener(
                  onPointerDown: (_) => _focus.requestFocus(),
                  onPointerSignal: _wheel,
                  child: ScrollConfiguration(
                    behavior: ScrollConfiguration.of(context).copyWith(
                      scrollbars: false,
                      dragDevices: {
                        ...ScrollConfiguration.of(context).dragDevices,
                        PointerDeviceKind.mouse,
                      },
                    ),
                    child: SingleChildScrollView(
                      key:
                          widget.scrollKey ??
                          (widget.showChart
                              ? const PageStorageKey(
                                  'weather-hourly-chart-scroll',
                                )
                              : const PageStorageKey('weather-hourly-list')),
                      controller: _scroll,
                      primary: false,
                      scrollDirection: Axis.horizontal,
                      child: SizedBox(
                        width: w * hours.length,
                        child: Column(
                          children: [
                            RepaintBoundary(
                              child: CustomPaint(
                                key: const ValueKey(
                                  'weather-temperature-curve',
                                ),
                                size: Size(w * hours.length, h),
                                painter: HourlyTemperaturePainter(
                                  hours,
                                  scale: s,
                                  textScaler: scaler,
                                  fontFamily: style.fontFamily,
                                  fontFamilyFallback: style.fontFamilyFallback,
                                ),
                              ),
                            ),
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                for (var i = 0; i < hours.length; i++)
                                  _cell(hours[i], i == 0, w, s, style),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _cell(
    ChinaWeatherHour hour,
    bool first,
    double w,
    double s,
    TextStyle style,
  ) {
    final time = hour.time.toUtc().add(chinaWeatherOffset);
    final midnight = !first && time.hour == 0 && time.minute == 0;
    return Semantics(
      label: _temperatureText(hour),
      child: Container(
        width: w,
        padding: EdgeInsets.symmetric(horizontal: 2 * s, vertical: 5 * s),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(height: 4 * s),
            WeatherPrototypeGlyph(
              code: hour.weatherCode,
              size: (widget.compact ? 18 : 20) * s,
            ),
            SizedBox(height: 4 * s),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                chinaWeatherName(hour.weatherCode),
                maxLines: 1,
                softWrap: false,
                textAlign: TextAlign.center,
              ),
            ),
            SizedBox(height: 2 * s),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                '${_codeLabel(_windNames, hour.windDirectionCode)} ${_codeLabel(_windLevels, hour.windScaleCode)}',
                maxLines: 1,
                softWrap: false,
                textAlign: TextAlign.center,
                style: style.copyWith(
                  fontSize: 10 * s,
                  color: const Color(0xB3FFFFFF),
                ),
              ),
            ),
            SizedBox(height: 6 * s),
            Text(
              '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}',
              style: style.copyWith(
                color: first ? const Color(0xfffde68a) : Colors.white70,
                fontWeight: first ? FontWeight.w600 : FontWeight.w500,
              ),
            ),
            if (midnight)
              Container(
                margin: EdgeInsets.only(top: 2 * s),
                padding: EdgeInsets.symmetric(horizontal: 5 * s),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: .15),
                  borderRadius: BorderRadius.circular(4 * s),
                ),
                child: Text(
                  '${time.month}/${time.day}',
                  style: style.copyWith(fontSize: 9 * s),
                ),
              )
            else
              SizedBox(height: 14 * s),
          ],
        ),
      ),
    );
  }
}

double? _temperature(ChinaWeatherHour hour) {
  final value = double.tryParse(hour.temperature);
  return value != null && value.isFinite && value.abs() < 100 ? value : null;
}

String _temperatureText(ChinaWeatherHour hour) =>
    _temperature(hour) == null ? '—' : '${hour.temperature}℃';

IconData chinaWeatherIcon(String code) => switch (code) {
  '00' => Icons.wb_sunny_outlined,
  '01' || '02' => Icons.cloud_outlined,
  '04' || '05' => Icons.thunderstorm_outlined,
  '03' ||
  '07' ||
  '08' ||
  '09' ||
  '10' ||
  '11' ||
  '12' ||
  '19' ||
  '21' ||
  '22' ||
  '23' ||
  '24' ||
  '25' ||
  '301' => Icons.water_drop_outlined,
  '06' ||
  '13' ||
  '14' ||
  '15' ||
  '16' ||
  '17' ||
  '26' ||
  '27' ||
  '28' ||
  '302' => Icons.ac_unit,
  _ => Icons.horizontal_rule,
};

class HourlyTemperaturePainter extends CustomPainter {
  HourlyTemperaturePainter(
    this.hours, {
    this.scale = 1,
    this.textScaler = TextScaler.noScaling,
    this.fontFamily,
    this.fontFamilyFallback,
  });
  final double scale;
  final TextScaler textScaler;
  final String? fontFamily;
  final List<String>? fontFamilyFallback;
  final List<ChinaWeatherHour> hours;

  @override
  void paint(Canvas canvas, Size size) {
    final values = hours.map(_temperature).toList();
    final valid = values.whereType<double>().toList();
    if (valid.isEmpty) return;
    final min = valid.reduce((a, b) => a < b ? a : b),
        max = valid.reduce((a, b) => a > b ? a : b);
    final labelH = textScaler.scale(11 * scale);
    final inset = labelH + 14 * scale;
    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2 * scale
      ..strokeCap = StrokeCap.round
      ..color = const Color(0xfffcd34d);
    final area = Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Color(0x52fbbf24), Color(0x00fbbf24)],
      ).createShader(Offset.zero & size);
    final run = <Offset>[];
    void flush() {
      if (run.isEmpty) return;
      final path = weatherTemperaturePath(run);
      final fill = Path.from(path)
        ..lineTo(run.last.dx, size.height)
        ..lineTo(run.first.dx, size.height)
        ..close();
      canvas.drawPath(fill, area);
      canvas.drawPath(path, line);
      run.clear();
    }

    final coords = <Offset?>[];
    for (var i = 0; i < values.length; i++) {
      final v = values[i];
      if (v == null) {
        flush();
        coords.add(null);
        continue;
      }
      final point = Offset(
        (i + .5) * size.width / values.length,
        inset +
            (max - v) /
                ((max - min).clamp(1, double.infinity)) *
                (size.height - inset - 14 * scale),
      );
      run.add(point);
      coords.add(point);
    }
    flush();
    for (var i = 0; i < coords.length; i++) {
      final pt = coords[i];
      if (pt != null) {
        canvas.drawCircle(
          pt,
          3.3 * scale,
          Paint()..color = const Color(0xff1e293b),
        );
        canvas.drawCircle(
          pt,
          2.5 * scale,
          Paint()..color = const Color(0xfffef08a),
        );
      }
      final text = TextPainter(
        text: TextSpan(
          text: pt == null ? '—' : '${hours[i].temperature}°',
          style: TextStyle(
            fontSize: 11 * scale,
            fontFamily: fontFamily,
            fontFamilyFallback: fontFamilyFallback,
            color: Colors.white,
            fontWeight: FontWeight.w600,
            height: 1,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        textDirection: TextDirection.ltr,
        textScaler: textScaler,
      )..layout();
      text.paint(
        canvas,
        Offset(
          (i + .5) * size.width / values.length - text.width / 2,
          (pt?.dy ?? size.height / 2) - 7 * scale - text.height,
        ),
      );
      text.dispose();
    }
  }

  @override
  bool shouldRepaint(HourlyTemperaturePainter oldDelegate) {
    if (scale != oldDelegate.scale ||
        textScaler != oldDelegate.textScaler ||
        hours.length != oldDelegate.hours.length) {
      return true;
    }
    for (var i = 0; i < hours.length; i++) {
      if (hours[i].time != oldDelegate.hours[i].time ||
          hours[i].temperature != oldDelegate.hours[i].temperature) {
        return true;
      }
    }
    return false;
  }
}

enum _WeatherGlyphKind {
  sun,
  partCloud,
  overcast,
  shower,
  lightRain,
  moderateRain,
  heavyRain,
  stormRain,
  freezingRain,
  lightning,
  hail,
  snowShower,
  lightSnow,
  moderateSnow,
  heavySnow,
  sleet,
  fog,
  heavyFog,
  haze,
  heavyHaze,
  dust,
  sandstorm,
  unknown,
}

class WeatherPrototypeGlyph extends StatelessWidget {
  const WeatherPrototypeGlyph({
    super.key,
    required this.code,
    required this.size,
  });
  final String code;
  final double size;

  @override
  Widget build(BuildContext context) {
    final value = code.trim().toLowerCase().replaceFirst(RegExp(r'^[dn]'), '');
    final kind = switch (value) {
      '00' => _WeatherGlyphKind.sun,
      '01' => _WeatherGlyphKind.partCloud,
      '02' => _WeatherGlyphKind.overcast,
      '03' => _WeatherGlyphKind.shower,
      '07' || '301' => _WeatherGlyphKind.lightRain,
      '08' || '21' => _WeatherGlyphKind.moderateRain,
      '09' || '22' => _WeatherGlyphKind.heavyRain,
      '10' || '11' || '12' || '23' || '24' || '25' =>
        _WeatherGlyphKind.stormRain,
      '19' => _WeatherGlyphKind.freezingRain,
      '04' => _WeatherGlyphKind.lightning,
      '05' => _WeatherGlyphKind.hail,
      '06' => _WeatherGlyphKind.sleet,
      '13' => _WeatherGlyphKind.snowShower,
      '14' || '302' => _WeatherGlyphKind.lightSnow,
      '15' || '26' => _WeatherGlyphKind.moderateSnow,
      '16' || '17' || '27' || '28' => _WeatherGlyphKind.heavySnow,
      '18' => _WeatherGlyphKind.fog,
      '32' || '49' || '57' || '58' => _WeatherGlyphKind.heavyFog,
      '53' || '54' => _WeatherGlyphKind.haze,
      '55' || '56' => _WeatherGlyphKind.heavyHaze,
      '29' || '30' => _WeatherGlyphKind.dust,
      '20' || '31' => _WeatherGlyphKind.sandstorm,
      _ => _WeatherGlyphKind.unknown,
    };
    return CustomPaint(
      size: Size.square(size),
      painter: _WeatherGlyphPainter(kind),
    );
  }
}

class _WeatherGlyphPainter extends CustomPainter {
  const _WeatherGlyphPainter(this.kind);
  final _WeatherGlyphKind kind;
  static const _cloudWhite = Color(0xFFE2E8F0);
  static const _stormCloud = Color(0xFFCBD5E1);
  static const _coldGray = Color(0xFF94A3B8);
  static const _hazeGray = Color(0xFFCBD5E1);
  static const _gold = Color(0xFFFDE047);
  static const _warm = Color(0xFFFDE68A);
  static const _amber = Color(0xFFF59E0B);
  static const _rainLight = Color(0xFFBAE6FD);
  static const _rainBlue = Color(0xFF7DD3FC);
  static const _rainDeep = Color(0xFF38BDF8);
  static const _rainStorm = Color(0xFF0EA5E9);
  static const _ice = Color(0xFFBAE6FD);
  static const _dustGold = Color(0xFFFCD34D);

  Paint _stroke(Color color, {double width = 1.9}) => Paint()
    ..color = color
    ..style = PaintingStyle.stroke
    ..strokeWidth = width
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;

  void _line(
    Canvas c,
    double x1,
    double y1,
    double x2,
    double y2,
    Color color, {
    double width = 1.9,
  }) => c.drawLine(Offset(x1, y1), Offset(x2, y2), _stroke(color, width: width));

  void _sun(Canvas c, Offset center, double radius, {bool rays = false}) {
    c.drawCircle(center, radius, Paint()..color = _warm.withValues(alpha: .24));
    c.drawCircle(center, radius, _stroke(_gold));
    if (rays) {
      const dirs = [
        Offset(1, 0),
        Offset(-1, 0),
        Offset(0, 1),
        Offset(0, -1),
        Offset(.707, .707),
        Offset(-.707, .707),
        Offset(.707, -.707),
        Offset(-.707, -.707),
      ];
      for (final d in dirs) {
        c.drawLine(
          center + d * (radius + 2.4),
          center + d * (radius + 4.4),
          _stroke(_gold),
        );
      }
    }
  }

  void _cloud(
    Canvas c, {
    double x = 0,
    double y = 0,
    double factor = 1,
    Color color = _cloudWhite,
  }) {
    final path = Path()
      ..moveTo(5.6, 14.5)
      ..cubicTo(1, 14.5, 1.1, 8.4, 5.4, 8.2)
      ..cubicTo(6.4, 4.7, 11.2, 3.4, 14, 6.1)
      ..cubicTo(15.2, 7.2, 15.6, 8.1, 15.8, 9)
      ..cubicTo(20.4, 8, 23, 14.5, 18.5, 14.5)
      ..close();
    c.save();
    c.translate(x, y);
    // Scale the coordinates, not the stroke, to keep icon family at 1.9.
    final t = Matrix4.identity()..scaleByDouble(factor, factor, 1, 1);
    c.drawPath(path.transform(t.storage), _stroke(color));
    c.restore();
  }

  void _snowflake(Canvas c, double x, double y, {double r = 2.6}) {
    final dx = r * 0.88;
    final dy = r * 0.5;
    final w = r < 2.2 ? 1.55 : 1.75;
    _line(c, x, y - r, x, y + r, _ice, width: w);
    _line(c, x - dx, y - dy, x + dx, y + dy, _ice, width: w);
    _line(c, x - dx, y + dy, x + dx, y - dy, _ice, width: w);
  }

  @override
  void paint(Canvas c, Size s) {
    final scale = s.shortestSide / 24;
    c.save();
    c.translate((s.width - 24 * scale) / 2, (s.height - 24 * scale) / 2);
    c.scale(scale);
    switch (kind) {
      case _WeatherGlyphKind.sun:
        _sun(c, const Offset(12, 12), 4.1, rays: true);
      case _WeatherGlyphKind.partCloud:
        _sun(c, const Offset(16.5, 7), 3.8);
        _cloud(c, x: 1, y: 5, factor: .84);
      case _WeatherGlyphKind.overcast:
        _cloud(c, x: 6, y: 1, factor: .69, color: _coldGray);
        _cloud(c, x: 0, y: 4, factor: .89);
      case _WeatherGlyphKind.shower:
        _sun(c, const Offset(17.2, 6.2), 3.0);
        _cloud(c, x: 0.6, y: 2.0, factor: .86);
        for (final x in [8.8, 14.0]) {
          _line(c, x, 17.5, x - 1.3, 20.8, _rainBlue);
        }
      case _WeatherGlyphKind.lightRain:
        _cloud(c, x: 1);
        _line(c, 12.4, 17.6, 11.1, 20.8, _rainLight);
      case _WeatherGlyphKind.moderateRain:
        _cloud(c, x: 1);
        for (final x in [9.5, 15.2]) {
          _line(c, x, 17.4, x - 1.4, 21.1, _rainBlue);
        }
      case _WeatherGlyphKind.heavyRain:
        _cloud(c, x: 1);
        for (final x in [7.4, 12.5, 17.6]) {
          _line(c, x, 17.0, x - 1.6, 21.4, _rainDeep);
        }
      case _WeatherGlyphKind.stormRain:
        _cloud(c, x: 1, color: _stormCloud);
        for (final (x, yTop, yBot) in const [
          (6.4, 16.9, 20.9),
          (10.5, 16.9, 22.0),
          (14.7, 16.9, 21.1),
          (18.8, 16.9, 22.0),
        ]) {
          _line(c, x, yTop, x - 1.8, yBot, _rainStorm, width: 2.0);
        }
      case _WeatherGlyphKind.freezingRain:
        _cloud(c, x: 1);
        _line(c, 8.4, 17.5, 7.1, 20.8, _rainBlue);
        _line(c, 16.4, 17.5, 15.1, 20.8, _rainBlue);
        c.drawCircle(const Offset(12.2, 19.6), 1.45, Paint()..color = _ice);
      case _WeatherGlyphKind.lightning:
      case _WeatherGlyphKind.hail:
        _cloud(c, x: 1);
        final strike = Path()
          ..moveTo(12.9, 14.9)
          ..lineTo(9.7, 18.8)
          ..lineTo(13, 18.8)
          ..lineTo(11.7, 22.1);
        c.drawPath(strike, _stroke(_gold));
        if (kind == _WeatherGlyphKind.hail) {
          c.drawCircle(const Offset(6.8, 19), 1.15, Paint()..color = _ice);
          c.drawCircle(const Offset(17.7, 20.6), 1.15, Paint()..color = _ice);
        }
      case _WeatherGlyphKind.snowShower:
        _sun(c, const Offset(17.2, 6.2), 3.0);
        _cloud(c, x: 0.6, y: 2.0, factor: .86);
        _snowflake(c, 11.4, 19.6, r: 2.3);
      case _WeatherGlyphKind.lightSnow:
        _cloud(c, x: 1);
        _snowflake(c, 12, 19.5, r: 2.6);
      case _WeatherGlyphKind.moderateSnow:
        _cloud(c, x: 1);
        _snowflake(c, 8.6, 19.3, r: 2.2);
        _snowflake(c, 15.6, 19.8, r: 2.2);
      case _WeatherGlyphKind.heavySnow:
        _cloud(c, x: 1, color: _stormCloud);
        _snowflake(c, 6.9, 19.1, r: 1.95);
        _snowflake(c, 12.2, 20.4, r: 1.95);
        _snowflake(c, 17.5, 19.1, r: 1.95);
      case _WeatherGlyphKind.sleet:
        _cloud(c, x: 1);
        _line(c, 8, 17.6, 6.6, 21, _rainBlue);
        _snowflake(c, 15.6, 19.6, r: 2.4);
      case _WeatherGlyphKind.fog:
        _line(c, 6.2, 7.3, 19.5, 7.3, _hazeGray);
        _line(c, 3, 12, 17.8, 12, _cloudWhite);
        _line(c, 7.7, 16.7, 21, 16.7, _coldGray);
      case _WeatherGlyphKind.heavyFog:
        _line(c, 4.5, 6.2, 19.5, 6.2, _hazeGray, width: 2.1);
        _line(c, 2.5, 10.2, 18.5, 10.2, _cloudWhite, width: 2.1);
        _line(c, 5.5, 14.2, 21.5, 14.2, _cloudWhite, width: 2.1);
        _line(c, 3.5, 18.2, 19.0, 18.2, _coldGray, width: 2.1);
      case _WeatherGlyphKind.haze:
        c.drawCircle(
          const Offset(13.5, 8.7),
          4.55,
          Paint()..color = _warm.withValues(alpha: .24),
        );
        c.drawArc(
          const Rect.fromLTRB(9, 4.2, 18, 13.2),
          3.55,
          2.72,
          false,
          _stroke(_warm),
        );
        _line(c, 5.1, 12.4, 20, 12.4, _warm);
        _line(c, 3.7, 16.6, 17.2, 16.6, _hazeGray);
        _line(c, 8.2, 20.3, 21, 20.3, _hazeGray);
      case _WeatherGlyphKind.heavyHaze:
        c.drawCircle(
          const Offset(13.5, 8.7),
          4.55,
          Paint()..color = _amber.withValues(alpha: .32),
        );
        c.drawArc(
          const Rect.fromLTRB(9, 4.2, 18, 13.2),
          3.55,
          2.72,
          false,
          _stroke(_amber),
        );
        _line(c, 4.2, 12.4, 20.4, 12.4, _amber, width: 2.1);
        _line(c, 3.2, 16.6, 18.2, 16.6, _warm, width: 2.1);
        _line(c, 7.2, 20.3, 21.2, 20.3, _amber, width: 2.1);
      case _WeatherGlyphKind.dust:
      case _WeatherGlyphKind.sandstorm:
        final heavy = kind == _WeatherGlyphKind.sandstorm;
        final gust = Path()
          ..moveTo(3.3, 7.5)
          ..lineTo(16, 7.5)
          ..cubicTo(20, 7.5, 19, 3.9, 16.5, 4.6)
          ..moveTo(5.8, 12.2)
          ..lineTo(19.6, 12.2)
          ..moveTo(3.6, 17.1)
          ..lineTo(12.5, 17.1)
          ..cubicTo(16.3, 17.1, 15.8, 20.3, 13.8, 20);
        c.drawPath(
          gust,
          _stroke(heavy ? _warm : _hazeGray, width: heavy ? 2.05 : 1.9),
        );
        final dots = heavy
            ? const [
                Offset(4.1, 11.4),
                Offset(10.2, 10.0),
                Offset(18.0, 17.6),
                Offset(20.4, 8.9),
                Offset(20.6, 15.0),
              ]
            : const [
                Offset(4.1, 11.4),
                Offset(18.0, 17.6),
                Offset(20.4, 8.9),
              ];
        for (final p in dots) {
          c.drawCircle(
            p,
            heavy ? 1.35 : 1.25,
            Paint()..color = heavy ? _amber : _dustGold,
          );
        }
      case _WeatherGlyphKind.unknown:
        _line(c, 9, 12, 15, 12, _coldGray);
    }
    c.restore();
  }

  @override
  bool shouldRepaint(_WeatherGlyphPainter oldDelegate) =>
      oldDelegate.kind != kind;
}
