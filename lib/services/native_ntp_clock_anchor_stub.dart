import 'dart:typed_data';

final class NativeNtpClockAnchor {
  NativeNtpClockAnchor() {
    throw UnsupportedError('Native NTP clock');
  }
  static bool get supported => false;
  int get offset => throw UnsupportedError('Native NTP clock');
  DateTime? get sample => throw UnsupportedError('Native NTP clock');
  int state(DateTime now) => throw UnsupportedError('Native NTP clock');
  int usableOffset(DateTime now) => throw UnsupportedError('Native NTP clock');
  void restore(int offset, DateTime? at, bool synced) =>
      throw UnsupportedError('Native NTP clock');
  void accept(int offset, DateTime at) =>
      throw UnsupportedError('Native NTP clock');
  void fail() => throw UnsupportedError('Native NTP clock');
  int? wakeAt(int now) => throw UnsupportedError('Native NTP clock');
  void cancelRetry(int now) => throw UnsupportedError('Native NTP clock');
  void scheduleRetry(int now) => throw UnsupportedError('Native NTP clock');
  void startPeriodic(int now) => throw UnsupportedError('Native NTP clock');
  bool takeWake(int now) => throw UnsupportedError('Native NTP clock');
  bool get hasPeriodic => throw UnsupportedError('Native NTP clock');
  Iterable<({String server, Duration timeout})> serverAttempts(
    String requested,
  ) => throw UnsupportedError('Native NTP clock');
  Uint8List encodePacket(int unixMs, int entropy) =>
      throw UnsupportedError('Native NTP clock');
  int decodePacket(Uint8List bytes, int unixReceivedMs) =>
      throw UnsupportedError('Native NTP clock');
}
