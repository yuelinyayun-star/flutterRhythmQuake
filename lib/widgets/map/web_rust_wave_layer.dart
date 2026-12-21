import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

import '../../models/native_wave_frame.dart';
import '../../models/quake_message.dart';
import 'wave_layer.dart';

/// Existing map wave rendering driven exclusively by a Rust-owned view token.
/// A missing or released frame shows only the active event marker; it must not
/// fall back to [QuakeWaveLayer]'s Dart wave clock.
///
/// This widget owns no session and does not attach a second event owner. Its
/// caller binds [event] to [activeViewToken] in the *same* Worker session that
/// supplied [snapshot].
final class WebRustWaveLayer extends StatelessWidget {
  const WebRustWaveLayer({
    super.key,
    required this.event,
    required this.activeViewToken,
    required this.snapshot,
    this.userPosition,
  });

  final QuakeMessage event;
  final int activeViewToken;
  final NativeWaveSnapshot? snapshot;
  final LatLng? userPosition;

  @override
  Widget build(BuildContext context) {
    NativeWaveFrame? frame;
    for (final candidate in snapshot?.frames ?? const <NativeWaveFrame>[]) {
      if (candidate.token == activeViewToken) {
        frame = candidate;
        break;
      }
    }
    return IgnorePointer(
      child: QuakeWaveLayer(
        event: event,
        nativeFrame: frame,
        showWaves: frame != null,
        userPosition: userPosition,
      ),
    );
  }
}
