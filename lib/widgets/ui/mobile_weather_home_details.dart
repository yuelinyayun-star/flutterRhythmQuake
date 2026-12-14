import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../services/sources/china_weather_hourly_service.dart';
import '../../services/sources/cma_local_weather_service.dart';
import 'weather_home_bento.dart';
import 'mobile_weather_home.dart' show WeatherGlassCard;

String weatherAqiText(ChinaWeatherCurrent? current) {
  final raw = current?.raw['aqi']?.toString() ?? '';
  final value = int.tryParse(raw);
  if (value == null || value < 0 || value > 500) return '—';
  final level = switch (value) {
    <= 50 => '优',
    <= 100 => '良',
    <= 150 => '轻度污染',
    <= 200 => '中度污染',
    <= 300 => '重度污染',
    _ => '严重污染',
  };
  return '$raw · $level';
}

Color weatherAqiColor(ChinaWeatherCurrent? current) {
  final value = int.tryParse(current?.raw['aqi']?.toString() ?? '');
  if (value == null || value < 0 || value > 500) return const Color(0xB3FFFFFF);
  return switch (value) {
    <= 50 => const Color(0xFF9BD69A),
    <= 100 => const Color(0xFFF9DA65),
    <= 150 => const Color(0xFFF2C339),
    <= 200 => const Color(0xFFDB555E),
    <= 300 => const Color(0xFFBA37D4),
    _ => const Color(0xFFED8EA8),
  };
}

ChinaWeatherIndex? weatherUv(ChinaWeatherHourlyState state, DateTime now) {
  for (final item
      in state.outlook?.todayIndices(now) ?? <ChinaWeatherIndex>[]) {
    if (item.code == 'uv') return item;
  }
  return null;
}

const _accent = Color(0xffb7e9f3);
const _muted = TextStyle(color: Color(0xB3FFFFFF), fontSize: 11, height: 1.35);
const _nums = [FontFeature.tabularFigures()];
const _scale = [
  Color(0xff4ade80),
  Color(0xfffacc15),
  Color(0xfffb923c),
  Color(0xfff87171),
  Color(0xffc084fc),
  Color(0xffbe123c),
];

class MobileWeatherAdvice extends StatelessWidget {
  const MobileWeatherAdvice({
    super.key,
    required this.state,
    this.now,
    this.compact = false,
  });
  final ChinaWeatherHourlyState state;
  final DateTime? now;
  final bool compact;
  @override
  Widget build(BuildContext context) {
    for (final item
        in state.outlook?.todayIndices(now ?? DateTime.now()) ??
            <ChinaWeatherIndex>[]) {
      if (item.code != 'ct' || item.description.trim().isEmpty) continue;
      return Padding(
        padding: EdgeInsets.only(bottom: compact ? 14 : 16),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: const Color(0x52101724),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: const Color(0x24FFFFFF)),
          ),
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: compact ? 14 : 16,
              vertical: 10,
            ),
            child: Row(
              crossAxisAlignment: compact
                  ? CrossAxisAlignment.start
                  : CrossAxisAlignment.center,
              children: [
                if (!compact) ...[
                  const Icon(
                    Icons.checkroom_outlined,
                    color: Color(0xfffde68a),
                    size: 16,
                  ),
                  const SizedBox(width: 10),
                ],
                Text(
                  compact ? '穿衣' : '穿衣建议',
                  style: TextStyle(
                    color: const Color(0xfffde68a),
                    fontSize: compact ? 11 : 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                SizedBox(width: compact ? 8 : 10),
                Expanded(
                  child: Text(
                    item.description,
                    maxLines: compact ? null : 1,
                    overflow: compact
                        ? TextOverflow.clip
                        : TextOverflow.ellipsis,
                    style: TextStyle(
                      color: const Color(0xCCFFFFFF),
                      fontSize: compact ? 11 : 12,
                      height: 1.6,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }
    return const SizedBox.shrink();
  }
}

class MobileWeatherHomeDetails extends StatelessWidget {
  const MobileWeatherHomeDetails({
    super.key,
    required this.state,
    this.observation,
    this.now,
    this.showTopDivider = true,
    this.station,
    this.prototypeDesktop,
  });
  final ChinaWeatherHourlyState state;
  final CmaLocalWeatherObservation? observation;
  final DateTime? now;
  final bool showTopDivider;
  final Widget? station;
  final bool? prototypeDesktop;

  MobileWeatherHomeDetails forPrototype({
    required bool desktop,
    Widget? nearby,
  }) => MobileWeatherHomeDetails(
    key: key,
    state: state,
    observation: observation,
    now: now,
    showTopDivider: showTopDivider,
    station: nearby ?? station,
    prototypeDesktop: desktop,
  );

  MobileWeatherHomeDetails withNearbyStation(Widget station) =>
      MobileWeatherHomeDetails(
        key: key,
        state: state,
        observation: observation,
        now: now,
        showTopDivider: showTopDivider,
        station: station,
      );

  @override
  Widget build(BuildContext context) {
    final instant = now ?? DateTime.now(),
        today = state.outlook?.today(instant),
        o = observation;
    final width = MediaQuery.sizeOf(context).width;
    final desktop = prototypeDesktop ?? width >= 900;
    final gap = desktop ? 16.0 : 14.0;
    final uv = weatherUv(state, instant);
    String number(double? n, String u, {int digits = 1}) =>
        n != null && n.isFinite && n.abs() < 9000
        ? '${n.toStringAsFixed(digits)}$u'
        : '—';
    double? ratio(double? n, double low, double high) =>
        n != null && n.isFinite && n.abs() < 9000
        ? ((n - low) / (high - low)).clamp(0.0, 1.0)
        : null;
    final vis = state.current?.raw['njd']?.toString();
    final visNumber = vis == null
        ? null
        : double.tryParse(
            RegExp(r'^\s*(\d+(?:\.\d+)?)').firstMatch(vis)?.group(1) ?? '',
          );
    final wind = [
      o?.windDirection ?? '',
      o?.windScale ?? '',
    ].where((t) => t.isNotEmpty).join(' · ');
    final uvScale = const {
      '最弱': 0.1,
      '弱': 0.3,
      '中等': 0.5,
      '强': 0.75,
      '很强': 1.0,
    };
    final metrics = <Widget>[
      _Metric(
        '体感',
        number(o?.feelsLike, '℃'),
        ratio(o?.feelsLike, -20, 45),
        const Color(0xff38bdf8),
      ),
      _Metric(
        '风',
        wind.isEmpty ? '—' : wind,
        null,
        const Color(0xff7dd3fc),
        windDegrees: o?.windDirectionDegree,
        wind: true,
      ),
      _Metric(
        '湿度',
        number(o?.humidity, '%', digits: 0),
        ratio(o?.humidity, 0, 100),
        const Color(0xff7dd3fc),
      ),
      _Metric(
        '紫外线',
        uv?.level ?? '—',
        uvScale[uv?.level],
        const Color(0xfffacc15),
      ),
      _Metric(
        '能见度',
        vis == null || vis.trim().isEmpty ? '—' : vis,
        ratio(
          visNumber,
          0,
          vis?.toLowerCase().contains('km') == true ? 50 : 50000,
        ),
        const Color(0xff94a3b8),
      ),
      _Metric(
        '气压',
        number(o?.pressure, 'hPa', digits: 0),
        ratio(o?.pressure, 920, 1060),
        const Color(0xffa78bfa),
      ),
    ];
    final sourceIndices = {
      for (final item
          in state.outlook?.todayIndices(instant) ??
              const <ChinaWeatherIndex>[])
        item.code: item,
    };
    final indices = [
      for (final code in const ['ct', 'gm', 'yd', 'xc', 'tr', 'fs'])
        ?sourceIndices[code],
    ];
    final daily = WeatherDailyBento(
      state: state,
      now: instant,
      compact: !desktop,
    );
    final quality = _Quality(state.current, compact: !desktop);
    final sun = _Sun(
      today?.sunrise ?? '',
      today?.sunset ?? '',
      instant,
      compact: !desktop,
    );
    return DefaultTextStyle.merge(
      style: const TextStyle(
        color: Colors.white,
        fontSize: 13,
        height: 1.35,
        fontFeatures: _nums,
      ),
      child: LayoutBuilder(
        builder: (context, box) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (desktop && width >= 1280 && box.maxWidth >= 490)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(flex: 7, child: daily),
                  const SizedBox(width: 16),
                  Expanded(
                    flex: 5,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [quality, const SizedBox(height: 16), sun],
                    ),
                  ),
                ],
              )
            else ...[
              daily,
              SizedBox(height: gap),
              quality,
            ],
            if (desktop && (width < 1280 || box.maxWidth < 490)) ...[
              SizedBox(height: gap),
              sun,
            ],
            SizedBox(height: gap),
            Semantics(
              key: const ValueKey('weather-home-live-metrics'),
              label: '气象实况',
              container: true,
              child: _Grid(desktop ? 3 : 2, metrics, gap: desktop ? 12 : 10),
            ),
            if (!desktop) ...[SizedBox(height: gap), sun],
            if (station != null) ...[SizedBox(height: gap), station!],
            SizedBox(height: gap),
            WeatherGlassCard(
              blur: false,
              padding: EdgeInsets.all(desktop ? 16 : 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const _Label('生活指数'),
                  SizedBox(height: desktop ? 12 : 10),
                  if (indices.isEmpty)
                    const Text('暂无当日生活指数', style: _muted)
                  else
                    _Grid(desktop ? 3 : 2, [
                      for (final item in indices)
                        _Index(
                          key: PageStorageKey('weather-index-${item.code}'),
                          item: item,
                        ),
                    ], gap: desktop ? 10 : 8),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Label extends StatelessWidget {
  const _Label(this.text);
  final String text;
  @override
  Widget build(BuildContext context) => Text(
    text,
    style: const TextStyle(
      color: Color(0xCCFFFFFF),
      fontSize: 12,
      fontWeight: FontWeight.w600,
    ),
  );
}

class _Grid extends StatelessWidget {
  const _Grid(this.count, this.children, {this.gap = 8});
  final int count;
  final double gap;
  final List<Widget> children;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (_, b) => Wrap(
      spacing: gap,
      runSpacing: gap,
      children: [
        for (final child in children)
          SizedBox(
            width: ((b.maxWidth - gap * (count - 1)) / count).clamp(
              0,
              double.infinity,
            ),
            child: child,
          ),
      ],
    ),
  );
}

class _Quality extends StatelessWidget {
  const _Quality(this.current, {required this.compact});
  final ChinaWeatherCurrent? current;
  final bool compact;
  @override
  Widget build(BuildContext context) {
    final n = int.tryParse(current?.raw['aqi']?.toString() ?? '');
    double? mark;
    if (n != null && n >= 0 && n <= 500) {
      const limits = [0, 50, 100, 150, 200, 300, 500];
      for (var i = 0; i < 6; i++) {
        if (n <= limits[i + 1]) {
          mark = (i + (n - limits[i]) / (limits[i + 1] - limits[i])) / 6;
          break;
        }
      }
    }
    return WeatherGlassCard(
      blur: false,
      padding: EdgeInsets.all(compact ? 14 : 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              _Label('空气质量'),
              Flexible(
                child: Text('当前实况', textAlign: TextAlign.end, style: _muted),
              ),
            ],
          ),
          SizedBox(height: compact ? 6 : 12),
          Row(
            key: const ValueKey('weather-home-aqi'),
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(
                n == null || mark == null ? '—' : '$n',
                style: TextStyle(
                  fontSize: compact ? 24 : 36,
                  height: 1,
                  fontWeight: FontWeight.w700,
                  color: weatherAqiColor(current),
                  fontFeatures: _nums,
                ),
              ),
              if (mark != null) ...[
                SizedBox(width: compact ? 8 : 10),
                Text(
                  weatherAqiText(current).split(' · ').last,
                  style: TextStyle(
                    fontSize: compact ? 14 : 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ],
          ),
          SizedBox(height: compact ? 10 : 16),
          SizedBox(
            height: 14,
            child: LayoutBuilder(
              builder: (_, b) => Stack(
                alignment: Alignment.center,
                children: [
                  Container(
                    height: 8,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(99),
                      gradient: const LinearGradient(
                        colors: _scale,
                        stops: [0, .24, .46, .66, .84, 1],
                      ),
                    ),
                  ),
                  if (mark != null)
                    Positioned(
                      left: mark * (b.maxWidth - 14),
                      child: Container(
                        width: 14,
                        height: 14,
                        decoration: BoxDecoration(
                          color: Colors.white,
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: const Color(0xff0f172a),
                            width: 2,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (!compact) ...[
            const SizedBox(height: 6),
            const Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text('0 优', style: _muted),
                Text('100 良', style: _muted),
                Text('200 中度', style: _muted),
                Text('300+', style: _muted),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _Sun extends StatelessWidget {
  const _Sun(this.rise, this.set, this.now, {required this.compact});
  final bool compact;
  final String rise, set;
  final DateTime now;
  int? _minute(String time) {
    final match = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(time);
    if (match == null) return null;
    final h = int.parse(match[1]!), m = int.parse(match[2]!);
    return h < 24 && m < 60 ? h * 60 + m : null;
  }

  @override
  Widget build(BuildContext context) {
    final r = _minute(rise),
        s = _minute(set),
        cn = now.toUtc().add(const Duration(hours: 8)),
        m = cn.hour * 60 + cn.minute;
    final phase = r != null && s != null && s > r && m >= r && m <= s
        ? (m - r) / (s - r)
        : null;
    Widget clock(String label, String value, {bool amber = false}) {
      final text = Text(
        value.isEmpty ? '—' : value,
        style: TextStyle(
          fontSize: compact ? 18 : 12,
          fontWeight: FontWeight.w600,
          color: amber ? const Color(0xfffde68a) : Colors.white,
        ),
      );
      return compact
          ? Column(
              crossAxisAlignment: amber
                  ? CrossAxisAlignment.end
                  : CrossAxisAlignment.start,
              children: [
                Text(label, style: _muted),
                text,
              ],
            )
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(label, style: _muted),
                const SizedBox(width: 6),
                text,
              ],
            );
    }

    final arc = CustomPaint(painter: _SunArc(phase, compact));
    return WeatherGlassCard(
      blur: false,
      padding: EdgeInsets.all(compact ? 14 : 16),
      child: compact
          ? Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Flexible(child: clock('日出', rise)),
                Flexible(child: SizedBox(width: 112, height: 44, child: arc)),
                Flexible(child: clock('日落', set, amber: true)),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    _Label('日出日落'),
                    Text('UTC+8', style: _muted),
                  ],
                ),
                Center(child: SizedBox(width: 240, height: 72, child: arc)),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [clock('日出', rise), clock('日落', set, amber: true)],
                ),
              ],
            ),
    );
  }
}

class _SunArc extends CustomPainter {
  const _SunArc(this.phase, this.compact);
  final double? phase;
  final bool compact;
  @override
  void paint(Canvas c, Size s) {
    final width = compact ? 120.0 : 220.0, height = compact ? 44.0 : 74.0;
    final scale = math.min(s.width / width, s.height / height);
    c.save();
    c.translate((s.width - width * scale) / 2, (s.height - height * scale) / 2);
    c.scale(scale);
    final x0 = compact ? 14.0 : 28.0, x1 = width - x0;
    final y = compact ? 36.0 : 58.0, ctrl = compact ? 4.0 : 2.0;
    final dash = compact ? 2.0 : 3.0, start = compact ? 6.0 : 14.0;
    for (var x = start; x < width - start; x += dash * 2) {
      c.drawLine(
        Offset(x, y),
        Offset(x + dash, y),
        Paint()..color = const Color(0x33ffffff),
      );
    }
    c.drawPath(
      Path()
        ..moveTo(x0, y)
        ..quadraticBezierTo(width / 2, ctrl, x1, y),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = compact ? 2 : 2.5
        ..shader = compact
            ? null
            : const LinearGradient(
                colors: [
                  Color(0x66f59e0b),
                  Color(0xf2fde047),
                  Color(0x66fb923c),
                ],
              ).createShader(Rect.fromLTRB(x0, 0, x1, height))
        ..color = const Color(0xfffde047),
    );
    if (phase case final double t) {
      final p = Offset(x0 + (x1 - x0) * t, y + 2 * t * (1 - t) * (ctrl - y));
      if (!compact) {
        c.drawCircle(p, 6, Paint()..color = const Color(0x47fde047));
      }
      c.drawCircle(p, 3.5, Paint()..color = const Color(0xfffef08a));
    }
    c.restore();
  }

  @override
  bool shouldRepaint(_SunArc old) =>
      old.phase != phase || old.compact != compact;
}

class _Metric extends StatelessWidget {
  const _Metric(
    this.label,
    this.value,
    this.fraction,
    this.color, {
    this.wind = false,
    this.windDegrees,
  });
  final String label, value;
  final double? fraction, windDegrees;
  final Color color;
  final bool wind;
  @override
  Widget build(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    // All six tiles use the same text-scaled height, even when values differ.
    final height = math
        .max(
          88.0,
          52 +
              1.35 * (scaler.scale(11) + scaler.scale(20)) +
              (scaler.scale(20) - 20).clamp(0.0, double.infinity) * .35,
        )
        .ceilToDouble();
    final labelValue = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            color: Color(0xB3FFFFFF),
            fontSize: 11,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(height: 6),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(
            value,
            maxLines: 1,
            style: TextStyle(
              fontSize: wind ? 18 : 20,
              fontWeight: FontWeight.w600,
              fontFeatures: _nums,
            ),
          ),
        ),
      ],
    );
    return SizedBox(
      key: ValueKey('weather-home-metric-$label'),
      height: height,
      child: WeatherGlassCard(
        blur: false,
        padding: const EdgeInsets.all(14),
        child: wind
            ? Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(child: labelValue),
                  const SizedBox(width: 8),
                  SizedBox.square(
                    dimension: 34,
                    child: CustomPaint(
                      painter: _MetricCompass(windDegrees, color),
                    ),
                  ),
                ],
              )
            : Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  labelValue,
                  const SizedBox(height: 12),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(99),
                    child: SizedBox(
                      height: 6,
                      child: ColoredBox(
                        color: const Color(0x24FFFFFF),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: FractionallySizedBox(
                            widthFactor: fraction ?? 0,
                            child: ColoredBox(
                              color: color,
                              child: const SizedBox.expand(),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

class _MetricCompass extends CustomPainter {
  const _MetricCompass(this.degrees, this.color);
  final double? degrees;
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 28, size.height / 28);
    canvas.drawCircle(
      const Offset(14, 14),
      11,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2
        ..color = const Color(0x33FFFFFF),
    );
    final angle = degrees;
    if (angle != null && angle.isFinite && angle >= 0 && angle <= 360) {
      canvas.translate(14, 14);
      canvas.rotate(angle * math.pi / 180);
      canvas.translate(-14, -14);
      canvas.drawPath(
        Path()
          ..moveTo(14, 5)
          ..lineTo(17, 15)
          ..lineTo(14, 13)
          ..lineTo(11, 15)
          ..close(),
        Paint()..color = color,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_MetricCompass oldDelegate) =>
      oldDelegate.degrees != degrees || oldDelegate.color != color;
}

class _Index extends StatefulWidget {
  const _Index({super.key, required this.item});
  final ChinaWeatherIndex item;
  @override
  State<_Index> createState() => _IndexState();
}

class _IndexState extends State<_Index> {
  bool open = false, restored = false;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!restored) {
      open = PageStorage.maybeOf(context)?.readState(context) == true;
      restored = true;
    }
  }

  void toggle() {
    setState(() => open = !open);
    PageStorage.maybeOf(context)?.writeState(context, open);
  }

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    expanded: open,
    child: InkWell(
      onTap: toggle,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        decoration: BoxDecoration(
          color: open ? const Color(0x1AFFFFFF) : const Color(0x0EFFFFFF),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: open ? const Color(0x73FCD34D) : const Color(0x12FFFFFF),
          ),
        ),
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    widget.item.name,
                    style: const TextStyle(
                      fontSize: 11,
                      color: Color(0xA6FFFFFF),
                    ),
                  ),
                ),
                AnimatedRotation(
                  turns: open ? 0.5 : 0,
                  duration: const Duration(milliseconds: 180),
                  child: const Icon(
                    Icons.expand_more,
                    color: Color(0xB3FFFFFF),
                    size: 15,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              widget.item.level,
              style: const TextStyle(
                color: _accent,
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
            ),
            AnimatedSize(
              alignment: Alignment.topLeft,
              duration: const Duration(milliseconds: 180),
              child: open && widget.item.description.isNotEmpty
                  ? Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Divider(height: 1, color: Color(0x24FFFFFF)),
                          const SizedBox(height: 8),
                          Text(
                            widget.item.description,
                            style: const TextStyle(
                              fontSize: 11,
                              height: 1.6,
                              color: Color(0xCCFFFFFF),
                            ),
                          ),
                        ],
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
          ],
        ),
      ),
    ),
  );
}

class WeatherNearbyStation extends StatelessWidget {
  const WeatherNearbyStation({
    super.key,
    required this.stationText,
    required this.stationId,
    required this.timeText,
    required this.readings,
    required this.desktop,
    this.alarms = const [],
  });
  final String stationText, stationId, timeText;
  final List<(String, String)> readings;
  final bool desktop;
  final List<Widget> alarms;
  @override
  Widget build(BuildContext context) => DefaultTextStyle.merge(
    style: const TextStyle(
      color: Colors.white,
      fontSize: 13,
      fontFeatures: _nums,
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            if (desktop) ...[
              const Icon(Icons.sensors, size: 14, color: Color(0xff7dd3fc)),
              const SizedBox(width: 6),
            ],
            Expanded(
              child: Text(
                desktop ? '附近气象站' : '附近气象站 · $stationText',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: Color(0xCCFFFFFF),
                ),
              ),
            ),
            if (desktop && timeText.isNotEmpty)
              Text(
                '实况 $timeText',
                style: const TextStyle(fontSize: 10, color: Color(0xB3FFFFFF)),
              ),
            if (!desktop) Text('#$stationId', style: _muted),
          ],
        ),
        SizedBox(height: desktop ? 8 : 10),
        if (desktop) ...[
          Row(
            children: [
              Expanded(
                child: Text(
                  stationText,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              Text('#$stationId', style: _muted),
            ],
          ),
          const SizedBox(height: 8),
          const Divider(height: 1, color: Color(0x24FFFFFF)),
          const SizedBox(height: 10),
        ],
        _StationReadingGrid(
          columns: desktop ? 2 : 3,
          gap: 8,
          children: [
            for (final row in readings)
              DecoratedBox(
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: .055),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: const Color(0x12FFFFFF)),
                ),
                child: Padding(
                  padding: EdgeInsets.symmetric(
                    vertical: desktop ? 7 : 8,
                    horizontal: desktop ? 10 : 4,
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: desktop
                        ? CrossAxisAlignment.start
                        : CrossAxisAlignment.center,
                    children: [
                      Text(
                        row.$1,
                        textAlign: desktop ? TextAlign.start : TextAlign.center,
                        style: const TextStyle(
                          color: Color(0xB3FFFFFF),
                          fontSize: 10,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        row.$2,
                        textAlign: desktop ? TextAlign.start : TextAlign.center,
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: desktop
                              ? (row.$2.length > 10 ? 11.5 : 13.5)
                              : 12,
                          height: 1.25,
                          color: row.$1.contains('湿度')
                              ? const Color(0xffbae6fd)
                              : Colors.white,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
        if (!desktop && timeText.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text('实况 $timeText', style: _muted),
        ],
        ...alarms,
      ],
    ),
  );
}

class _StationReadingGrid extends StatelessWidget {
  const _StationReadingGrid({
    required this.columns,
    required this.children,
    this.gap = 8,
  });

  final int columns;
  final double gap;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    for (var i = 0; i < children.length; i += columns) {
      final slice = children.sublist(
        i,
        math.min(i + columns, children.length),
      );
      if (rows.isNotEmpty) {
        rows.add(SizedBox(height: gap));
      }
      rows.add(
        IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var j = 0; j < columns; j++) ...[
                if (j > 0) SizedBox(width: gap),
                Expanded(
                  child: j < slice.length ? slice[j] : const SizedBox.shrink(),
                ),
              ],
            ],
          ),
        ),
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: rows,
    );
  }
}
