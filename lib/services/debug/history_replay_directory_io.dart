import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as paths;

import '../../models/eew_event_group.dart';
import '../../models/station_history_frame.dart';
import '../../models/unified_quake_data.dart';
import '../native_replay_history_files_io.dart';
import '../windows_history_report_projection.dart';
import 'history_replay.dart';
import 'native_directory_report_index_io.dart';
import 'native_directory_station_index_io.dart';
import 'station_replay_blocks.dart';
import 'station_archive_storage_io.dart' as compression;

const replayFolderLayout = 'files-v1';
const _maxEntryBytes = 128 * 1024 * 1024;
const _maxArchiveBytes = 64 * 1024 * 1024 * 1024;
const _maxEntries = 1001001;

Future<String> _digest(File file) async =>
    (await sha256.bind(file.openRead()).first).toString();

Future<String> _writeJson((String, Map<String, dynamic>) request) async {
  final (path, value) = request;
  final bytes = JsonUtf8Encoder().convert(value);
  if (bytes.length > _maxEntryBytes) {
    throw const FormatException('单帧或单报超过 128 MiB');
  }
  final file = File(path);
  await file.parent.create(recursive: true);
  final stored = path.endsWith('.gz') ? compression.compress(bytes) : bytes;
  await file.writeAsBytes(stored, flush: true);
  return sha256.convert(stored).toString();
}

const _nativeZipGzipWriteCandidate = bool.fromEnvironment(
  'RQ_WINDOWS_NATIVE_REPLAY_ZIP_GZIP_WRITE_CANDIDATE',
  defaultValue: true,
);

const _androidNativeZipGzipWrite = bool.fromEnvironment(
  'RQ_ANDROID_NATIVE_REPLAY_DIRECTORY_GZIP_WRITE',
  defaultValue: true,
);

Future<(String, String)> _writeNativeZipGzipFrame(
  (String, String, Map<String, dynamic>, bool) request,
) async {
  final (root, key, value, androidDirectory) = request;
  final bytes = JsonUtf8Encoder().convert(value);
  if (bytes.length > _maxEntryBytes) {
    throw const FormatException('单帧或单报超过 128 MiB');
  }
  // Deliberate compatibility for large temporary frames: the two encoders
  // produce different byte lengths, which must not alter a legacy limit.
  if (androidDirectory && bytes.length > _maxEntryBytes ~/ 2) {
    final file = File(paths.join(root, key));
    final stored = compression.compress(bytes);
    await file.writeAsBytes(stored, flush: true);
    return (file.path, sha256.convert(stored).toString());
  }
  try {
    final owner = NativeReplayHistoryFiles(root);
    try {
      owner.writeSerializedFrame(key, bytes);
      final file = File(owner.framePath(key));
      if (await file.length() > _maxEntryBytes) {
        throw const FormatException('单帧或单报超过 128 MiB');
      }
      return (file.path, await _digest(file));
    } finally {
      owner.dispose();
    }
  } on ArgumentError {
    if (!Platform.isAndroid) rethrow;
    throw StateError('回放新测站帧需要新版 Rust GZIP 写入接口');
  }
}

/// Only small path descriptors and the manifest cross into the ZIP worker.
Future<void> _zipFiles((String, List<(String, String)>) request) async {
  final (destination, files) = request;
  if (_nativeZipStandardWriteForPlatform) {
    NativeReplayHistoryFiles.requireZipExportCapability(mobile: Platform.isAndroid);
    final staging = await Directory.systemTemp.createTemp('rq-replay-zip-metadata-');
    try {
      final index = File(paths.join(staging.path, 'zip-members.ndjson'));
      final sink = index.openWrite();
      try {
        for (final (source, name) in files) {
          final file = File(source).absolute;
          final epoch = (await file.lastModified()).millisecondsSinceEpoch ~/ 1000;
          final mode = (await file.stat()).mode;
          final local = DateTime.fromMillisecondsSinceEpoch(epoch * 1000);
          final dos = local.year < 1980
              ? DateTime(1980)
              : local.year > 2107 ? DateTime(2107, 12, 31, 23, 59, 58) : local;
          sink.writeln(jsonEncode([
            file.path,
            name,
            [dos.year, dos.month, dos.day, dos.hour, dos.minute, dos.second & ~1],
            epoch & 0xffffffff,
            (mode << 16) & 0xffffffff,
          ]));
        }
      } finally {
        await sink.close();
      }
      final owner = NativeReplayHistoryFiles(staging.path);
      try {
        final output = File(destination).absolute.path;
        if (Platform.isAndroid) {
          if (owner.writeBoundedMobileZipContainer(
            output,
            HistoryReplayPackage.maxBytes,
          )) {
            return;
          }
          // Rust selected the explicit compatibility route before creating
          // output: either the size bound or the ordinary member grammar did
          // not apply. The established exporter is authoritative here.
        } else {
          owner.writeStandardZipContainer(output);
          return;
        }
      } finally {
        owner.dispose();
      }
    } finally {
      await staging.delete(recursive: true);
    }
  }
  final encoder = ZipFileEncoder()..create(destination, level: 1);
  try {
    for (final (source, name) in files) {
      await encoder.addFile(File(source), name, name.endsWith('.gz') ? 0 : 1);
    }
  } finally {
    await encoder.close();
  }
  final handle = await File(destination).open(mode: FileMode.append);
  try {
    await handle.flush();
  } finally {
    await handle.close();
  }
}

/// Sources already on disk are compressed directly; expanded frame graphs are
/// never accumulated. Old in-memory packages are converted one frame at a time.
Future<void> exportReplayDirectory(
  HistoryReplayPackage package,
  String destination, {
  bool directoryOnly = false,
  bool nativeLegacyInlineGzip = false,
}) async {
  final staging = await Directory.systemTemp.createTemp('rq-replay-export-');
  final target = File(destination);
  Directory? nativePendingRoot;
  var pending = File('$destination.pending');
  final files = <(String, String)>[];
  final reports = <Map<String, dynamic>>[];
  var expandedBytes = 0;
  // At most 255 records, each capped at 128 MiB, cannot approach the
  // historical aggregate 64 GiB acceptance boundary. Android sharing and
  // larger directory conversions retain their original byte-size rules.
  final androidDirectory = directoryOnly &&
      nativeLegacyInlineGzip &&
      Platform.isAndroid &&
      _androidNativeZipGzipWrite &&
      package.stationFrames is! StationReplayFrames &&
      package.stationFrames.length + package.reports.length < 256;
  Future<(String, String, int)> item(
    String? existing,
    String temporary,
    Map<String, dynamic> Function() value,
  ) async {
    final String path;
    final String digest;
    if (existing != null) {
      path = existing;
      digest = await _digest(File(path));
    } else if (temporary.endsWith('.json.gz') &&
        ((!directoryOnly && _nativeZipGzipWriteCandidate &&
            Platform.isWindows) ||
            androidDirectory)) {
      (path, digest) = await compute(
        _writeNativeZipGzipFrame,
        (staging.path, temporary, value(), androidDirectory),
        debugLabel: 'write-one-native-replay-frame',
      );
    } else {
      path = '${staging.path}/$temporary';
      digest = await compute(
        _writeJson,
        (path, value()),
        debugLabel: 'write-one-replay-record',
      );
    }
    final length = await File(path).length();
    if (length > _maxEntryBytes) {
      throw const FormatException('单帧或单报超过 128 MiB');
    }
    expandedBytes += length;
    if (expandedBytes > _maxArchiveBytes) {
      throw const FormatException('回放数据超过 64 GiB');
    }
    return (path, digest, length);
  }

  try {
    for (var i = 0; i < package.reports.length; i++) {
      final report = package.reports[i];
      final ref = package.storedReports?.payloads[report];
      if (ref != null && ref.filePath == null) {
        throw StateError('旧历史报文尚未加载');
      }
      var timing = HistoryReplayPackage.reportTiming(report, ref);
      if (timing.needsPayload) {
        final original = await compute(_readReport, (
          ref!.filePath!,
          ref.fileId!,
        ));
        _validateOriginal(original, historyReportSignature(report));
        timing = HistoryReplayPackage.reportTiming(original);
      }
      final record = await item(ref?.filePath, 'report-$i.json', report.toMap);
      final name = 'reports/${i.toString().padLeft(4, '0')}_${record.$2}.json';
      files.add((record.$1, name));
      reports.add({
        'file': name,
        'sha256': record.$2,
        'bytes': record.$3,
        'signature': historyReportSignature(report),
        'summary': report.copyWith(clearSourcePayload: true).toMap(),
        'reportInstant': timing.instant?.toIso8601String(),
        if (ref?.sasmexFields != null) 'sasmexFields': ref!.sasmexFields,
      });
    }
    var count = 0;
    final identities = <String>{};
    for (final frame in StationReplayFrames.describe(package.stationFrames)) {
      final key = '${frame.receivedAt.microsecondsSinceEpoch}_${frame.kind}';
      if (!identities.add(key)) {
        throw const FormatException('重复的测站帧时间');
      }
      if (++count + reports.length + 1 > _maxEntries) {
        throw const FormatException('回放帧数过多');
      }
      final StationHistoryFrame? loaded = frame.filePath == null
          ? await frame.loadAsync()
          : null;
      final suffix = frame.filePath == null || frame.filePath!.endsWith('.gz')
          ? '.json.gz'
          : '.json';
      final record = await item(
        frame.filePath,
        'frame-$count$suffix',
        () => loaded!.toMap(),
      );
      files.add((record.$1, 'frames/${key}_${record.$2}$suffix'));
    }
    if (package.storedStations?.frameKeys.isNotEmpty ?? false) {
      throw StateError('测站文件索引尚未加载');
    }
    final manifest = {
      'format': HistoryReplayPackage.format,
      'version': 3,
      'layout': replayFolderLayout,
      'name': package.name,
      'reports': reports,
      'frameCount': count,
      'omittedReports': package.omittedReports,
      'arrivalInstantsUtc': package.arrivalInstants
          .map((t) => t?.toIso8601String())
          .toList(),
      if (package.captureEndedAt != null)
        'captureEndedAt': package.captureEndedAt!.toIso8601String(),
    };
    final manifestPath = '${staging.path}/manifest.json';
    await compute(_writeJson, (manifestPath, manifest));
    files.insert(0, (manifestPath, 'manifest.json'));
    if (directoryOnly) {
      final directory = Directory(destination);
      await directory.create(recursive: true);
      if (!await directory.list(followLinks: false).isEmpty) {
        throw StateError('回放转换目录必须为空');
      }
      for (final (source, name) in files) {
        final output = File('$destination/$name');
        await output.parent.create(recursive: true);
        // Only move files created by this export, never an existing raw source.
        if (paths.isWithin(staging.path, source)) {
          await File(source).rename(output.path);
        } else {
          await File(source).copy(output.path);
        }
      }
      return;
    }
    await target.parent.create(recursive: true);
    if (_nativeZipStandardWriteForPlatform) {
      nativePendingRoot = await target.parent.createTemp('rq-replay-pending-');
      pending = File(paths.join(nativePendingRoot.path, 'export.zip'));
    }
    await compute(_zipFiles, (
      pending.path,
      files,
    ), debugLabel: 'stream-replay-zip');
    await pending.rename(target.path);
  } finally {
    if (await pending.exists()) {
      await pending.delete();
    }
    await nativePendingRoot?.delete();
    // createTemp returned this exact owned child; no imported path is deleted.
    await staging.delete(recursive: true);
  }
}

const _nativeZipExpandedBudget = bool.fromEnvironment(
  'RQ_WINDOWS_NATIVE_ZIP_EXPANDED_BUDGET',
  defaultValue: true,
);

const _nativeZipExtractedVerification = bool.fromEnvironment(
  'RQ_WINDOWS_NATIVE_ZIP_EXTRACTED_VERIFY',
  defaultValue: true,
);

const _nativeZipEntryType = bool.fromEnvironment(
  'RQ_WINDOWS_NATIVE_ZIP_ENTRY_TYPE',
  defaultValue: true,
);

const nativeZipMemberCardinalityEnabled = bool.fromEnvironment(
  'RQ_WINDOWS_NATIVE_ZIP_MEMBER_CARDINALITY',
  defaultValue: true,
);

const _nativeZipStandardWriteCandidate = bool.fromEnvironment(
  'RQ_NATIVE_REPLAY_ZIP_STANDARD_WRITE_CANDIDATE',
  defaultValue: true,
);

const nativeZipStandardReadCandidate = bool.fromEnvironment(
  'RQ_NATIVE_REPLAY_ZIP_STANDARD_READ_CANDIDATE',
  defaultValue: true,
);
const _nativeAndroidZipStandardRead = bool.fromEnvironment(
  'RQ_NATIVE_ANDROID_REPLAY_ZIP_STANDARD_READ',
  defaultValue: true,
);
const _nativeAndroidZipStandardWrite = bool.fromEnvironment(
  'RQ_NATIVE_ANDROID_REPLAY_ZIP_STANDARD_WRITE',
  defaultValue: true,
);

bool get _nativeZipStandardReadForPlatform =>
    (Platform.isWindows && nativeZipStandardReadCandidate) ||
    (Platform.isAndroid && _nativeAndroidZipStandardRead);
bool get _nativeZipStandardWriteForPlatform =>
    (Platform.isWindows && _nativeZipStandardWriteCandidate) ||
    (Platform.isAndroid && _nativeAndroidZipStandardWrite);

Future<String> _extractReplay((String, String) request) async {
  final (source, root) = request;
  if (_nativeZipStandardReadForPlatform) {
    if (!NativeReplayHistoryFiles.supported) {
      throw UnsupportedError('当前平台未启用 Rust 回放 ZIP 容器');
    }
    final owner = NativeReplayHistoryFiles(root);
    try {
      if (owner.extractStandardZipContainer(File(source).absolute.path)) {
        return root;
      }
      // Rust positively identified an old supported non-standard codec before
      // any member was written. No IO, integrity, or capability failure retries.
    } finally {
      owner.dispose();
    }
  }
  final input = InputFileStream(source);
  NativeReplayHistoryFiles? owner;
  final nativeBudget = _nativeZipExpandedBudget && Platform.isWindows;
  final nativeVerify = _nativeZipExtractedVerification && Platform.isWindows;
  try {
    final decoder = ZipDecoder();
    final archive = decoder.decodeStream(input);
    if (nativeZipMemberCardinalityEnabled && Platform.isWindows) {
      owner ??= NativeReplayHistoryFiles(root);
      owner.checkZipMemberCardinality(
        decoder.directory.fileHeaders.length,
        archive.length,
      );
    } else if (decoder.directory.fileHeaders.length != archive.length ||
        archive.length > _maxEntries) {
      throw const FormatException('回放压缩包包含重复文件或文件过多');
    }
    var expanded = 0;
    for (final file in archive.files) {
      if (_nativeZipEntryType && Platform.isWindows) {
        owner ??= NativeReplayHistoryFiles(root);
        owner.checkZipEntryType(file.name, regular: file.isFile && !file.isSymbolicLink);
      } else if (!file.isFile ||
          file.isSymbolicLink ||
          !(file.name == 'manifest.json' ||
              RegExp(r'^reports/\d{4}_[a-f0-9]{64}\.json$')
                  .hasMatch(file.name) ||
              RegExp(
                r'^frames/\d+_(nied|snet|kma|cwa|seisjs|palert|lpgm)_[a-f0-9]{64}\.json(?:\.gz)?$',
              ).hasMatch(file.name))) {
        throw const FormatException('回放压缩包含有无效路径或文件类型');
      }
      if (nativeBudget) {
        owner ??= NativeReplayHistoryFiles(root);
        expanded = owner.authorizeZipExpandedBytes(expanded, file.size);
      } else {
        expanded += file.size;
      }
      if (!nativeBudget && (file.size > _maxEntryBytes || expanded > _maxArchiveBytes)) {
        throw const FormatException('回放解压大小超过限制');
      }
      final destination = File('$root/${file.name}');
      await destination.parent.create(recursive: true);
      final output = OutputFileStream(destination.path);
      try {
        file.writeContent(output);
      } finally {
        await output.close();
      }
      if (nativeVerify) {
        owner ??= NativeReplayHistoryFiles(root);
        owner.checkExtractedZipMember(file.name, file.size);
        continue;
      }
      if (await destination.length() != file.size) {
        throw const FormatException('回放文件大小不一致');
      }
      if (file.name != 'manifest.json') {
        final expected = RegExp(r'_([a-f0-9]{64})\.json(?:\.gz)?$')
            .firstMatch(file.name)![1]!;
        if (await _digest(destination) != expected) {
          throw const FormatException('回放文件校验失败');
        }
      }
    }
  } finally {
    try {
      owner?.dispose();
    } finally {
      await input.close();
    }
  }
  return root;
}

Future<Map<String, dynamic>> _readJson(String path) async {
  final file = File(path);
  if (await file.length() > _maxEntryBytes) {
    throw const FormatException('回放文件过大');
  }
  final raw = await file.readAsBytes();
  final bytes = path.endsWith('.gz')
      ? compression.expand(raw, _maxEntryBytes)
      : raw;
  return Map<String, dynamic>.from(jsonDecode(utf8.decode(bytes)) as Map);
}

Future<StationHistoryFrame> _readFrame((String, String) request) async {
  if (await _digest(File(request.$1)) != request.$2) {
    throw const FormatException('测站帧校验失败');
  }
  return StationHistoryFrame.fromMap(await _readJson(request.$1));
}

bool get nativeZipGzipReadEnabled =>
    const bool.hasEnvironment('RQ_NATIVE_REPLAY_ZIP_GZIP_READ')
    ? const bool.fromEnvironment('RQ_NATIVE_REPLAY_ZIP_GZIP_READ')
    : (Platform.isWindows || Platform.isAndroid);

StationHistoryFrame _readIndexedZipGzipFrame((String, String, String) request) {
  final (root, path, hash) = request;
  final owner = NativeReplayHistoryFiles(root);
  try {
    final (expanded, bytes) = owner.readPagedZipGzipFrame(
      'frames/' + paths.basename(path),
      hash,
    );
    // Compatibility is for older well-defined decoding semantics only, not
    // an unavailable native backend or a failed original digest/size limit.
    final body = expanded ? bytes : compression.expand(bytes, _maxEntryBytes);
    return StationHistoryFrame.fromMap(
      Map<String, dynamic>.from(jsonDecode(utf8.decode(body)) as Map),
    );
  } finally {
    owner.dispose();
  }
}

Future<UnifiedQuakeData> _readReport((String, String) request) async {
  if (await _digest(File(request.$1)) != request.$2) {
    throw const FormatException('回放报文校验失败');
  }
  return UnifiedQuakeData.fromMap(await _readJson(request.$1));
}

void _validateOriginal(UnifiedQuakeData original, String signature) {
  if (!matchesHistoryReportSignature(original, signature) ||
      original.sourcePayload?.isNotEmpty != true) {
    throw const FormatException('回放报文与索引不一致');
  }
}

const nativeZipOriginalProjectionEnabled = bool.fromEnvironment(
  'RQ_WINDOWS_NATIVE_ZIP_ORIGINAL_REPORT',
  defaultValue: true,
);
const nativeZipGlobalQuakeProjectionEnabled = bool.fromEnvironment(
  'RQ_WINDOWS_NATIVE_ZIP_GLOBALQUAKE_REPORT',
  defaultValue: true,
);
const nativeZipJmaProjectionEnabled = bool.fromEnvironment(
  'RQ_WINDOWS_NATIVE_ZIP_JMA_REPORT',
  defaultValue: true,
);
const nativeZipKmaProjectionEnabled = bool.fromEnvironment(
  'RQ_WINDOWS_NATIVE_ZIP_KMA_REPORT',
  defaultValue: true,
);
const nativeZipShakeAlertProjectionEnabled = bool.fromEnvironment(
  'RQ_WINDOWS_NATIVE_ZIP_SHAKEALERT_REPORT',
  defaultValue: true,
);
const nativeZipJmaPlumProjectionEnabled = bool.fromEnvironment(
  'RQ_WINDOWS_NATIVE_ZIP_JMA_PLUM_REPORT',
  defaultValue: true,
);
const nativeZipJmaWolfxCancelProjectionEnabled = bool.fromEnvironment(
  'RQ_WINDOWS_NATIVE_ZIP_JMA_WOLFX_CANCEL_REPORT',
  defaultValue: true,
);
int _nativeZipOriginalProjections = 0;
@visibleForTesting
int get nativeZipOriginalProjectionsForTest => _nativeZipOriginalProjections;

const nativeZipPaddedShakeAlertProjectionEnabled = bool.fromEnvironment(
  'RQ_WINDOWS_NATIVE_ZIP_PADDED_SHAKEALERT_REPORT',
  defaultValue: true,
);

const nativeZipPagedShakeAlertProjectionEnabled = bool.fromEnvironment(
  'RQ_WINDOWS_NATIVE_ZIP_PAGED_SHAKEALERT_REPORT',
  defaultValue: true,
);

UnifiedQuakeData? _readPagedShakeAlertOriginal(
  String root, String path, String checksum, String signature,
) {
  final owner = NativeReplayHistoryFiles(root);
  try {
    final descriptor = owner.preparePagedZipShakeAlert(
      'reports/${paths.basename(path)}', checksum, signature,
    );
    if (descriptor['projection'] == 'needsLegacy') return null;
    if (descriptor['projection'] != 'shakealert-eew-v1') {
      throw const FormatException('Unknown native paged replay report projection');
    }
    final length = descriptor['bodyBytes'];
    if (length is! int || length <= 1024 * 1024 || length > _maxEntryBytes) {
      throw const FormatException('Invalid native replay report page length');
    }
    final bytes = BytesBuilder(copy: false);
    while (bytes.length < length) {
      const pageBytes = 64 * 1024;
      final expected = length - bytes.length < pageBytes
          ? length - bytes.length
          : pageBytes;
      final page = owner.readPagedZipShakeAlert(bytes.length, expected);
      if (page.length != expected) {
        throw const FormatException('Invalid native replay report page length');
      }
      bytes.add(page);
    }
    // Preserve existing Dart JSON value/materialization semantics, including
    // Unicode and number handling. Rust owns original SHA and canonical report
    // verification. Syntax not shared by both readers stays in legacy.
    final Object? payload;
    try {
      payload = jsonDecode(utf8.decode(bytes.takeBytes()));
    } on FormatException {
      return null;
    }
    if (payload is! Map<String, dynamic> || payload.isEmpty) return null;
    final dto = Map<String, dynamic>.from(descriptor['report'] as Map);
    dto['sourcePayload'] = payload;
    return bindWindowsHistoryReport(dto);
  } finally {
    owner.dispose();
  }
}

bool get nativeZipPagedRawOriginalEnabled =>
    const bool.hasEnvironment('RQ_NATIVE_REPLAY_ZIP_PAGED_RAW_ORIGINAL')
    ? const bool.fromEnvironment('RQ_NATIVE_REPLAY_ZIP_PAGED_RAW_ORIGINAL')
    : (Platform.isWindows || Platform.isAndroid);

UnifiedQuakeData _readPagedRawZipOriginal(
  (String, String, String, String) request,
) {
  final (root, path, checksum, signature) = request;
  final owner = NativeReplayHistoryFiles(root);
  try {
    final bytes = owner.readPagedZipOriginal('reports/' + paths.basename(path), checksum);
    // Raw bytes were already SHA-checked on the same pinned file handle.
    // Keep the original binder and summary/signature/payload checks.
    final original = UnifiedQuakeData.fromMap(
      Map<String, dynamic>.from(jsonDecode(utf8.decode(bytes)) as Map),
    );
    _validateOriginal(original, signature);
    return original;
  } finally {
    owner.dispose();
  }
}

const _nativeZipExpandedReport = bool.fromEnvironment(
  'RQ_WINDOWS_NATIVE_ZIP_EXPANDED_REPORT',
  defaultValue: true,
);
const _androidNativeZipExpandedReport = bool.fromEnvironment(
  'RQ_ANDROID_NATIVE_ZIP_EXPANDED_REPORT',
  defaultValue: true,
);

bool get _nativeZipExpandedReportForPlatform => Platform.isWindows
    ? _nativeZipExpandedReport
    : Platform.isAndroid &&
        NativeReplayHistoryFiles.supported &&
        _androidNativeZipExpandedReport;
const _expandedZipSources = <String>{
  'fjEew', 'cqEew', 'scEew', 'sasmex', 'kmaEew', 'sa', 'jmaEew',
};

Future<(UnifiedQuakeData, bool)> _readProjectedZipOriginal(
  (String, String, String, String, String, bool, bool, bool, bool) request,
) async {
  final (root, path, checksum, signature, source, jmaPlum, jmaWolfxCancel, lpgm, expanded) = request;
  final reader = await File(path).open();
  final Uint8List? bytes;
  try {
    bytes = await reader.length() <= 1024 * 1024
        ? await reader.read(1024 * 1024 + 1)
        : null;
  } finally {
    await reader.close();
  }
  if (bytes == null || bytes.length > 1024 * 1024) {
    if (Platform.isWindows && source == 'sa' && nativeZipPagedShakeAlertProjectionEnabled) {
      final paged = _readPagedShakeAlertOriginal(root, path, checksum, signature);
      if (paged != null) return (paged, true);
    }
    if (Platform.isWindows && source == 'sa' && nativeZipPaddedShakeAlertProjectionEnabled) {
      final scoped = NativeReplayHistoryFiles(root);
      try {
        final result = scoped.projectBoundedZipShakeAlert(
          'reports/${paths.basename(path)}', checksum, signature,
        );
        switch (result['projection']) {
          case 'shakealert-eew-v1':
            return (bindWindowsHistoryReport(
              Map<String, dynamic>.from(result['report'] as Map),
            ), true);
          case 'needsLegacy':
            break;
          default:
            throw const FormatException('Unknown native bounded replay report projection');
        }
      } finally {
        scoped.dispose();
      }
    }
    if (nativeZipPagedRawOriginalEnabled && NativeReplayHistoryFiles.supported) {
      return (_readPagedRawZipOriginal((root, path, checksum, signature)), false);
    }
    final original = await _readReport((path, checksum));
    _validateOriginal(original, signature);
    return (original, false);
  }
  final native = NativeReplayHistoryFiles(root);
  try {
    final Map<String, dynamic> projected;
    try {
      projected = native.projectImportedReport(bytes, checksum, signature,
        globalQuake: source == 'globalQuakeEew', jma: source == 'jmaEew',
        kma: source == 'kmaEew', shakeAlert: source == 'sa', jmaPlum: jmaPlum,
        jmaWolfxCancel: jmaWolfxCancel,
        regional: expanded,
        lpgm: lpgm,
      );
    } on FormatException {
      if (source == 'jmaEew' && sha256.convert(bytes).toString() == checksum) {
        final decoded = UnifiedQuakeData.fromMap(
          Map<String, dynamic>.from(jsonDecode(utf8.decode(bytes)) as Map),
        );
        if (decoded.isJmaPlumEew &&
            decoded.sourcePayload?['isPLUM'] == true &&
            matchesHistoryReportSignature(decoded, signature)) {
          return (decoded, false);
        }
      }
      rethrow;
    }
    switch (projected['projection']) {
      case 'cwa-cea-v1':
      case 'globalquake-v1':
      case 'jma-eew-v1':
      case 'kma-eew-v1':
      case 'shakealert-eew-v1':
      case 'cn-regional-eew-v1':
      case 'sasmex-eew-v1':
      case 'jma-eew-expanded-v1':
      case 'kma-eew-expanded-v1':
      case 'shakealert-eew-expanded-v1':
      case 'jma-lpgm-v1':
        return (bindWindowsHistoryReport(
          Map<String, dynamic>.from(projected['report'] as Map),
        ), true);
      case 'compatibility':
      case 'legacySyntax':
        final map = projected['projection'] == 'compatibility'
            ? projected['report'] as Map
            : jsonDecode(utf8.decode(bytes)) as Map;
        final original = UnifiedQuakeData.fromMap(Map<String, dynamic>.from(map));
        _validateOriginal(original, signature);
        return (original, false);
      default:
        throw const FormatException('Unknown native replay report projection');
    }
  } finally {
    native.dispose();
  }
}

bool get nativeZipWideClockOrderEnabled =>
    const bool.hasEnvironment('RQ_NATIVE_REPLAY_ZIP_WIDE_CLOCK_ORDER')
    ? const bool.fromEnvironment('RQ_NATIVE_REPLAY_ZIP_WIDE_CLOCK_ORDER')
    : (Platform.isWindows || Platform.isAndroid);

const nativeZipMetadataClockEnabled = bool.fromEnvironment(
  'RQ_WINDOWS_NATIVE_ZIP_METADATA_CLOCK',
  defaultValue: true,
);

int _nativeZipMetadataClocks = 0;
@visibleForTesting
int get nativeZipMetadataClocksForTest => _nativeZipMetadataClocks;

DateTime? _parseZipMetadataClock(String root, Object? value, bool nativeZip) {
  if (value == null) return null;
  final wide = NativeReplayHistoryFiles.supported && (nativeZipWideClockOrderEnabled || nativeZipWideDirectoryEnabled);
  if (nativeZip && value is String &&
      (wide || (Platform.isWindows && nativeZipMetadataClockEnabled &&
          (value.length == 24 || value.length == 27)))) {
    final owner = NativeReplayHistoryFiles(root);
    try {
      final micros = owner.projectZipMetadataClock(value, wide: wide);
      if (micros != null) {
        _nativeZipMetadataClocks++;
        return DateTime.fromMicrosecondsSinceEpoch(micros, isUtc: true);
      }
    } finally {
      owner.dispose();
    }
  }
  return DateTime.parse(value as String);
}

(UnifiedQuakeData, StoredReportPayload) _reportFromIndex(
  String root,
  Map v, {
  bool nativeZip = false,
}) {
  final report = UnifiedQuakeData.fromMap(
    Map<String, dynamic>.from(v['summary'] as Map),
  );
  final signature = historyReportSignature(report);
  if (report.sourcePayload != null || signature != v['signature']) {
    throw const FormatException('报文摘要校验失败');
  }
  final path = '$root/${v['file']}';
  Future<UnifiedQuakeData> loadOriginal() async {
    final globalQuake = report.source == 'globalQuakeEew';
    final jmaPlum = report.source == 'jmaEew' && report.origin == 3 &&
        report.isAssumption && nativeZipJmaPlumProjectionEnabled;
    final jmaWolfxCancel = report.source == 'jmaEew' && report.origin == 0 &&
        report.isCanceled && !report.isAssumption && nativeZipJmaWolfxCancelProjectionEnabled;
    final lpgm = _nativeZipExpandedReportForPlatform &&
        const <String>{'jmaEew', 'jmaEqlist', 'jmaLpgm'}.contains(report.source) &&
        report.jmaLpgmBulletin != null && report.rawEvent == null;
    final selected = globalQuake
        ? nativeZipGlobalQuakeProjectionEnabled && report.rawEvent == null
        : report.source == 'jmaEew'
        ? report.rawEvent == null && (jmaWolfxCancel || (!report.isCanceled &&
            (jmaPlum || (nativeZipJmaProjectionEnabled && !report.isAssumption))))
        : report.source == 'kmaEew'
        ? nativeZipKmaProjectionEnabled && report.origin == 3 &&
            report.rawEvent == null && !report.isCanceled
        : report.source == 'sa'
        ? nativeZipShakeAlertProjectionEnabled && report.origin == 3 &&
            report.rawEvent == null && !report.isCanceled && !report.isAssumption
        : nativeZipOriginalProjectionEnabled &&
            (report.source == 'ceaEew' || report.source == 'cwaEew');
    // Android only enters the two expanded FFI operations here. Preserve the
    // established Windows priority of its existing narrow source projections.
    final standard = Platform.isWindows && selected;
    final expanded = !standard && _nativeZipExpandedReportForPlatform &&
        _expandedZipSources.contains(report.source) && report.rawEvent == null;
    if (nativeZip && !report.isVolcanoEvent &&
        (lpgm || ((standard || expanded) && report.isEew && !report.isJmaLpgm))) {
      final original = await compute(
        _readProjectedZipOriginal,
        (root, path, v['sha256'] as String, signature, report.source, jmaPlum, jmaWolfxCancel, lpgm, expanded),
      );
      if (original.$2) _nativeZipOriginalProjections++;
      return original.$1;
    }
    if (nativeZip && nativeZipPagedRawOriginalEnabled &&
        NativeReplayHistoryFiles.supported &&
        await File(path).length() > 1024 * 1024) {
      return compute(_readPagedRawZipOriginal, (root, path, v['sha256'] as String, signature),
          debugLabel: 'read-large-zip-report-pages');
    }
    final original = await compute(_readReport, (path, v['sha256'] as String));
    _validateOriginal(original, signature);
    return original;
  }

  final publication = _parseZipMetadataClock(root, v['reportInstant'], nativeZip);
  return (
    report,
    StoredReportPayload(
      signature: signature,
      isNotEmpty: true,
      fileId: v['sha256'] as String,
      filePath: path,
      reportInstant: publication,
      sasmexFields: v['sasmexFields'] is Map
          ? Map<String, String>.from(v['sasmexFields'] as Map)
          : null,
      load: loadOriginal,
    ),
  );
}

StationReplayEntry _frameFromIndex(
  String path,
  DateTime receipt,
  String kind,
  String hash, {
  String? zipRoot,
}) => StationReplayEntry.file(
  receipt,
  kind,
  hash,
  filePath: path,
  load: () async {
    final frame = zipRoot != null && path.endsWith('.json.gz') &&
            nativeZipGzipReadEnabled && NativeReplayHistoryFiles.supported
        ? await compute(_readIndexedZipGzipFrame, (zipRoot, path, hash))
        : await compute(_readFrame, (path, hash));
    if (frame.receivedAt != receipt || frame.kind != kind) {
      throw const FormatException('测站帧与索引不一致');
    }
    return frame;
  },
);

Future<HistoryReplayPackage> openReplayDirectory(
  String root, {
  bool owned = false,
  bool allowRawReportIndex = true,
  bool allowRawStationIndex = true,
  bool nativeLegacyIndex = false,
  bool legacyCompressedStations = false,
  bool nativePlainStations = false,
  bool nativeCompressedDirectory = false,
}) async {
  final manifest = await compute(_readJson, '$root/manifest.json');
  final nativeReportIndex =
      allowRawReportIndex &&
          const bool.fromEnvironment('RQ_NATIVE_DIRECTORY_REPORT_INDEX')
      ? NativeDirectoryReportIndex()
      : null;
  final reports = <UnifiedQuakeData>[];
  final references = <UnifiedQuakeData, StoredReportPayload>{};
  final files = <String>{'manifest.json'};
  late final List arrivals;
  try {
    if (nativeReportIndex != null) {
      nativeReportIndex.admitManifest(manifest);
    } else {
      if (manifest['format'] != HistoryReplayPackage.format ||
          manifest['version'] != 3 ||
          manifest['layout'] != replayFolderLayout ||
          manifest['reports'] is! List ||
          manifest['name'] is! String ||
          manifest['frameCount'] is! int ||
          manifest['omittedReports'] is! int) {
        throw const FormatException('不是受支持的文件夹回放格式');
      }
      final values = manifest['reports'] as List;
      if (values.isEmpty || values.length > HistoryReplayPackage.maxReports) {
        throw const FormatException('回放报文数量无效');
      }
      final clocks = manifest['arrivalInstantsUtc'];
      if (clocks is! List || clocks.length != values.length) {
        throw const FormatException('报文接收时间索引无效');
      }
    }
    arrivals = manifest['arrivalInstantsUtc'] as List;
    for (final v in manifest['reports'] as List) {
      if (nativeReportIndex != null) {
        nativeReportIndex.admitRow(v);
        files.add((v as Map)['file'] as String);
      } else if (v is! Map ||
          v['file'] is! String ||
          !RegExp(r'^reports/\d{4}_[a-f0-9]{64}\.json$')
              .hasMatch(v['file'] as String) ||
          v['sha256'] is! String ||
          !(v['file'] as String).endsWith('_${v['sha256']}.json') ||
          !files.add(v['file'] as String)) {
        throw const FormatException('报文文件索引无效');
      }
      // Interleave admission with the unchanged DTO binder. A broken summary
      // on an earlier row still wins against a malformed path on a later row.
      final (report, reference) = _reportFromIndex(root, v);
      reports.add(report);
      references[report] = reference;
    }
  } finally {
    nativeReportIndex?.dispose();
  }

  final entries = <StationReplayEntry>[];
  final timestamps = <String>{};
  final frames = Directory('$root/frames');
  final nativeStationIndex =
      allowRawStationIndex &&
          const bool.fromEnvironment('RQ_NATIVE_DIRECTORY_STATION_INDEX')
      ? NativeDirectoryStationIndex()
      : null;
  try {
    if (await frames.exists()) {
      await for (final entry in frames.list(followLinks: false)) {
        if (entry is! File) {
          throw const FormatException('测站帧目录含非文件项');
        }
        final name = entry.uri.pathSegments.last;
        if (nativeStationIndex != null) {
          final (micros, kind, hash) = nativeStationIndex.push(name);
          files.add('frames/$name');
          entries.add(_frameFromIndex(
            entry.path,
            DateTime.fromMicrosecondsSinceEpoch(micros, isUtc: true),
            kind,
            hash,
          ));
          continue;
        }
        final match = RegExp(
          r'^(\d+)_(nied|snet|kma|cwa|seisjs|palert|lpgm)_([a-f0-9]{64})\.json(?:\.gz)?$',
        ).firstMatch(name);
        if (match == null || !timestamps.add('${match[1]}_${match[2]}')) {
          throw const FormatException('测站帧索引冲突');
        }
        final receipt = DateTime.fromMicrosecondsSinceEpoch(
          int.parse(match[1]!),
          isUtc: true,
        );
        final kind = match[2]!;
        final hash = match[3]!;
        files.add('frames/$name');
        entries.add(_frameFromIndex(entry.path, receipt, kind, hash));
      }
    }
    if ((nativeStationIndex?.count ?? entries.length) != manifest['frameCount']) {
      throw const FormatException('测站帧数量不一致');
    }
  } finally {
    nativeStationIndex?.dispose();
  }

  await for (final file in Directory(
    root,
  ).list(recursive: true, followLinks: false)) {
    if (file is File) {
      final name = file.path
          .substring(Directory(root).path.length + 1)
          .replaceAll('\\', '/');
      if (!files.contains(name)) {
        throw const FormatException('回放包含未索引的文件');
      }
    } else if (file is Link) {
      throw const FormatException('回放目录不允许符号链接');
    }
  }
  for (final name in files) {
    if (!await File('$root/$name').exists()) {
      throw const FormatException('回放缺少文件');
    }
  }
  return _finishReplayDirectory(
    root: root,
    owned: owned,
    name: manifest['name'] as String,
    reports: reports,
    references: references,
    entries: entries,
    arrivals: arrivals,
    omitted: manifest['omittedReports'] as int,
    captureEndedAt: manifest['captureEndedAt'],
    nativeLegacyIndex: nativeLegacyIndex,
    legacyCompressedStations: legacyCompressedStations,
    nativePlainStations: nativePlainStations,
    nativeCompressedDirectory: nativeCompressedDirectory,
  );
}

const nativeZipFrameOrderEnabled = bool.fromEnvironment(
  'RQ_WINDOWS_NATIVE_ZIP_FRAME_ORDER',
  defaultValue: true,
);

int _nativeZipFrameOrders = 0;
@visibleForTesting
int get nativeZipFrameOrdersForTest => _nativeZipFrameOrders;

List<StationReplayEntry> _orderedStationFrameEntries(
  String root,
  List<StationReplayEntry> entries,
  bool nativeZipIndex,
) {
  final wide = NativeReplayHistoryFiles.supported && (nativeZipWideClockOrderEnabled || nativeZipWideDirectoryEnabled);
  if (nativeZipIndex && (wide || (Platform.isWindows && nativeZipFrameOrderEnabled)) &&
      entries.isNotEmpty) {
    final owner = NativeReplayHistoryFiles(root);
    try {
      final order = owner.orderZipStationFrames([
        for (final entry in entries) entry.receivedAt.microsecondsSinceEpoch,
      ], wide: wide);
      if (order != null) {
        if (order.length != entries.length ||
            order.any((i) => i < 0 || i >= entries.length) ||
            order.toSet().length != entries.length) {
          throw const FormatException('Invalid native station frame ordering');
        }
        _nativeZipFrameOrders++;
        return [for (final i in order) entries[i]];
      }
    } finally {
      owner.dispose();
    }
  }
  return entries..sort((a, b) => a.receivedAt.compareTo(b.receivedAt));
}

const nativeZipArrivalIndexEnabled = bool.fromEnvironment(
  'RQ_WINDOWS_NATIVE_ZIP_ARRIVAL_INDEX',
  defaultValue: true,
);

int _nativeZipArrivalIndexes = 0;
@visibleForTesting
int get nativeZipArrivalIndexesForTest => _nativeZipArrivalIndexes;

List<DateTime?>? _projectZipArrivalIndex(
  String root, List arrivals, bool nativeZipIndex,
) {
  final wide = NativeReplayHistoryFiles.supported && (nativeZipWideClockOrderEnabled || nativeZipWideDirectoryEnabled);
  if (!nativeZipIndex || (!wide && (!Platform.isWindows || !nativeZipArrivalIndexEnabled))) {
    return null;
  }
  final owner = NativeReplayHistoryFiles(root);
  try {
    final projected = owner.projectZipArrivals(arrivals.cast<Object?>(), wide: wide);
    if (projected == null) return null;
    if (projected.length != arrivals.length) {
      throw const FormatException('Invalid native ZIP arrival index');
    }
    _nativeZipArrivalIndexes++;
    return [
      for (final micros in projected)
        if (micros == null) null
        else DateTime.fromMicrosecondsSinceEpoch(micros, isUtc: true),
    ];
  } finally {
    owner.dispose();
  }
}

Future<HistoryReplayPackage> _finishReplayDirectory({
  required String root,
  required bool owned,
  required String name,
  required List<UnifiedQuakeData> reports,
  required Map<UnifiedQuakeData, StoredReportPayload> references,
  required List<StationReplayEntry> entries,
  required List arrivals,
  required int omitted,
  required dynamic captureEndedAt,
  bool nativeZipIndex = false,
  bool nativeLegacyIndex = false,
  bool legacyCompressedStations = false,
  bool nativePlainStations = false,
  bool nativeCompressedDirectory = false,
}) async {
  // Validate the entire directory/file index before opening any old body.
  // Repair only the in-memory publication index, one original at a time;
  // neither original manifests nor report bytes are rewritten/retained.
  for (final report in reports) {
    final ref = references[report]!;
    if (HistoryReplayPackage.reportTiming(report, ref).needsPayload) {
      final publication = HistoryReplayPackage.reportTiming(await ref.load!())
          .instant;
      references[report] = StoredReportPayload(
        signature: ref.signature,
        isNotEmpty: ref.isNotEmpty,
        fileId: ref.fileId,
        filePath: ref.filePath,
        reportInstant: publication,
        sasmexFields: ref.sasmexFields,
        load: ref.load,
      );
    }
  }
  final package = HistoryReplayPackage.files(
    name: name,
    reports: reports,
    storedReports: StoredReportHistory(recordKey: root, payloads: references),
    stationFrames: StationReplayFrames(
      _orderedStationFrameEntries(root, entries, nativeZipIndex),
    ),
    arrivals: _projectZipArrivalIndex(root, arrivals, nativeZipIndex) ?? arrivals.map<DateTime?>((v) {
      if (v == null) {
        return null;
      }
      final time = v is String ? DateTime.tryParse(v) : null;
      if (time == null || !time.isUtc) {
        throw const FormatException('回放接收时间必须包含时区');
      }
      return time;
    }).toList(),
    omittedReports: omitted,
    captureEndedAt: _parseZipMetadataClock(root, captureEndedAt, nativeZipIndex),
    nativeZipIndex: nativeZipIndex,
    nativeLegacyIndex: nativeLegacyIndex,
    legacyCompressedStations: legacyCompressedStations,
    nativePlainStations: nativePlainStations,
    nativeCompressedDirectory: nativeCompressedDirectory,
  );
  if (owned) {
    package.releaseFiles = () async {
      final directory = Directory(root);
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    };
  }
  return package;
}

bool get nativeZipWideDirectoryEnabled =>
    const bool.hasEnvironment('RQ_NATIVE_REPLAY_ZIP_WIDE_DIRECTORY')
    ? const bool.fromEnvironment('RQ_NATIVE_REPLAY_ZIP_WIDE_DIRECTORY')
    : (Platform.isWindows || Platform.isAndroid);

Map<String, dynamic> _indexOwnedZipDirectory(String root) {
  final owner = NativeReplayHistoryFiles(root);
  try {
    return owner.indexOwnedZipDirectory();
  } finally {
    owner.dispose();
  }
}

Future<HistoryReplayPackage?> _openOwnerIndexedZip(
  String root,
  ReplayZipIndexer indexZip,
) async {
  final manifestFile = File('$root/manifest.json');
  // Bounds for the opt-in event-owner message only. Large archives keep the
  // established directory path; neither limits nor content are changed.
  if (!await manifestFile.exists() ||
      await manifestFile.length() > 1024 * 1024) {
    return null;
  }
  final files = <List<String>>[];
  await for (final entity in Directory(
    root,
  ).list(recursive: true, followLinks: false)) {
    if (entity is File || entity is Link) {
      final name = entity.path
          .substring(Directory(root).path.length + 1)
          .replaceAll('\\', '/');
      files.add([name, entity is File ? 'file' : 'link']);
      if (files.length > 8192) return null;
    }
  }
  final frames = <String?>[];
  final directory = Directory('$root/frames');
  if (await directory.exists()) {
    await for (final entry in directory.list(followLinks: false)) {
      frames.add(entry is File ? entry.uri.pathSegments.last : null);
      if (frames.length > 8192) return null;
    }
  }
  final index = await indexZip(
    await manifestFile.readAsString(encoding: utf8),
    files,
    frames,
  );
  return _bindOwnerIndexedZip(root, Map<String, dynamic>.from(index));
}

Future<HistoryReplayPackage?> _bindOwnerIndexedZip(
  String root,
  Map<String, dynamic> index,
) async {
  if (index['indexVersion'] != 1) {
    throw StateError('Missing saved ZIP index response');
  }
  if (index['useLegacy'] == true) return null;
  final reports = <UnifiedQuakeData>[];
  final references = <UnifiedQuakeData, StoredReportPayload>{};
  for (final row in index['reports'] as List) {
    final value = row as Map;
    final (report, reference) = _reportFromIndex(root, {
      ...value,
      'summary': jsonDecode(value['summaryJson'] as String),
      'sasmexFields': jsonDecode(value['sasmexJson'] as String),
    }, nativeZip: true);
    reports.add(report);
    references[report] = reference;
  }
  if (index['error'] case final String error) {
    throw FormatException(error);
  }
  return _finishReplayDirectory(
    root: root,
    owned: true,
    name: index['name'] as String,
    reports: reports,
    references: references,
    entries: [
      for (final frame in index['frames'] as List)
        _frameFromIndex(
          '$root/${frame['file']}',
          DateTime.fromMicrosecondsSinceEpoch(
            int.parse(frame['at'] as String),
            isUtc: true,
          ),
          frame['kind'] as String,
          frame['sha256'] as String,
          zipRoot: root,
        ),
    ],
    arrivals: index['arrivals'] as List,
    omitted: index['omitted'] as int,
    captureEndedAt: index['captureEndedAt'],
    nativeZipIndex: true,
  );
}

Future<bool> _convertLegacyReplay((String, String) request) async {
  final package = HistoryReplayPackage.decode(
    await File(request.$1).readAsString(encoding: utf8),
  );
  // The established block reader still validates and expands these archives.
  // Mark eligibility only after that read and scratch conversion succeeds.
  await exportReplayDirectory(package, request.$2, directoryOnly: true);
  return package.hasLegacyCompressedStations;
}

/// Host transport only: keep compressed data off the actor port. Rust
/// validates the named format and indexes the bounded envelope.
Future<String?> _projectLegacyStationBody((String, String) request) async {
  final text = await File(request.$1).readAsString(encoding: utf8);
  final Object? decoded;
  try {
    decoded = jsonDecode(text);
  } on FormatException {
    return null; // Preserve the existing parser error on the compatibility route.
  }
  if (decoded is! Map<String, dynamic>) return null;
  final archive = decoded['stationArchive'];
  if (decoded['version'] != 2 ||
      archive is! Map ||
      archive['format'] != StationReplayFrames.format) {
    return null;
  }
  final reportEnvelope = {
    for (final entry in decoded.entries)
      if (entry.key != 'stationArchive') entry.key: entry.value,
  };
  final archiveHeader = {'format': archive['format'], 'projectedBody': true};
  String makeEnvelope(Map header) =>
      jsonEncode({...reportEnvelope, 'stationArchive': header});
  var envelope = makeEnvelope(archiveHeader);
  if (utf8.encode(envelope).length > 1024 * 1024) return null;
  if (HistoryReplayPackage.nativeCompressedDirectoryEnabled) {
    final blocks = archive['blocks'];
    final boundedDirectory = blocks is List && blocks.length <= 8192
        ? [
            for (final block in blocks)
              if (block is Map)
                {
                  'dataIsString': block['data'] is String,
                  'sha256':
                      block['sha256'] is String &&
                          (block['sha256'] as String).length == 64
                      ? block['sha256']
                      : null,
                  'frames': block['frames'] is List ? block['frames'] : null,
                }
              else
                null,
          ]
        : null;
    final indexedEnvelope = makeEnvelope({
      ...archiveHeader,
      'directory': boundedDirectory,
    });
    if (utf8.encode(indexedEnvelope).length <= 1024 * 1024) {
      envelope = indexedEnvelope;
    }
  }
  await File(request.$2).writeAsString(jsonEncode(archive), flush: true);
  return envelope;
}

bool get nativeWideLegacyImportEnabled =>
    const bool.hasEnvironment('RQ_NATIVE_REPLAY_WIDE_LEGACY_IMPORT')
    ? const bool.fromEnvironment('RQ_NATIVE_REPLAY_WIDE_LEGACY_IMPORT')
    : (Platform.isWindows || Platform.isAndroid);

Map<String, dynamic> _indexWideLegacyReplay((String, String) request) {
  final owner = NativeReplayHistoryFiles(request.$2);
  try {
    return owner.indexLegacyImport(request.$1);
  } finally {
    owner.dispose();
  }
}

Future<void> _convertIndexedLegacyReplay(
  (Map<String, dynamic>, String, String?) request,
) async {
  Map<String, dynamic>? stations;
  if (request.$3 case final String path) {
    final file = File(path);
    stations = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    await file.delete();
  }
  final package = HistoryReplayPackage.decodeNativeLegacyIndex(
    request.$1,
    stationArchive: stations,
  );
  await exportReplayDirectory(
    package,
    request.$2,
    directoryOnly: true,
    nativeLegacyInlineGzip: request.$1['plainStationBody'] == true &&
        request.$1['legacyTableBody'] != true,
  );
}

void _requireZipImportCapabilities() {
  if (!NativeReplayHistoryFiles.supported) return;
  var needed = 0;
  if (nativeZipWideClockOrderEnabled || nativeZipWideDirectoryEnabled) {
    needed |= NativeReplayHistoryFiles.importWideZipClockOrder;
  }
  if (nativeZipWideDirectoryEnabled) {
    needed |= NativeReplayHistoryFiles.importWideZipDirectory;
  }
  if (nativeZipPagedRawOriginalEnabled) {
    needed |= NativeReplayHistoryFiles.importRawZipReportPages;
  }
  if (nativeZipGzipReadEnabled) {
    needed |= NativeReplayHistoryFiles.importZipGzipRead;
  }
  if (_nativeZipStandardReadForPlatform) {
    needed |= NativeReplayHistoryFiles.importStandardZipContainer;
  }
  if (_nativeZipExpandedReportForPlatform) {
    needed |= NativeReplayHistoryFiles.importExpandedZipReports;
  }
  NativeReplayHistoryFiles.requireImportCapabilities(needed);
}

Future<HistoryReplayPackage> importReplayFile(
  String path, {
  ReplayZipIndexer? indexZip,
  ReplayLegacyIndexer? indexLegacy,
}) async {
  final handle = await File(path).open();
  late final List<int> magic;
  try {
    magic = await handle.read(4);
  } finally {
    await handle.close();
  }
  if (magic.length >= 4 &&
      magic[0] == 0x50 &&
      magic[1] == 0x4b &&
      magic[2] == 3 &&
      magic[3] == 4) {
    _requireZipImportCapabilities();
    final root = await Directory.systemTemp.createTemp('rq-replay-import-');
    try {
      await compute(_extractReplay, (
        path,
        root.path,
      ), debugLabel: 'extract-replay-files');
      final wide = NativeReplayHistoryFiles.supported &&
          nativeZipWideDirectoryEnabled;
      final indexed = wide
          ? await _bindOwnerIndexedZip(root.path, await compute(
              _indexOwnedZipDirectory,
              root.path,
              debugLabel: 'index-wide-zip-replay-directory',
            ))
          : indexZip == null
          ? null
          : await _openOwnerIndexedZip(root.path, indexZip);
      return indexed ??
          await openReplayDirectory(
            root.path,
            owned: true,
            allowRawReportIndex: false,
            allowRawStationIndex: false,
          );
    } catch (_) {
      await root.delete(recursive: true);
      rethrow;
    }
  }
  final legacyLength = await File(path).length();
  if (legacyLength > HistoryReplayPackage.maxBytes) {
    throw const FormatException('旧 JSON 回放包超过 128 MiB');
  }
  // Compatibility is read-only. New saves/exports always use the directory ZIP.
  if (NativeReplayHistoryFiles.supported && nativeWideLegacyImportEnabled) {
    NativeReplayHistoryFiles.requireImportCapabilities(
      NativeReplayHistoryFiles.importWideLegacy,
    );
  }
  final root = await Directory.systemTemp.createTemp('rq-replay-import-');
  try {
    if (NativeReplayHistoryFiles.supported && nativeWideLegacyImportEnabled) {
      final index = await compute(_indexWideLegacyReplay, (path, root.path),
          debugLabel: 'index-wide-legacy-replay');
      if (index['indexVersion'] != 1) {
        throw StateError('Missing saved legacy replay index');
      }
      if (index['useLegacy'] != true) {
        final compressed = index['compressedStationBody'] == true;
        await compute(_convertIndexedLegacyReplay, (
          index,
          root.path,
          compressed ? paths.join(root.path, '.legacy-station-body.json') : null,
        ), debugLabel: 'convert-wide-legacy-replay-files');
        return await openReplayDirectory(
          root.path,
          owned: true,
          nativeLegacyIndex: true,
          legacyCompressedStations: compressed,
          nativePlainStations: index['plainStationBody'] == true &&
              index['legacyTableBody'] != true,
          nativeCompressedDirectory: index['compressedStationDirectory'] is List,
        );
      }
    }
    if (indexLegacy != null) {
      final stationScratch = '${root.path}/.legacy-station-body.json';
      final projected =
          const bool.fromEnvironment(
            'RQ_WINDOWS_NATIVE_COMPRESSED_OUTER_INDEX',
            defaultValue: true,
          )
          ? await compute(_projectLegacyStationBody, (
              path,
              stationScratch,
            ), debugLabel: 'split-legacy-station-body')
          : null;
      if (projected != null || legacyLength <= 1024 * 1024) {
        final index = await indexLegacy(
          projected ?? await File(path).readAsString(encoding: utf8),
        );
        if (index['indexVersion'] != 1 ||
            (projected != null &&
                (index['useLegacy'] == true ||
                    (index['compressedStationBody'] != true &&
                        index['error'] == null)))) {
          throw StateError('Missing saved legacy replay index');
        }
        final plainStation = index['plainStationBody'] == true;
        if (index['useLegacy'] != true &&
            (!plainStation ||
                HistoryReplayPackage.nativePlainStationCandidate)) {
          final projection = <String, dynamic>{
            for (final entry in index.entries)
              entry.key as String: entry.value is List
                  ? List<Object?>.of(entry.value as List)
                  : entry.value,
          };
          await compute(_convertIndexedLegacyReplay, (
            projection,
            root.path,
            projected == null ? null : stationScratch,
          ), debugLabel: 'convert-indexed-legacy-replay-files');
          return await openReplayDirectory(
            root.path,
            owned: true,
            nativeLegacyIndex: true,
            legacyCompressedStations: projected != null,
            nativePlainStations: plainStation,
            nativeCompressedDirectory:
                index['compressedStationDirectory'] is List,
          );
        }
      }
    }
    final compressedStations = await compute(_convertLegacyReplay, (
      path,
      root.path,
    ), debugLabel: 'convert-legacy-replay-files');
    return await openReplayDirectory(
      root.path,
      owned: true,
      legacyCompressedStations: compressedStations,
    );
  } catch (_) {
    await root.delete(recursive: true);
    rethrow;
  }
}
