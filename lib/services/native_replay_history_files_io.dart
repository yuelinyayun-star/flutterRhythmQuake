import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'replay_history_files.dart';
import 'sources/native_station_core_library_io.dart';

const windowsRustGlobalQuakeHistoryReportProjection = bool.fromEnvironment(
  'RQ_WINDOWS_RUST_HISTORY_GLOBALQUAKE_REPORT',
  defaultValue: true,
);

const windowsRustJmaHistoryReportProjection = bool.fromEnvironment(
  'RQ_WINDOWS_RUST_HISTORY_JMA_REPORT',
  defaultValue: true,
);

/// Serialization boundary for the Rust file owner. Live reception uses its
/// byte-bounded writer; no asynchronous Dart closure retains incoming models.
class NativeReplayHistoryFiles extends ReplayHistoryFiles
    implements Finalizable {
  NativeReplayHistoryFiles(super.root) {
    if (!supported) {
      throw UnsupportedError(
        'Native replay files require a supported file backend',
      );
    }
    using((arena) {
      final bytes = utf8.encode(root);
      final input = arena<Uint8>(bytes.length);
      input.asTypedList(bytes.length).setAll(0, bytes);
      _owner = _api.open(input, bytes.length);
    });
    if (_owner == nullptr) {
      throw StateError('Native replay store requires an absolute UTF-8 root');
    }
    _finalizer.attach(this, _owner, detach: this);
  }

  // Replay IO has no Windows dependency. Android uses the packaged Rust
  // backend; Linux is separately enabled for this file-only implementation.
  static bool get supported => StationCoreLibrary.replaySupported;
  static const importWideZipClockOrder = 1 << 0;
  static const importWideZipDirectory = 1 << 1;
  static const importExpandedZipReports = 1 << 2;
  static const importWideLegacy = 1 << 3;
  static const importRawZipReportPages = 1 << 4;
  static const importZipGzipRead = 1 << 5;
  static const importStandardZipContainer = 1 << 6;
  static const exportStandardZipContainer = 1 << 7;
  static const exportMobileBoundedZipContainer = 1 << 8;

  /// Called only by an import entry, never by history-store setup. An old
  /// binary must fail this import explicitly rather than fall back to Dart.
  static void requireImportCapabilities(int required) {
    if (required == 0) return;
    const message = '回放导入需要新版 Rust 文件库，缺少所需的导入接口';
    final int available;
    try {
      available = _api.importCapabilities();
    } on ArgumentError {
      throw StateError(message);
    } on StateError {
      throw StateError(message);
    }
    if ((available & required) != required) {
      throw StateError(message);
    }
  }

  static void requireZipExportCapability({bool mobile = false}) {
    const message = '回放导出需要新版 Rust 文件库，缺少 ZIP 写入接口';
    final int available;
    try {
      available = _api.importCapabilities();
    } on ArgumentError {
      throw StateError(message);
    } on StateError {
      throw StateError(message);
    }
    final required =
        mobile ? exportMobileBoundedZipContainer : exportStandardZipContainer;
    if ((available & required) == 0) {
      throw StateError(message);
    }
  }

  static final _api = _Bindings();
  static final _finalizer = NativeFinalizer(_api.closePointer);
  static int get sessions => _api.sessions();
  static int get results => _api.results();
  static int get calls => _api.calls();
  Pointer<Void> _owner = nullptr;
  NativeCallable<_HistoryTicket>? _historyTicketCallback;

  bool historyLifecycle(
    int operation,
    int generation,
    int ticket, {
    void Function(int, int)? onTicket,
  }) {
    if (_owner == nullptr) {
      throw StateError('Rust 历史保存调度器已关闭');
    }
    if (onTicket != null) {
      _historyTicketCallback ??= NativeCallable<_HistoryTicket>.listener(
        onTicket,
      );
      _historyTicketCallback!.keepIsolateAlive = false;
    }
    final result = _api.historyLifecycle(
      _owner,
      operation,
      generation,
      ticket,
      _historyTicketCallback?.nativeFunction ?? nullptr,
    );
    if (result < 0) {
      throw StateError('Rust 历史保存调度失败（操作 $operation）');
    }
    return result != 0;
  }

  @override
  void dispose() {
    if (_owner == nullptr) {
      return;
    }
    _finalizer.detach(this);
    _api.close(_owner);
    _historyTicketCallback?.close();
    _historyTicketCallback = null;
    _owner = nullptr;
  }

  @override
  void acceptFrame(String key, Map frame) =>
      _call(8, key, bytes: JsonUtf8Encoder().convert(frame));

  @override
  String acceptReport(String key, Map report) =>
      utf8.decode(_call(9, key, bytes: JsonUtf8Encoder().convert(report))!);

  @override
  String acceptCollectorJson(String directory, String prefix, Map value) =>
      utf8.decode(
        _call(
          12,
          directory,
          digest: prefix,
          bytes: JsonUtf8Encoder().convert(value),
        )!,
      );

  @override
  String acceptCollectorFrame(String prefix, Map frame) => utf8.decode(
    _call(
      13,
      'frames',
      digest: prefix,
      bytes: JsonUtf8Encoder().convert(frame),
    )!,
  );

  @override
  Map<String, dynamic> get pendingStatus =>
      Map<String, dynamic>.from(jsonDecode(utf8.decode(_call(10, '')!)) as Map);

  @override
  Future<void> flushPending() async {
    // Poll metadata only; never block the Flutter isolate waiting for disk.
    while ((pendingStatus['pending'] as int) != 0) {
      await Future<void>.delayed(const Duration(milliseconds: 4));
    }
  }

  @override
  void retryPending() => _call(11, '');

  Uint8List? _call(
    int op,
    String key, {
    String digest = '',
    List<int> bytes = const [],
  }) {
    if (_owner == nullptr) {
      throw StateError('Native replay store is closed');
    }
    if (bytes.length > 128 * 1024 * 1024) {
      throw const FormatException('Replay file exceeds size limit');
    }
    return using((arena) {
      Pointer<Uint8> copy(List<int> bytes) {
        final pointer = arena<Uint8>(bytes.isEmpty ? 1 : bytes.length);
        pointer.asTypedList(bytes.length).setAll(0, bytes);
        return pointer;
      }

      final keyBytes = utf8.encode(key), digestBytes = utf8.encode(digest);
      final result = _api.apply(
        _owner,
        op,
        copy(keyBytes),
        keyBytes.length,
        copy(digestBytes),
        digestBytes.length,
        copy(bytes),
        bytes.length,
      );
      if (result == nullptr) {
        throw StateError('Native replay file request failed');
      }
      try {
        final length = arena<Size>(), code = arena<Int32>();
        final data = _api.result(result, length, code);
        if (length.value > 128 * 1024 * 1024 ||
            (data == nullptr && length.value != 0)) {
          throw StateError('Invalid native replay file response');
        }
        if (code.value == 1) {
          return null;
        }
        if (code.value != 0) {
          final message = utf8.decode(data.asTypedList(length.value));
          if (code.value == 2) {
            throw FormatException(message);
          }
          throw StateError(message);
        }
        return Uint8List.fromList(data.asTypedList(length.value));
      } finally {
        _api.resultFree(result);
      }
    });
  }

  @override
  Future<Map<String, dynamic>?> record(String key) async {
    final bytes = _call(0, key);
    return bytes == null
        ? null
        : Map<String, dynamic>.from(jsonDecode(utf8.decode(bytes)) as Map);
  }

  bool migrateLegacyStation(
    String preferenceKey,
    String text, {
    required bool standalone,
    required bool table,
  }) =>
      _call(
        table ? 18 : 17,
        preferenceKey,
        digest: table && !standalone ? 'table-only' : '',
        bytes: utf8.encode(text),
      ) !=
      null;

  Map<String, dynamic> legacyPreferencePlan(Object? value) =>
      Map<String, dynamic>.from(
        jsonDecode(
          utf8.decode(_call(19, '', bytes: JsonUtf8Encoder().convert(value))!),
        ) as Map,
      );

  Map<String, dynamic> preparePagedZipShakeAlert(
    String name, String checksum, String signature,
  ) => Map<String, dynamic>.from(jsonDecode(utf8.decode(
    _call(35, name, digest: checksum, bytes: utf8.encode(signature))!,
  )) as Map);

  Uint8List readPagedZipShakeAlert(int offset, int maxBytes) =>
      _call(36, '$offset', digest: '$maxBytes')!;

  Map<String, dynamic> projectBoundedZipShakeAlert(
    String name, String checksum, String signature,
  ) => Map<String, dynamic>.from(jsonDecode(utf8.decode(
    _call(34, name, digest: checksum, bytes: utf8.encode(signature))!,
  )) as Map);

  bool extractStandardZipContainer(String source) {
    final result = _call(50, '', bytes: utf8.encode(source));
    if (result == null || result.length != 1 || (result.single != 0 && result.single != 1)) {
      throw StateError('Rust 回放 ZIP 导入返回无效');
    }
    return result.single == 1;
  }

  void writeStandardZipContainer(String destination) {
    _call(51, '', bytes: utf8.encode(destination));
  }

  bool writeBoundedMobileZipContainer(String destination, int cap) {
    final result = _call(52, cap.toString(), bytes: utf8.encode(destination));
    if (result == null || result.length != 1 ||
        result.single > 2) {
      throw StateError('Rust 移动回放 ZIP 导出返回无效');
    }
    // 0: cannot prove both ZIPs fit; 2: safe legacy name outside the proof.
    // In either case no output was opened and the legacy writer is authoritative.
    return result.single == 1;
  }

  (bool, Uint8List) readPagedZipGzipFrame(String relativePath, String digest) {
    const pageSize = 1024 * 1024;
    final descriptor = ascii.decode(_call(49, relativePath, digest: digest)!).split(':');
    final count = descriptor.length == 2 ? int.tryParse(descriptor[1]) : null;
    if (count == null || count < 0 || count > 128 * 1024 * 1024 ||
        (descriptor[0] != 'gzip' && descriptor[0] != 'legacy')) {
      throw const FormatException('Invalid native ZIP station frame size');
    }
    final out = BytesBuilder(copy: false);
    for (var offset = 0; offset < count; offset += pageSize) {
      final page = _call(49, '$offset')!;
      final remaining = count - offset;
      final expected = remaining < pageSize ? remaining : pageSize;
      if (page.length != expected) {
        throw const FormatException('Invalid native ZIP station frame page length');
      }
      out.add(page);
    }
    return (descriptor[0] == 'gzip', out.takeBytes());
  }

  Uint8List readPagedZipOriginal(String relativePath, String digest) {
    const pageSize = 64 * 1024;
    final count = int.tryParse(ascii.decode(_call(48, relativePath, digest: digest)!));
    if (count == null || count < 0 || count > 128 * 1024 * 1024) {
      throw const FormatException('Invalid native ZIP report size');
    }
    final out = BytesBuilder(copy: false);
    for (var offset = 0; offset < count; offset += pageSize) {
      final page = _call(48, '$offset')!;
      final remaining = count - offset;
      final expected = remaining < pageSize ? remaining : pageSize;
      if (page.length != expected) {
        throw const FormatException('Invalid native ZIP report page length');
      }
      out.add(page);
    }
    return out.takeBytes();
  }

  Map<String, dynamic> indexOwnedZipDirectory() => _readPagedIndex(44);

  Map<String, dynamic> indexLegacyImport(String path) =>
      _readPagedIndex(47, input: utf8.encode(path));

  Map<String, dynamic> _readPagedIndex(int op, {List<int> input = const []}) {
    const pageSize = 1024 * 1024;
    final size = int.tryParse(ascii.decode(_call(op, '', bytes: input)!));
    if (size == null || size <= 0) {
      throw const FormatException('Invalid native ZIP directory index');
    }
    final data = BytesBuilder(copy: false);
    for (var offset = 0; offset < size; offset += pageSize) {
      final page = _call(op, '$offset')!;
      final remaining = size - offset;
      final expected = remaining < pageSize ? remaining : pageSize;
      if (page.length != expected) {
        throw const FormatException('Invalid native ZIP directory page');
      }
      data.add(page);
    }
    return Map<String, dynamic>.from(
      jsonDecode(utf8.decode(data.takeBytes())) as Map,
    );
  }

  int? projectZipMetadataClock(String value, {bool wide = false}) =>
      jsonDecode(utf8.decode(_call(wide ? 43 : 40, value)!)) as int?;

  List<int?>? projectZipArrivals(List<Object?> arrivals, {bool wide = false}) {
    final result = jsonDecode(utf8.decode(
      _call(wide ? 42 : 39, '', bytes: JsonUtf8Encoder().convert(arrivals))!,
    ));
    return result == null ? null : List<int?>.from(result as List);
  }

  List<int>? orderZipStationFrames(List<int> epochMicroseconds, {bool wide = false}) {
    final result = jsonDecode(utf8.decode(
      _call(wide ? 41 : 38, '', bytes: JsonUtf8Encoder().convert(epochMicroseconds))!,
    ));
    return result == null ? null : List<int>.from(result as List);
  }

  void checkZipMemberCardinality(int rawHeaders, int distinctMembers) {
    _call(37, '$rawHeaders', digest: '$distinctMembers');
  }

  void checkZipEntryType(String name, {required bool regular}) {
    _call(33, name, digest: regular ? 'regular' : '');
  }

  void checkExtractedZipMember(String name, int declaredBytes) {
    _call(32, name, digest: '$declaredBytes');
  }

  int authorizeZipExpandedBytes(int previous, int entry) =>
      int.parse(utf8.decode(_call(31, '$previous', digest: '$entry')!));

  Map<String, dynamic> projectImportedReport(
    Uint8List bytes,
    String fileDigest,
    String summarySignature, {
    bool globalQuake = false,
    bool jma = false,
    bool kma = false,
    bool shakeAlert = false,
    bool jmaPlum = false,
    bool jmaWolfxCancel = false,
    bool regional = false,
    bool lpgm = false,
  }) => Map<String, dynamic>.from(
    jsonDecode(utf8.decode(
      _call(lpgm ? 46 : regional ? 45 : jmaWolfxCancel ? 30 : jmaPlum ? 29 : shakeAlert ? 28 : kma ? 27 : jma ? 26 : globalQuake ? 25 : 24, summarySignature, digest: fileDigest, bytes: bytes)!,
    )) as Map,
  );

  Map<String, dynamic> projectHistoryReport(
    String recordKey,
    String fileDigest,
    String summarySignature,
  ) => Map<String, dynamic>.from(
    jsonDecode(
      utf8.decode(
        _call(
          windowsRustJmaHistoryReportProjection
              ? (windowsRustGlobalQuakeHistoryReportProjection ? 22 : 23)
              : (windowsRustGlobalQuakeHistoryReportProjection ? 21 : 20),
          recordKey,
          digest: fileDigest,
          bytes: utf8.encode(summarySignature),
        )!,
      ),
    ) as Map,
  );

  String writeNativeManifest(String key, Map input) =>
      utf8.decode(_call(15, key, bytes: JsonUtf8Encoder().convert(input))!);

  Object? readNativeManifest(String key) {
    final bytes = _call(16, key);
    return bytes == null ? null : jsonDecode(utf8.decode(bytes));
  }

  Map<String, dynamic> planHistoryCommit(Map command) =>
      Map<String, dynamic>.from(
        jsonDecode(
          utf8.decode(
            _call(14, '', bytes: JsonUtf8Encoder().convert(command))!,
          ),
        ) as Map,
      );

  @override
  Future<bool> writeRecord(String key, Object? value, Map? snapshot) async {
    _call(
      1,
      key,
      bytes: JsonUtf8Encoder().convert({
        'key': key,
        'value': value,
        'snapshot': ?snapshot,
      }),
    );
    return true;
  }

  @override
  Future<String> writeReport(String key, Map report) async =>
      utf8.decode(_call(2, key, bytes: JsonUtf8Encoder().convert(report))!);

  @override
  Future<Map<String, dynamic>> readReport(String key, String digest) async =>
      Map<String, dynamic>.from(
        jsonDecode(utf8.decode(_call(3, key, digest: digest)!)) as Map,
      );

  @override
  Future<bool> writeFrame(String key, Map frame) async {
    writeSerializedFrame(key, JsonUtf8Encoder().convert(frame));
    return true;
  }

  /// Atomically write a new immutable gzip frame from exact serialized bytes.
  void writeSerializedFrame(String key, List<int> bytes) {
    _call(4, key, bytes: bytes);
  }

  @override
  Future<Map<String, dynamic>> readFrame(String key) async =>
      Map<String, dynamic>.from(jsonDecode(utf8.decode(_call(5, key)!)) as Map);

  @override
  Future<bool> remove(String key, {bool frame = false}) async {
    _call(frame ? 7 : 6, key);
    return true;
  }
}

typedef _Close = Void Function(Pointer<Void>);
typedef _HistoryTicket = Void Function(Uint64, Uint64);

class _Bindings {
  final lib = StationCoreLibrary.library;
  late final importCapabilities = lib.lookupFunction<
      Uint32 Function(), int Function()>('rq_replay_files_import_caps_v1');

  late final open = lib
      .lookupFunction<
        Pointer<Void> Function(Pointer<Uint8>, Size),
        Pointer<Void> Function(Pointer<Uint8>, int)
      >('rq_replay_files_open');
  late final apply = lib
      .lookupFunction<
        Pointer<Void> Function(
          Pointer<Void>,
          Uint32,
          Pointer<Uint8>,
          Size,
          Pointer<Uint8>,
          Size,
          Pointer<Uint8>,
          Size,
        ),
        Pointer<Void> Function(
          Pointer<Void>,
          int,
          Pointer<Uint8>,
          int,
          Pointer<Uint8>,
          int,
          Pointer<Uint8>,
          int,
        )
      >('rq_replay_files_apply');
  late final historyLifecycle = lib
      .lookupFunction<
        Int32 Function(
          Pointer<Void>,
          Uint32,
          Uint64,
          Uint64,
          Pointer<NativeFunction<_HistoryTicket>>,
        ),
        int Function(
          Pointer<Void>,
          int,
          int,
          int,
          Pointer<NativeFunction<_HistoryTicket>>,
        )
      >('rq_replay_files_history_lifecycle');
  late final result = lib
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Void>, Pointer<Size>, Pointer<Int32>),
        Pointer<Uint8> Function(Pointer<Void>, Pointer<Size>, Pointer<Int32>)
      >('rq_replay_files_result');
  late final resultFree = lib
      .lookupFunction<_Close, void Function(Pointer<Void>)>(
        'rq_replay_files_result_free',
      );
  late final closePointer = lib.lookup<NativeFunction<_Close>>(
    'rq_replay_files_close',
  );
  late final close = closePointer.asFunction<void Function(Pointer<Void>)>();
  late final sessions = lib.lookupFunction<Size Function(), int Function()>(
    'rq_replay_files_sessions',
  );
  late final results = lib.lookupFunction<Size Function(), int Function()>(
    'rq_replay_files_results',
  );
  late final calls = lib.lookupFunction<Size Function(), int Function()>(
    'rq_replay_files_calls',
  );
}
