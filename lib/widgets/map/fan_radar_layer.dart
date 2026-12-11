import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:maplibre/maplibre.dart' as ml;

import '../../services/sources/fan_radar_service.dart';
import 'vector_basemap_gpu_overlays.dart';

/// Cache identity is the original byte buffer, as with MemoryImage. Desktop
/// consumes the already validated pixels; an Android handoff decodes locally.
class RadarFrameImage extends ImageProvider<RadarFrameImage> {
  const RadarFrameImage(this.frame);
  final FanRadarFrame frame;

  @override
  Future<RadarFrameImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    RadarFrameImage key,
    ImageDecoderCallback decode,
  ) {
    final validated = frame.validatedImage?.take();
    return OneFrameImageStreamCompleter(
      validated != null
          ? SynchronousFuture(ImageInfo(image: validated))
          : _decode(decode),
    );
  }

  Future<ImageInfo> _decode(ImageDecoderCallback decode) async {
    final codec = await decode(
      await ui.ImmutableBuffer.fromUint8List(frame.imageBytes),
    );
    try {
      return ImageInfo(image: (await codec.getNextFrame()).image);
    } finally {
      codec.dispose();
    }
  }

  @override
  bool operator ==(Object other) =>
      other is RadarFrameImage &&
      identical(frame.imageBytes, other.frame.imageBytes);
  @override
  int get hashCode => identityHashCode(frame.imageBytes);
}

class FanRadarLayer extends StatefulWidget {
  const FanRadarLayer({super.key, required this.frame});

  final FanRadarFrame? frame;

  @override
  State<FanRadarLayer> createState() => _FanRadarLayerState();
}

class _FanRadarLayerState extends State<FanRadarLayer> {
  static int _nextGpuGroupSeq = 0;

  late final String _gpuGroupId = 'fan_radar_${++_nextGpuGroupSeq}';
  VectorBasemapGpuOverlayController? _activeGpuController;
  Uint8List? _gpuUploadedBytes;
  bool _gpuCommitted = false;
  int _gpuSyncGeneration = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncGpuBinding();
  }

  @override
  void didUpdateWidget(covariant FanRadarLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    final previous = oldWidget.frame?.imageBytes;
    if (previous != null && !identical(previous, widget.frame?.imageBytes)) {
      // The displayed image owns its own handle. Evict only this retired frame
      // after the new overlay has been built; other layers keep their caches.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !identical(previous, widget.frame?.imageBytes)) {
          PaintingBinding.instance.imageCache.evict(
            RadarFrameImage(oldWidget.frame!),
          );
        }
      });
    }
    _syncGpuBinding();
  }

  @override
  void dispose() {
    _gpuSyncGeneration++;
    final controller = _activeGpuController;
    _activeGpuController = null;
    if (controller != null && !controller.isDisposed) {
      unawaited(controller.removeGroup(_gpuGroupId));
    }
    final bytes = widget.frame?.imageBytes;
    if (bytes != null) {
      PaintingBinding.instance.imageCache.evict(RadarFrameImage(widget.frame!));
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
      _gpuSyncGeneration++;
      _gpuCommitted = false;
      if (previous != null && !previous.isDisposed) {
        unawaited(previous.removeGroup(_gpuGroupId));
      }
    }

    if (controller == null) return;

    final data = widget.frame;
    if (data == null || data.imageBytes.isEmpty) {
      if (_gpuCommitted || _gpuUploadedBytes != null) {
        _gpuUploadedBytes = null;
        _gpuCommitted = false;
        _gpuSyncGeneration++;
        unawaited(controller.removeGroup(_gpuGroupId));
      }
      return;
    }

    if (identical(_gpuUploadedBytes, data.imageBytes)) return;

    final bytes = data.imageBytes;
    _gpuUploadedBytes = bytes;
    final generation = ++_gpuSyncGeneration;
    final sw = data.southWest;
    final ne = data.northEast;
    final quad = ml.LngLatQuad(
      topLeft: ml.Geographic(lon: sw.longitude, lat: ne.latitude),
      topRight: ml.Geographic(lon: ne.longitude, lat: ne.latitude),
      bottomRight: ml.Geographic(lon: ne.longitude, lat: sw.latitude),
      bottomLeft: ml.Geographic(lon: sw.longitude, lat: sw.latitude),
    );

    unawaited(
      controller
          .upsertImageBytesGroup(
            groupId: _gpuGroupId,
            slot: VectorBasemapGpuLayerSlot.weatherRaster,
            bytes: bytes,
            coordinates: quad,
            opacity: 0.60,
          )
          .then((ok) {
            if (!mounted ||
                generation != _gpuSyncGeneration ||
                !identical(controller, _activeGpuController)) {
              return;
            }
            if (ok != _gpuCommitted) {
              setState(() => _gpuCommitted = ok);
            }
          }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final data = widget.frame;
    if (data == null) return const SizedBox.shrink();
    if ((VectorBasemapGpuOverlayScope.useNativeLayersOf(context)) ||
        (_gpuCommitted &&
            _activeGpuController != null &&
            !_activeGpuController!.isDisposed)) {
      return const SizedBox.shrink();
    }
    final bounds = LatLngBounds.fromPoints([data.southWest, data.northEast]);
    return RepaintBoundary(
      child: OverlayImageLayer(
        overlayImages: [
          OverlayImage(
            key: ValueKey('fan-radar-${data.time.toIso8601String()}'),
            bounds: bounds,
            imageProvider: RadarFrameImage(data),
            opacity: 0.60,
            gaplessPlayback: true,
            filterQuality: FilterQuality.medium,
          ),
        ],
      ),
    );
  }
}
