import 'package:flutter/material.dart';

import '../../services/sources/china_weather_hourly_service.dart';
import 'china_weather_hourly_panel.dart';
import 'mobile_weather_home.dart' show WeatherGlassCard;

const _muted = Color(0xB3FFFFFF);
const _cool = Color(0xFFBAE6FD);
const _warm = Color(0xFFFDE68A);
const _figures = [FontFeature.tabularFigures()];

class WeatherDailyBento extends StatelessWidget {
  const WeatherDailyBento({
    super.key,
    required this.state,
    required this.now,
    this.compact = false,
  });

  final ChinaWeatherHourlyState state;
  final DateTime now;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final outlook = state.outlook;
    final days =
        outlook?.upcoming(now).take(8).toList(growable: false) ??
        const <ChinaWeatherDay>[];
    final today = outlook?.today(now)?.date;
    final values = [
      for (final day in days) ...[
        chinaWeatherTemperature(day.low),
        chinaWeatherTemperature(day.high),
      ],
    ].whereType<double>();
    double? minimum, maximum;
    for (final value in values) {
      if (minimum == null || value < minimum) minimum = value;
      if (maximum == null || value > maximum) maximum = value;
    }
    return WeatherGlassCard(
      blur: false,
      padding: EdgeInsets.all(compact ? 14 : 16),
      child: DefaultTextStyle.merge(
        style: const TextStyle(
          color: Colors.white,
          fontSize: 12,
          fontFeatures: _figures,
        ),
        child: Column(
          key: const PageStorageKey('weather-home-daily-scroll'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Text(
                  '每日预报',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                if (days.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      [
                        if (!compact && state.areaName.isNotEmpty)
                          state.areaName,
                        '未来 ${days.length} 天',
                      ].join(' · '),
                      textAlign: TextAlign.end,
                      style: const TextStyle(color: _muted, fontSize: 11),
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 9),
            if (state.failed)
              const Text('更新失败，显示上次有效预报', style: TextStyle(color: _muted)),
            if (days.isEmpty)
              Text(
                state.loading ? '正在获取每日预报…' : '暂无有效每日预报',
                style: const TextStyle(color: _muted),
              ),
            for (var i = 0; i < days.length; i++) ...[
              if (i != 0)
                const Divider(
                  height: 1,
                  thickness: 1,
                  color: Color(0x24FFFFFF),
                ),
              _DailyRow(
                key: ValueKey(
                  'weather-home-day-${days[i].date.toIso8601String()}',
                ),
                day: days[i],
                compact: compact,
                isToday: days[i].date == today,
                minimum: minimum,
                maximum: maximum,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _DailyRow extends StatelessWidget {
  const _DailyRow({
    super.key,
    required this.day,
    required this.compact,
    required this.isToday,
    required this.minimum,
    required this.maximum,
  });

  final ChinaWeatherDay day;
  final bool isToday, compact;
  final double? minimum, maximum;

  Widget _conditions() => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      if (day.dayCode.isNotEmpty)
        WeatherPrototypeGlyph(code: day.dayCode, size: 18),
      const SizedBox(width: 6),
      Flexible(
        child: Text(
          [
            if (day.dayCode.isNotEmpty) chinaWeatherName(day.dayCode),
            if (!compact && day.nightCode.isNotEmpty)
              chinaWeatherName(day.nightCode),
          ].join('/'),
          style: const TextStyle(fontSize: 11, color: Color(0xCCFFFFFF)),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
    ],
  );

  Widget _temperatures() {
    final low = chinaWeatherTemperature(day.low);
    final high = chinaWeatherTemperature(day.high);
    return Row(
      children: [
        SizedBox(
          width: 28,
          child: Text(
            low == null ? '—' : '${day.low}°',
            textAlign: TextAlign.end,
            style: const TextStyle(color: _cool),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: _RangeBar(
            low: low,
            high: high,
            minimum: minimum,
            maximum: maximum,
          ),
        ),
        const SizedBox(width: 8),
        SizedBox(
          width: 28,
          child: Text(
            high == null ? '—' : '${day.high}°',
            style: const TextStyle(color: _warm, fontWeight: FontWeight.w600),
          ),
        ),
      ],
    );
  }

  Widget _date() => Text.rich(
    TextSpan(
      children: [
        TextSpan(
          text: isToday ? '今天' : '周${'一二三四五六日'[day.date.weekday - 1]}',
          style: TextStyle(
            fontWeight: FontWeight.w600,
            color: isToday ? _warm : Colors.white,
          ),
        ),
        TextSpan(
          text: ' ${day.date.month}/${day.date.day}',
          style: const TextStyle(color: _muted, fontSize: 10),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8.5),
    child: LayoutBuilder(
      builder: (context, box) {
        final scale = MediaQuery.textScalerOf(context).scale(12) / 12;
        if (box.maxWidth < 266 || scale > 1.25) {
          return Column(
            children: [
              Row(
                children: [
                  Expanded(child: _date()),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: _conditions(),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 5),
              _temperatures(),
            ],
          );
        }
        return Row(
          children: [
            SizedBox(width: 64, child: _date()),
            const SizedBox(width: 8),
            SizedBox(width: compact ? 78 : 96, child: _conditions()),
            const SizedBox(width: 8),
            Expanded(child: _temperatures()),
          ],
        );
      },
    ),
  );
}

class _RangeBar extends StatelessWidget {
  const _RangeBar({this.low, this.high, this.minimum, this.maximum});
  final double? low, high, minimum, maximum;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 6,
    child: LayoutBuilder(
      builder: (context, box) {
        final min = minimum, max = maximum, a = low, b = high;
        final valid =
            min != null && max != null && a != null && b != null && a <= b;
        var left = 0.0, right = 0.0;
        if (valid) {
          if (min == max) {
            left = box.maxWidth / 2;
            right = left;
          } else {
            left = ((a - min) / (max - min)).clamp(0.0, 1.0) * box.maxWidth;
            right = ((b - min) / (max - min)).clamp(0.0, 1.0) * box.maxWidth;
          }
          final visibleWidth = (right - left).clamp(
            box.maxWidth * .14,
            box.maxWidth,
          );
          left = left.clamp(0.0, box.maxWidth - visibleWidth);
          right = left + visibleWidth;
        }
        return DecoratedBox(
          decoration: BoxDecoration(
            color: const Color(0x1FFFFFFF),
            borderRadius: BorderRadius.circular(99),
          ),
          child: Stack(
            children: [
              if (valid)
                Positioned(
                  left: left,
                  width: right - left,
                  top: 0,
                  bottom: 0,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: const LinearGradient(
                        colors: [
                          Color(0xFF60A5FA),
                          Color(0xFF38BDF8),
                          Color(0xFFFACC15),
                          Color(0xFFFB923C),
                        ],
                        stops: [0, .3, .7, 1],
                      ),
                      borderRadius: BorderRadius.circular(99),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    ),
  );
}

/// Presentation values from a real minute forecast. No weather source is
/// inferred here: intensity is a normalized 0..1 chart scale supplied by
/// the source adapter, and [headline] is the real forecast summary.
class WeatherMinuteRainData {
  WeatherMinuteRainData({
    required this.headline,
    required Iterable<({int minute, double intensity})> points,
  }) : points = List.unmodifiable(
         (points
             .where(
               (p) =>
                   p.minute >= 0 &&
                   p.minute <= 120 &&
                   p.intensity.isFinite &&
                   p.intensity >= 0 &&
                   p.intensity <= 1,
             )
             .toList()
           ..sort((a, b) => a.minute.compareTo(b.minute))),
       );

  final String headline;
  final List<({int minute, double intensity})> points;

  bool get hasRain => points.any((p) => p.intensity > 0);
}

class WeatherMinuteRainBento extends StatelessWidget {
  const WeatherMinuteRainBento({super.key, this.data, this.compact = false});
  final WeatherMinuteRainData? data;
  final bool compact;
  @override
  Widget build(BuildContext context) {
    final frame = data;
    if (frame == null || !frame.hasRain) return const SizedBox.shrink();
    final chartHeight = compact ? 66.0 : 76.0;
    final top = 10.0, plotHeight = chartHeight - 16;
    return Padding(
      padding: EdgeInsets.only(bottom: compact ? 14 : 16),
      child: WeatherGlassCard(
        key: const ValueKey('weather-home-minute-rain'),
        blur: false,
        padding: EdgeInsets.all(compact ? 14 : 16),
        child: DefaultTextStyle.merge(
          style: const TextStyle(color: Colors.white, fontFeatures: _figures),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  Expanded(
                    child: Text(
                      frame.headline,
                      style: TextStyle(
                        fontSize: compact ? 14 : 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  const Text(
                    '未来 2 小时',
                    style: TextStyle(fontSize: 11, color: _muted),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              SizedBox(
                height: chartHeight,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    RepaintBoundary(
                      child: CustomPaint(
                        painter: _MinuteRainChart(frame.points),
                      ),
                    ),
                    for (final (f, label) in const [
                      (.15, '大雨'),
                      (.5, '中雨'),
                      (.82, '小雨'),
                    ])
                      Positioned(
                        right: 9,
                        top: top + f * plotHeight - 6,
                        child: Text(
                          label,
                          style: const TextStyle(
                            fontSize: 9,
                            color: Color(0x99FFFFFF),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 4),
              Padding(
                padding: const EdgeInsets.only(right: 32),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    for (final label in const [
                      '现在',
                      '30分',
                      '60分',
                      '90分',
                      '120分',
                    ])
                      Flexible(
                        child: Text(
                          label,
                          style: const TextStyle(fontSize: 10, color: _muted),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MinuteRainChart extends CustomPainter {
  const _MinuteRainChart(this.points);
  final List<({int minute, double intensity})> points;
  @override
  void paint(Canvas canvas, Size size) {
    const left = 6.0, top = 10.0;
    final right = size.width - 34, bottom = size.height - 6;
    if (right <= left || bottom <= top || points.isEmpty) return;
    final guides = Paint()..color = const Color(0x1FFFFFFF);
    for (final fraction in const [.15, .5, .82]) {
      final y = top + (bottom - top) * fraction;
      for (double x = left; x < right; x += 6) {
        canvas.drawLine(
          Offset(x, y),
          Offset((x + 3).clamp(left, right), y),
          guides,
        );
      }
    }
    Offset project(({int minute, double intensity}) p) => Offset(
      left + (right - left) * p.minute / 120,
      top + (1 - p.intensity) * (bottom - top),
    );
    final first = project(points.first);
    var previous = first;
    final line = Path()..moveTo(first.dx, first.dy);
    for (final p in points.skip(1)) {
      final next = project(p), mid = (previous.dx + next.dx) / 2;
      line.cubicTo(mid, previous.dy, mid, next.dy, next.dx, next.dy);
      previous = next;
    }
    final stroke = Paint()
      ..color = const Color(0xff7dd3fc)
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 2.2;
    if (points.length == 1) {
      canvas.drawCircle(first, 2, stroke..style = PaintingStyle.fill);
      return;
    }
    final fill = Path.from(line)
      ..lineTo(previous.dx, bottom)
      ..lineTo(first.dx, bottom)
      ..close();
    canvas.drawPath(
      fill,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0x8C38BDF8), Color(0x0A38BDF8)],
        ).createShader(Offset.zero & size),
    );
    canvas.drawPath(line, stroke);
  }

  @override
  bool shouldRepaint(_MinuteRainChart oldDelegate) =>
      !identical(points, oldDelegate.points);
}
