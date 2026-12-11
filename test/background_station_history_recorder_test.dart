import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutterrhythmquake/models/eew_event_group.dart';
import 'package:flutterrhythmquake/models/station_history_frame.dart';
import 'package:flutterrhythmquake/models/unified_quake_data.dart';
import 'package:flutterrhythmquake/services/background_station_history_recorder.dart';
import 'package:flutterrhythmquake/services/debug/station_replay_blocks.dart';
import 'package:flutterrhythmquake/services/eew_history_store.dart';
import 'package:flutterrhythmquake/services/station_history_capture.dart';
import 'package:flutterrhythmquake/services/history_storage_io.dart';

Future<List<StationHistoryFrame>> _hydrate(dynamic frames) async => [
  for (final entry in StationReplayFrames.describe(
    frames as List<StationHistoryFrame>,
  ))
    await entry.loadAsync(),
];

const String _preferenceKey = 'unified_eew_history_recorder_test';

UnifiedQuakeData _eewEvent(String eventId, {int reportNum = 1}) {
  final now = DateTime.now().toUtc();
  return UnifiedQuakeData(
    source: 'jmaEew',
    origin: 1,
    eventId: eventId,
    isEew: true,
    timeZone: 0,
    titleText: '紧急地震速报',
    reportNumText: '第$reportNum报',
    useShindo: true,
    maxIntensity: '5-',
    className: 'orange',
    hypocenter: '测试区域',
    originTime: now.subtract(const Duration(minutes: 1)),
    reportTime: now,
    magnitude: 5,
    depth: 10,
    depthText: '深度: 10km',
    lat: 30,
    lng: 120,
  );
}

Map<String, dynamic> _frameMap(
  String kind,
  DateTime receivedAt, {
  Map<String, dynamic>? detection,
}) => {
  'receivedAt': receivedAt.toUtc().toIso8601String(),
  'snapshot': {
    'kind': kind,
    'stations': [
      {'id': 's1', 'level': 2},
    ],
    if (detection != null) 'detection': detection,
  },
  'originalJson': {'raw': kind},
};

const _detection = {
  'stage': 'detected',
  'weakCount': 1,
  'detectedCount': 2,
  'strongCount': 0,
  'maxShindo': 3,
  'gridCells': <String, dynamic>{},
  'detectedStations': <Map<String, dynamic>>[
    {
      'code': 's1',
      'prefecture': '奈良',
      'detectReason': 'auto',
      'level': 2,
      'jmaShindo': 2,
      'detectState': 1,
    },
  ],
};

Future<
  (
    Directory,
    EewHistoryStore,
    BackgroundStationHistoryRecorder,
    List<List<Map<String, dynamic>>> ended,
  )
>
_recorderFixture(SharedPreferences prefs, DateTime Function()? clock) async {
  final temp = await Directory.systemTemp.createTemp('rq-recorder-test');
  final storage = DirectoryHistoryStorage('${temp.path}/replay_history/v3');
  final store = EewHistoryStore(
    preferenceKey: _preferenceKey,
    storage: storage,
  );
  final ended = <List<Map<String, dynamic>>>[];
  final recorder = BackgroundStationHistoryRecorder(
    preferenceKey: _preferenceKey,
    onRecordingEnded: ended.add,
    store: store,
    clock: clock,
  );
  return (temp, store, recorder, ended);
}

Future<Directory> _deleteLater(Directory temp) async {
  addTearDown(() async {
    if (await temp.exists()) {
      await temp.delete(recursive: true);
    }
  });
  return temp;
}

class _OneSaveFailure extends EewHistoryStore {
  _OneSaveFailure(DirectoryHistoryStorage storage)
    : super(preferenceKey: _preferenceKey, storage: storage);

  final firstFailure = Completer<void>();
  final recovered = Completer<void>();

  @override
  Future<void> save(SharedPreferences prefs, List<EewEventGroup> groups) async {
    if (!firstFailure.isCompleted) {
      firstFailure.complete();
      throw StateError('fixture disk failure');
    }
    await super.save(prefs, groups);
    if (!recovered.isCompleted) recovered.complete();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('known save failure releases managed and NIED prepared writers until retry succeeds', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final event = _eewEvent('recover-managed-writer');
    final now = event.reportTime!.toUtc();
    final temp = await _deleteLater(
      await Directory.systemTemp.createTemp('rq-managed-failure'),
    );
    final store = _OneSaveFailure(DirectoryHistoryStorage('${temp.path}/v3'));
    final recorder = BackgroundStationHistoryRecorder(
      preferenceKey: _preferenceKey,
      onRecordingEnded: (_) {},
      store: store,
      clock: () => now,
    );
    await recorder.setRecording(
      true,
      groups: [
        {
          'recordKey': EewHistoryStore.recordKeyFor(
            _preferenceKey,
            event.source,
            event.eventId,
          ),
          'firstArrivedAt': now.toIso8601String(),
          'latest': event.toMap(),
        },
      ],
      preferences: prefs,
    );
    await store.firstFailure.future.timeout(const Duration(seconds: 8));
    await Future<void>.delayed(Duration.zero);
    final managed = StationHistoryFrame.fromMap(_frameMap('kma', now));
    final nied = StationHistoryFrame.fromMap(
      _frameMap('nied', now, detection: _detection),
    );
    await expectLater(
      recorder.acceptManagedFrame(managed, 'kma'),
      throwsStateError,
    );
    expect(await recorder.acceptPreparedNiedFrame(nied), isFalse);
    // The background owner retries the stored observation without UI recording.
    await store.recovered.future.timeout(const Duration(seconds: 8));
    await Future<void>.delayed(Duration.zero);
    expect(
      await recorder.acceptManagedFrame(managed, 'kma'),
      ManagedArchiveResult.accepted,
    );
    expect(await recorder.acceptPreparedNiedFrame(nied), isTrue);
    await recorder.setRecording(false, preferences: prefs);
  });

  test('managed source records once and only matches an exact display frame', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final event = _eewEvent('rec-managed');
    final time = event.reportTime!.toUtc();
    final (temp, store, recorder, ended) = await _recorderFixture(
      prefs,
      () => time,
    );
    await _deleteLater(temp);
    final key = EewHistoryStore.recordKeyFor(
      _preferenceKey,
      event.source,
      event.eventId,
    );
    final prepared = <StationHistoryFrame>[];
    for (final kind in BackgroundStationHistoryRecorder.managedKinds) {
      final stationKey = kind == 'lpgm' ? 'topStations' : 'stations';
      final sourceTime = time.subtract(const Duration(milliseconds: 75));
      final display = {
        'kind': kind,
        'dataTime': sourceTime.toIso8601String(),
        stationKey: [
          {'id': 1, 'level': 3},
        ],
      };
      final frame = StationHistoryFrame(
        receivedAt: time,
        snapshot: {
          ...display,
          stationKey: [
            {'id': 1, 'level': 3, 'ownerField': 'retained'},
          ],
          if (kind == 'palert')
            'detectionGrid': [
              {'lat': 23.5, 'level': 3},
            ],
        },
        originalJson: {'raw': kind},
      );
      expect(StationHistoryCapture.matchesDisplayFrame(frame, display), isTrue);
      expect(
        StationHistoryCapture.matchesDisplayFrame(frame, {
          ...display,
          stationKey: [
            {'id': 1, 'level': 4},
          ],
        }),
        isFalse,
      );
      expect(
        StationHistoryCapture.matchesDisplayFrame(frame, {
          ...display,
          'dataTime': time.toIso8601String(),
        }),
        isFalse,
      );
      expect(
        await recorder.acceptManagedFrame(frame, kind),
        ManagedArchiveResult.noWindow,
      );
      prepared.add(frame);
    }
    await recorder.setRecording(
      true,
      groups: [
        {
          'recordKey': key,
          'firstArrivedAt': time.toIso8601String(),
          'latest': event.toMap(),
        },
      ],
      preferences: prefs,
    );
    expect(
      await recorder.acceptManagedFrame(null, 'palert', displayOnly: true),
      ManagedArchiveResult.displayOnly,
    );
    await expectLater(recorder.acceptManagedFrame(null, 'kma'), throwsStateError);
    await expectLater(
      recorder.acceptManagedFrame(
        prepared.firstWhere((frame) => frame.kind != 'cwa'),
        'cwa',
      ),
      throwsStateError,
    );
    for (final frame in prepared) {
      expect(
        await recorder.acceptManagedFrame(frame, frame.kind),
        ManagedArchiveResult.accepted,
      );
      // Retries to the shared sink must not duplicate a committed archive key.
      expect(
        await recorder.acceptManagedFrame(frame, frame.kind),
        ManagedArchiveResult.accepted,
      );
    }
    await recorder.setRecording(false, preferences: prefs);
    expect(ended.single.single['frameKeys'], hasLength(StationHistoryFrame.kinds.length));
    final restored = await store.restoreForStartup(prefs, lazyReports: true);
    final hydrated = await store.loadStationFrames(restored.single);
    final frames = await _hydrate(hydrated.stationFrames);
    expect(
      frames.map((f) => f.toMap()),
      unorderedEquals(prepared.map((f) => f.toMap())),
    );
  });

  test(
    'background missing-index compatibility is opt-in and keeps old refs',
    () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final oldEvent = _eewEvent('missing-ref');
      final newEvent = _eewEvent('fresh-ref');
      final time = newEvent.reportTime!.toUtc();
      String keyOf(UnifiedQuakeData event) => EewHistoryStore.recordKeyFor(
        _preferenceKey,
        event.source,
        event.eventId,
      );
      Map<String, dynamic> seed(UnifiedQuakeData event) => {
        'recordKey': keyOf(event),
        'firstArrivedAt': time.toIso8601String(),
        'latest': event.toMap(),
      };
      final oldKey = keyOf(oldEvent), newKey = keyOf(newEvent);
      for (final scenario in ['strict', 'new', 'activeMissing']) {
        final temp = await Directory.systemTemp.createTemp('rq-missing-index');
        await _deleteLater(temp);
        final files = DirectoryHistoryStorage('${temp.path}/v3');
        final store = EewHistoryStore(
          preferenceKey: _preferenceKey,
          storage: files,
        );
        final ended = <List<Map<String, dynamic>>>[];
        final recorder = BackgroundStationHistoryRecorder(
          preferenceKey: _preferenceKey,
          onRecordingEnded: ended.add,
          store: store,
          clock: () => time,
          preserveMissingIndexedRecords: scenario != 'strict',
        );
        await files.write(store.indexKey, [oldKey]);
        final start = recorder.setRecording(
          true,
          groups: [
            seed(newEvent),
            if (scenario == 'activeMissing') seed(oldEvent),
          ],
          preferences: prefs,
        );
        if (scenario == 'strict') {
          await expectLater(start, throwsFormatException);
          await expectLater(
            recorder.setRecording(false, preferences: prefs),
            throwsFormatException,
          );
          expect(await files.read(store.indexKey), [oldKey]);
        } else {
          await start;
          final raw = StationHistoryFrame.fromMap(
            _frameMap('nied', time, detection: _detection),
          );
          expect(
            await recorder.acceptPreparedNiedFrame(raw),
            scenario == 'new',
          );
          await recorder.setRecording(false, preferences: prefs);
          expect(await files.read(store.indexKey), [oldKey, newKey]);
          expect(
            ended.single.single['frameKeys'],
            scenario == 'new' ? hasLength(1) : isEmpty,
          );
          final reader = EewHistoryStore(
            preferenceKey: _preferenceKey,
            storage: files,
          );
          if (scenario == 'new') {
            final restored = await reader.restoreForStartup(
              prefs,
              lazyReports: true,
              migrateLegacy: false,
              preserveMissingIndexedRecords: true,
            );
            final loaded = await reader.loadStationFrames(restored.single);
            expect(
              (await _hydrate(loaded.stationFrames)).single.toMap(),
              raw.toMap(),
            );
          }
        }
        expect(await files.read(oldKey), isNull);
        await files.close();
      }
    },
  );

  test('recorder persists forwarded UI frames, dedups and finalizes', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final (temp, _, recorder, ended) = await _recorderFixture(prefs, null);
    await _deleteLater(temp);

    final event = _eewEvent('rec-e2e');
    final seedKey = EewHistoryStore.recordKeyFor(
      _preferenceKey,
      event.source,
      event.eventId,
    );
    await recorder.setRecording(
      true,
      groups: [
        {
          'recordKey': seedKey,
          'firstArrivedAt': DateTime.now().toUtc().toIso8601String(),
          'latest': event.toMap(),
        },
      ],
      enabledKinds: ['nied'],
      preferences: prefs,
    );

    final base = DateTime.now().toUtc();
    await recorder.acceptUiFrame(
      _frameMap('nied', base, detection: _detection),
    );
    await recorder.acceptUiFrame(
      _frameMap('nied', base.add(const Duration(seconds: 1))),
    );
    // 重复帧必须去重。
    await recorder.acceptUiFrame(_frameMap('nied', base));
    await recorder.setRecording(false, preferences: prefs);

    expect(ended, hasLength(1));
    expect(ended.single, hasLength(1));
    final frameKeys = (ended.single.single['frameKeys'] as List).cast<String>();
    expect(frameKeys, hasLength(2));
    expect(ended.single.single['key'], seedKey);

    // UI isolate 侧（同一磁盘目录）必须能完整恢复。
    final uiStore = EewHistoryStore(
      preferenceKey: _preferenceKey,
      storage: DirectoryHistoryStorage('${temp.path}/replay_history/v3'),
    );
    final restored = await uiStore.restoreForStartup(
      prefs,
      lazyReports: true,
      migrateLegacy: false,
    );
    expect(restored, hasLength(1));
    expect(uiStore.recordKey(restored.single), seedKey);
    expect(
      restored.single.storedStations!.frameKeys.toSet(),
      frameKeys.toSet(),
    );

    final hydrated = await uiStore.loadStationFrames(restored.single);
    final frames = await _hydrate(hydrated.stationFrames);
    expect(frames, hasLength(2));
    expect(
      frames.map((frame) => (frame as dynamic).kind),
      everyElement('nied'),
    );
    expect(
      frames.map((frame) => (frame as dynamic).snapshot['detection']?['stage']),
      contains('detected'),
    );
    expect(
      frames.map(
        (frame) => ((frame as dynamic).originalJson?['raw'] as String?) ?? '',
      ),
      everyElement('nied'),
    );
  });

  test(
    'prepared NIED recording writes once without UI or lossy fallback',
    () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final event = _eewEvent('rec-native-prepared');
      var now = event.reportTime!.toUtc();
      final (temp, store, recorder, ended) = await _recorderFixture(
        prefs,
        () => now,
      );
      await _deleteLater(temp);
      final frame = StationHistoryFrame.fromMap(
        _frameMap('nied', now, detection: _detection),
      );
      expect(await recorder.acceptPreparedNiedFrame(frame), isFalse);
      await recorder.setRecording(
        true,
        groups: [
          {
            'recordKey': EewHistoryStore.recordKeyFor(
              _preferenceKey,
              event.source,
              event.eventId,
            ),
            'firstArrivedAt': now.toIso8601String(),
            'latest': event.toMap(),
          },
        ],
        enabledKinds: ['nied'],
        preferences: prefs,
      );
      expect(
        await recorder.acceptPreparedNiedFrame(
          StationHistoryFrame.fromMap(_frameMap('nied', now)),
        ),
        isFalse,
      );
      expect(await recorder.acceptPreparedNiedFrame(frame), isTrue);
      expect(await recorder.acceptPreparedNiedFrame(frame), isTrue);
      now = now.add(const Duration(seconds: 1));
      recorder.observeStationPayload({'kind': 'nied', 'stations': <Object>[]});
      await recorder.setRecording(false, preferences: prefs);
      expect(ended.single.single['frameKeys'] as List, hasLength(1));
      final restored = await store.restoreForStartup(
        prefs,
        lazyReports: true,
        migrateLegacy: false,
      );
      final hydrated = await store.loadStationFrames(restored.single);
      final frames = await _hydrate(hydrated.stationFrames);
      expect(frames.single.snapshot, equals(frame.snapshot));
      expect(frames.single.originalJson, equals(frame.originalJson));
      expect(frames.single.receivedAt, frame.receivedAt);
    },
  );

  test(
    'background payloads take over once UI forwarding goes silent',
    () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      var now = DateTime.utc(2026, 1, 1, 12);
      final (temp, _, recorder, ended) = await _recorderFixture(
        prefs,
        () => now,
      );
      await _deleteLater(temp);

      final event = _eewEvent('rec-fallback');
      await recorder.setRecording(
        true,
        groups: [
          {
            'recordKey': EewHistoryStore.recordKeyFor(
              _preferenceKey,
              event.source,
              event.eventId,
            ),
            'firstArrivedAt': now.toIso8601String(),
            'latest': event.toMap(),
          },
        ],
        enabledKinds: ['nied', 'kma'],
        preferences: prefs,
      );

      await recorder.acceptUiFrame(_frameMap('nied', now));
      // UI 帧仍然新鲜：后台 payload 不应重复写入。
      now = now.add(const Duration(seconds: 1));
      recorder.observeStationPayload({
        'kind': 'nied',
        'stations': <Map<String, dynamic>>[],
      });
      // UI 引擎死亡 4 秒后，后台 payload 兜底录制。
      now = now.add(const Duration(seconds: 6));
      recorder.observeStationPayload({
        'kind': 'nied',
        'stations': <Map<String, dynamic>>[
          {'id': 'fallback', 'level': 3},
        ],
        'originalJson': {'raw': 'fallback'},
      });
      now = now.add(const Duration(seconds: 1));
      recorder.observeStationPayload({
        'kind': 'kma',
        'stations': <Map<String, dynamic>>[
          {'id': 'kma1', 'level': 1},
        ],
      });
      // 未启用的 kind 不应落盘。
      recorder.observeStationPayload({
        'kind': 'snet',
        'stations': <Map<String, dynamic>>[],
      });

      await recorder.setRecording(false, preferences: prefs);
      expect(ended, hasLength(1));
      final records = {
        for (final record in ended.single)
          record['key'] as String: (record['frameKeys'] as List).cast<String>(),
      };
      expect(records, hasLength(1));
      expect(records.values.single, hasLength(3));

      final uiStore = EewHistoryStore(
        preferenceKey: _preferenceKey,
        storage: DirectoryHistoryStorage('${temp.path}/replay_history/v3'),
      );
      final restored = await uiStore.restoreForStartup(
        prefs,
        lazyReports: true,
        migrateLegacy: false,
      );
      final hydrated = await uiStore.loadStationFrames(restored.single);
      final frames = await _hydrate(hydrated.stationFrames);
      final kinds = frames.map((frame) => (frame as dynamic).kind).toSet();
      expect(kinds, {'nied', 'kma'});
      final fallback = frames.firstWhere(
        (frame) => ((frame as dynamic).snapshot['stations'] as List).any(
          (station) => station is Map && station['id'] == 'fallback',
        ),
      );
      expect((fallback as dynamic).originalJson?['raw'], 'fallback');
    },
  );

  test('UI adopt plus save keeps background frames on disk', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final (temp, _, recorder, ended) = await _recorderFixture(prefs, null);
    await _deleteLater(temp);

    final event = _eewEvent('rec-reconcile');
    final recordKey = EewHistoryStore.recordKeyFor(
      _preferenceKey,
      event.source,
      event.eventId,
    );
    await recorder.setRecording(
      true,
      groups: [
        {
          'recordKey': recordKey,
          'firstArrivedAt': DateTime.now().toUtc().toIso8601String(),
          'latest': event.toMap(),
        },
      ],
      enabledKinds: ['nied'],
      preferences: prefs,
    );
    final base = DateTime.now().toUtc();
    await recorder.acceptUiFrame(_frameMap('nied', base));
    await recorder.acceptUiFrame(
      _frameMap('nied', base.add(const Duration(seconds: 1))),
    );
    await recorder.setRecording(false, preferences: prefs);
    final backgroundKeys = (ended.single.single['frameKeys'] as List)
        .cast<String>();

    // UI 侧恢复 + 对账合并 + 本地持久化，之后磁盘不得丢失后台帧。
    final uiStore = EewHistoryStore(
      preferenceKey: _preferenceKey,
      storage: DirectoryHistoryStorage('${temp.path}/replay_history/v3'),
    );
    final groups = await uiStore.restoreForStartup(
      prefs,
      lazyReports: true,
      migrateLegacy: false,
    );
    expect(groups, hasLength(1));
    final index = groups.indexWhere(
      (group) => uiStore.recordKey(group) == recordKey,
    );
    final adopted = uiStore.adoptStoredFrameKeys(
      recordKey,
      groups[index],
      backgroundKeys,
    );
    await uiStore.save(prefs, [adopted]);

    final verifyStore = EewHistoryStore(
      preferenceKey: _preferenceKey,
      storage: DirectoryHistoryStorage('${temp.path}/replay_history/v3'),
    );
    final reRestored = await verifyStore.restoreForStartup(
      prefs,
      lazyReports: true,
      migrateLegacy: false,
    );
    expect(reRestored, hasLength(1));
    final refs = reRestored.single.storedStations!;
    expect(refs.frameKeys.toSet(), containsAll(backgroundKeys));
    expect(refs.frameKeys.toSet(), backgroundKeys.toSet());
    final hydrated = await verifyStore.loadStationFrames(reRestored.single);
    expect(await _hydrate(hydrated.stationFrames), hasLength(2));

    // 未知记录可从磁盘恢复。
    final diskRecord = await uiStore.restoreRecordFromDisk(recordKey);
    expect(diskRecord, isNotNull);
    expect(
      diskRecord!.storedStations!.frameKeys.toSet(),
      refs.frameKeys.toSet(),
    );
  });

  test('a second recording window extends the same record', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final (temp, _, recorder, ended) = await _recorderFixture(prefs, null);
    await _deleteLater(temp);

    final event = _eewEvent('rec-window');
    final seed = {
      'recordKey': EewHistoryStore.recordKeyFor(
        _preferenceKey,
        event.source,
        event.eventId,
      ),
      'firstArrivedAt': DateTime.now().toUtc().toIso8601String(),
      'latest': event.toMap(),
    };
    await recorder.setRecording(true, groups: [seed], preferences: prefs);
    final base = DateTime.now().toUtc();
    await recorder.acceptUiFrame(_frameMap('nied', base));
    await recorder.setRecording(false, preferences: prefs);
    await recorder.setRecording(true, groups: [seed], preferences: prefs);
    await recorder.acceptUiFrame(
      _frameMap('nied', base.add(const Duration(seconds: 2))),
    );
    await recorder.setRecording(false, preferences: prefs);

    expect(ended, hasLength(2));
    final uiStore = EewHistoryStore(
      preferenceKey: _preferenceKey,
      storage: DirectoryHistoryStorage('${temp.path}/replay_history/v3'),
    );
    final restored = await uiStore.restoreForStartup(
      prefs,
      lazyReports: true,
      migrateLegacy: false,
    );
    expect(restored, hasLength(1));
    final hydrated = await uiStore.loadStationFrames(restored.single);
    expect(await _hydrate(hydrated.stationFrames), hasLength(2));
  });
}
