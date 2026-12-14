import 'package:flutter/material.dart';

import '../../services/sources/china_weather_hourly_service.dart';
import 'china_weather_hourly_panel.dart';
import 'mobile_weather_home.dart';
import 'mobile_weather_home_details.dart';
import 'weather_marquee.dart';
import 'weather_home_bento.dart';

/// Keeps the one map mounted while the desktop weather workspace is open.
class DesktopWeatherWorkspace extends StatelessWidget {
  const DesktopWeatherWorkspace({
    super.key,
    required this.active,
    required this.mapVisible,
    required this.map,
    this.weather,
  });
  final bool active, mapVisible;
  final Widget map;
  final Widget? weather;
  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      Offstage(
        offstage: active && !mapVisible,
        child: TickerMode(enabled: !active || mapVisible, child: map),
      ),
      if (active && weather != null) Positioned.fill(child: weather!),
    ],
  );
}

/// Desktop layout for the existing weather home, without mobile navigation.
class DesktopWeatherHome extends StatelessWidget {
  const DesktopWeatherHome({
    super.key,
    required this.state,
    required this.station,
    required this.onBack,
    required this.onMap,
    required this.onLocate,
    required this.onLayers,
    this.stationTemperature,
    this.stationLabel = '',
    this.locationLabel = '',
    this.feelsLike,
    this.details = const SizedBox.shrink(),
    this.advice = const SizedBox.shrink(),
    this.minuteRain,
    this.forecastMessage,
    this.sourceText,
    this.now,
  });
  final ChinaWeatherHourlyState state;
  final Widget station, details, advice;
  final VoidCallback onBack, onMap, onLocate, onLayers;
  final double? stationTemperature, feelsLike;
  final String stationLabel, locationLabel;
  final String? forecastMessage, sourceText;
  final DateTime? now;
  final WeatherMinuteRainData? minuteRain;

  @override
  Widget build(BuildContext context) {
    final current = state.current;
    final city = current?.cityName.isNotEmpty == true
        ? current!.cityName
        : state.areaName.isNotEmpty
        ? state.areaName
        : locationLabel;
    final cityTemperature = chinaWeatherTemperature(
      current?.raw['temp']?.toString() ?? '',
    );
    final temperature =
        cityTemperature ??
        chinaWeatherTemperature(stationTemperature?.toString() ?? '');
    final today = state.outlook?.today(now ?? DateTime.now());
    final high = chinaWeatherTemperature(today?.high ?? '');
    final low = chinaWeatherTemperature(today?.low ?? '');
    final background = mobileWeatherBackground(current?.weatherCode ?? '');
    final resolvedCondition = resolveChinaWeatherCondition(state, now: now);
    final conditionText = resolvedCondition.label.isNotEmpty
        ? resolvedCondition.label
        : (state.loading || state.currentLoading
              ? '正在获取天气状况…'
              : '天气状况暂不可用');
    final summary = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          city.isEmpty ? '等待定位信息' : city,
          key: const ValueKey('weather-home-city'),
          textAlign: TextAlign.center,
          style: const TextStyle(
            shadows: weatherHeroShadows,
            fontSize: 22,
            height: 1.2,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          '${temperature?.toStringAsFixed(0) ?? '—'}°',
          key: const ValueKey('weather-home-temperature'),
          textAlign: TextAlign.center,
          style: const TextStyle(
            shadows: weatherHeroShadows,
            fontSize: 74,
            height: 1.02,
            letterSpacing: -3,
            fontWeight: FontWeight.w300,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          conditionText,
          key: const ValueKey('weather-home-condition'),
          textAlign: TextAlign.center,
          style: const TextStyle(
            shadows: weatherHeroShadows,
            fontSize: 16,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(height: 6),
        if (high != null ||
            low != null ||
            (feelsLike != null &&
                feelsLike!.isFinite &&
                feelsLike!.abs() < 100))
          Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 10,
            runSpacing: 2,
            children: [
              if (high != null || low != null)
                Text(
                  [
                    if (high != null) '最高 ${high.toStringAsFixed(0)}°',
                    if (low != null) '最低 ${low.toStringAsFixed(0)}°',
                  ].join(' · '),
                  style: const TextStyle(
                    shadows: weatherHeroShadows,
                    fontSize: 12.5,
                    color: Color(0xD9FFFFFF),
                  ),
                ),
              if (feelsLike case final feels?
                  when feels.isFinite && feels.abs() < 100) ...[
                if (high != null || low != null)
                  const Text(
                    '|',
                    style: TextStyle(
                      shadows: weatherHeroShadows,
                      fontSize: 12.5,
                      color: Color(0x57FFFFFF),
                    ),
                  ),
                Text(
                  '体感 ${feels.toStringAsFixed(0)}°',
                  style: const TextStyle(
                    shadows: weatherHeroShadows,
                    fontSize: 12.5,
                    color: Color(0xD9FFFFFF),
                  ),
                ),
              ],
            ],
          ),
        if (current != null && weatherAqiText(current) != '—') ...[
          const SizedBox(height: 8),
          Center(
            child: DecoratedBox(
              key: const ValueKey('weather-home-hero-aqi'),
              decoration: BoxDecoration(
                color: const Color(0x52101724),
                border: Border.all(color: const Color(0x24FFFFFF)),
                borderRadius: BorderRadius.circular(24),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 11,
                  vertical: 3,
                ),
                child: Text(
                  '空气质量 ${weatherAqiText(current)}',
                  style: TextStyle(
                    shadows: weatherHeroShadows,
                    color: weatherAqiColor(current),
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ),
          ),
        ],
        const SizedBox(height: 8),
        if (current != null)
          Text(
            '${current.date} ${current.time} 更新 · UTC+8',
            textAlign: TextAlign.center,
            style: const TextStyle(
              shadows: weatherHeroShadows,
              color: Color(0xB3FFFFFF),
              fontSize: 11,
            ),
          ),
        if (cityTemperature == null &&
            temperature != null &&
            stationLabel.isNotEmpty)
          Text(
            '$stationLabel · 气象站实况',
            textAlign: TextAlign.center,
            style: const TextStyle(
              shadows: weatherHeroShadows,
              color: Color(0xB3FFFFFF),
              fontSize: 11,
            ),
          ),
      ],
    );
    final stationCard = WeatherGlassCard(
      blur: false,
      padding: const EdgeInsets.all(14),
      child: station is WeatherNearbyStation
          ? station
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '附近气象站',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 10),
                station,
              ],
            ),
    );
    final forecast = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const WeatherHomeAlertCard(),
        advice,
        WeatherMinuteRainBento(data: minuteRain),
        WeatherGlassCard(
          blur: false,
          child: forecastMessage != null
              ? Text(
                  forecastMessage!,
                  style: const TextStyle(color: Colors.white70),
                )
              : ChinaWeatherHourlyPanel(
                  state: state,
                  now: now,
                  showChart: true,
                  maxHours: 17,
                  showSource: false,
                  showTopDivider: false,
                ),
        ),
        if (details is! SizedBox) ...[
          const SizedBox(height: 16),
          if (details case final MobileWeatherHomeDetails pane)
            pane.forPrototype(desktop: true)
          else
            details,
        ],
      ],
    );

    return Stack(
      fit: StackFit.expand,
      children: [
        WeatherHomeBackdrop(background: background, desktop: true),
        SafeArea(
          child: DefaultTextStyle(
            style: (Theme.of(context).textTheme.bodyMedium ?? const TextStyle())
                .copyWith(
                  color: Colors.white,
                  fontSize: 14,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  height: 1.35,
                ),
            child: Column(
              children: [
                SizedBox(
                  key: const ValueKey('desktop-weather-prototype-toolbar'),
                  height: 56,
                  child: DecoratedBox(
                    decoration: const BoxDecoration(
                      color: Color(0x26000000),
                      border: Border(
                        bottom: BorderSide(color: Color(0x1AFFFFFF)),
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: Row(
                        children: [
                          WeatherPrototypeButton(
                            key: const ValueKey('desktop-weather-back'),
                            icon: Icons.west,
                            label: '返回地震',
                            onPressed: onBack,
                          ),
                          const SizedBox(width: 12),
                          const Expanded(
                            child: Text(
                              '当地天气',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w500,
                                color: Color(0xBFFFFFFF),
                              ),
                            ),
                          ),
                          WeatherPrototypeButton(
                            icon: Icons.my_location,
                            tooltip: '回到所在地',
                            onPressed: onLocate,
                          ),
                          const SizedBox(width: 8),
                          WeatherPrototypeButton(
                            icon: Icons.tune,
                            tooltip: '气象图层与预警设置',
                            onPressed: onLayers,
                          ),
                          const SizedBox(width: 8),
                          WeatherPrototypeButton(
                            key: const ValueKey('weather-home-open-map'),
                            icon: Icons.map_outlined,
                            label: '气象地图',
                            emphasis: true,
                            onPressed: onMap,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final wide = constraints.maxWidth >= 900;
                      final stationAndSource = Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          stationCard,
                          if (sourceText != null)
                            Padding(
                              padding: const EdgeInsets.only(top: 12),
                              child: Text(
                                sourceText!,
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                  color: Color(0xB3FFFFFF),
                                  fontSize: 10,
                                ),
                              ),
                            ),
                        ],
                      );
                      Widget left(double minHeight) => ConstrainedBox(
                        constraints: BoxConstraints(minHeight: minHeight),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(
                                top: 4,
                                bottom: 14,
                              ),
                              child: summary,
                            ),
                            stationAndSource,
                          ],
                        ),
                      );
                      const scrollKey = PageStorageKey(
                        'desktop-weather-home-scroll',
                      );
                      if (!wide) {
                        return SingleChildScrollView(
                          key: scrollKey,
                          padding: const EdgeInsets.all(20),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              left(0),
                              const SizedBox(height: 20),
                              forecast,
                            ],
                          ),
                        );
                      }
                      final leftWidth = (constraints.maxWidth * 0.30).clamp(
                        328.0,
                        380.0,
                      );
                      return Row(
                        key: const ValueKey('desktop-weather-columns'),
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Container(
                            width: leftWidth,
                            decoration: BoxDecoration(
                              border: Border(
                                right: BorderSide(
                                  color: Colors.white.withValues(alpha: .10),
                                ),
                              ),
                            ),
                            child: SingleChildScrollView(
                              primary: false,
                              padding: const EdgeInsets.fromLTRB(
                                18,
                                14,
                                18,
                                14,
                              ),
                              child: left(
                                (constraints.maxHeight - 28)
                                    .clamp(0.0, double.infinity)
                                    .toDouble(),
                              ),
                            ),
                          ),
                          Expanded(
                            child: SingleChildScrollView(
                              key: scrollKey,
                              padding: const EdgeInsets.all(20),
                              child: forecast,
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
