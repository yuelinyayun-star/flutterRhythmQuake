/// Display-only projection of an accepted Rust event view. No table, timer,
/// event-matching rule, or extrapolation belongs in this codec.
final class NativeWaveFrame {
  const NativeWaveFrame._({
    required this.token,
    required this.started,
    required this.pRadiusKm,
    required this.sRadiusKm,
    required this.cameraRadiusKm,
    required this.progress,
    required this.arrivalSeconds,
    required this.countdown,
  });

  final int token;
  final bool started;
  final double pRadiusKm, sRadiusKm, cameraRadiusKm;
  final (double, double)? progress;
  final (double, double)? arrivalSeconds;
  final (int, int) countdown;

  factory NativeWaveFrame.decode(Map row) {
    (double, double)? pair(Object? value) => switch (value) {
      null => null,
      [num p, num s] => (p.toDouble(), s.toDouble()),
      _ => throw const FormatException('Invalid P/S display pair'),
    };
    final seconds = row['countdown'] as List;
    return NativeWaveFrame._(
      token: row['token'] as int,
      started: row['started'] as bool,
      pRadiusKm: (row['pRadiusKm'] as num).toDouble(),
      sRadiusKm: (row['sRadiusKm'] as num).toDouble(),
      cameraRadiusKm: (row['cameraRadiusKm'] as num).toDouble(),
      progress: pair(row['progress']),
      arrivalSeconds: pair(row['arrivalSeconds']),
      countdown: (seconds[0] as int, seconds[1] as int),
    );
  }
}

typedef NativeSasmexMask = ({int index, bool severe});

final class NativeWaveSnapshot {
  NativeWaveSnapshot.decode(Map raw)
    : sasmexMask = {
        for (final row in (raw['sasmexMask'] as List? ?? const []))
          if ((row as Map)['index'] is int)
            row['token'] as int: (
              index: row['index'] as int,
              severe: row['severe'] as bool,
            ),
      },
      generation = raw['generation'] as int,
      status = raw['status'] as String,
      error = raw['error'] as String?,
      frames = List<NativeWaveFrame>.unmodifiable(
        (raw['rows'] as List).map((row) => NativeWaveFrame.decode(row as Map)),
      );

  final int generation;
  final Map<int, NativeSasmexMask> sasmexMask;
  final String status;
  final String? error;
  final List<NativeWaveFrame> frames;
}
