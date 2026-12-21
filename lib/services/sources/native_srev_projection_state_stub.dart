import '../../core/source_estimation/srev_kaizou_magnitude.dart';
import 'nied_monitor.dart';
import 'native_srev_member_observation.dart';

final class NativeSrevProjectionState {
  static bool get isAndroid => false;
  static bool get supportsForegroundContract => false;
  static bool get supported => false;
  static bool get requiresWideSelection => false;
  static bool get supportsMembers => false;
  static bool get supportsLifecycle => false;
  (List<int>, List<int>, int) lifecycle(List<(int, int)> keys, int previous) =>
      _unavailable();
  static bool get supportsMagnitude => false;
  (SrevKaizouMagnitudeResult?, double?) calculateMagnitude(
    double latitude,
    double longitude,
    double intensity,
    bool multiple,
  ) => _unavailable();
  static bool get supportsDetectionView => false;
  (int, int, List<(int, bool)>) detectionView(
    List<(bool, int)> rows,
    int primary,
  ) => _unavailable();
  static bool get supportsWideSelection => false;
  static bool get supportsSelection => false;
  (int, int) stage(int level, int previous) => _unavailable();
  (int, List<int>)? rank(List<(bool, int)> rows, int previous) =>
      _unavailable();
  List<NativeSrevMemberObservation> observeMembers(
    int startMs,
    int slot,
    DateTime observed,
    List<NiedStation> members,
  ) => _unavailable();

  Never _unavailable() => throw UnsupportedError('NIED Rust SREV projection');
  void reset() => _unavailable();
  void beginFrame(DateTime observed, List<NiedStation> stations) =>
      _unavailable();
  (double?, double?) peak(
    int startMs,
    int slot,
    bool multiple,
    List<NiedStation> members,
  ) => _unavailable();
  void endFrame() => _unavailable();
  int report(int old, num? accepted, Object? observed, num? previous) =>
      _unavailable();
}
