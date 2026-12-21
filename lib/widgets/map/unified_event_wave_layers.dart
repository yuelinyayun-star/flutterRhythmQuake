import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';
import '../../core/intensity_class.dart';
import '../../models/quake_message.dart';
import '../../models/native_wave_frame.dart';
import '../../models/unified_event_presentation.dart';
import '../../models/unified_quake_data.dart';
import '../../services/native_wave_display.dart';
import 'wave_layer.dart';

String unifiedMapLayerKey({
  required QuakeSourceType source,
  required String? eventId,
  required bool isEew,
  required int index,
}) {
  final id = eventId == null || eventId.isEmpty ? 'noid_$index' : eventId;
  final eventType = isEew ? 'eew' : 'info';
  // Preserve state between reports, and keep EEW distinct from information.
  return '${source.name}_${eventType}_$id';
}

/// The existing automatic EEW/information rendering path. Manual selection
/// remains in HistoryMarkerLayer; grids, product data and cameras live elsewhere.
class UnifiedEventWaveLayers extends StatelessWidget {
  const UnifiedEventWaveLayers({
    super.key,
    required this.events,
    required this.mapEvents,
    required this.waveColor,
    required this.blinkOn,
    this.blinkListenable,
    this.userPosition,
    this.nativeWaves,
  });
  final List<UnifiedQuakeData> events;
  final List<QuakeMessage> mapEvents;
  final Color Function(String) waveColor;
  final bool blinkOn;
  final ValueListenable<bool>? blinkListenable;
  final LatLng? userPosition;
  final ValueListenable<Map<UnifiedQuakeData, NativeWaveFrame>>? nativeWaves;

  Color _waveColorForEvent(UnifiedQuakeData event) {
    final estimated = estimatedEewIntensityValue(event);
    if (estimated == null) return waveColor(event.className);
    // Reuse the badge estimate, translating weak/strong labels to the
    // application's existing intensity palette without changing source data.
    final intensity = switch (estimated) {
      '5-' => 5.0,
      '5+' => 5.5,
      '6-' => 6.0,
      '6+' => 6.5,
      _ => double.parse(estimated),
    };
    return waveColor(intensityClassName(intensity, useShindo: event.useShindo));
  }

  bool _product(UnifiedQuakeData event) =>
      event.source == 'usgsDyfi' || event.source == 'usgsShakeMap';

  bool _separateSymbol(UnifiedQuakeData event, QuakeMessage mapped) =>
      event.isVolcanoEvent ||
      mapped.source == QuakeSourceType.fssnCmt ||
      mapped.source == QuakeSourceType.cencCmt ||
      mapped.source == QuakeSourceType.usgsCmt ||
      mapped.source == QuakeSourceType.jmaCmt ||
      mapped.source == QuakeSourceType.fnetCmt ||
      mapped.source == QuakeSourceType.hinetAquaCmt;

  @override
  Widget build(BuildContext context) {
    final source = nativeWaves;
    final count = math.min(events.length, mapEvents.length);
    final layers = <Widget>[];
    // Resolve identities, colours and static layers once per event-list
    // change. A native pulse updates only ordinary EEW display values.
    final animated = source == null
        ? null
        : <int, Widget Function(Map<UnifiedQuakeData, NativeWaveFrame>)>{};
    // An ordinary report and its supplemental products share one epicenter.
    // Keep the existing ordinary report key/state; different event IDs remain.
    final ordinaryKeys = <String>{
      for (var i = 0; i < count; i++)
        if (!_product(events[i]) && !_separateSymbol(events[i], mapEvents[i]))
          unifiedMapLayerKey(
            source: mapEvents[i].source,
            eventId: events[i].eventId,
            isEew: events[i].isEew,
            index: i,
          ),
    };
    final productKeys = <String>{};
    for (var i = 0; i < count; i++) {
      final u = events[i];
      final qm = mapEvents[i];
      if (_separateSymbol(u, qm)) continue;
      final key = unifiedMapLayerKey(
        source: qm.source,
        eventId: u.eventId,
        isEew: u.isEew,
        index: i,
      );
      if (_product(u) &&
          (ordinaryKeys.contains(key) || !productKeys.add(key))) {
        continue;
      }
      // Missing native row means marker only, not a second wave clock.
      final native = source != null && u.isEew &&
          (qm.source != QuakeSourceType.sasmex ||
              NativeWaveDisplay.sasmexEnabled);
      final color = _waveColorForEvent(u);
      Widget layer(NativeWaveFrame? frame) => IgnorePointer(
        child: QuakeWaveLayer(
          key: ValueKey('unified_$key'),
          event: qm,
          showWaves: u.isEew && (!native || frame != null),
          nativeFrame: frame,
          showEpicenterLabel: qm.source != QuakeSourceType.sasmex,
          userPosition: userPosition,
          colorMode: SWaveColorMode.intensity,
          blinkOn: u.isEew ? blinkOn : true,
          blinkListenable: u.isEew ? blinkListenable : null,
          sWaveColor: color,
        ),
      );
      if (native) {
        animated![layers.length] = (frames) => layer(frames[u]);
        layers.add(const SizedBox.shrink()); // Replaced before mounting.
      } else {
        layers.add(layer(null));
      }
    }
    if (source == null) return Stack(children: layers);
    return ValueListenableBuilder<Map<UnifiedQuakeData, NativeWaveFrame>>(
      valueListenable: source,
      builder: (_, frames, _) {
        final result = List<Widget>.of(layers, growable: false);
        animated!.forEach((index, buildLayer) {
          result[index] = buildLayer(frames);
        });
        return Stack(children: result);
      },
    );
  }
}
