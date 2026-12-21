import 'unified_quake_data.dart';

enum WebStationRecorderPhase { start, update, stop }

/// Immutable recorder request chosen by the same Rust session as admissions.
final class WebStationRecorderIntent {
  const WebStationRecorderIntent(this.phase, this.seeds);

  factory WebStationRecorderIntent.decode(
    Map row,
    Map<int, UnifiedQuakeData> pool,
  ) => WebStationRecorderIntent(
    WebStationRecorderPhase.values.byName(row['phase'] as String),
    List.unmodifiable([
      for (final seed in (row['seeds'] as List).cast<List>())
        (
          source: seed[0] as String,
          eventId: seed[1] as String,
          firstArrivedAt: DateTime.fromMicrosecondsSinceEpoch(
            seed[2] as int,
            isUtc: true,
          ),
          latest: pool[seed[3]]!,
        ),
    ]),
  );

  final WebStationRecorderPhase phase;
  final List<
    ({
      String source,
      String eventId,
      DateTime firstArrivedAt,
      UnifiedQuakeData latest,
    })
  >
  seeds;
}
