import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:intl/intl.dart';

import 'gpu_raster_tile_overlay.dart';
import 'vector_basemap_gpu_overlays.dart';

/// Displays the source's hourly 2 m temperature tiles at the current UTC hour.
class GlobalTemperatureLayer extends StatefulWidget {
  const GlobalTemperatureLayer({super.key});

  @override
  State<GlobalTemperatureLayer> createState() => _GlobalTemperatureLayerState();
}

class _GlobalTemperatureLayerState extends State<GlobalTemperatureLayer>
    with WidgetsBindingObserver {
  final _tileProvider = NetworkTileProvider();
  final _periodFormat = DateFormat('yyyyMMddHH', 'en_US');
  late String _period;
  Timer? _refresh;

  @override
  void initState() {
    super.initState();
    _period = _periodFormat.format(DateTime.now().toUtc());
    WidgetsBinding.instance.addObserver(this);
    _refreshAtNextHour();
  }

  void _refreshAtNextHour() {
    _refresh?.cancel();
    final now = DateTime.now().toUtc();
    final period = _periodFormat.format(now);
    if (period != _period) setState(() => _period = period);
    final nextHour = DateTime.utc(now.year, now.month, now.day, now.hour + 1);
    _refresh = Timer(nextHour.difference(now), _refreshAtNextHour);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refreshAtNextHour();
    if (state == AppLifecycleState.paused) _refresh?.cancel();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _refresh?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final urlTemplate =
        'https://weathermaps.weatherapi.com/tmp2m/tiles/'
        '$_period/{z}/{x}/{y}.png';
    return GpuRasterTileOverlay(
      groupId: 'global_temperature',
      slot: VectorBasemapGpuLayerSlot.temperature,
      sourceSignature: _period,
      minZoom: 0,
      maxZoom: 6,
      opacity: 0.75,
      directUrlTemplate: urlTemplate,
      localTileHandler: (z, x, y) => WeatherTileHttpFetcher.fetchTemplate(
        urlTemplate,
        z,
        x,
        y,
        defaultContentType: 'image/png',
      ),
      fallbackBuilder: (_) => TileLayer(
        urlTemplate: urlTemplate,
        userAgentPackageName: 'flutterrhythmquake/1.0',
        tileProvider: _tileProvider,
        maxNativeZoom: 6,
        panBuffer: 0,
        keepBuffer: 1,
        evictErrorTileStrategy: EvictErrorTileStrategy.dispose,
        tileDisplay: const TileDisplay.instantaneous(opacity: 0.75),
      ),
    );
  }
}
