import '../../models/volcano_event_data.dart';

abstract final class NativeJmaAshfall {
  static const supported = false;
  static const selectedByBuild = false;
  static Never _unavailable() =>
      throw UnsupportedError('Native JMA ashfall supplement');
  static void requireAbi() => _unavailable();
  static int gate(int phase, int fact) => _unavailable();
  static int gap(DateTime? candidate, DateTime expected) => _unavailable();
  static List<(String, Uri?, DateTime?)> feed(String xml, String kindCode) =>
      _unavailable();
  static List<VolcanoAshfallWindow> detail(
    String xml, {
    String? expectedEvent,
  }) => _unavailable();
}
