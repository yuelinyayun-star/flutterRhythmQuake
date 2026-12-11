import 'foreground_station_payload.dart';
import 'sources/nied_monitor.dart';
import 'sources/shake_detection_service.dart';

/// Canonical NIED archive shape, independent of the display transport.
/// Call with post-detector station rows and the snapshot for that same frame.
Map<String, dynamic> niedHistorySnapshot(
  List<NiedStation> stations,
  String source,
  ShakeDetectionSnapshot detection,
) {
  return {
    ...ForegroundStationPayload.nied(
      stations,
      source: source,
      includeTrackingHistory: false,
    ),
    'detection': {
      'stage': detection.stage.name,
      'weakCount': detection.weakCount,
      'detectedCount': detection.detectedCount,
      'strongCount': detection.strongCount,
      'maxShindo': detection.maxShindo,
      'gridCells': {
        for (final entry in detection.gridCells.entries)
          entry.key: {
            'lat': entry.value.center.latitude,
            'lng': entry.value.center.longitude,
            'level': entry.value.level,
            'shindo': entry.value.shindo,
          },
      },
      'detectedStations': [
        for (final station in detection.detectedStations)
          {
            'code': station.code,
            'prefecture': station.prefecture,
            'level': station.level,
            'jmaShindo': station.jmaShindo,
            'detectState': station.detectState,
            'detectReason': station.detectReason,
          },
      ],
    },
  };
}
