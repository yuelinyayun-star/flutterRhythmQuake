import '../../../models/quake_message.dart';
abstract final class NativeCencCatalog {
  static bool get enabled => false;
  static void requireAbi() => throw UnsupportedError('Native CENC catalogue unavailable');
  static bool gate(int phase, int fact) =>
      throw UnsupportedError('Native CENC catalogue unavailable');
  static Never _scheduleMissing() => throw UnsupportedError('Native CENC schedule unavailable');
  static void requireScheduleAbi() => _scheduleMissing();
  static bool startTimer(bool active) => _scheduleMissing();
  static bool admitPoll(int? ageUs) => _scheduleMissing();
  static Duration duration(int phase) => _scheduleMissing();
  static const selectedRowsByBuild = false;
  static void requireRowsAbi() => throw UnsupportedError('Native CENC HTTP rows');
  static List<QuakeMessage> rows(Map<String,dynamic> original) =>
      throw UnsupportedError('Native CENC HTTP rows');
}
