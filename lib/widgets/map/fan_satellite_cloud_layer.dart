import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:maplibre/maplibre.dart' as ml;

import '../../services/sources/fan_satellite_cloud_service.dart';
import 'vector_basemap_gpu_overlays.dart';

class FanSatelliteCloudLayer extends StatefulWidget {
  const FanSatelliteCloudLayer({super.key, required this.frame});

  final FanSatelliteCloudFrame? frame;

  @override
  State<FanSatelliteCloudLayer> createState() => _FanSatelliteCloudLayerState();
}

class _FanSatelliteCloudLayerState extends State<FanSatelliteCloudLayer> {
  static int _nextGpuGroupSeq = 0;

  late final String _gpuGroupId = 'fan_sat_${++_nextGpuGroupSeq}';
  VectorBasemapGpuOverlayController? _activeGpuController;
  Uint8List? _gpuUploadedBytes;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncGpuBinding();
  }

  @override
  void didUpdateWidget(covariant FanSatelliteCloudLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncGpuBinding();
  }

  @override
  void dispose() {
    final controller = _activeGpuController;
    _activeGpuController = null;
    if (controller != null && !controller.isDisposed) {
      unawaited(controller.removeGroup(_gpuGroupId));
    }
    super.dispose();
  }

  void _syncGpuBinding() {
    final gpuScope = VectorBasemapGpuOverlayScope.maybeOf(context);
    final controller =
        gpuScope != null &&
            gpuScope.allowWeatherRasters &&
            !gpuScope.controller.isDisposed
        ? gpuScope.controller
        : null;

    if (!identical(controller, _activeGpuController)) {
      final previous = _activeGpuController;
      _activeGpuController = controller;
      _gpuUploadedBytes = null;
      if (previous != null && !previous.isDisposed) {
        unawaited(previous.removeGroup(_gpuGroupId));
      }
    }

    if (controller == null) return;

    final data = widget.frame;
    if (data == null || data.imageBytes.isEmpty) {
      if (_gpuUploadedBytes != null) {
        _gpuUploadedBytes = null;
        unawaited(controller.removeGroup(_gpuGroupId));
      }
      return;
    }

    if (identical(_gpuUploadedBytes, data.imageBytes)) return;

    final bytes = data.imageBytes;
    _gpuUploadedBytes = bytes;
    final sw = data.southWest;
    final ne = data.northEast;
    final quad = ml.LngLatQuad(
      topLeft: ml.Geographic(lon: sw.longitude, lat: ne.latitude),
      topRight: ml.Geographic(lon: ne.longitude, lat: ne.latitude),
      bottomRight: ml.Geographic(lon: ne.longitude, lat: sw.latitude),
      bottomLeft: ml.Geographic(lon: sw.longitude, lat: sw.latitude),
    );

    unawaited(
      controller.upsertProjectedImageFrame(
        groupId: _gpuGroupId,
        slot: VectorBasemapGpuLayerSlot.weatherRaster,
        bytes: bytes,
        coordinates: quad,
        opacity: 0.72,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final data = widget.frame;
    if (data == null) return const SizedBox.shrink();
    if (VectorBasemapGpuOverlayScope.useNativeLayersOf(context)) {
      return const SizedBox.shrink();
    }
    final bounds = LatLngBounds.fromPoints([data.southWest, data.northEast]);
    return OverlayImageLayer(
      overlayImages: [
        OverlayImage(
          key: ValueKey('fan-satellite-cloud-${data.time.toIso8601String()}'),
          bounds: bounds,
          imageProvider: MemoryImage(data.imageBytes),
          opacity: 0.72,
          gaplessPlayback: true,
          filterQuality: FilterQuality.medium,
        ),
      ],
    );
  }
}
