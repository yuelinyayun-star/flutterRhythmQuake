import '../core/app_edition.dart';
import '../models/source_payload.dart';
import '../models/station_history_frame.dart';

/// Raw JSON is kept separately from decoded display snapshots. Image/binary
/// sources intentionally have no originalJson rather than invented JSON.
class StationHistoryCapture {
  static final instance = StationHistoryCapture();
  final _raw = <String, Map<String, dynamic>>{};
  final _latest = <String, StationHistoryFrame Function()>{};
  final _listeners = <void Function(StationHistoryFrame)>{};
  final _recordingListeners = <void Function()>{};
  final _disabledKinds = <String>{};
  bool get recording => _listeners.isNotEmpty;

  bool isEnabled(String kind) =>
      StationHistoryFrame.kinds.contains(kind) &&
      !_disabledKinds.contains(kind) &&
      (kind != 'palert' || AppEdition.hasPAlertStations);

  void setEnabled(String kind, bool enabled) {
    if (!StationHistoryFrame.kinds.contains(kind)) {
      throw ArgumentError.value(
        kind,
        'kind',
        'Unsupported station history kind',
      );
    }
    if (enabled) {
      _disabledKinds.remove(kind);
    } else {
      _disabledKinds.add(kind);
    }
    // Never seed a later EEW with a frame from before this source was disabled.
    if (!isEnabled(kind)) _latest.remove(kind);
  }

  void retainOriginal(String source, String part, Map payload) {
    _raw[source] = snapshotSourcePayload({
      ...?_raw[source],
      part: snapshotSourcePayload(Map<String, dynamic>.from(payload)),
    });
  }

  void restoreOriginal(String source, Map payload) =>
      _raw[source] = snapshotSourcePayload(Map<String, dynamic>.from(payload));

  Map<String, dynamic>? original(String source) => _raw[source];

  void publish(
    String kind,
    Map<String, dynamic> Function() snapshot, {
    String? source,
    Map<String, dynamic>? originalJson,
    Map<String, dynamic>? Function()? originalJsonLoader,
    DateTime? receivedAt,
  }) {
    if (!isEnabled(kind)) return;
    final received = receivedAt ?? DateTime.now();
    final original = originalJson ?? (source == null ? null : _raw[source]);
    StationHistoryFrame build() => StationHistoryFrame(
      receivedAt: received,
      snapshot: snapshot(),
      originalJson: originalJsonLoader?.call() ?? original,
    );
    _latest[kind] = build;
    if (!recording) return;
    final frame = build();
    for (final listener in List.of(_listeners)) {
      if (!isEnabled(kind)) break;
      listener(frame);
    }
  }

  /// Require the same source frame clock and exact displayed station fields.
  /// The original archive may carry additional owner-only values.
  static bool matchesDisplayFrame(
    StationHistoryFrame frame,
    Map<String, dynamic> display,
  ) {
    if (frame.kind != display['kind']) return false;
    final stationKey = frame.kind == 'lpgm' ? 'topStations' : 'stations';
    final time = display['dataTime'];
    final archivedTime = frame.snapshot['dataTime'];
    if (time is! String || archivedTime is! String) return false;
    final sourceTime = DateTime.tryParse(time);
    final archiveTime = DateTime.tryParse(archivedTime);
    return sourceTime != null &&
        archiveTime != null &&
        sourceTime.isAtSameMomentAs(archiveTime) &&
        _containsDisplayFields(frame.snapshot[stationKey], display[stationKey]);
  }

  static bool _containsDisplayFields(Object? archive, Object? display) {
    if (display is Map) {
      return archive is Map &&
          display.entries.every(
            (e) =>
                archive.containsKey(e.key) &&
                _containsDisplayFields(archive[e.key], e.value),
          );
    }
    if (display is List) {
      if (archive is! List || archive.length != display.length) return false;
      for (var i = 0; i < display.length; i++) {
        if (!_containsDisplayFields(archive[i], display[i])) return false;
      }
      return true;
    }
    return archive == display;
  }

  StationHistoryFrame? latestFor(String kind) =>
      isEnabled(kind) ? _latest[kind]?.call() : null;

  Iterable<StationHistoryFrame> get latest => _latest.entries
      .where((entry) => isEnabled(entry.key))
      .map((entry) => entry.value());
  void addListener(void Function(StationHistoryFrame) listener) {
    final wasRecording = recording;
    _listeners.add(listener);
    if (recording != wasRecording) _notifyRecordingChanged();
  }

  void removeListener(void Function(StationHistoryFrame) listener) {
    final wasRecording = recording;
    _listeners.remove(listener);
    if (recording != wasRecording) _notifyRecordingChanged();
  }

  void addRecordingListener(void Function() listener) =>
      _recordingListeners.add(listener);
  void removeRecordingListener(void Function() listener) =>
      _recordingListeners.remove(listener);
  void _notifyRecordingChanged() {
    for (final listener in List.of(_recordingListeners)) {
      listener();
    }
  }

  // A native source's lazy archive view expires with its owner.
  void clearLatest(String kind) => _latest.remove(kind);
}
