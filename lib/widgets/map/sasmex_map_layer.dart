import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';

import '../../core/event_animation_clock.dart';
import 'cut17_product_geojson_group.dart';
import 'vector_basemap_gpu_overlays.dart';
import '../../models/sasmex_map_geometry.dart';
import '../../models/native_wave_frame.dart';
import '../../models/unified_quake_data.dart';
import '../../services/ntp_service.dart';

/// Website state highlight.
/// The existing QuakeWaveLayer draws our waves and epicenter above this layer.
class SasmexMapLayer extends StatefulWidget {
  final List<UnifiedQuakeData> events;

  /// Historical preview clock; does not modify any source event field.
  final DateTime Function()? displayClock;
  final ValueListenable<Map<UnifiedQuakeData, NativeSasmexMask>>? nativeMask;
  const SasmexMapLayer({
    super.key,
    required this.events,
    this.displayClock,
    this.nativeMask,
  });

  @override
  State<SasmexMapLayer> createState() => _SasmexMapLayerState();
}

class _SasmexMapLayerState extends State<SasmexMapLayer> {
  SasmexMapCatalog? _catalog;
  EventAnimationLease? _lease;

  @override
  void initState() {
    super.initState();
    _syncClock();
    _load();
  }

  void _syncClock() {
    if (widget.events.isNotEmpty && widget.nativeMask == null) {
      _lease ??= EventAnimationClock.instance.acquire();
    } else {
      _lease?.dispose();
      _lease = null;
    }
  }

  @override
  void didUpdateWidget(covariant SasmexMapLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncClock();
  }

  Future<void> _load() async {
    try {
      final catalog = await SasmexMapCatalog.load();
      if (mounted) setState(() => _catalog = catalog);
    } catch (error) {
      debugPrint('SASMEX map catalog load failed: $error');
    }
  }

  @override
  void dispose() {
    _lease?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final mask = widget.nativeMask;
    return RepaintBoundary(
      child: mask != null
          ? ValueListenableBuilder<Map<UnifiedQuakeData, NativeSasmexMask>>(
              valueListenable: mask,
              builder: (context, states, _) => _render(context, states: states),
            )
          : ValueListenableBuilder<int>(
              valueListenable: EventAnimationClock.instance.second1Fps,
              builder: (context, tick, _) => _render(
                context,
                now: widget.displayClock?.call() ?? NtpService().now,
              ),
            ),
    );
  }

  Widget _render(
    BuildContext context, {
    Map<UnifiedQuakeData, NativeSasmexMask>? states,
    DateTime? now,
  }) {
    final polygons = <Polygon>[];
    final native = VectorBasemapGpuOverlayScope.useNativeLayersOf(context);
    final selections = <(SasmexStateGeometry, bool)>[];
    for (final event in widget.events) {
      final catalog = _catalog;
      if (catalog == null) continue;
      final selected = states?[event];
      final ({SasmexStateGeometry state, bool severe})? mask;
      if (states == null) {
        mask = catalog.maskFor(event, now!);
      } else if (selected != null &&
          selected.index >= 0 &&
          selected.index < catalog.states.length) {
        mask = (state: catalog.states[selected.index], severe: selected.severe);
      } else {
        mask = null;
      }
      if (mask == null) continue;
      final (:state, :severe) = mask;
      final color = severe ? const Color(0xFFEF4444) : const Color(0xFFEAB308);
      final border = severe ? const Color(0xFFB91C1C) : const Color(0xFFA16207);
      if (native) {
        selections.add((state, severe));
        continue;
      }
      for (final rings in state.polygons) {
        polygons.add(
          Polygon(
            points: rings.first,
            holePointsList: rings.length > 1 ? rings.sublist(1) : null,
            color: color.withValues(alpha: .3),
            borderColor: border.withValues(alpha: .8),
            borderStrokeWidth: 2,
          ),
        );
      }
    }
    if (native) {
      if (selections.isEmpty) return const SizedBox.shrink();
      return ProductGeoJsonGroup(
        group: 'sasmex',
        slot: VectorBasemapGpuLayerSlot.sasmex,
        revision: _SasmexRevision(selections),
        layers: productPolygonLayers,
        features: () => [
          for (final (state, severe) in selections)
            for (final rings in state.polygons)
              productFeature('Polygon', productRings(rings), {
                'fc': severe ? '#EF4444' : '#EAB308',
                'fo': .3,
                'bc': severe ? '#B91C1C' : '#A16207',
                'bo': .8,
                'bw': 2,
              }),
        ],
      );
    }
    if (polygons.isEmpty) return const SizedBox.shrink();
    return IgnorePointer(
      child: PolygonLayer(polygons: polygons, polygonLabels: false),
    );
  }
}

class _SasmexRevision {
  const _SasmexRevision(this.states);
  final List<(SasmexStateGeometry, bool)> states;
  @override
  int get hashCode => Object.hashAll(states);
  @override
  bool operator ==(Object other) {
    if (other is! _SasmexRevision || other.states.length != states.length) {
      return false;
    }
    for (var i = 0; i < states.length; i++) {
      if (states[i] != other.states[i]) return false;
    }
    return true;
  }
}
