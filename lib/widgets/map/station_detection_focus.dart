import 'package:flutter/widgets.dart';
import 'package:latlong2/latlong.dart';

import '../../providers/map_state_provider.dart';

/// A single camera target for all currently detected networks. Inputs are
/// confirmed grid centers (or the network's existing confirmed focus points),
/// never the full station inventory.
class StationDetectionFocus {
  StationDetectionFocus(Map<String, List<LatLng>> networks) {
    sources = networks.keys.where((key) => networks[key]!.isNotEmpty).toList()
      ..sort();
    points = sources.expand((key) => networks[key]!).toSet().toList()
      ..sort((a, b) {
        final latitude = a.latitude.compareTo(b.latitude);
        return latitude != 0 ? latitude : a.longitude.compareTo(b.longitude);
      });
  }

  late final List<String> sources;
  late final List<LatLng> points;

  bool get isCombined => sources.length > 1;
  double get minZoom => isCombined ? 1.0 : 4.5;
  String get sourceTag => 'policy-${sources.join('-')}-station';

  /// Keep the same fitting dimensions, but center the extent on the map
  /// instead of shifting it toward the side with less overlay chrome.
  EdgeInsets? viewportPadding(EdgeInsets? combinedPadding) {
    if (!isCombined) return null;
    final padding = combinedPadding ?? const EdgeInsets.all(50);
    return EdgeInsets.symmetric(
      horizontal: padding.horizontal / 2,
      vertical: padding.vertical / 2,
    );
  }

  bool moveCamera(
    MapStateProvider mapState, {
    required bool force,
    EdgeInsets? combinedPadding,
    Duration minInterval = const Duration(milliseconds: 2000),
  }) {
    if (points.isEmpty) return false;
    mapState.smartMoveToPoints(
      points,
      minZoom: minZoom,
      maxZoom: 8.5,
      padding: points.length <= 1 ? 0.45 : (points.length <= 3 ? 0.65 : 0.9),
      viewportPadding: viewportPadding(combinedPadding),
      screenOffset: Offset.zero,
      sourceTag: sourceTag,
      force: force,
      minInterval: minInterval,
    );
    return true;
  }

  String get signature =>
      '$sourceTag:${points.map((point) => '${point.latitude},${point.longitude}').join('|')}';
}
