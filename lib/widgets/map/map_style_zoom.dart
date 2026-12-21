import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

/// Size markers from the presented map zoom, subscribing only to zoom changes.
double mapStyleZoomOf(BuildContext context, {double fallback = 4.0}) =>
    MapInheritedModel.maybeZoomOf(context) ?? fallback;

/// Emit grid centers only when the set actually changes.
mixin GridCentersEmitMixin<T extends StatefulWidget> on State<T> {
  String? _lastGridCentersSignature;

  void emitGridCentersIfChanged(
    List<LatLng> centers,
    void Function(List<LatLng> centers)? callback,
  ) {
    if (callback == null) return;
    final signature = centers
        .map(
          (c) =>
              '${c.latitude.toStringAsFixed(3)},${c.longitude.toStringAsFixed(3)}',
        )
        .join('|');
    if (signature == _lastGridCentersSignature) return;
    _lastGridCentersSignature = signature;
    final snapshot = List<LatLng>.unmodifiable(centers);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      callback(snapshot);
    });
  }
}
