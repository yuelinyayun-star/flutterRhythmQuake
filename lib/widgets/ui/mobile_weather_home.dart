import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/sources/china_weather_hourly_service.dart';
import 'china_weather_hourly_panel.dart';
import 'mobile_weather_home_details.dart';
import 'weather_glass_shadow.dart';
import 'weather_marquee.dart';
import 'weather_home_bento.dart';

/// Visual selection only. Source observations and forecast values are untouched.
String? mobileWeatherBackground(String code) {
  final value = code.trim().toLowerCase();
  if (!RegExp(r'^[dn]?\d{2,3}$').hasMatch(value)) return null;
  final night = value.startsWith('n');
  final number = int.tryParse(value.replaceFirst(RegExp(r'^[dn]'), ''));
  return switch (number) {
    0 => night ? 'clear_night' : 'clear_day',
    1 || 2 => night ? 'cloudy_night' : 'cloudy_day',
    4 || 5 => 'storm',
    6 || 13 || 14 || 15 || 16 || 17 || 26 || 27 || 28 || 302 => 'snow',
    3 ||
    7 ||
    8 ||
    9 ||
    10 ||
    11 ||
    12 ||
    19 ||
    21 ||
    22 ||
    23 ||
    24 ||
    25 ||
    301 => 'rain',
    18 || 20 || 29 || 30 || 31 || 32 || 49 || 53 || 54 || 55 || 56 || 57 || 58 => 'fog',
    _ => null,
  };
}

class MobileWeatherHome extends StatelessWidget {
  const MobileWeatherHome({
    super.key,
    required this.state,
    required this.station,
    required this.onMap,
    required this.onLayers,
    required this.onLocate,
    this.mapVisible = false,
    this.locationLabel = '',
    this.stationTemperature,
    this.stationTemperatureLabel = '',
    this.feelsLike,
    this.advice = const SizedBox.shrink(),
    this.details = const SizedBox.shrink(),
    this.forecastMessage,
    this.sourceText,
    this.now,
    this.mapOverlay,
    this.minuteRain,
    this.sectionTopInset = 0,
  });

  final ChinaWeatherHourlyState state;
  final Widget station, advice, details;
  final VoidCallback onMap, onLayers, onLocate;
  final bool mapVisible;
  final String locationLabel, stationTemperatureLabel;
  final double? stationTemperature, feelsLike;
  final String? forecastMessage, sourceText;
  final DateTime? now;
  final Widget? mapOverlay;
  final WeatherMinuteRainData? minuteRain;
  final double sectionTopInset;

  @override
  Widget build(BuildContext context) {
    final padding = MediaQuery.paddingOf(context);
    if (mapVisible) {
      if (mapOverlay != null) return mapOverlay!;
      return Align(
        alignment: Alignment.topCenter,
        child: Padding(
          padding: EdgeInsets.fromLTRB(16, padding.top + 76, 16, 0),
          child: WeatherGlassCard(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            child: Row(
              children: [
                TextButton.icon(
                  key: const ValueKey('weather-map-back'),
                  onPressed: onMap,
                  icon: const Icon(Icons.arrow_back_rounded, size: 20),
                  label: const Text('天气首页'),
                  style: TextButton.styleFrom(foregroundColor: Colors.white),
                ),
                const Spacer(),
                _WeatherAction(
                  icon: Icons.my_location_rounded,
                  tooltip: '回到所在地',
                  onPressed: onLocate,
                ),
                _WeatherAction(
                  icon: Icons.tune_rounded,
                  tooltip: '气象图层与预警设置',
                  onPressed: onLayers,
                ),
              ],
            ),
          ),
        ),
      );
    }
    final current = state.current;
    final city = current?.cityName.isNotEmpty == true
        ? current!.cityName
        : state.areaName.isNotEmpty
        ? state.areaName
        : locationLabel;
    final cityTemperature = chinaWeatherTemperature(
      current?.raw['temp']?.toString() ?? '',
    );
    final fallback = stationTemperature;
    final temperature =
        cityTemperature ??
        (fallback != null && fallback.isFinite && fallback.abs() < 100
            ? fallback
            : null);
    final day = state.outlook?.today(now ?? DateTime.now());
    final high = day == null ? null : chinaWeatherTemperature(day.high);
    final low = day == null ? null : chinaWeatherTemperature(day.low);
    final background = mobileWeatherBackground(current?.weatherCode ?? '');
    final resolvedCondition = resolveChinaWeatherCondition(state, now: now);
    final conditionLabel = resolvedCondition.label;
    final heroStyle =
        (Theme.of(context).textTheme.bodyMedium ?? const TextStyle()).copyWith(
          color: Colors.white,
          height: 1.35,
          letterSpacing: 0,
          fontFeatures: const [ui.FontFeature.tabularFigures()],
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
    return Stack(
      fit: StackFit.expand,
      children: [
        WeatherHomeBackdrop(
          key: const ValueKey('mobile-weather-home-background'),
          background: background,
        ),
        Positioned.fill(
          top: padding.top + sectionTopInset,
          child: _ScrollingWeatherHome(
            bottom: padding.bottom,
            style: heroStyle.copyWith(
              fontSize: 14,
              fontFeatures: const [ui.FontFeature.tabularFigures()],
            ),
            summary: [
              if (city.isNotEmpty) city,
              [
                if (temperature != null) '${temperature.toStringAsFixed(0)}°',
                if (conditionLabel.isNotEmpty) conditionLabel,
              ].join(' '),
            ].where((part) => part.isNotEmpty).join(' · '),
            actions: [
              WeatherPrototypeButton(
                round: true,
                icon: Icons.my_location,
                tooltip: '回到所在地',
                onPressed: onLocate,
              ),
              WeatherPrototypeButton(
                round: true,
                icon: Icons.tune,
                tooltip: '气象图层与预警设置',
                onPressed: onLayers,
              ),
              WeatherPrototypeButton(
                round: true,
                emphasis: true,
                key: const ValueKey('mobile-weather-map-entry'),
                icon: Icons.map_outlined,
                tooltip: '气象地图',
                onPressed: onMap,
              ),
            ],
            hero: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  city.isEmpty ? '等待定位信息' : city,
                  key: const ValueKey('weather-home-city'),
                  textAlign: TextAlign.center,
                  style: heroStyle.copyWith(
                    shadows: weatherHeroShadows,
                    fontSize: 26,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  temperature == null
                      ? '—°'
                      : '${temperature.toStringAsFixed(0)}°',
                  key: const ValueKey('weather-home-temperature'),
                  textAlign: TextAlign.center,
                  style: heroStyle.copyWith(
                    shadows: weatherHeroShadows,
                    fontFeatures: const [ui.FontFeature.tabularFigures()],
                    fontSize: 84,
                    height: 1.02,
                    letterSpacing: -4,
                    fontWeight: FontWeight.w300,
                  ),
                ),
                Text(
                  conditionLabel.isNotEmpty
                      ? conditionLabel
                      : (state.loading || state.currentLoading
                            ? '正在获取天气状况…'
                            : '天气状况暂不可用'),
                  key: const ValueKey('weather-home-condition'),
                  textAlign: TextAlign.center,
                  style: heroStyle.copyWith(
                    shadows: weatherHeroShadows,
                    fontSize: 18,
                  ),
                ),
                const SizedBox(height: 6),
                if (high != null || low != null || feelsLike != null)
                  Text(
                    [
                      if (high != null) '最高 ${high.toStringAsFixed(0)}°',
                      if (low != null) '最低 ${low.toStringAsFixed(0)}°',
                      if (feelsLike case final feels?
                          when feels.isFinite && feels.abs() < 100)
                        '体感 ${feels.toStringAsFixed(0)}°',
                    ].join(' · '),
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      shadows: weatherHeroShadows,
                      color: Color(0xD9FFFFFF),
                      fontSize: 13,
                    ),
                  ),
                const SizedBox(height: 10),
                if (current != null && weatherAqiText(current) != '—')
                  Center(
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: const Color(0x52101724),
                          border: Border.all(color: const Color(0x24FFFFFF)),
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 4,
                          ),
                          child: Text(
                            '空气质量 ${weatherAqiText(current)}',
                            style: TextStyle(
                              shadows: weatherHeroShadows,
                              color: weatherAqiColor(current),
                              fontSize: 11,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                if (current != null)
                  Text(
                    '${current.date} ${current.time} 更新 · UTC+8',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      shadows: weatherHeroShadows,
                      color: Color(0xB3FFFFFF),
                      fontSize: 10,
                    ),
                  ),
                if (cityTemperature == null &&
                    temperature != null &&
                    stationTemperatureLabel.isNotEmpty)
                  Text(
                    '$stationTemperatureLabel · 气象站实况',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      shadows: weatherHeroShadows,
                      color: Color(0xB3FFFFFF),
                      fontSize: 10,
                    ),
                  ),
              ],
            ),
            body: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const WeatherHomeAlertCard(compact: true),
                advice,
                WeatherMinuteRainBento(data: minuteRain, compact: true),
                if (forecastMessage != null)
                  WeatherGlassCard(
                    blur: false,
                    child: Text(
                      forecastMessage!,
                      style: const TextStyle(color: Colors.white70),
                    ),
                  )
                else
                  WeatherGlassCard(
                    blur: false,
                    padding: const EdgeInsets.all(14),
                    child: ChinaWeatherHourlyPanel(
                      state: state,
                      now: now,
                      compact: true,
                      scrollKey: const PageStorageKey(
                        'weather-home-hourly-scroll',
                      ),
                      showChart: true,
                      maxHours: 17,
                      showTopDivider: false,
                      showSource: false,
                    ),
                  ),
                if (details is MobileWeatherHomeDetails) ...[
                  const SizedBox(height: 14),
                  (details as MobileWeatherHomeDetails).forPrototype(
                    desktop: false,
                    nearby: stationCard,
                  ),
                ] else ...[
                  if (details is! SizedBox) ...[
                    const SizedBox(height: 14),
                    details,
                  ],
                  const SizedBox(height: 14),
                  stationCard,
                ],
                if (sourceText != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 18),
                    child: Text(
                      sourceText!,
                      key: const ValueKey('mobile-weather-source'),
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Color(0xB3FFFFFF),
                        fontSize: 10,
                        height: 1.5,
                      ),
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

/// Match the four HTML atmospheres; other observed conditions retain their
/// existing art. Missing weather stays neutral rather than looking like fog.
class WeatherHomeBackdrop extends StatelessWidget {
  const WeatherHomeBackdrop({
    super.key,
    required this.background,
    this.desktop = false,
  });
  final String? background;
  final bool desktop;

  @override
  Widget build(BuildContext context) {
    final kind = background;
    const neutral = Color(0xFF1B2638);
    if (kind == null) return const ColoredBox(color: neutral);
    final bright = const {'clear_day', 'cloudy_day', 'snow'}.contains(kind);
    final width = desktop
        ? 1600
        : (MediaQuery.sizeOf(context).width *
                  MediaQuery.devicePixelRatioOf(context))
              .round()
              .clamp(320, 900);
    return ColoredBox(
      color: neutral,
      child: Stack(
        fit: StackFit.expand,
        children: [
          RepaintBoundary(
            child: Image.asset(
              'assets/images/weather/$kind.png',
              key: ValueKey('weather-background-$kind'),
              alignment: desktop ? Alignment.center : Alignment.topCenter,
              fit: BoxFit.cover,
              cacheWidth: width,
              gaplessPlayback: true,
              excludeFromSemantics: true,
            ),
          ),
          IgnorePointer(
            child: DecoratedBox(
              key: const ValueKey('weather-background-scrim'),
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: const [0, .52, 1],
                  colors: bright
                      ? const [
                          Color(0x6B0F172A),
                          Color(0x590F172A),
                          Color(0xA60B1220),
                        ]
                      : const [
                          Color(0x380F172A),
                          Color(0x470F172A),
                          Color(0x8C0B1220),
                        ],
                ),
              ),
            ),
          ),
          if (bright)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              height: desktop ? 128 : 182,
              child: const IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Color(0x550B1220), Color(0x000B1220)],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

const weatherHeroShadows = [
  Shadow(color: Color(0x59000000), blurRadius: 12, offset: Offset(0, 2)),
];

class WeatherGlassCard extends StatelessWidget {
  const WeatherGlassCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
    this.blur = true,
  });
  final Widget child;
  final EdgeInsets padding;

  /// True: live BackdropFilter glass (over moving content, e.g. the map).
  /// False: plain translucent fill — use only over the static pre-blurred
  /// weather backdrop, where live glass would be visually identical.
  final bool blur;

  Widget _card(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: blur ? const Color(0x44202C40) : const Color(0x6B0F172A),
      borderRadius: BorderRadius.circular(22),
      border: Border.all(
        color: blur ? const Color(0x24FFFFFF) : const Color(0x2BFFFFFF),
        width: blur ? .7 : 1,
      ),
    ),
    child: Material(
      type: MaterialType.transparency,
      textStyle: DefaultTextStyle.of(context).style,
      child: Padding(padding: padding, child: child),
    ),
  );
  @override
  Widget build(BuildContext context) => blur
      ? ClipRRect(
          borderRadius: BorderRadius.circular(22),
          child: BackdropFilter.grouped(
            filter: ui.ImageFilter.blur(sigmaX: 8, sigmaY: 8),
            child: _card(context),
          ),
        )
      : WeatherGlassOuterShadow(child: _card(context));
}

/// Bakes blur(sigma 8) of the weather art once per (asset, width bucket) and
/// paints it cover with the given alignment, mirroring the visible background
/// image. The weather backdrop is static, so glass cards read this pre-baked
/// layer through plain translucent fills instead of live BackdropFilters.
/// Edges fading into the solid base color match what a live backdrop blur
/// would sample underneath.
class WeatherFrozenBackdrop extends StatefulWidget {
  const WeatherFrozenBackdrop({
    super.key,
    required this.asset,
    this.alignment = Alignment.topCenter,
    this.decodeWidth,
    this.prototypeAtmosphere = false,
  });
  final String asset;
  final Alignment alignment;
  final bool prototypeAtmosphere;

  /// Fixed decode width. Null: responsive clamp(320, 900) like the visible
  /// background image.
  final int? decodeWidth;
  @override
  State<WeatherFrozenBackdrop> createState() => _WeatherGlassBackdropState();
}

class _WeatherGlassBackdropState extends State<WeatherFrozenBackdrop> {
  static const _blurSigma = 8.0;
  static final Map<String, ui.Image> _cache = {};
  static const _cacheLimit = 12;

  ui.Image? _image;
  String? _key;
  int _generation = 0;
  bool _baking = false;
  String? _pendingKey;

  @override
  void didUpdateWidget(covariant WeatherFrozenBackdrop old) {
    super.didUpdateWidget(old);
    if (old.asset != widget.asset) _scheduleBake();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _scheduleBake();
  }

  String get _targetKey {
    final width =
        widget.decodeWidth ??
        (MediaQuery.sizeOf(context).width *
                MediaQuery.devicePixelRatioOf(context))
            .round()
            .clamp(320, 900);
    return '${widget.asset}@$width';
  }

  void _scheduleBake() {
    if (widget.prototypeAtmosphere) return;
    final key = _targetKey;
    if (key == _key) return;
    final cached = _cache[key];
    if (cached != null) {
      _generation++;
      setState(() {
        _image = cached;
        _key = key;
      });
      return;
    }
    _pendingKey = key;
    if (_baking) return;
    _baking = true;
    _runBake();
  }

  Future<void> _runBake() async {
    while (mounted && _pendingKey != null) {
      final key = _pendingKey!;
      _pendingKey = null;
      final split = key.lastIndexOf('@');
      final asset = key.substring(0, split);
      final width = int.parse(key.substring(split + 1));
      final generation = ++_generation;
      try {
        final image = await _bake(asset, width);
        if (!mounted || generation != _generation) continue;
        if (_cache.length >= _cacheLimit) {
          for (final stale
              in _cache.keys.take(_cache.length - _cacheLimit + 1).toList()) {
            _cache.remove(stale);
          }
        }
        _cache[key] = image;
        setState(() {
          _image = image;
          _key = key;
        });
      } catch (_) {
        // Keep the previous image; glass falls back to tint-only cards.
      }
    }
    _baking = false;
  }

  static Future<ui.Image> _bake(String asset, int width) async {
    final data = await rootBundle.load(asset);
    final codec = await ui.instantiateImageCodec(
      data.buffer.asUint8List(),
      targetWidth: width,
    );
    final frame = await codec.getNextFrame();
    final src = frame.image;
    try {
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      canvas.drawImage(
        src,
        ui.Offset.zero,
        Paint()
          ..imageFilter = ui.ImageFilter.blur(
            sigmaX: _blurSigma,
            sigmaY: _blurSigma,
          ),
      );
      return recorder.endRecording().toImageSync(src.width, src.height);
    } finally {
      src.dispose();
    }
  }

  @override
  void dispose() {
    _generation++;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.prototypeAtmosphere) {
      return RepaintBoundary(
        child: CustomPaint(
          size: Size.infinite,
          painter: _PrototypeAtmosphere(widget.asset),
        ),
      );
    }
    final image = _image;
    if (image == null) return const SizedBox.expand();
    return RepaintBoundary(
      child: CustomPaint(
        size: Size.infinite,
        painter: _BackdropPainter(image, widget.alignment),
      ),
    );
  }
}

class _BackdropPainter extends CustomPainter {
  _BackdropPainter(this.image, this.alignment);
  final ui.Image image;
  final Alignment alignment;
  @override
  void paint(Canvas canvas, Size size) {
    paintImage(
      canvas: canvas,
      rect: ui.Offset.zero & size,
      image: image,
      alignment: alignment,
      fit: BoxFit.cover,
      filterQuality: FilterQuality.medium,
    );
  }

  @override
  bool shouldRepaint(_BackdropPainter old) =>
      old.image != image || old.alignment != alignment;
}

class _WeatherAction extends StatelessWidget {
  const _WeatherAction({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
  });
  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;
  @override
  Widget build(BuildContext context) => IconButton(
    constraints: const BoxConstraints.tightFor(width: 34, height: 34),
    padding: const EdgeInsets.all(9),
    iconSize: 16,
    tooltip: tooltip,
    style: IconButton.styleFrom(
      backgroundColor: Colors.white.withValues(alpha: .10),
      tapTargetSize: MaterialTapTargetSize.padded,
      maximumSize: const Size(36, 36),
      minimumSize: const Size(32, 32),
    ),
    onPressed: onPressed,
    color: Colors.white,
    icon: Icon(icon),
  );
}

class _ScrollingWeatherHome extends StatefulWidget {
  const _ScrollingWeatherHome({
    required this.bottom,
    required this.style,
    required this.summary,
    required this.actions,
    required this.hero,
    required this.body,
  });
  final double bottom;
  final TextStyle style;
  final String summary;
  final List<Widget> actions;
  final Widget hero, body;
  @override
  State<_ScrollingWeatherHome> createState() => _ScrollingWeatherHomeState();
}

class _ScrollingWeatherHomeState extends State<_ScrollingWeatherHome> {
  late final ScrollController _controller = ScrollController(
    onAttach: (_) {
      // PageStorage may restore the scroll position without a change event.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() {});
      });
    },
  );
  double get _ratio => _controller.hasClients
      ? (_controller.offset / 120).clamp(0.0, 1.0).toDouble()
      : 0;
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => DefaultTextStyle(
    style: widget.style,
    child: Column(
      children: [
        AnimatedBuilder(
          animation: _controller,
          builder: (context, child) {
            final p = Curves.easeOut.transform(
              ((_ratio * 120 - 68) / 36).clamp(0.0, 1.0).toDouble(),
            );
            return SizedBox(
              key: const ValueKey('mobile-weather-prototype-toolbar'),
              height: 58,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 10),
                child: Row(
                  children: [
                    Expanded(
                      child: Stack(
                        alignment: Alignment.centerLeft,
                        children: [
                          ExcludeSemantics(
                            excluding: p >= .5,
                            child: Opacity(
                              opacity: 1 - p,
                              child: const Text(
                                '当地天气',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Colors.white70,
                                  shadows: weatherHeroShadows,
                                ),
                              ),
                            ),
                          ),
                          ExcludeSemantics(
                            excluding: p < .5,
                            child: Opacity(
                              key: const ValueKey(
                                'mobile-weather-compact-summary',
                              ),
                              opacity: p,
                              child: Transform.translate(
                                offset: Offset(0, -4 * (1 - p)),
                                child: Text(
                                  widget.summary.isEmpty
                                      ? '当地天气'
                                      : widget.summary,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w600,
                                    shadows: weatherHeroShadows,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    for (var i = 0; i < widget.actions.length; i++) ...[
                      if (i > 0) const SizedBox(width: 6),
                      widget.actions[i],
                    ],
                  ],
                ),
              ),
            );
          },
        ),
        Expanded(
          child: SingleChildScrollView(
            key: const PageStorageKey('mobile-weather-home-scroll'),
            controller: _controller,
            padding: EdgeInsets.fromLTRB(16, 8, 16, widget.bottom + 32),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                AnimatedBuilder(
                  animation: _controller,
                  child: widget.hero,
                  builder: (context, child) {
                    final p = _ratio;
                    return Opacity(
                      opacity: (1 - 1.15 * p).clamp(.08, 1).toDouble(),
                      child: Transform.translate(
                        offset: Offset(0, -14 * p),
                        child: Transform.scale(
                          scale: 1 - .06 * p,
                          child: child,
                        ),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 14),
                widget.body,
              ],
            ),
          ),
        ),
      ],
    ),
  );
}

class _PrototypeAtmosphere extends CustomPainter {
  const _PrototypeAtmosphere(this.kind);
  final String kind;

  @override
  void paint(Canvas canvas, Size s) {
    final (colors, stops, glows) = switch (kind) {
      'clear_day' => (
        const [Color(0xff1d5fa7), Color(0xff2772bd), Color(0xff163b6d)],
        const [0.0, .45, 1.0],
        const [
          (78.0, 14.0, 36.0, 36.0, Color(0x59fde047)),
          (25.0, 25.0, 54.0, 36.0, Color(0x7360a5fa)),
        ],
      ),
      'clear_night' => (
        const [Color(0xff0b132b), Color(0xff162246), Color(0xff090e1f)],
        const [0.0, .52, 1.0],
        const [
          (75.0, 18.0, 40.0, 40.0, Color(0x40818cf8)),
          (20.0, 80.0, 50.0, 50.0, Color(0x4d1e40af)),
        ],
      ),
      'rain' || 'storm' => (
        const [Color(0xff273449), Color(0xff1d293d), Color(0xff111827)],
        const [0.0, .5, 1.0],
        const [
          (30.0, 10.0, 51.0, 30.0, Color(0x5c64748b)),
          (80.0, 90.0, 45.5, 39.0, Color(0x611e3a8a)),
        ],
      ),
      _ => (
        const [Color(0xff4b5668), Color(0xff374152), Color(0xff232c3b)],
        const [0.0, .46, 1.0],
        const [
          (22.0, 15.0, 49.6, 34.1, Color(0x57bac6d6)),
          (82.0, 85.0, 45.5, 32.5, Color(0x73475569)),
        ],
      ),
    };
    final fog = colors.first == const Color(0xff4b5668);
    final dx = fog ? .2588190451 : .1736481777;
    final dy = fog ? .9659258263 : .9848077530;
    final center = (Offset.zero & s).center;
    final half = (s.width * dx + s.height * dy) / 2;
    final axis = Offset(dx, dy) * half;
    canvas.drawRect(
      Offset.zero & s,
      Paint()
        ..shader = ui.Gradient.linear(
          center - axis,
          center + axis,
          colors,
          stops,
        ),
    );
    for (final (x, y, rx, ry, color) in glows.reversed) {
      final paint = Paint()
        ..shader = ui.Gradient.radial(Offset.zero, 1, [
          color,
          color.withValues(alpha: 0),
        ]);
      canvas.save();
      canvas.translate(s.width * x / 100, s.height * y / 100);
      canvas.scale(s.width * rx / 100, s.height * ry / 100);
      canvas.drawCircle(Offset.zero, 1, paint);
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_PrototypeAtmosphere oldDelegate) =>
      oldDelegate.kind != kind;
}

class WeatherPrototypeButton extends StatelessWidget {
  const WeatherPrototypeButton({
    super.key,
    required this.icon,
    required this.onPressed,
    this.label,
    this.tooltip,
    this.round = false,
    this.emphasis = false,
  });
  final IconData icon;
  final VoidCallback onPressed;
  final String? label, tooltip;
  final bool round, emphasis;
  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(round ? 99 : 12);
    final button = Material(
      color: emphasis ? const Color(0x660F172A) : const Color(0x470F172A),
      shape: RoundedRectangleBorder(
        borderRadius: radius,
        side: const BorderSide(color: Color(0x2BFFFFFF)),
      ),
      child: InkWell(
        borderRadius: radius,
        onTap: onPressed,
        child: label == null
            ? SizedBox.square(
                dimension: 32,
                child: Icon(icon, size: 16, color: Colors.white),
              )
            : Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(icon, size: 14, color: Colors.white),
                    const SizedBox(width: 6),
                    Text(
                      label!,
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.white,
                        fontWeight: emphasis
                            ? FontWeight.w600
                            : FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
      ),
    );
    return tooltip == null ? button : Tooltip(message: tooltip!, child: button);
  }
}
