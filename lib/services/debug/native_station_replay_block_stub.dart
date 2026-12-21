import '../../models/station_history_frame.dart';

class NativeStationReplayBlock {
  static bool get supported => false;
  static int get validatedModelsForTest => 0;
  static (List<StationHistoryFrame>, int) decode(
    Map block, {
    bool validateModel = false,
  }) => throw UnsupportedError('Native replay archive');
  static Future<(List<StationHistoryFrame>, int)> decodeAsync(
    Map block, {
    bool validateModel = false,
  }) => throw UnsupportedError('Native replay archive');
}
