import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../models/weather_alert_badge_catalog.dart';
import '../../services/sources/china_weather_hourly_service.dart';
import '../map/weather_alert_map_layer.dart';
import 'china_weather_hourly_panel.dart';
import 'mobile_weather_home.dart';

typedef WeatherStatusAlert = ({String text, Color color});

/// A read-only view of the same observation used by the weather home.
class WeatherStatusEntry extends StatelessWidget {
  const WeatherStatusEntry({
    super.key,
    required this.state,
    required this.onPressed,
    this.stationTemperature,
    this.alerts = const [],
    this.scale = 1,
  });
  final ChinaWeatherHourlyState state;
  final VoidCallback onPressed;
  final double? stationTemperature;
  final List<WeatherStatusAlert> alerts;
  final double scale;

  @override
  Widget build(BuildContext context) {
    final current = state.current;
    final code = current?.weatherCode ?? '';
    final background = mobileWeatherBackground(code);
    final resolved = resolveChinaWeatherCondition(state);
    final temperature =
        chinaWeatherTemperature(current?.raw['temp']?.toString() ?? '') ??
        chinaWeatherTemperature(stationTemperature?.toString() ?? '');
    final condition = resolved.label;
    final label =
        '${condition.isEmpty ? '天气' : condition} '
        '${temperature?.toStringAsFixed(0) ?? '—'}℃';
    final Widget iconWidget = background == 'clear_night'
        ? Icon(
            Icons.nightlight_round,
            size: 18 * scale,
            color: const Color(0xFFFFDF9B),
          )
        : resolved.code.isEmpty
        ? Icon(
            Icons.cloud_queue_rounded,
            size: 18 * scale,
            color: const Color(0xFFFFDF9B),
          )
        : WeatherPrototypeGlyph(code: resolved.code, size: 18 * scale);
    return Tooltip(
      message: ['打开天气首页 · $label', for (final a in alerts) a.text].join('\n'),
      child: TextButton.icon(
        key: const ValueKey('desktop-weather-entry'),
        onPressed: onPressed,
        icon: iconWidget,
        label: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(label, maxLines: 1),
            if (alerts.isNotEmpty) ...[
              SizedBox(width: 10 * scale),
              Flexible(
                child: _WeatherAlerts(alerts: alerts, scale: scale),
              ),
            ],
          ],
        ),
        style: TextButton.styleFrom(
          foregroundColor: Colors.white.withValues(alpha: .85),
          textStyle: Theme.of(context).textTheme.bodyMedium
              ?.copyWith(fontSize: 12 * scale, fontWeight: FontWeight.w500),
          minimumSize: Size(0, 32 * scale),
          padding: EdgeInsets.symmetric(horizontal: 8 * scale),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        ),
      ),
    );
  }
}

class _WeatherAlerts extends StatefulWidget {
  const _WeatherAlerts({required this.alerts, required this.scale});

  final List<WeatherStatusAlert> alerts;
  final double scale;

  @override
  State<_WeatherAlerts> createState() => _WeatherAlertsState();
}

class _WeatherAlertsState extends State<_WeatherAlerts> {
  final _controller = PageController();
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _syncRotation();
  }

  @override
  void didUpdateWidget(_WeatherAlerts oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!listEquals(oldWidget.alerts, widget.alerts)) _syncRotation();
  }

  void _syncRotation() {
    _timer?.cancel();
    if (_controller.hasClients) _controller.jumpToPage(0);
    if (widget.alerts.length < 2) return;
    _timer = Timer.periodic(const Duration(seconds: 4), (_) {
      if (!_controller.hasClients || !TickerMode.valuesOf(context).enabled) {
        return;
      }
      _controller.nextPage(
        duration: const Duration(milliseconds: 320),
        curve: Curves.easeInOut,
      );
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scale = widget.scale;
    return SizedBox(
      width: 122 * scale,
      height: 24 * scale,
      child: PageView.builder(
        controller: _controller,
        scrollDirection: Axis.vertical,
        physics: const NeverScrollableScrollPhysics(),
        itemBuilder: (context, index) {
          final alert = widget.alerts[index % widget.alerts.length];
          final kind = weatherAlertSymbolForLabel(alert.text);
          return Row(
            children: [
              if (kind != null) ...[
                CustomPaint(
                  painter: WeatherAlertSymbolPainter(kind, alert.color),
                  size: Size.square(16 * scale),
                ),
                SizedBox(width: 4 * scale),
              ],
              Expanded(
                child: Text(
                  alert.text,
                  style: TextStyle(color: alert.color),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
