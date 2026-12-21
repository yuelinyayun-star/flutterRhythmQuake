final class NativeNiedLivePolicy {
  static bool get required => false;

  static bool get supported => false;
  static Duration wait(Duration elapsed) =>
      throw UnsupportedError('NIED Rust policy');
  static (int, bool) requestPlan(List<DateTime> stamps) =>
      throw UnsupportedError('NIED Rust policy');
  static int afterRequests(bool attempted, bool fetched, bool previous) =>
      throw UnsupportedError('NIED Rust policy');
  static int metadataAction(
    bool recovering,
    bool anchor,
    Duration? sinceRefresh,
  ) => throw UnsupportedError('NIED Rust policy');
  static DateTime? metadataTime(String source) =>
      throw UnsupportedError('NIED Rust policy');
  static String metadataUrl(String source, int nonce) =>
      throw UnsupportedError('NIED Rust policy');
  static bool requestPhysical({
    required bool replay,
    required bool enabled,
    required bool forward,
    required bool lastAttempt,
  }) => throw UnsupportedError('NIED Rust policy');

  static int physicalEffect({
    required bool replay,
    required bool initiallyEnabled,
    required bool stillEnabled,
    required DateTime requested,
    required DateTime? visible,
  }) => throw UnsupportedError('NIED Rust policy');

  static String gifUrl(
    String source,
    int layer,
    DateTime time,
    bool borehole,
  ) => throw UnsupportedError('NIED Rust policy');

  static (DateTime, int) correctedClock(DateTime corrected, int delayMs) =>
      throw UnsupportedError('NIED Rust policy');

  static List<DateTime>? candidates(
    DateTime latest,
    DateTime? projected,
    DateTime? previous,
  ) => null;
}

final class NativeNiedLiveRun {
  Never _unsupported() => throw UnsupportedError('NIED Rust run');
  void resetHealth(Duration now, {required bool resetDelay}) => _unsupported();
  bool get recovering => _unsupported();
  bool stalled(Duration now) => _unsupported();
  bool beginRecovery() => _unsupported();
  void frameProgress(Duration now) => _unsupported();
  int get realtimeDelayMs => _unsupported();
  void increaseDelay() => _unsupported();
  void decayDelay() => _unsupported();
  void resetDelay() => _unsupported();
  DateTime? get anchor => _unsupported();
  void updateAnchor(DateTime time, Duration now, {required bool force}) =>
      _unsupported();
  DateTime? project(Duration now) => _unsupported();
  int selectMetadata(Duration now) => _unsupported();
  bool acquirePhysical(int generation) => _unsupported();
  void releasePhysical(int generation) => _unsupported();
  int requestClock(int generation, Duration elapsed, {required bool force}) =>
      _unsupported();
  void completeClock(int token) => _unsupported();
  void resetClockCooldown() => _unsupported();
  DateTime? get lastCommittedFrame => _unsupported();
  bool acceptsFrame(int generation, DateTime stamp, {required bool replay}) =>
      _unsupported();
  bool commitFrame(int generation, DateTime stamp, Duration elapsed) =>
      _unsupported();
  void resetFrameCursor() => _unsupported();
  bool get replayEnabled => _unsupported();
  void configureReplay(bool enabled, DateTime? start, int step) =>
      _unsupported();
  DateTime? nextReplay(int generation) => _unsupported();
  int replayBridgeWaitMs(Duration since, bool hasWork) => _unsupported();
  void restart() => _unsupported();
  void stop() => _unsupported();
  int? enterTick() => _unsupported();
  void leaveTick(int generation) => _unsupported();
  bool current(int generation) => _unsupported();
  int nextMetadata(int generation) => _unsupported();
  bool currentMetadata(int generation, int sequence) => _unsupported();
}
