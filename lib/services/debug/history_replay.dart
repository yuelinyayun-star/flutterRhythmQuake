import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/utils/quake_time.dart';
import '../../models/eew_event_group.dart';
import '../../models/unified_quake_data.dart';
import '../../models/eew_display_duration.dart';
import '../../models/station_history_frame.dart';
import '../ntp_service.dart';
import '../native_replay_policy.dart';
import 'native_legacy_replay_report_cursor_stub.dart'
    if (dart.library.io) 'native_legacy_replay_report_cursor_io.dart';
import 'native_legacy_replay_station_cursor_stub.dart'
    if (dart.library.io) 'native_legacy_replay_station_cursor_io.dart';
import 'native_legacy_replay_expiry_stub.dart'
    if (dart.library.io) 'native_legacy_replay_expiry_io.dart';
import 'native_legacy_replay_report_delay_stub.dart'
    if (dart.library.io) 'native_legacy_replay_report_delay_io.dart';
import 'native_legacy_replay_runtime_stub.dart'
    if (dart.library.io) 'native_legacy_replay_runtime_io.dart';
import 'station_json_archive.dart';
import 'station_replay_blocks.dart';
import 'replay_source_estimation.dart';
import 'station_archive_storage_web.dart'
    if (dart.library.io) 'station_archive_storage_io.dart'
    as compression;

enum HistoryReplayTiming { report, arrival, manual }

// Windows and newly built Android use Rust unless explicitly disabled.
// Unpinned desktop unit tests retain their isolated Dart baseline.
bool get _legacyReplayRuntime => const bool.hasEnvironment('RQ_NATIVE_LEGACY_REPLAY_RUNTIME')
    ? const bool.fromEnvironment('RQ_NATIVE_LEGACY_REPLAY_RUNTIME')
    : (NativeReplayPolicy.windowsHost || NativeLegacyReplayRuntime.androidHost) &&
          NativeReplayPolicy.supported;

bool get _legacyDelayEnabled => const bool.hasEnvironment('RQ_NATIVE_LEGACY_REPLAY_REPORT_DELAY')
    ? const bool.fromEnvironment('RQ_NATIVE_LEGACY_REPLAY_REPORT_DELAY')
    : _legacyReplayRuntime;
bool get _legacyExpiryEnabled => const bool.hasEnvironment('RQ_NATIVE_LEGACY_REPLAY_EXPIRY')
    ? const bool.fromEnvironment('RQ_NATIVE_LEGACY_REPLAY_EXPIRY')
    : _legacyReplayRuntime;
bool get _legacyStationEnabled => const bool.hasEnvironment('RQ_NATIVE_LEGACY_REPLAY_STATION_CURSOR')
    ? const bool.fromEnvironment('RQ_NATIVE_LEGACY_REPLAY_STATION_CURSOR')
    : _legacyReplayRuntime;
bool get _legacyReportEnabled => const bool.hasEnvironment('RQ_NATIVE_LEGACY_REPLAY_REPORT_CURSOR')
    ? const bool.fromEnvironment('RQ_NATIVE_LEGACY_REPLAY_REPORT_CURSOR')
    : _legacyReplayRuntime;

bool _legacyLinkedClockChecked = false;

Object? _legacyRuntimeRule(String op, Map<String,Object?> wire) =>
    NativeLegacyReplayRuntime.command(op, wire);

void _requireLegacyRuntime({
  bool preflightPlayback = false,
  bool linked = false,
  bool expiryCallbacks = false,
}) {
  if (!_legacyReplayRuntime) return;
  if (!NativeLegacyReplayRuntime.supported) {
    throw StateError('Rust legacy replay runtime unavailable on this host');
  }
  NativeLegacyReplayRuntime.requireAbi();
  if (!preflightPlayback) return;
  NativeLegacyReplayRuntime.requireSymbols([
    if (_legacyReportEnabled) ...const [
      'rq_legacy_replay_report_cursor_open',
      'rq_legacy_replay_report_cursor_step',
      'rq_legacy_replay_report_cursor_close',
    ],
    if (_legacyStationEnabled) ...const [
      'rq_legacy_replay_station_cursor_open',
      'rq_legacy_replay_station_cursor_step',
      'rq_legacy_replay_station_cursor_close',
    ],
    if (_legacyDelayEnabled) 'rq_legacy_replay_report_delay_micros',
    if (_legacyExpiryEnabled && linked && expiryCallbacks) ...const [
      'rq_legacy_replay_expiry_reports',
      'rq_legacy_replay_expiry_delay_micros',
    ],
  ]);
  if (linked && !_legacyLinkedClockChecked) {
    try {
      final result = NativeReplayPolicy.prepare({
        'op':'legacyPackageClockAdmission','rows':const [],
        'arrival':const [],'checkOnly':true,
      });
      if (result is! Map || result['valid'] != true) {
        throw StateError('unexpected package clock capability response');
      }
    } on StateError catch (error) {
      throw StateError('Required Rust legacy linked replay clock capability unavailable: ${error.message}');
    }
    _legacyLinkedClockChecked = true;
  }
}

bool _sameLegacyStation(String first,String second) => _legacyReplayRuntime
    ? _legacyRuntimeRule('stationEqual',{'left':first,'right':second}) as bool
    : first == second;


final class _MissingLegacyPackageClockAdmission extends StateError {
  _MissingLegacyPackageClockAdmission()
    : super(
        'Missing Rust replay package clock admission capability: '
        'Unknown replay policy operation',
      );
}

class HistoryReplayPackage {
  static const format = 'rhythmquake-replay';
  static const version = 2;
  static const maxBytes = 128 * 1024 * 1024;
  static const maxReports = 1000;
  static const maxDuration = Duration(days: 1);

  final String name;
  final List<UnifiedQuakeData> reports;
  final List<DateTime> times;
  final int omittedReports;
  final HistoryReplayTiming timing;
  final List<DateTime?> _arrivalInstants;
  final bool usesDeviceArrivalTimeZone;
  final List<StationHistoryFrame> stationFrames;
  final StoredStationHistory? storedStations;
  final StoredReportHistory? storedReports;
  final DateTime? captureEndedAt;

  /// Imported native ZIPs own an extracted temporary directory until unloaded.
  Future<void> Function()? releaseFiles;
  bool _nativeZipIndex = false;
  bool _nativeLegacyIndex = false;
  bool _legacyCompressedStations = false;
  bool _nativePlainStations = false;
  static const nativeCompressedModelEnabled = bool.fromEnvironment(
    'RQ_WINDOWS_NATIVE_COMPRESSED_FRAME_MODEL',
    defaultValue: true,
  );
  static const nativeCompressedDirectoryEnabled = bool.fromEnvironment(
    'RQ_WINDOWS_NATIVE_COMPRESSED_BLOCK_DIRECTORY',
    defaultValue: true,
  );
  bool _nativeCompressedDirectory = false;
  @visibleForTesting
  bool get usesNativeCompressedDirectoryForTest => _nativeCompressedDirectory;
  static const nativePlainStationCandidate = bool.fromEnvironment(
    'RQ_WINDOWS_NATIVE_PLAIN_STATIONS',
    defaultValue: true,
  );
  bool get hasLegacyCompressedStations => _legacyCompressedStations;
  @visibleForTesting
  bool get usesNativeLegacyIndexForTest => _nativeLegacyIndex;
  @visibleForTesting
  bool get usesNativeZipIndexForTest => _nativeZipIndex;
  bool get manualTiming => timing == HistoryReplayTiming.manual;
  bool get usesArrivalTiming => timing == HistoryReplayTiming.arrival;
  bool get hasFileReports =>
      storedReports != null &&
      storedReports!.payloads.values.every((ref) => ref.load != null);

  bool needsHistoryLoading({bool storedSelection = false}) =>
      NativeReplayPolicy.prepare({
        'op': 'needsHistory',
        'hasStoredReports': storedReports != null,
        'hasFileReports': hasFileReports,
        'hasStoredStations': storedStations?.frameKeys.isNotEmpty ?? false,
        'storedSelection': storedSelection,
      }) as bool;

  factory HistoryReplayPackage.files({
    required String name,
    required List<UnifiedQuakeData> reports,
    required StoredReportHistory storedReports,
    required List<StationHistoryFrame> stationFrames,
    required List<DateTime?> arrivals,
    required int omittedReports,
    DateTime? captureEndedAt,
    bool nativeZipIndex = false,
    bool nativeLegacyIndex = false,
    bool legacyCompressedStations = false,
    bool nativePlainStations = false,
    bool nativeCompressedDirectory = false,
  }) =>
      HistoryReplayPackage._validated(
          name,
          reports,
          omittedReports,
          storedReports: storedReports,
          stationFrames: stationFrames,
          arrivalInstants: arrivals,
          captureEndedAt: captureEndedAt,
          nativeZipReportOrderCandidate: nativeZipIndex,
        )
        .._nativeZipIndex = nativeZipIndex
        .._nativeLegacyIndex = nativeLegacyIndex
        .._legacyCompressedStations = legacyCompressedStations
        .._nativePlainStations = nativePlainStations
        .._nativeCompressedDirectory = nativeCompressedDirectory;

  List<DateTime?> get arrivalInstants => _arrivalInstants;

  HistoryReplayPackage._(
    this.name,
    this.reports,
    this.times,
    this.omittedReports,
    this.timing,
    this._arrivalInstants,
    this.usesDeviceArrivalTimeZone,
    this.stationFrames,
    this.captureEndedAt,
    this.storedStations,
    this.storedReports,
  );

  static bool hasPayload(UnifiedQuakeData event) =>
      event.sourcePayload?.isNotEmpty == true;

  factory HistoryReplayPackage.fromGroup(
    EewEventGroup group, {
    bool hasArchivedStations = false,
  }) {
    final saved = group.reports.where(group.hasReportPayload).toList();
    return HistoryReplayPackage._validated(
      group.latest.displayHypocenter,
      saved,
      group.reports.length - saved.length,
      stationFrames: group.stationFrames,
      storedStations: group.storedStations,
      storedReports: group.storedReports,
      captureEndedAt: group.captureEndedAt,
      hasArchivedStations: hasArchivedStations,
    );
  }

  static DateTime? reportInstant(UnifiedQuakeData event) {
    return _sourceReportInstant(event) ?? event.arrivedAt?.toUtc();
  }

  static DateTime? _sourceReportInstant(
    UnifiedQuakeData event, [
    StoredReportHistory? stored,
  ]) {
    return reportTiming(event, stored?.payloads[event]).instant;
  }

  /// Shared by package validation and directory indexes. Rust decides source
  /// precedence/time conversion and whether an older index needs one raw body.
  static ({DateTime? instant, bool needsPayload}) reportTiming(
    UnifiedQuakeData event, [
    StoredReportPayload? ref,
  ]) {
    final result = NativeReplayPolicy.prepare({
      'op': 'reportInstant',
      'reportTime': event.reportTime?.toIso8601String(),
      'timeZone': event.timeZone,
      'hasStoredRef': ref != null,
      'storedReportInstant': ref?.reportInstant?.microsecondsSinceEpoch,
      'sourcePayload': event.sourcePayload,
    }) as Map;
    final micros = result['micros'] as int?;
    return (
      instant: micros == null
          ? null
          : DateTime.fromMicrosecondsSinceEpoch(micros, isUtc: true),
      needsPayload: result['needsPayload'] as bool,
    );
  }

  static const nativeZipReportOrderEnabled = bool.fromEnvironment(
    'RQ_WINDOWS_NATIVE_ZIP_REPORT_ORDER',
    defaultValue: true,
  );

  static int _nativeZipReportOrders = 0;
  @visibleForTesting
  static int get nativeZipReportOrdersForTest => _nativeZipReportOrders;

  static List<(int, UnifiedQuakeData)> _zipReportOrder(
    List<UnifiedQuakeData> reports,
    List<DateTime?> selectedTimes,
    bool manual,
  ) {
    final result = NativeReplayPolicy.prepare({
      'op': 'zipReportOrder',
      'rows': [
        for (final (index, report) in reports.indexed)
          [
            manual ? 0 : selectedTimes[index]!.microsecondsSinceEpoch,
            report.isCanceled,
            _reportNumber(report),
          ],
      ],
    }) as List;
    final indexes = result.cast<int>();
    if (indexes.length != reports.length ||
        indexes.toSet().length != indexes.length ||
        indexes.any((i) => i < 0 || i >= reports.length)) {
      throw StateError('Invalid native ZIP report permutation');
    }
    _nativeZipReportOrders++;
    return [for (final i in indexes) (i, reports[i])];
  }

  static int _reportNumber(UnifiedQuakeData event) =>
      int.tryParse(
        RegExp(r'\d+').firstMatch(event.reportNumText)?.group(0) ?? '',
      ) ??
      0;


  static const _nativeClockAdmission = bool.fromEnvironment(
    'RQ_NATIVE_REPLAY_PACKAGE_CLOCK_ADMISSION',
  );

  static Map _clockAdmission(
    List<UnifiedQuakeData> reports,
    List<DateTime?> arrivals, {
    List<DateTime?>? source,
    bool hasStations = false,
    HistoryReplayTiming? forced,
  }) {
    if (!NativeReplayPolicy.supported) {
      throw StateError('Rust replay package clock admission unavailable');
    }
    final groups = <String, int>{};
    final hostErrors = <int, (Object, StackTrace)>{};
    final rows = [
      for (final (i, event) in reports.indexed)
        [
          if (event.originTime == null) null else (() {
            try {
              return QuakeTime.unifiedInstantUtc(event).microsecondsSinceEpoch;
            } catch (error, stack) {
              // The old decision can return before it reaches an invalid
              // origin conversion. Defer any host error until Rust asks.
              hostErrors[i] = (error, stack);
              return null;
            }
          })(),
          hostErrors.containsKey(i),
          if (!event.isCanceled && event.hasReportSequence)
            groups.putIfAbsent(
              '${event.source}:${event.eventId}',
              () => groups.length,
            )
          else null,
          if (!event.isCanceled && event.hasReportSequence)
            event.reportNumText.codeUnits
          else null,
        ],
    ];
    final Map result;
    try {
      result = NativeReplayPolicy.prepare({
        'op': 'legacyPackageClockAdmission',
      'rows': rows,
      'arrival': [for (final t in arrivals) t?.microsecondsSinceEpoch],
      if (source != null)
        'source': [for (final t in source) t?.microsecondsSinceEpoch]
      else
        'checkOnly': true,
        'stations': hasStations,
        'forced': forced?.name,
      }) as Map;
    } on StateError catch (error) {
      // Only this exact FFI operation's missing-capability diagnostic escapes
      // legacy archive's broad invalid-format error normalization.
      if (error.message == 'Rust replay policy: Unknown replay policy operation') {
        throw _MissingLegacyPackageClockAdmission();
      }
      rethrow;
    }
    if (result['hostError'] case final int row) {
      final error = hostErrors[row]!;
      Error.throwWithStackTrace(error.$1, error.$2);
    }
    return result;
  }

  static bool _consistentTimes(
    List<UnifiedQuakeData> reports,
    List<DateTime?> times,
  ) {
    if (_nativeClockAdmission) {
      return _clockAdmission(reports, times)['valid'] as bool;
    }
    final sequences = <String, List<(int, DateTime)>>{};
    for (var i = 0; i < reports.length; i++) {
      final event = reports[i];
      final time = times[i];
      if (time == null) {
        return false;
      }
      if (event.originTime != null) {
        final age = time.difference(QuakeTime.unifiedInstantUtc(event));
        if (age.isNegative || age > maxDuration) {
          return false;
        }
      }
      if (!event.isCanceled &&
          event.hasReportSequence &&
          _reportNumber(event) > 0) {
        final key = '${event.source}:${event.eventId}';
        (sequences[key] ??= []).add((_reportNumber(event), time));
      }
    }
    for (final sequence in sequences.values) {
      sequence.sort((a, b) => a.$1.compareTo(b.$1));
      for (var i = 1; i < sequence.length; i++) {
        if (sequence[i].$2.isBefore(sequence[i - 1].$2)) {
          return false;
        }
      }
    }
    return true;
  }

  factory HistoryReplayPackage._validated(
    String name,
    List<UnifiedQuakeData> reports,
    int omitted, {
    List<DateTime?>? arrivalInstants,
    bool importedLegacy = false,
    List<StationHistoryFrame> stationFrames = const [],
    StoredStationHistory? storedStations,
    StoredReportHistory? storedReports,
    DateTime? captureEndedAt,
    HistoryReplayTiming? forcedTiming,
    bool legacyRuntimeClock = false,
    bool nativeZipReportOrderCandidate = false,
    bool hasArchivedStations = false,
  }) {
    if (reports.isEmpty || reports.length > maxReports || omitted < 0) {
      throw const FormatException('回放报文数量无效');
    }
    for (final event in reports) {
      if ((!hasPayload(event) &&
              storedReports?.payloads[event]?.isNotEmpty != true) ||
          event.isEmpty ||
          event.source.isEmpty ||
          event.eventId.isEmpty ||
          event.timeZone < -12 ||
          event.timeZone > 14 ||
          !event.magnitude.isFinite ||
          !event.depth.isFinite ||
          (event.lat != null &&
              (!event.lat!.isFinite || event.lat!.abs() > 90)) ||
          (event.lng != null &&
              (!event.lng!.isFinite || event.lng!.abs() > 180))) {
        throw const FormatException('回放报文缺少原始数据或事件字段无效');
      }
    }
    final sourceTimes = reports
        .map((report) => _sourceReportInstant(report, storedReports))
        .toList();
    final arrivalTimes =
        arrivalInstants ??
        reports.map((event) => event.arrivedAt?.toUtc()).toList();
    final hasStations =
        hasArchivedStations ||
        stationFrames.isNotEmpty ||
        (storedStations?.frameKeys.isNotEmpty ?? false);
    final HistoryReplayTiming timing;
    if (_nativeClockAdmission || legacyRuntimeClock) {
      final result = _clockAdmission(
        reports, arrivalTimes,
        source: sourceTimes, hasStations: hasStations, forced: forcedTiming,
      );
      switch (result['errorKind']) {
        case 'stationClock':
          throw const FormatException('测站回放需要有效的报文接收时间');
        case 'linkedClock':
          throw const FormatException('回放缺少可联动的时间信息');
      }
      timing = HistoryReplayTiming.values.byName(result['timing'] as String);
    } else {
      final hasArrivalTimeline =
          hasStations && _consistentTimes(reports, arrivalTimes);
      if (hasStations && !hasArrivalTimeline) {
        throw const FormatException('测站回放需要有效的报文接收时间');
      }
      if (forcedTiming != null &&
          (forcedTiming == HistoryReplayTiming.manual ||
              !_consistentTimes(
                reports,
                forcedTiming == HistoryReplayTiming.arrival
                    ? arrivalTimes
                    : sourceTimes,
              ) ||
              (hasStations && forcedTiming != HistoryReplayTiming.arrival))) {
        throw const FormatException('回放缺少可联动的时间信息');
      }
      timing =
          forcedTiming ??
          (!hasArrivalTimeline && _consistentTimes(reports, sourceTimes)
              ? HistoryReplayTiming.report
              : _consistentTimes(reports, arrivalTimes)
              ? HistoryReplayTiming.arrival
              : HistoryReplayTiming.manual);
    }
    final selectedTimes = timing == HistoryReplayTiming.arrival
        ? arrivalTimes
        : sourceTimes;
    final manual = timing == HistoryReplayTiming.manual;
    List<(int, UnifiedQuakeData)> legacyOrder() {
      return reports.indexed.toList()
        ..sort((a, b) {
          final time = manual
              ? 0
              : selectedTimes[a.$1]!.compareTo(selectedTimes[b.$1]!);
          if (time != 0) {
            return time;
          }
          if (a.$2.isCanceled != b.$2.isCanceled) {
            return a.$2.isCanceled ? 1 : -1;
          }
          final number = _reportNumber(a.$2).compareTo(_reportNumber(b.$2));
          return number == 0 ? a.$1.compareTo(b.$1) : number;
        });
    }
    final indexed = nativeZipReportOrderCandidate &&
            nativeZipReportOrderEnabled &&
            NativeReplayPolicy.windowsHost && NativeReplayPolicy.supported
        ? _zipReportOrder(reports, selectedTimes, manual)
        : legacyOrder();
    final ordered = indexed.map((item) => item.$2).toList();
    final times = manual
        ? List.filled(
            ordered.length,
            QuakeTime.unifiedInstantUtc(ordered.first),
          )
        : indexed.map((item) => selectedTimes[item.$1]!).toList();
    if (times.last.difference(times.first) > maxDuration) {
      throw const FormatException('单个回放包跨度不能超过 24 小时');
    }
    if ((captureEndedAt != null &&
            (captureEndedAt.isBefore(times.first) ||
                captureEndedAt.difference(times.first) > maxDuration)) ||
        StationReplayFrames.describe(stationFrames).any(
          (frame) =>
              frame.receivedAt.difference(times.first).abs() > maxDuration,
        )) {
      throw const FormatException('测站回放时间跨度无效');
    }
    return HistoryReplayPackage._(
      name,
      List.unmodifiable(ordered),
      List.unmodifiable(times),
      omitted,
      timing,
      List.unmodifiable(indexed.map((item) => arrivalTimes[item.$1])),
      importedLegacy &&
          arrivalInstants == null &&
          timing == HistoryReplayTiming.arrival &&
          reports.any((event) => event.arrivedAt?.isUtc == false),
      stationFrames is StationReplayFrames
          ? stationFrames
          : List.unmodifiable(
              List<StationHistoryFrame>.of(stationFrames)
                ..sort((a, b) => a.receivedAt.compareTo(b.receivedAt)),
            ),
      captureEndedAt?.toUtc(),
      storedStations,
      storedReports,
    );
  }

  Duration get duration => times.last.difference(times.first);

  String get identity {
    final keys =
        reports.map((r) => jsonEncode([r.source, r.eventId])).toSet().toList()
          ..sort();
    return jsonEncode(keys);
  }

  HistoryReplayPackage _withTiming(HistoryReplayTiming timing) =>
      HistoryReplayPackage._validated(
        name,
        reports,
        omittedReports,
        arrivalInstants: _arrivalInstants,
        stationFrames: stationFrames,
        storedStations: storedStations,
        storedReports: storedReports,
        captureEndedAt: captureEndedAt,
        forcedTiming: timing,
        legacyRuntimeClock: _legacyReplayRuntime,
      );

  Duration get playbackDuration {
    var end = times.last.add(const Duration(seconds: 30));
    final last = reports.last;
    if (last.isEew && last.originTime != null) {
      final expiry = QuakeTime.unifiedInstantUtc(last)
          .add(eewDisplayDuration(last));
      if (expiry.isAfter(end)) {
        end = expiry;
      }
    }
    if (captureEndedAt != null && captureEndedAt!.isAfter(end)) {
      end = captureEndedAt!;
    }
    if (stationFrames.isNotEmpty) {
      final stationEnd = StationReplayFrames.describe(stationFrames)
          .last
          .receivedAt
          .add(const Duration(seconds: 30));
      if (stationEnd.isAfter(end)) {
        end = stationEnd;
      }
    }
    final storedEnd = storedStations?.lastReceivedAt?.add(
      const Duration(seconds: 30),
    );
    if (storedEnd != null && storedEnd.isAfter(end)) {
      end = storedEnd;
    }
    return end.difference(times.first);
  }

  String encode() {
    return utf8.decode(encodeBytes());
  }

  Uint8List encodeBytes() {
    if (storedReports != null) {
      throw StateError('Load saved reports before exporting');
    }
    if (storedStations?.frameKeys.isNotEmpty ?? false) {
      throw StateError('Load saved station data before exporting');
    }
    final bytes = JsonUtf8Encoder().convert({
      ...exportMetadata(),
      if (stationFrames.isNotEmpty)
        'stationArchive':
            stationFrames is StationReplayFrames &&
                (stationFrames as StationReplayFrames).archive != null
            ? (stationFrames as StationReplayFrames).archive
            : _compressedStations(stationFrames),
    });
    if (bytes.length > maxBytes) {
      throw const FormatException('回放包超过 128 MiB');
    }
    return bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
  }

  static Map<String, dynamic> _compressedStations(
    List<StationHistoryFrame> frames,
  ) => {
    'format': StationReplayFrames.format,
    'blocks': [
      for (var start = 0; start < frames.length; start += 64)
        () {
          final end = (start + 64).clamp(0, frames.length);
          final table = StationJsonArchive.encode(frames.sublist(start, end));
          return StationReplayFrames.encodeBlock(
            table,
            compression.compress(JsonUtf8Encoder().convert(table)),
          );
        }(),
    ],
  };

  /// Shared metadata for regular and incremental native-file exports.
  Map<String, dynamic> exportMetadata() {
    if (storedReports != null) {
      throw StateError('Load saved reports before exporting');
    }
    return {
      'format': format,
      'version': version,
      'name': name,
      'omittedReports': omittedReports,
      'arrivalInstantsUtc': _arrivalInstants
          .map((time) => time?.toUtc().toIso8601String())
          .toList(),
      'reports': reports.map((e) => e.toMap()).toList(),
      if (captureEndedAt != null)
        'captureEndedAt': captureEndedAt!.toIso8601String(),
    };
  }

  factory HistoryReplayPackage.decode(String text) {
    if (utf8.encode(text).length > maxBytes) {
      throw const FormatException('回放包超过 128 MiB');
    }
    try {
      final value = jsonDecode(text);
      if (value is! Map<String, dynamic> ||
          value['format'] != format ||
          (value['version'] != 1 && value['version'] != version) ||
          value['reports'] is! List ||
          value['name'] is! String ||
          value['omittedReports'] is! int) {
        throw const FormatException('不是受支持的 RhythmQuake 回放包');
      }
      final package = _decodeLegacyValue(value);
      final stationArchive = value['stationArchive'];
      return package
        .._legacyCompressedStations =
            value['version'] == version &&
            package.stationFrames.isNotEmpty &&
            stationArchive is Map &&
            stationArchive['format'] == StationReplayFrames.format;
    } on _MissingLegacyPackageClockAdmission {
      rethrow;
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException('回放包结构或事件字段无效');
    }
  }

  factory HistoryReplayPackage.decodeNativeLegacyIndex(
    Map<String, dynamic> index, {
    Map<String, dynamic>? stationArchive,
  }) {
    if (index['indexVersion'] != 1) {
      throw StateError('Missing saved legacy replay index');
    }
    if (index['error'] case final String error) {
      throw FormatException(error);
    }
    if ((index['compressedStationBody'] == true) != (stationArchive != null)) {
      throw const FormatException('压缩测站档与索引不一致');
    }
    try {
      return _decodeLegacyValue({
        'name': index['name'],
        'reports': [
          for (final row in index['reportsJson'] as List)
            jsonDecode(row as String),
        ],
        'omittedReports': index['omittedReports'],
        if (index['arrivalInstantsUtc'] != null)
          'arrivalInstantsUtc': index['arrivalInstantsUtc'],
        'captureEndedAt': index['captureEndedAt'],
        'stationArchive': ?stationArchive,
      }, projectedStations: index['plainStationBody'] == true ? () {
        if (index['plainStationError'] case final String error) {
          throw FormatException(error);
        }
        return [
          for (final row in index['plainStationFrames'] as List)
            _materializeNativeInlineStation(row as Map),
        ];
      } : (index['compressedStationDirectory'] is List ||
          index['compressedStationDirectoryError'] is String) ? () {
        if (index['compressedStationDirectoryError'] case final String error) {
          throw FormatException(error);
        }
        return StationReplayFrames.decode(
          stationArchive!,
          nativeDirectory: index['compressedStationDirectory'] as List,
          validateNativeModel: nativeCompressedModelEnabled,
        );
      } : null);
    } on _MissingLegacyPackageClockAdmission {
      rethrow;
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException('回放包结构或事件字段无效');
    }
  }

  static StationHistoryFrame _materializeNativeInlineStation(Map row) {
    final frame = jsonDecode(row['frame'] as String) as Map<String, dynamic>;
    return StationHistoryFrame.fromNativeReplayIndex(
      receivedMicros: row['micros'] as int,
      snapshot: frame['snapshot'] as Map<String, dynamic>,
      originalJson: frame['originalJson'] as Map<String, dynamic>?,
    );
  }

  static HistoryReplayPackage _decodeLegacyValue(
    Map<String, dynamic> value, {
    List<StationHistoryFrame> Function()? projectedStations,
  }) {
    final reports = value['reports'] as List;
    if (reports.length > maxReports) {
      throw const FormatException('回放报文过多');
    }
    List<DateTime?>? arrivalInstants;
    if (value.containsKey('arrivalInstantsUtc')) {
      final arrivals = value['arrivalInstantsUtc'];
      if (arrivals is! List || arrivals.length != reports.length) {
        throw const FormatException('接收时间元数据无效');
      }
      arrivalInstants = arrivals.map<DateTime?>((time) {
        if (time == null) {
          return null;
        }
        final instant = time is String ? DateTime.tryParse(time) : null;
        if (instant == null || !instant.isUtc) {
          throw const FormatException('接收时间必须标明 UTC 或时区');
        }
        return instant;
      }).toList();
    }
    return HistoryReplayPackage._validated(
      value['name'],
      reports
          .map(
            (e) =>
                UnifiedQuakeData.fromMap(Map<String, dynamic>.from(e as Map)),
          )
          .toList(),
      value['omittedReports'],
      arrivalInstants: arrivalInstants,
      importedLegacy: true,
      stationFrames: projectedStations != null
          ? projectedStations()
          : value['stationArchive'] != null
          ? (value['stationArchive']['format'] == StationReplayFrames.format
                ? StationReplayFrames.decode(value['stationArchive'] as Map)
                : StationJsonArchive.decode(value['stationArchive'] as Map))
          : (value['stationFrames'] as List? ?? const [])
                .map((frame) => StationHistoryFrame.fromMap(frame as Map))
                .toList(),
      captureEndedAt: value['captureEndedAt'] == null
          ? null
          : DateTime.parse(value['captureEndedAt'] as String),
    );
  }
}

Duration _legacyPlaybackWindow(HistoryReplayPackage package) {
  if (!_legacyReplayRuntime) return package.playbackDuration;
  final last = package.reports.last;
  final base = package.times.last.add(const Duration(seconds:30));
  final expiry = last.isEew && last.originTime != null
      ? QuakeTime.unifiedInstantUtc(last).add(eewDisplayDuration(last))
      : null;
  final capture = package.captureEndedAt;
  final station = package.stationFrames.isNotEmpty
      ? StationReplayFrames.describe(package.stationFrames).last.receivedAt
          .add(const Duration(seconds:30)) : null;
  final stored = package.storedStations?.lastReceivedAt?.add(const Duration(seconds:30));
  return Duration(microseconds:_legacyRuntimeRule('window',{
    'start':package.times.first.microsecondsSinceEpoch,
    'ends':[for(final time in [base,expiry,capture,station,stored])
      if(time!=null) time.microsecondsSinceEpoch],
  }) as int);
}

class _ReplayPlan {
  final List<(UnifiedQuakeData, DateTime)> reports;
  final List<StationHistoryFrame> stationFrames;
  final List<(HistoryReplayPackage, DateTime)> expiries;
  final DateTime start;
  final DateTime end;
  final bool manual;
  final int eventCount;
  final int skipped;
  final bool missingAnchorTime;
  final bool usesArrivalTiming;
  final Map<UnifiedQuakeData, Future<UnifiedQuakeData> Function()>
  reportReaders;

  _ReplayPlan({
    required this.reports,
    required this.stationFrames,
    required this.expiries,
    required this.start,
    required this.end,
    required this.manual,
    required this.eventCount,
    this.skipped = 0,
    this.missingAnchorTime = false,
    this.usesArrivalTiming = false,
    this.reportReaders = const {},
  });

  factory _ReplayPlan.single(
    HistoryReplayPackage package, {
    bool missingAnchorTime = false,
  }) => _ReplayPlan(
    reports: [
      for (var i = 0; i < package.reports.length; i++)
        (package.reports[i], package.times[i]),
    ],
    stationFrames: package.stationFrames,
    expiries: const [],
    start: package.times.first,
    end: package.times.first.add(_legacyPlaybackWindow(package)),
    manual: package.manualTiming,
    eventCount: 1,
    missingAnchorTime: missingAnchorTime,
    usesArrivalTiming: package.usesArrivalTiming,
    reportReaders: {
      for (final entry
          in package.storedReports?.payloads.entries ??
              const <MapEntry<UnifiedQuakeData, StoredReportPayload>>[])
        if (entry.value.load != null) entry.key: entry.value.load!,
    },
  );

  factory _ReplayPlan.linked(
    HistoryReplayPackage anchor,
    Iterable<HistoryReplayPackage> candidates, {
    int skipped = 0,
  }) {
    final HistoryReplayTiming basis;
    if (_legacyReplayRuntime) {
      _requireLegacyRuntime();
      final arrival = HistoryReplayPackage._clockAdmission(
        anchor.reports, anchor._arrivalInstants,
      )['valid'] as bool;
      final mode = _legacyRuntimeRule('basis', {
        'arrival':arrival,'manual':anchor.manualTiming,
      }) as String;
      if (mode == 'manual') {
        return _ReplayPlan.single(anchor, missingAnchorTime:true);
      }
      basis = HistoryReplayTiming.values.byName(mode);
    } else if (HistoryReplayPackage._consistentTimes(
      anchor.reports,
      anchor._arrivalInstants,
    )) {
      basis = HistoryReplayTiming.arrival;
    } else if (!anchor.manualTiming) {
      basis = HistoryReplayTiming.report;
    } else {
      return _ReplayPlan.single(anchor, missingAnchorTime: true);
    }
    final primary = anchor._withTiming(basis);
    final start = primary.times.first;
    final anchorEnd = start.add(_legacyPlaybackWindow(primary));
    final selected = [primary];
    final seen = {primary.identity};
    // Match the clicked event's window, not an unbounded chain of overlaps.
    for (final candidate in candidates) {
      if (seen.contains(candidate.identity)) {
        continue;
      }
      try {
        final timed = candidate._withTiming(basis);
        seen.add(candidate.identity);
        final end = timed.times.first.add(_legacyPlaybackWindow(timed));
        final overlap = _legacyReplayRuntime
            ? _legacyRuntimeRule('overlap', {
                'candidateStart':timed.times.first.microsecondsSinceEpoch,
                'candidateEnd':end.microsecondsSinceEpoch,
                'anchorStart':start.microsecondsSinceEpoch,
                'anchorEnd':anchorEnd.microsecondsSinceEpoch,
              }) as bool
            : timed.times.first.isBefore(anchorEnd) && end.isAfter(start);
        if (overlap) selected.add(timed);
      } on FormatException {
        skipped++;
      }
    }
    final reports = <(UnifiedQuakeData, DateTime)>[];
    final frames = <String, StationReplayEntry>{};
    final releases = <void Function()>[];
    final expiries = <(HistoryReplayPackage, DateTime)>[];
    final readers = <UnifiedQuakeData, Future<UnifiedQuakeData> Function()>{};
    var end = anchorEnd;
    for (final package in selected) {
      for (final entry
          in package.storedReports?.payloads.entries ??
              const <MapEntry<UnifiedQuakeData, StoredReportPayload>>[]) {
        if (entry.value.load != null) {
          readers[entry.key] = entry.value.load!;
        }
      }
      final expiry = package.times.first.add(_legacyPlaybackWindow(package));
      expiries.add((package, expiry));
      if (!_legacyReplayRuntime && expiry.isAfter(end)) {
        end = expiry;
      }
      if (!_legacyReplayRuntime) {
      final initial = <String, UnifiedQuakeData>{};
      for (var i = 0; i < package.reports.length; i++) {
        final report = package.reports[i];
        final time = package.times[i];
        if (!identical(package, primary) && !time.isAfter(start)) {
          initial[jsonEncode([report.source, report.eventId])] = report;
        } else {
          reports.add((report, time));
        }
      }
      // Restore already-active events at the cursor using their latest report.
      reports.addAll(initial.values.map((report) => (report, start)));
      }
      if (package.stationFrames is StationReplayFrames) {
        releases.add((package.stationFrames as StationReplayFrames).release);
      }
      for (final frame in StationReplayFrames.describe(package.stationFrames)) {
        final key = '${frame.kind}:${frame.receivedAt.microsecondsSinceEpoch}';
        final previous = frames[key];
        final stationChoice = _legacyReplayRuntime
            ? _legacyRuntimeRule('stationChoice', {
                'already':previous != null,
                'sameKnownIdentity':frame.identity != null &&
                    previous?.identity == frame.identity,
                'eitherFile':previous?.filePath != null || frame.filePath != null,
              }) as int
            : null;
        if (previous != null && (stationChoice == null
            ? previous.identity != frame.identity || frame.identity == null
            : stationChoice >= 2)) {
          if (stationChoice == null
              ? previous.filePath != null || frame.filePath != null
              : stationChoice == 3) {
            frames[key] = StationReplayEntry.file(
              frame.receivedAt,
              frame.kind,
              '${previous.identity}:${frame.identity}',
              filePath: null,
              load: () async {
                final a = await previous.loadAsync();
                final b = await frame.loadAsync();
                if (!_sameLegacyStation(jsonEncode(a.toMap()), jsonEncode(b.toMap()))) {
                  throw const FormatException('联动回放的同一时刻测站记录冲突');
                }
                return a;
              },
            );
            continue;
          } else {
            if (!_sameLegacyStation(
                jsonEncode(previous.load().toMap()), jsonEncode(frame.load().toMap()))) {
              throw const FormatException('联动回放的同一时刻测站记录冲突');
            }
          }
        }
        frames[key] = previous ?? frame;
      }
    }
    final List<(UnifiedQuakeData,DateTime)> orderedReports;
    final List<StationReplayEntry> orderedStations;
    if (_legacyReplayRuntime) {
      final endIndex = _legacyRuntimeRule('endIndex', {
        'anchorEnd':anchorEnd.microsecondsSinceEpoch,
        'times':[for (final expiry in expiries) expiry.$2.microsecondsSinceEpoch],
      }) as int?;
      if (endIndex != null) end = expiries[endIndex].$2;
      final slots = <(String,String),int>{};
      final order = _legacyRuntimeRule('reports', {
        'start':start.microsecondsSinceEpoch,
        'groups':[
          for (final package in selected)
            [
              for (final (i,report) in package.reports.indexed)
                [
                  package.times[i].microsecondsSinceEpoch,
                  slots.putIfAbsent((report.source,report.eventId),()=>slots.length),
                ],
            ],
        ],
      }) as List;
      (UnifiedQuakeData,DateTime) project(List row) {
        final package = selected[row[0] as int];
        final i = row[1] as int;
        return (package.reports[i],row[2]==true ? start : package.times[i]);
      }
      orderedReports = [for (final row in order.cast<List>()) project(row)];
      final stationEntries = frames.values.toList();
      final orderStations = _legacyRuntimeRule('stations', {
        'times':[for(final e in stationEntries) e.receivedAt.microsecondsSinceEpoch],
      }) as List;
      orderedStations = [for(final i in orderStations.cast<int>()) stationEntries[i]];
    } else {
      final indexed = reports.indexed.toList()
        ..sort((a, b) {
          final time = a.$2.$2.compareTo(b.$2.$2);
          return time != 0 ? time : a.$1.compareTo(b.$1);
        });
      orderedReports = indexed.map((item) => item.$2).toList();
      orderedStations = frames.values.toList()
        ..sort((a,b)=>a.receivedAt.compareTo(b.receivedAt));
    }
    return _ReplayPlan(
      reports: orderedReports,
      stationFrames: StationReplayFrames(orderedStations, release: releases),
      expiries: expiries,
      start: start,
      end: end,
      manual: false,
      eventCount: selected.length,
      skipped: skipped,
      usesArrivalTiming: basis == HistoryReplayTiming.arrival,
      reportReaders: readers,
    );
  }
}

typedef SavedStationWire = Map<EewEventGroup, List<Map<String, Object>>>;
typedef SavedArrivalWire = Map<EewEventGroup, Map<UnifiedQuakeData, DateTime?>>;
typedef ReplayLegacyIndexer = Future<Map> Function(String text);
typedef ReplayZipIndexer = Future<Map> Function(
  String manifest,
  List<List<String>> files,
  List<String?> frames,
);

/// Keep the controller's selection gate and the provider's transport in sync.
const windowsStagedImportedReplay = bool.fromEnvironment(
  'RQ_WINDOWS_STAGED_IMPORTED_STATIONS',
  defaultValue: true,
);
const windowsNativeMixedStationImport = bool.fromEnvironment(
  'RQ_WINDOWS_NATIVE_MIXED_STATION_IMPORT',
  defaultValue: true,
);

/// Plays accepted historical snapshots, not new upstream deliveries. The raw
/// bodies and displayed source times remain unchanged; only the map clock shifts.
class HistoryReplayController extends ChangeNotifier {
  final void Function(UnifiedQuakeData) onReport;
  final void Function(String) onClear;
  final DateTime Function() now;
  final Iterable<EewEventGroup> Function()? historyGroups;
  final Future<EewEventGroup> Function(EewEventGroup)? loadHistoryGroup;
  final Future<EewEventGroup> Function(EewEventGroup)? prepareNativeLegacyReplayIndex;
  final Future<List<int>> Function(EewEventGroup, List<EewEventGroup>,
      Map<UnifiedQuakeData, DateTime?>, DateTime?)? previewNativeLegacyImportLocal;
  final void Function(String, UnifiedQuakeData)? onEventExpired;
  final FutureOr<void> Function(
    EewEventGroup,
    int,
    List<EewEventGroup>?,
    SavedStationWire,
    SavedArrivalWire?,
  )?
  requestNativeStoredReplay;
  final bool Function(EewEventGroup)? canReadIndexedStations;
  final List<StationReplayEntry> Function(EewEventGroup)? readIndexedStations;
  final void Function(String, int, int, String?)? answerNativeStationReplay;
  final ReplayZipIndexer? indexReplayZip;
  final ReplayLegacyIndexer? indexLegacyReplay;
  final bool requireNativeBackend;
  final bool nativeImportedPlayback;
  final bool nativeImportedManualPlayback;
  final bool nativeImportedCompressedStationsPlayback;
  final void Function(String, int)? controlNativeStoredReplay;
  final void Function(int, int, UnifiedQuakeData?, String?)?
  finishNativeStoredReplayRead;
  HistoryReplayController({
    required this.onReport,
    required this.onClear,
    DateTime Function()? now,
    this.historyGroups,
    this.loadHistoryGroup,
    this.prepareNativeLegacyReplayIndex,
    this.previewNativeLegacyImportLocal,
    this.onEventExpired,
    this.requestNativeStoredReplay,
    this.controlNativeStoredReplay,
    this.finishNativeStoredReplayRead,
    this.canReadIndexedStations,
    this.readIndexedStations,
    this.answerNativeStationReplay,
    this.indexReplayZip,
    this.indexLegacyReplay,
    this.requireNativeBackend = false,
    this.nativeImportedPlayback = false,
    this.nativeImportedManualPlayback = false,
    this.nativeImportedCompressedStationsPlayback = false,
  }) : now = now ?? (() => NtpService().now.toUtc());

  HistoryReplayPackage? _package;
  EewEventGroup? _storedAnchor;
  EewEventGroup? _nativeSelection;
  int? _nativeRequest;
  Completer<void>? _nativeStart;
  Map<UnifiedQuakeData, Future<UnifiedQuakeData> Function()> _nativeReaders =
      const {};
  final _nativeStationReaders = <int, StationReplayEntry>{};
  final _nativeStationFrames = <int, StationHistoryFrame>{};
  final _nativeStationReads = <int, List<int>>{};
  String? _nativeStationSession;
  ({
    int total,
    int stations,
    int eventCount,
    int skipped,
    bool missingTime,
    bool arrival,
  })?
  _nativeDisplay;
  HistoryReplayPackage? get package => _package;
  String? _session;
  Timer? _timer;
  Timer? _stationTimer;
  Timer? _stationPublishTimer;
  bool _stationDelivering = false;
  static const _stationUiPublishInterval = Duration(milliseconds: 80);
  Map<String, StationHistoryFrame> _stationDisplayCurrent = const {};
  Map<String, StationHistoryFrame>? _pendingStationSnapshot;
  DateTime? _lastStationSnapshotPublishedAt;
  String? playbackError;
  final List<Timer> _expiryTimers = [];
  final Map<String, HistoryReplayPackage> _imports = {};
  List<EewEventGroup> _relatedHistory = const [];
  _ReplayPlan? _plan;
  bool _timelineLinked = false;
  bool _timelineSettingChanged = false;
  static const timelinePreferenceKey = 'history_replay_timeline_linked';
  bool get timelineLinked => _timelineLinked;
  int get totalReports =>
      _nativeDisplay?.total ??
      _plan?.reports.length ??
      package?.reports.length ??
      0;
  int get totalStationFrames =>
      _nativeDisplay?.stations ??
      _plan?.stationFrames.length ??
      ((package?.stationFrames.length ?? 0) +
          (package?.storedStations?.frameKeys.length ?? 0));
  int get linkedEventCount =>
      _nativeDisplay?.eventCount ?? _plan?.eventCount ?? 1;
  int get skippedLinkedEvents => _nativeDisplay?.skipped ?? _plan?.skipped ?? 0;
  bool get missingTimelineTime =>
      _nativeDisplay?.missingTime ?? _plan?.missingAnchorTime ?? false;
  bool get usesArrivalTimeline =>
      _nativeDisplay?.arrival ??
      _plan?.usesArrivalTiming ??
      package?.usesArrivalTiming ??
      false;
  List<HistoryReplayPackage> get importedPackages =>
      List.unmodifiable(_imports.values);

  void restoreTimelineLinked(bool value) {
    if (_timelineSettingChanged || _timelineLinked == value) {
      return;
    }
    _timelineLinked = value;
    notifyListeners();
  }

  void setTimelineLinked(bool value) {
    if (_timelineLinked == value) {
      return;
    }
    _timelineSettingChanged = true;
    _timelineLinked = value;
    if (!active) {
      _plan = null;
    }
    notifyListeners();
    unawaited(
      SharedPreferences.getInstance()
          .then((prefs) async {
            if (!await prefs.setBool(timelinePreferenceKey, value)) {
              throw StateError('Could not save replay timeline setting');
            }
          })
          .catchError((Object error) {
            debugPrint('Replay timeline setting save failed: $error');
          }),
    );
  }

  bool _sharesBackingDirectory(
    HistoryReplayPackage candidate,
    Iterable<HistoryReplayPackage> retained,
  ) {
    final root = candidate.storedReports?.recordKey;
    if (root == null || root.isEmpty) {
      return false;
    }
    return retained.any(
      (other) =>
          !identical(other, candidate) &&
          other.storedReports?.recordKey == root,
    );
  }

  void _releaseSupersededPackages(Iterable<HistoryReplayPackage> superseded) {
    final retained = <HistoryReplayPackage>{
      ..._imports.values,
      if (_package != null) _package!,
    };
    for (final package in superseded.toSet()) {
      if (retained.contains(package) ||
          _sharesBackingDirectory(package, retained)) {
        continue;
      }
      unawaited(package.releaseFiles?.call());
    }
  }

  void importPackages(List<HistoryReplayPackage> values) {
    if (values.isEmpty) {
      return;
    }
    stop();
    final superseded = <HistoryReplayPackage>[];
    for (final value in values) {
      final previous = _imports[value.identity];
      if (previous != null && !identical(previous, value)) {
        superseded.add(previous);
      }
      _imports[value.identity] = value;
    }
    final target = _imports[values.first.identity]!;
    load(target);
    _releaseSupersededPackages(superseded);
  }

  final stationSnapshots = ValueNotifier<Map<String, StationHistoryFrame>>(
    const {},
  );
  NativeLegacyReplayReportCursor? _legacyReportCursor;
  NativeLegacyReplayStationCursor? _legacyStationCursor;
  VoidCallback? _advance;
  int _sequence = 0;
  int? _transportCanceledRequest;
  int played = 0;
  Duration _clockOffset = Duration.zero;
  Duration get clockOffset => _clockOffset;
  DateTime get position => now().subtract(_clockOffset);
  bool get active => _session != null;
  @visibleForTesting
  bool get usesNativeStoredReplayForTest => _nativeRequest != null;
  bool get holding => active &&
      (_legacyReportCursor == null
          ? played == totalReports
          : _legacyReportCursor!.schedule == 1);

  bool _supportsNativeSelection(
    EewEventGroup group,
    Iterable<EewEventGroup>? linked,
  ) =>
      requestNativeStoredReplay != null &&
      controlNativeStoredReplay != null &&
      _supportsNativeGroup(group) &&
      (linked == null ||
          (_imports.isEmpty
              ? linked.every(_supportsNativeGroup)
              : _nativeLocalAnchorMayLinkImports(group, linked)));

  static const _useCrossImportedStations = bool.fromEnvironment(
    'RQ_WINDOWS_NATIVE_CROSS_IMPORTED_STATIONS',
    defaultValue: true,
  );

  static const _useThreeImportedStations = bool.fromEnvironment(
    'RQ_WINDOWS_NATIVE_THREE_IMPORTED_STATIONS',
    defaultValue: true,
  );

  static const _useFourImportedStations = bool.fromEnvironment(
    'RQ_WINDOWS_NATIVE_FOUR_IMPORTED_STATIONS',
    defaultValue: true,
  );

  static const _useMixedImportedReplay = bool.fromEnvironment(
    'RQ_WINDOWS_NATIVE_MIXED_IMPORTED_REPLAY',
    defaultValue: true,
  );

  bool _canStageMixedStationImports(
    Iterable<EewEventGroup> local,
    Iterable<HistoryReplayPackage> imported,
  ) {
    if (!windowsNativeMixedStationImport || !_useMixedImportedReplay || !requireNativeBackend ||
        !nativeImportedPlayback || local.isEmpty || imported.isEmpty ||
        !local.any((group) => group.hasStationHistory)) {
      return false;
    }
    for (final group in local) {
      if (!_supportsNativeGroup(group)) return false;
      try {
        final shaped = HistoryReplayPackage.fromGroup(group);
        if (!shaped.usesArrivalTiming) return false;
      } on FormatException {
        return false;
      }
    }
    const nativeMixedZip = bool.fromEnvironment(
      'RQ_WINDOWS_NATIVE_MIXED_ZIP_STATIONS',
      defaultValue: true,
    );
    final sameFormat = imported.every((p) => p.hasLegacyCompressedStations) ||
        (nativeMixedZip && imported.every((p) => p._nativeZipIndex));
    const nativeBlend = bool.fromEnvironment('RQ_WINDOWS_NATIVE_MIXED_ZIP_V2_STATIONS', defaultValue: true);
    final supportedFormats = sameFormat || (nativeMixedZip && nativeBlend &&
        imported.every((p) => p.hasLegacyCompressedStations || p._nativeZipIndex));
    return supportedFormats && imported.every((package) =>
        package.stationFrames.isNotEmpty && package.usesArrivalTiming &&
        _supportsNativeImport(package));
  }

  bool _nativeLocalAnchorMayLinkImports(
    EewEventGroup anchor,
    Iterable<EewEventGroup> local,
  ) {
    if (_canStageMixedStationImports([anchor, ...local], _imports.values)) {
      return true;
    }
    if (!_useMixedImportedReplay || !nativeImportedPlayback) return false;
    for (final group in [anchor, ...local]) {
      if (group.hasStationHistory || !_supportsNativeGroup(group)) return false;
      try {
        final package = HistoryReplayPackage.fromGroup(group);
        if (!HistoryReplayPackage._consistentTimes(
          package.reports,
          package.arrivalInstants,
        )) {
          return false;
        }
      } on FormatException {
        return false;
      }
    }
    return _imports.values.every(
      (package) =>
          package.stationFrames.isEmpty &&
          _supportsNativeImport(package) &&
          HistoryReplayPackage._consistentTimes(
            package.reports,
            package.arrivalInstants,
          ),
    );
  }

  EewEventGroup _importAsLoadedGroup(HistoryReplayPackage package) =>
      EewEventGroup(
        eventId: package.reports.first.eventId,
        firstArrivedAt: package.times.first,
        reports: package.reports,
        storedReports: package.storedReports,
        stationFrames: package.stationFrames,
        captureEndedAt: package.captureEndedAt,
      );

  Future<void> _playNativeLocalAnchorWithImports(
    EewEventGroup anchor,
    List<EewEventGroup> local,
  ) {
    final imports = {
      for (final package in _imports.values)
        _importAsLoadedGroup(package): package,
    };
    return _playNativeStoredGroup(
      anchor,
      [...local, ...imports.keys],
      checkCrossImportedStations: _canStageMixedStationImports(
        [anchor, ...local], _imports.values,
      ),
      importedStations: {
        for (final entry in imports.entries)
          if (entry.value.stationFrames.isNotEmpty)
            entry.key: StationReplayFrames.describe(entry.value.stationFrames).toList(),
      },
      importedArrivals: {
        for (final group in [anchor, ...local])
          group: {for (final report in group.reports) report: report.arrivedAt},
        for (final entry in imports.entries)
          entry.key: {
            for (final (i, report) in entry.value.reports.indexed)
              report: entry.value.arrivalInstants[i],
          },
      },
    );
  }

  bool _supportsNativeGroup(EewEventGroup group) =>
      (!group.hasStationHistory ||
          (canReadIndexedStations?.call(group) == true &&
              readIndexedStations != null &&
              answerNativeStationReplay != null)) &&
      (!group.hasDeferredReports ||
          (finishNativeStoredReplayRead != null &&
              group.storedReports!.payloads.values.every(
                (ref) => ref.fileId != null && ref.load != null,
              ))) &&
      group.reports.every((r) => r.isEew && !r.isJmaLpgm && !r.isVolcanoEvent);

  /// Entry used by the saved-history row, not by imported replay bundles.
  /// Choose exactly one scheduler before preparation begins.
  void loadStoredGroup(
    EewEventGroup group,
    List<EewEventGroup> relatedHistory,
  ) {
    if (!_supportsNativeSelection(
      group,
      timelineLinked ? relatedHistory : null,
    )) {
      load(
        HistoryReplayPackage.fromGroup(group),
        remember: false,
        relatedHistory: relatedHistory,
        storedGroup: group,
      );
      return;
    }
    stop();
    _relatedHistory = relatedHistory;
    _storedAnchor = group;
    _nativeSelection = group;
    _package = null;
    played = 0;
    notifyListeners();
  }

  Future<void> _playNativeStoredGroup(
    EewEventGroup group,
    List<EewEventGroup>? linked, {
    Map<EewEventGroup, List<StationReplayEntry>>? importedStations,
    SavedArrivalWire? importedArrivals,
    bool checkCrossImportedStations = false,
  }) async {
    stop();
    _nativeReaders = {
      for (final selected in [group, ...?linked])
        for (final entry
            in selected.storedReports?.payloads.entries ??
                const <MapEntry<UnifiedQuakeData, StoredReportPayload>>[])
          entry.key: ?entry.value.load,
    };
    final request = ++_sequence;
    final started = Completer<void>();
    _nativeRequest = request;
    _nativeStart = started;
    preparing = true;
    playbackError = null;
    played = 0;
    notifyListeners();
    try {
      final stationWire = <EewEventGroup, List<Map<String, Object>>>{};
      for (final selected in [group, ...?linked]) {
        if (!selected.hasStationHistory || stationWire.containsKey(selected)) {
          continue;
        }
        stationWire[selected] = [
          for (final entry
              in importedStations?[selected] ?? readIndexedStations!(selected))
            () {
              final token = _nativeStationReaders.length + 1;
              _nativeStationReaders[token] = entry;
              return <String, Object>{
                'token': token,
                'at': entry.receivedAt.microsecondsSinceEpoch,
                'kind': entry.kind,
                'identity': entry.identity!,
                if (checkCrossImportedStations) 'checkWhenDue': true,
              };
            }(),
        ];
      }
      final transport = requestNativeStoredReplay!(
        group,
        request,
        linked,
        stationWire,
        importedArrivals,
      );
      if (transport is Future<void>) {
        // Attach an error handler before waiting on transport; the same
        // native batch can finish both the commit and the start handshake.
        unawaited(started.future.then<void>((_) {}, onError: (Object _) {}));
        await transport;
      }
      // Bound a bad bridge/start handshake only; reports and expiry always
      // use Rust's clock and never schedule a Dart replay timer.
      await started.future.timeout(const Duration(seconds: 5));
    } catch (_) {
      if (_nativeRequest == request) {
        stop();
      } else if (_transportCanceledRequest == request) {
        // A user stop invalidates an in-flight stage without a spurious error.
        return;
      }
      rethrow;
    }
  }

  void acceptNativeStoredReplay(Map state, Map<int, UnifiedQuakeData> views) {
    final request = _nativeRequest;
    if (request == null || state['request'] != request) return;
    if (state['error'] case final String message) {
      final waiter = _nativeStart;
      _nativeStart = null;
      _nativeRequest = null;
      _nativeReaders = const {};
      _nativeDisplay = null;
      _endNativeStationReplay();
      preparing = false;
      final label = switch (message) {
        'invalid report count' => '回放报文数量无效',
        'history spans over 24h' => '单个回放包跨度不能超过 24 小时',
        'invalid capture end' => '测站回放时间跨度无效',
        'missing linked clock' => '回放缺少可联动的时间信息',
        'stations require arrival clock' => '测站回放需要有效的报文接收时间',
        'conflicting station frames' => '联动回放的同一时刻测站记录冲突',
        _ => '回放报文缺少原始数据或事件字段无效',
      };
      waiter?.completeError(FormatException(label));
      notifyListeners();
      return;
    }
    played = state['played'] as int;
    _clockOffset = Duration(microseconds: state['offsetUs'] as int);
    if (state['active'] != true) {
      _nativeRequest = null;
      _session = null;
      _nativeReaders = const {};
      _nativeDisplay = null;
      _endNativeStationReplay();
      preparing = false;
      _refreshNativeFinishedSelection();
      if (state['readError'] case final String error) {
        playbackError = '回放报文读取失败：$error';
      }
      if (state['stationError'] case final String error) {
        playbackError = '回放失败：$error';
      }
      notifyListeners();
      return;
    }
    _session = state['session'] as String;
    final stations = state['stationCount'] as int? ?? 0;
    if (stations > 0 && _nativeStationSession == null) {
      _nativeStationSession = _session;
      ReplaySourceEstimation.instance.start(_session!, () => position);
    }
    _nativeDisplay = (
      total: state['total'] as int,
      stations: stations,
      eventCount: state['linkedEventCount'] as int? ?? 1,
      skipped: state['skipped'] as int? ?? 0,
      missingTime: state['missingAnchorTime'] == true,
      arrival: state['basis'] == 'arrival',
    );
    // Imported ZIPs keep their original package, including its ownership of
    // the temporary directory. Only a saved history row needs a UI package.
    final selection = _nativeSelection;
    if (selection != null && state['plan'] is List) {
      final plan = state['plan'] as List;
      final reports = [for (final row in plan) views[row[0]]!];
      _package = HistoryReplayPackage._(
        selection.latest.displayHypocenter,
        List.unmodifiable(reports),
        List.unmodifiable([
          for (final row in plan)
            DateTime.fromMicrosecondsSinceEpoch(row[1] as int, isUtc: true),
        ]),
        selection.reports.length - reports.length,
        HistoryReplayTiming.values.byName(
          (state['anchorBasis'] ?? state['basis']) as String,
        ),
        List.unmodifiable([
          for (final event in reports) event.arrivedAt?.toUtc(),
        ]),
        false,
        const [],
        selection.captureEndedAt,
        selection.storedStations,
        selection.storedReports,
      );
    }
    preparing = false;
    final waiter = _nativeStart;
    _nativeStart = null;
    waiter?.complete();
    notifyListeners();
    if (state['readBase'] case final int token) {
      final reader = _nativeReaders[views[token]];
      unawaited(_answerNativeStoredRead(request, token, reader));
    }
  }

  @visibleForTesting
  void Function(StationHistoryFrame, DateTime)? stationDeliveryObserverForTest;

  void acceptNativeStationReplay(Map state) {
    final request = _nativeRequest;
    if (request == null || state['request'] != request) return;
    if (state['accepted'] case final int id) _nativeStationReads.remove(id);
    if (state['view'] case final List tokens) {
      stationSnapshots.value = Map.unmodifiable({
        for (final token in tokens)
          _nativeStationFrames[token]!.kind: _nativeStationFrames[token]!,
      });
    }
    final retain = <int>{
      ...(state['retain'] as List).cast<int>(),
      ..._nativeStationReads.values.expand((ids) => ids),
    };
    _nativeStationFrames.removeWhere((token, _) => !retain.contains(token));
    if (state['read'] case final Map read) {
      final id = read['id'] as int;
      final tokens = (read['tokens'] as List).cast<int>();
      _nativeStationReads[id] = tokens;
      final checks = <int, List<int>>{
        for (final row in read['checks'] as List? ?? const [])
          (row['token'] as int): (row['with'] as List).cast<int>(),
      };
      unawaited(_readNativeStationBatch(request, id, tokens, checks));
    }
  }

  Future<void> _readNativeStationBatch(
    int request,
    int id,
    List<int> tokens,
    Map<int, List<int>> checks,
  ) async {
    final frames = <int, StationHistoryFrame>{};
    final inferences = <Future<void>>[];
    try {
      for (final token in tokens) {
        final entry = _nativeStationReaders[token]!;
        final frame = entry.cachedFrame ?? await entry.loadAsync();
        if (_nativeRequest != request) return;
        // The Rust station owner selects equality reads at their original
        // deadline. The host transports the same fully decoded frame bytes
        // the legacy reader compared, and leaves the decision to Rust.
        if (checks[token] case final alternatives?) {
          final canonical = jsonEncode(frame.toMap());
          for (final other in alternatives) {
            final reader = _nativeStationReaders[other]!;
            final alternative = reader.cachedFrame ?? await reader.loadAsync();
            if (_nativeRequest != request) return;
            if (NativeReplayPolicy.prepare({
                  'op': 'equalStationBody',
                  'left': canonical,
                  'right': jsonEncode(alternative.toMap()),
                }) !=
                true) {
              throw const FormatException('联动回放的同一时刻测站记录冲突');
            }
          }
        }
        frames[token] = frame;
        stationDeliveryObserverForTest?.call(frame, position);
        inferences.add(ReplaySourceEstimation.instance.process(frame));
      }
      if (_nativeRequest != request) return;
      _nativeStationFrames.addAll(frames);
      answerNativeStationReplay!('stationLoaded', request, id, null);
    } catch (error) {
      if (_nativeRequest == request) {
        answerNativeStationReplay!('stationReadFailed', request, id, '$error');
      }
      return;
    }
    await Future.wait(inferences);
    if (_nativeRequest == request) {
      answerNativeStationReplay!('stationInferred', request, id, null);
    }
  }

  void _endNativeStationReplay() {
    final session = _nativeStationSession;
    _nativeStationSession = null;
    _nativeStationReaders.clear();
    _nativeStationReads.clear();
    _nativeStationFrames.clear();
    if (session != null && ReplaySourceEstimation.instance.session == session) {
      ReplaySourceEstimation.instance.stop();
    }
    if (session != null && stationSnapshots.value.isNotEmpty) {
      stationSnapshots.value = const {};
    }
  }

  Future<void> _answerNativeStoredRead(
    int request,
    int token,
    Future<UnifiedQuakeData> Function()? reader,
  ) async {
    if (_nativeRequest != request) return;
    try {
      if (reader == null) throw StateError('Missing saved report reader');
      final event = await reader();
      if (_nativeRequest == request) {
        finishNativeStoredReplayRead!(request, token, event, null);
      }
    } catch (error) {
      if (_nativeRequest == request) {
        finishNativeStoredReplayRead!(request, token, null, '$error');
      }
    }
  }

  void load(
    HistoryReplayPackage value, {
    bool remember = true,
    List<EewEventGroup>? relatedHistory,
    EewEventGroup? storedGroup,
  }) {
    stop();
    HistoryReplayPackage? superseded;
    if (remember) {
      final previous = _imports[value.identity];
      if (previous != null && !identical(previous, value)) {
        superseded = previous;
      }
      _imports[value.identity] = value;
    }
    if (relatedHistory != null) {
      _relatedHistory = relatedHistory;
    }
    _package = value;
    _storedAnchor = storedGroup;
    _nativeSelection = null;
    _plan = null;
    played = 0;
    if (superseded != null) {
      _releaseSupersededPackages([superseded]);
    }
    notifyListeners();
  }

  int _preparation = 0;
  bool preparing = false;

  /// Keep only the provider's current summaries while a local selection is idle.
  /// In-flight playback owns its originals through _plan until stop().
  void _refreshNativeFinishedSelection() {
    final previous = _nativeSelection;
    final groups = historyGroups?.call();
    if (previous == null || groups == null) return;
    _relatedHistory = List.unmodifiable(groups);
    final current = _findStoredAnchor(previous, _relatedHistory);
    _storedAnchor = current;
    if (!identical(previous, current)) {
      _nativeSelection = current;
      _package = null;
    }
  }

  void refreshStoredSelection() {
    final groups = historyGroups?.call();
    if (groups == null) {
      return;
    }
    _relatedHistory = List.unmodifiable(groups);
    final anchor = _storedAnchor;
    if (anchor == null) {
      return;
    }
    final current = _findStoredAnchor(anchor, _relatedHistory);
    if (_nativeSelection != null) {
      if (active || preparing) return;
      _storedAnchor = current;
      if (current == null ||
          !_supportsNativeSelection(
            current,
            timelineLinked ? _relatedHistory : null,
          )) {
        _nativeSelection = null;
        _package = current == null || current.savedReportCount == 0
            ? null
            : HistoryReplayPackage.fromGroup(current);
      } else if (!identical(_nativeSelection, current)) {
        _nativeSelection = current;
        _package = null;
      }
      notifyListeners();
      return;
    }
    if (current != null) {
      _storedAnchor = current;
    }
    if (active || preparing) {
      return;
    }
    _storedAnchor = current;
    _package = current == null || current.savedReportCount == 0
        ? null
        : HistoryReplayPackage.fromGroup(current);
    notifyListeners();
  }

  EewEventGroup? _findStoredAnchor(
    EewEventGroup anchor,
    Iterable<EewEventGroup> groups,
  ) {
    for (final group in groups) {
      if (group.eventId == anchor.eventId &&
          group.latest.source == anchor.latest.source) {
        return group;
      }
    }
    return null;
  }

  bool _supportsNativeImport(
    HistoryReplayPackage package, {
    bool allowManual = false,
  }) =>
      (package._nativeZipIndex ||
          package._nativeLegacyIndex ||
          (nativeImportedCompressedStationsPlayback &&
              package.hasLegacyCompressedStations &&
              package.stationFrames.length <= 8192)) &&
      (!package.manualTiming ||
          (allowManual &&
              nativeImportedManualPlayback &&
              package.stationFrames.isEmpty)) &&
      package.hasFileReports &&
      package.reports.every(
        (r) => r.isEew && !r.isJmaLpgm && !r.isVolcanoEvent,
      ) &&
      (package.stationFrames.isEmpty ||
          (answerNativeStationReplay != null &&
              StationReplayFrames.describe(package.stationFrames).every(
                (entry) => entry.filePath != null && entry.identity != null,
              )));

  Future<void>? _tryPlayNativeImports({List<EewEventGroup>? preselectedLocals}) {
    final anchor = package;
    if (!nativeImportedPlayback ||
        _storedAnchor != null ||
        requestNativeStoredReplay == null ||
        controlNativeStoredReplay == null ||
        finishNativeStoredReplayRead == null ||
        anchor == null ||
        !_supportsNativeImport(anchor, allowManual: true)) {
      return null;
    }
    // Mixed local/import linkage is intentionally limited to report-only
    // groups with valid receipt clocks. Other combinations retain the old
    // preview loader and its error/skip behavior.
    final linked = timelineLinked;
    final candidates = linked
        ? _imports.values
        : const <HistoryReplayPackage>[];
    final locals = linked
        ? preselectedLocals ?? (historyGroups?.call() ?? _relatedHistory).toList()
        : const <EewEventGroup>[];
    final importedPackages = [
      anchor,
      ...candidates.where((p) => !identical(p, anchor)),
    ];
    final crossV2 =
        ((importedPackages.length == 2 && _useCrossImportedStations) ||
            (importedPackages.length == 3 && _useThreeImportedStations) ||
            (importedPackages.length == 4 && _useFourImportedStations) ||
            (importedPackages.length > 4 && windowsStagedImportedReplay)) &&
        importedPackages.every((p) => p.hasLegacyCompressedStations);
    final crossZip =
        ((importedPackages.length == 2 &&
            const bool.fromEnvironment('RQ_WINDOWS_NATIVE_CROSS_TWO_ZIP_STATIONS', defaultValue: true)) ||
         (importedPackages.length >= 3 && importedPackages.length <= 4 &&
            const bool.fromEnvironment('RQ_WINDOWS_NATIVE_CROSS_MANY_ZIP_STATIONS', defaultValue: true))) && importedPackages.every(
          (p) => p._nativeZipIndex && p.stationFrames.isNotEmpty,
        );
    final crossMixedZip =
        ((importedPackages.length == 2 && const bool.fromEnvironment('RQ_WINDOWS_NATIVE_CROSS_TWO_MIXED_STATIONS', defaultValue: true)) ||
         (importedPackages.length == 3 && const bool.fromEnvironment('RQ_WINDOWS_NATIVE_CROSS_THREE_MIXED_STATIONS', defaultValue: true)) || (importedPackages.length == 4 && const bool.fromEnvironment('RQ_WINDOWS_NATIVE_CROSS_FOUR_MIXED_STATIONS', defaultValue: true)) ||
         (importedPackages.length > 4 && windowsStagedImportedReplay && const bool.fromEnvironment('RQ_WINDOWS_NATIVE_CROSS_MANY_MIXED_STATIONS', defaultValue: true))) &&
        importedPackages.every((p) => p.stationFrames.isNotEmpty) &&
        importedPackages.any((p) => p._nativeZipIndex) &&
        importedPackages.any((p) => p.hasLegacyCompressedStations);
    final crossPlain = HistoryReplayPackage.nativePlainStationCandidate &&
        importedPackages.length == 2 &&
        importedPackages.every((p) => p._nativePlainStations);
    final crossPlainCompressed =
        const bool.fromEnvironment(
          'RQ_WINDOWS_NATIVE_PLAIN_COMPRESSED_STATIONS',
          defaultValue: true,
        ) &&
        importedPackages.length == 2 &&
        importedPackages.where((p) => p._nativePlainStations).length == 1 &&
        importedPackages.where((p) =>
            p.hasLegacyCompressedStations && p._nativeLegacyIndex).length == 1 &&
        importedPackages.every((p) =>
            p.stationFrames.isNotEmpty && p.stationFrames.length <= 8192);
    final crossImportedStations =
        requireNativeBackend && linked && locals.isEmpty &&
        (crossV2 || crossZip || crossMixedZip || crossPlain || crossPlainCompressed) &&
        importedPackages.every((p) => p.usesArrivalTiming && _supportsNativeImport(p));
    final mixedStationImports = linked &&
        _canStageMixedStationImports(locals, importedPackages);
    if (linked &&
        preselectedLocals == null &&
        !crossImportedStations &&
        !mixedStationImports &&
        (anchor.stationFrames.isNotEmpty ||
            candidates.any(
              (p) =>
                  !_supportsNativeImport(p, allowManual: anchor.manualTiming) ||
                  p.stationFrames.isNotEmpty,
            ))) {
      return null;
    }
    if (locals.isNotEmpty && !mixedStationImports) {
      if (!_useMixedImportedReplay ||
          !HistoryReplayPackage._consistentTimes(
            anchor.reports,
            anchor.arrivalInstants,
          ) ||
          candidates.any(
            (p) => !HistoryReplayPackage._consistentTimes(
              p.reports,
              p.arrivalInstants,
            ),
          )) {
        return null;
      }
      for (final local in locals) {
        if (local.hasStationHistory || !_supportsNativeGroup(local)) {
          return null;
        }
        try {
          final shaped = HistoryReplayPackage.fromGroup(local);
          if (!HistoryReplayPackage._consistentTimes(
            shaped.reports,
            shaped.arrivalInstants,
          )) {
            return null;
          }
        } on FormatException {
          return null;
        }
      }
    }
    final group = _importAsLoadedGroup(anchor);
    final groups = <EewEventGroup, HistoryReplayPackage>{
      group: anchor,
      for (final candidate in candidates)
        if (!identical(candidate, anchor))
          _importAsLoadedGroup(candidate): candidate,
    };
    // In v3 the explicit ZIP arrival index wins, including a null value. Do
    // not replace it with arrivedAt from an immutable report body.
    final arrivals = <EewEventGroup, Map<UnifiedQuakeData, DateTime?>>{
      for (final local in locals)
        local: {for (final report in local.reports) report: report.arrivedAt},
      for (final entry in groups.entries)
        entry.key: {
          for (final (i, report) in entry.value.reports.indexed)
            report: entry.value.arrivalInstants[i],
        },
    };
    return _playNativeStoredGroup(
      group,
      linked ? [...locals, ...groups.keys] : null,
      importedStations: {
        for (final entry in groups.entries)
          if (entry.value.stationFrames.isNotEmpty)
            entry.key: StationReplayFrames.describe(entry.value.stationFrames)
                .toList(),
      },
      importedArrivals: arrivals,
      checkCrossImportedStations: crossImportedStations || mixedStationImports,
    );
  }

  static const _nativeLegacyMixedLocalAnchor = bool.fromEnvironment(
    'RQ_WINDOWS_NATIVE_LEGACY_MIXED_LOCAL_ANCHOR',
    defaultValue: true,
  );

  static const _nativeLegacyGraphMixedLocalAnchor = bool.fromEnvironment(
    'RQ_WINDOWS_NATIVE_LEGACY_GRAPH_MIXED_LOCAL_ANCHOR',
    defaultValue: true,
  );

  static const _nativeMultiLegacyGraphMixedLocalAnchor = bool.fromEnvironment(
    'RQ_WINDOWS_NATIVE_MULTI_LEGACY_GRAPH_MIXED_LOCAL_ANCHOR',
    defaultValue: true,
  );

  static const _nativeManyLegacyGraphMixedLocalAnchor = bool.fromEnvironment(
    'RQ_WINDOWS_NATIVE_MANY_LEGACY_GRAPH_MIXED_LOCAL_ANCHOR',
    defaultValue: true,
  );

  static const _nativeLegacyBlendMixedLocalAnchor = bool.fromEnvironment(
    'RQ_WINDOWS_NATIVE_LEGACY_BLEND_MIXED_LOCAL_ANCHOR',
    defaultValue: true,
  );

  // The old writer named graph archives by source, 30s bucket and the
  // SHA-256 of the ordered frame keys. Do not admit other old index shapes.
  static final _legacyGraphArchiveKey = RegExp(
    r'^.+_station_archive_[a-zA-Z0-9_-]+_-?\d+_[0-9a-f]{64}$',
  );

  bool _canPrepareNativeLegacyLocalAnchor(EewEventGroup group) {
    final refs = group.storedStations;
    if (refs == null || refs.files || refs.frameKeys.isEmpty) return false;
    final supportedIndex =
        (_nativeLegacyMixedLocalAnchor &&
            refs.archiveKeys.isEmpty &&
            listEquals(refs.frameKeys, refs.standaloneFrameKeys)) ||
        ((refs.archiveKeys.length == 1
                ? _nativeLegacyGraphMixedLocalAnchor
                : refs.archiveKeys.length == 2
                    ? _nativeMultiLegacyGraphMixedLocalAnchor
                    : refs.archiveKeys.length > 2 &&
                          _nativeManyLegacyGraphMixedLocalAnchor) &&
            refs.standaloneFrameKeys.isEmpty &&
            refs.archiveKeys.every(_legacyGraphArchiveKey.hasMatch)) ||
        (_nativeLegacyBlendMixedLocalAnchor &&
            refs.archiveKeys.length == 1 &&
            _legacyGraphArchiveKey.hasMatch(refs.archiveKeys.single) &&
            refs.standaloneFrameKeys.length == 1 &&
            refs.frameKeys.contains(refs.standaloneFrameKeys.single));
    if (!supportedIndex || !windowsNativeMixedStationImport ||
        !_useMixedImportedReplay || !timelineLinked || !requireNativeBackend ||
        prepareNativeLegacyReplayIndex == null || !nativeImportedPlayback ||
        requestNativeStoredReplay == null || controlNativeStoredReplay == null ||
        group.stationFrames.isNotEmpty ||
        _imports.length != 1 ||
        !_imports.values.every((p) =>
            p.hasLegacyCompressedStations && p.stationFrames.isNotEmpty &&
            p.usesArrivalTiming && _supportsNativeImport(p)) ||
        (historyGroups?.call() ?? _relatedHistory).any(
          (local) => !identical(local, group),
        )) {
      return false;
    }
    try {
      return HistoryReplayPackage.fromGroup(group).usesArrivalTiming &&
          group.reports.every((r) => r.isEew && !r.isJmaLpgm && !r.isVolcanoEvent);
    } on FormatException {
      return false;
    }
  }

  Future<void> _startNativeLegacyLocalAnchor(EewEventGroup group) async {
    final generation = ++_preparation;
    preparing = true;
    notifyListeners();
    try {
      final indexed = await prepareNativeLegacyReplayIndex!(group);
      if (_preparation != generation) return;
      if (!_canStageMixedStationImports([indexed], _imports.values)) {
        throw const FormatException('Missing saved station index');
      }
      _nativeSelection = indexed;
      await _playNativeLocalAnchorWithImports(indexed, [indexed]);
    } finally {
      if (_preparation == generation) {
        preparing = false;
        notifyListeners();
      }
    }
  }

  static const _nativeLegacyGraphImportAnchor = bool.fromEnvironment(
    'RQ_WINDOWS_NATIVE_LEGACY_GRAPH_IMPORT_ANCHOR',
    defaultValue: true,
  );

  static const _nativeLegacyGraphImportTwoLocals = bool.fromEnvironment(
    'RQ_WINDOWS_NATIVE_LEGACY_GRAPH_IMPORT_TWO_LOCALS',
    defaultValue: true,
  );

  static const _nativeLegacyGraphImportThreeArchives = bool.fromEnvironment(
    'RQ_WINDOWS_NATIVE_LEGACY_GRAPH_IMPORT_THREE_ARCHIVES',
    defaultValue: true,
  );

  List<EewEventGroup>? _oldGraphBesideImportedAnchor() {
    final current = package;
    if (!_nativeLegacyGraphImportAnchor || !windowsNativeMixedStationImport ||
        !_useMixedImportedReplay || !timelineLinked || !requireNativeBackend ||
        !nativeImportedPlayback || previewNativeLegacyImportLocal == null ||
        prepareNativeLegacyReplayIndex == null || _storedAnchor != null ||
        _imports.length != 1 || current == null ||
        !current.hasLegacyCompressedStations || current.stationFrames.isEmpty ||
        !current.usesArrivalTiming || !_supportsNativeImport(current)) {
      return null;
    }
    final history = (historyGroups?.call() ?? _relatedHistory).toList();
    if (history.length != 1 &&
        !(history.length == 2 && _nativeLegacyGraphImportTwoLocals)) {
      return null;
    }
    final oneLocal = history.length == 1;
    if (!history.every(
      (local) => _isLegacyGraphImportCandidate(
        local,
        allowBlend: oneLocal && _nativeLegacyBlendImportAnchor,
        allowThreeArchives: oneLocal && _nativeLegacyGraphImportThreeArchives,
      ),
    )) {
      return null;
    }
    return history;
  }

  static const _nativeLegacyBlendImportAnchor = bool.fromEnvironment(
    'RQ_WINDOWS_NATIVE_LEGACY_BLEND_IMPORT_ANCHOR',
    defaultValue: true,
  );

  bool _isLegacyGraphImportCandidate(
    EewEventGroup local, {
    required bool allowBlend,
    required bool allowThreeArchives,
  }) {
    final refs = local.storedStations;
    if (refs == null || refs.files || refs.frameKeys.isEmpty ||
        (refs.archiveKeys.length != 1 &&
            !(allowThreeArchives && refs.archiveKeys.length == 3 &&
                refs.standaloneFrameKeys.isEmpty)) ||
        (refs.standaloneFrameKeys.isNotEmpty &&
            !(allowBlend && refs.standaloneFrameKeys.length == 1 &&
                refs.frameKeys.contains(refs.standaloneFrameKeys.single))) ||
        !refs.archiveKeys.every(_legacyGraphArchiveKey.hasMatch) ||
        local.stationFrames.isNotEmpty ||
        !local.reports.every((r) => r.isEew && !r.isJmaLpgm && !r.isVolcanoEvent)) {
      return false;
    }
    try {
      return HistoryReplayPackage.fromGroup(local).usesArrivalTiming;
    } on FormatException {
      return false;
    }
  }

  Future<void> _playNativeImportBesideOldGraph(List<EewEventGroup> locals) async {
    final anchor = package!;
    final importedGroup = _importAsLoadedGroup(anchor);
    final generation = ++_preparation;
    preparing = true;
    notifyListeners();
    try {
      final indices = await previewNativeLegacyImportLocal!(
        importedGroup, locals,
        {
          for (final (i, report) in anchor.reports.indexed)
            report: anchor.arrivalInstants[i],
        },
        StationReplayFrames.describe(anchor.stationFrames).last.receivedAt,
      );
      if (_preparation != generation) return;
      final indexed = <EewEventGroup>[];
      for (final index in indices) {
        indexed.add(await prepareNativeLegacyReplayIndex!(locals[index]));
        if (_preparation != generation) return;
      }
      if (indexed.isNotEmpty && !_canStageMixedStationImports(indexed, [anchor])) {
        throw const FormatException('Missing saved station index');
      }
      final replay = _tryPlayNativeImports(preselectedLocals: indexed);
      if (replay == null) throw const FormatException('Rust 回放核心不可用');
      await replay;
    } finally {
      if (_preparation == generation) {
        preparing = false;
        notifyListeners();
      }
    }
  }

  Future<void> playPrepared() async {
    if (_oldGraphBesideImportedAnchor() case final legacy?) {
      await _playNativeImportBesideOldGraph(legacy);
      return;
    }
    if (_storedAnchor case final anchor?
        when _canPrepareNativeLegacyLocalAnchor(anchor)) {
      await _startNativeLegacyLocalAnchor(anchor);
      return;
    }
    if (requireNativeBackend && requestNativeStoredReplay == null) {
      throw const FormatException('Rust 回放核心不可用');
    }
    if (_nativeSelection case final group?) {
      final linked = timelineLinked
          ? (historyGroups?.call() ?? _relatedHistory).toList()
          : null;
      if (_supportsNativeSelection(group, linked)) {
        if (linked != null && _imports.isNotEmpty) {
          await _playNativeLocalAnchorWithImports(group, linked);
        } else {
          await _playNativeStoredGroup(group, linked);
        }
        return;
      }
      // A linked group requiring station/archive support stays wholly in the
      // legacy plan. Never start a second clock for some of its reports.
      // Without an imported candidate this is definitely the legacy branch;
      // do not clear the old playback before verifying its replacement ABI.
      if (_imports.isEmpty) {
        _requireLegacyRuntime(preflightPlayback:true, linked:timelineLinked,
            expiryCallbacks:onEventExpired != null);
      }
      stop();
      _package = HistoryReplayPackage.fromGroup(group);
      _nativeSelection = null;
    }
    if (_tryPlayNativeImports() case final started?) {
      await started;
      return;
    }
    if (package != null) {
      _requireLegacyRuntime(preflightPlayback:true, linked:timelineLinked,
          expiryCallbacks:onEventExpired != null);
    }
    final loader = loadHistoryGroup;
    var value = package;
    if (loader == null || value == null) {
      play();
      return;
    }
    final generation = ++_preparation;
    preparing = true;
    notifyListeners();
    try {
      if (value.needsHistoryLoading(storedSelection: _storedAnchor != null)) {
        final anchor = _storedAnchor;
        if (anchor == null) {
          throw StateError('Missing saved replay selection');
        }
        final loaded = await loader(anchor);
        if (_preparation != generation) {
          return;
        }
        value = HistoryReplayPackage.fromGroup(loaded);
        _package = value;
      }
      if (!timelineLinked) {
        play();
        return;
      }
      final groups = (historyGroups?.call() ?? _relatedHistory).toList();
      final candidates = <HistoryReplayPackage>[];
      final identities = <String, EewEventGroup>{};
      var skipped = 0;
      for (final group in groups) {
        try {
          final candidate = HistoryReplayPackage.fromGroup(group);
          candidates.add(candidate);
          identities[candidate.identity] = group;
        } on FormatException {
          skipped++;
        }
      }
      final preview = _ReplayPlan.linked(value, [
        ...candidates,
        ..._imports.values,
      ], skipped: skipped);
      final prepared = <EewEventGroup>[];
      final Iterable<EewEventGroup> selectedGroups;
      if (_legacyReplayRuntime) {
        final slot = <String,int>{};
        int id(String identity) => slot.putIfAbsent(identity,()=>slot.length);
        final available = identities.entries.toList();
        final order = _legacyRuntimeRule('loadGroupOrder', {
          'anchor':id(value.identity),
          'selected':[for(final entry in preview.expiries) id(entry.$1.identity)],
          'identities':[for(final entry in available) id(entry.key)],
        }) as List;
        selectedGroups = [for(final index in order.cast<int>()) available[index].value];
      } else {
        final selected = preview.expiries.map((entry) => entry.$1.identity).toSet();
        selectedGroups = identities.entries
          .where((entry)=>selected.contains(entry.key) && entry.key != value!.identity)
          .map((entry)=>entry.value);
      }
      for (final group in selectedGroups) {
        prepared.add(await loader(group));
        if (_preparation != generation) {
          return;
        }
      }
      if (_preparation == generation) {
        play(preparedHistory: prepared, preparedSkipped: preview.skipped);
      }
    } finally {
      if (_preparation == generation) {
        preparing = false;
        notifyListeners();
      }
    }
  }

  void play({List<EewEventGroup>? preparedHistory, int preparedSkipped = 0}) {
    if (_nativeSelection != null) {
      unawaited(
        playPrepared().catchError((Object error) {
          playbackError = '回放失败：$error';
          notifyListeners();
        }),
      );
      return;
    }
    final value = package;
    if (value == null) {
      return;
    }
    _requireLegacyRuntime(preflightPlayback:true, linked:timelineLinked,
        expiryCallbacks:onEventExpired != null);
    var skipped = preparedSkipped;
    final candidates = <HistoryReplayPackage>[];
    if (timelineLinked) {
      for (final group
          in preparedHistory ?? historyGroups?.call() ?? _relatedHistory) {
        try {
          candidates.add(HistoryReplayPackage.fromGroup(group));
        } on FormatException {
          skipped++;
        }
      }
      candidates.addAll(_imports.values);
    }
    final plan = timelineLinked
        ? _ReplayPlan.linked(value, candidates, skipped: skipped)
        : _ReplayPlan.single(value);
    if (value.needsHistoryLoading() ||
        plan.expiries.any((entry) => entry.$1.needsHistoryLoading())) {
      throw StateError('Load saved station data before playback');
    }
    final legacyReportDelay = _legacyDelayEnabled ? NativeLegacyReplayReportDelay() : null;
    final legacyExpiry = _legacyExpiryEnabled && onEventExpired != null && plan.expiries.isNotEmpty
        ? NativeLegacyReplayExpiry()
        : null;
    final indexedStationEntries = _legacyStationEnabled ? StationReplayFrames.describe(plan.stationFrames).toList() : null;
    final legacyCursor = _legacyReportEnabled ? NativeLegacyReplayReportCursor(plan.reports.length, plan.manual) : null;
    NativeLegacyReplayStationCursor? openedStationCursor;
    try {
      if (indexedStationEntries != null) {
        openedStationCursor = NativeLegacyReplayStationCursor([
          for (final entry in indexedStationEntries)
            entry.receivedAt.microsecondsSinceEpoch,
        ], plan.stationFrames.length);
      }
      stop();
    } catch (_) {
      legacyCursor?.dispose();
      openedStationCursor?.dispose();
      rethrow;
    }
    final stationCursor = openedStationCursor;
    _legacyReportCursor?.dispose();
    _legacyStationCursor?.dispose();
    _legacyReportCursor = legacyCursor;
    _legacyStationCursor = stationCursor;
    _plan = plan;
    final started = now();
    final session = 'replay-${started.microsecondsSinceEpoch}-${++_sequence}';
    _session = session;
    bool isCurrentLegacySession() => _legacyReplayRuntime
        ? _legacyRuntimeRule('session',{'current':_session,'expected':session}) as bool
        : _session == session;
    playbackError = null;
    played = 0;
    final clockOffset = started.difference(plan.start);
    _clockOffset = clockOffset;
    ReplaySourceEstimation.instance.start(session, () => position);
    var stationIndex = 0;
    final stationEntries = indexedStationEntries ??
        StationReplayFrames.describe(plan.stationFrames).toList();
    Future<void> deliverStations() async {
      if (!isCurrentLegacySession()) {
        return;
      }
      if (stationCursor == null) {
        _stationDelivering = true;
      } else {
        stationCursor.beginDrain();
      }
      final current = Map<String, StationHistoryFrame>.of(
        _stationDisplayCurrent,
      );
      final position = now().subtract(clockOffset);
      try {
        while (true) {
          final int selected;
          if (stationCursor != null) {
            selected = stationCursor.takeDue(position.microsecondsSinceEpoch);
            if (selected < 0) break;
          } else {
            if (stationIndex >= stationEntries.length ||
                stationEntries[stationIndex].receivedAt.isAfter(position)) break;
            selected = stationIndex++;
          }
          final entry = stationEntries[selected];
          final frame = entry.cachedFrame ?? await entry.loadAsync();
          if (!isCurrentLegacySession()) {
            return;
          }
          unawaited(ReplaySourceEstimation.instance.processEntry(entry));
          current[frame.kind] = frame;
          stationDeliveryObserverForTest?.call(frame, this.position);
        }
      } catch (error) {
        if (!isCurrentLegacySession()) {
          return;
        }
        stop();
        playbackError = '回放失败：$error';
        notifyListeners();
        return;
      } finally {
        if (stationCursor != null) {
          stationCursor.endDrain();
        } else if (isCurrentLegacySession()) {
          _stationDelivering = false;
        }
      }
      _stationDisplayCurrent = current;
      _queueStationSnapshotPublish(session);
      if (!isCurrentLegacySession() ||
          !(stationCursor?.hasNextTimer ?? (stationIndex != plan.stationFrames.length))) {
        return;
      }
      final nextIndex = stationCursor?.nextIndex ?? stationIndex;
      final due = stationEntries[nextIndex].receivedAt.add(clockOffset);
      final delay = due.difference(now());
      _stationTimer = Timer(
        stationCursor?.clampTimerDelay(delay) ??
            (delay.isNegative ? Duration.zero : delay),
        deliverStations,
      );
    }

    unawaited(deliverStations());
    if (!isCurrentLegacySession()) {
      return;
    }
    void finishAfterInference() {
      if (!isCurrentLegacySession()) {
        return;
      }
      final pending = stationCursor?.hasPending ??
          (_stationDelivering || stationIndex < stationEntries.length);
      final idle = !pending && ReplaySourceEstimation.instance.isIdle;
      final finish = _legacyReplayRuntime
          ? _legacyRuntimeRule('finish',{'pending':pending,'inferenceIdle':idle}) as bool
          : idle;
      if (!finish) {
        _timer = Timer(
          stationCursor?.tailPollDelay ?? const Duration(milliseconds: 100),
          finishAfterInference,
        );
        return;
      }
      stop();
    }

    var deliveringReport = false;
    void deliver() async {
      if (!isCurrentLegacySession()) {
        return;
      }
      if (legacyCursor != null) {
        if (!legacyCursor.beginRead()) return;
      } else {
        if (deliveringReport) return;
        deliveringReport = true;
      }
      var report = plan.reports[legacyCursor?.played ?? played].$1;
      try {
        final reader = plan.reportReaders[report];
        if (reader != null) {
          report = await reader();
        }
      } catch (error) {
        if (!isCurrentLegacySession()) {
          return;
        }
        stop();
        playbackError = '回放报文读取失败：$error';
        notifyListeners();
        return;
      } finally {
        if (legacyCursor != null) {
          legacyCursor.endRead();
        } else {
          deliveringReport = false;
        }
      }
      if (!isCurrentLegacySession()) {
        return;
      }
      onReport(
        report.copyWith(
          eventId: '$session:${report.eventId}',
          replaySessionId: session,
          replayClockOffset: clockOffset,
          arrivedAt: now(),
          isHistory: false,
          isSnapshot: false,
          apiTypeLabel: 'Mock · 回放',
        ),
      );
      if (!isCurrentLegacySession()) {
        return;
      }
      played = legacyCursor?.acknowledgeReport() ?? (played + 1);
      notifyListeners();
      if (!isCurrentLegacySession()) {
        return;
      }
      final schedule = legacyCursor?.schedule;
      if (schedule == null ? played == plan.reports.length : schedule == 1) {
        final remaining = plan.end.add(clockOffset).difference(now());
        _timer = Timer(
          legacyReportDelay?.finalHold(remaining) ??
              (remaining < const Duration(seconds: 30)
                  ? const Duration(seconds: 30)
                  : remaining),
          finishAfterInference,
        );
      } else if (schedule == null ? !plan.manual : schedule == 2) {
        final due = started.add(plan.reports[played].$2.difference(plan.start));
        final delay = due.difference(now());
        _timer = Timer(
          legacyReportDelay?.next(delay) ??
              (delay.isNegative ? Duration.zero : delay),
          deliver,
        );
      }
    }

    _advance = deliver;
    deliver();
    if (isCurrentLegacySession() && onEventExpired != null) {
      for (final expiry in plan.expiries) {
        final rawDelay = expiry.$2.add(clockOffset).difference(now());
        _expiryTimers.add(
          Timer(legacyExpiry?.timerDelay(rawDelay) ?? rawDelay, () {
            if (!isCurrentLegacySession()) {
              return;
            }
            final reports = expiry.$1.reports;
            final Iterable<UnifiedQuakeData> selected;
            if (legacyExpiry != null) {
              final indices = legacyExpiry.select([
                for (final report in reports) (report.source, report.eventId),
              ]);
              selected = indices.map((index) => reports[index]);
            } else {
              final latest = <String, UnifiedQuakeData>{};
              for (final report in reports) {
                latest[jsonEncode([report.source, report.eventId])] = report;
              }
              selected = latest.values;
            }
            for (final report in selected) {
              if (!isCurrentLegacySession()) {
                return;
              }
              onEventExpired!(session, report);
            }
          }),
        );
      }
    }
  }

  void next() {
    if (_nativeRequest case final request?) {
      controlNativeStoredReplay!('next', request);
      return;
    }
    if (active && (_legacyReportCursor?.canNext ?? (_plan!.manual && !holding))) {
      _advance?.call();
    }
  }

  void stop() {
    _closeLegacyReplayCursors();
    _preparation++;
    preparing = false;
    if (_nativeRequest case final request?) {
      _transportCanceledRequest = request;
      _nativeRequest = null;
      _session = null;
      _nativeReaders = const {};
      _nativeDisplay = null;
      _endNativeStationReplay();
      final waiter = _nativeStart;
      _nativeStart = null;
      waiter?.complete();
      controlNativeStoredReplay!('stop', request);
      _refreshNativeFinishedSelection();
      notifyListeners();
      return;
    }
    _timer?.cancel();
    _timer = null;
    _stationTimer?.cancel();
    _stationTimer = null;
    _stationPublishTimer?.cancel();
    _stationPublishTimer = null;
    _stationDelivering = false;
    for (final timer in _expiryTimers) {
      timer.cancel();
    }
    _expiryTimers.clear();
    _advance = null;
    final frames = _plan?.stationFrames;
    if (frames is StationReplayFrames) {
      frames.release();
    }
    _plan = null;
    final session = _session;
    _session = null;
    if (session != null && ReplaySourceEstimation.instance.session == session) {
      ReplaySourceEstimation.instance.stop();
    }
    final anchor = _storedAnchor;
    if (anchor != null && _nativeSelection == null) {
      if (historyGroups != null) {
        _relatedHistory = List.unmodifiable(historyGroups!.call());
        _storedAnchor = _findStoredAnchor(anchor, _relatedHistory);
      }
      final current = _storedAnchor;
      _package = current == null || current.savedReportCount == 0
          ? null
          : HistoryReplayPackage.fromGroup(current);
    }
    _stationDisplayCurrent = const {};
    _pendingStationSnapshot = null;
    _lastStationSnapshotPublishedAt = null;
    stationSnapshots.value = const {};
    if (session != null) {
      onClear(session);
      notifyListeners();
    }
  }

  void _queueStationSnapshotPublish(String session) {
    if (_session != session) {
      return;
    }
    _pendingStationSnapshot = Map.unmodifiable(_stationDisplayCurrent);
    final current = now();
    final last = _lastStationSnapshotPublishedAt;
    final elapsed = last == null
        ? _stationUiPublishInterval
        : current.difference(last);
    if (last == null || elapsed >= _stationUiPublishInterval) {
      _publishStationSnapshot(session);
      return;
    }
    if (_stationPublishTimer != null) {
      return;
    }
    _stationPublishTimer = Timer(
      _stationUiPublishInterval - elapsed,
      () => _publishStationSnapshot(session),
    );
  }

  void _publishStationSnapshot(String session) {
    _stationPublishTimer = null;
    if (_session != session) {
      return;
    }
    final snapshot = _pendingStationSnapshot;
    if (snapshot == null) {
      return;
    }
    _pendingStationSnapshot = null;
    _lastStationSnapshotPublishedAt = now();
    stationSnapshots.value = snapshot;
  }

  void _closeLegacyReplayCursors() {
    final reportCursor = _legacyReportCursor;
    final stationCursor = _legacyStationCursor;
    _legacyReportCursor = null;
    _legacyStationCursor = null;
    reportCursor?.dispose();
    stationCursor?.dispose();
  }

  @override
  void dispose() {
    _closeLegacyReplayCursors();
    final request = _nativeRequest;
    _nativeRequest = null;
    _nativeReaders = const {};
    _nativeDisplay = null;
    _endNativeStationReplay();
    final waiter = _nativeStart;
    _nativeStart = null;
    waiter?.complete();
    if (request != null) controlNativeStoredReplay?.call('stop', request);
    final frames = _plan?.stationFrames;
    if (frames is StationReplayFrames) {
      frames.release();
    }
    _preparation++;
    preparing = false;
    _timer?.cancel();
    _timer = null;
    _stationTimer?.cancel();
    _stationTimer = null;
    _stationPublishTimer?.cancel();
    _stationPublishTimer = null;
    _stationDelivering = false;
    for (final timer in _expiryTimers) {
      timer.cancel();
    }
    _expiryTimers.clear();
    final session = _session;
    _session = null;
    // Dispose only this controller's inference owner. A newer replay may have
    // taken over; do not invoke stop() and its history/onClear UI side effects.
    if (session != null && ReplaySourceEstimation.instance.session == session) {
      ReplaySourceEstimation.instance.stop();
    }
    _stationDisplayCurrent = const {};
    _pendingStationSnapshot = null;
    _lastStationSnapshotPublishedAt = null;
    stationSnapshots.dispose();
    _advance = null;
    _plan = null;
    _package = null;
    _storedAnchor = null;
    _relatedHistory = const [];
    for (final package in _imports.values.toSet()) {
      unawaited(package.releaseFiles?.call());
    }
    _imports.clear();
    super.dispose();
  }
}
