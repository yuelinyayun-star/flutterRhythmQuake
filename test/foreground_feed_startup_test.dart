import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/models/unified_quake_data.dart';
import 'package:flutterrhythmquake/models/tsunami_message.dart';
import 'package:flutterrhythmquake/services/sources/foreground_feed_bindings.dart';
import 'package:flutterrhythmquake/services/sources/source_manager.dart';
import 'package:flutterrhythmquake/services/sources/wolfx_service.dart';

class FastWolfx extends WolfxService {
  int connections = 0;
  @override
  void connect() {
    connections++;
    send(1);
    send(2);
    send(3, cancel: true);
    emitTsunami(const TsunamiMessage(source: TsunamiSource.jma));
  }

  void send(
    int report, {
    bool cancel = false,
    String id = "fast",
    bool eew = true,
  }) {
    emitUnified(
      UnifiedQuakeData.fromMap({
        'eventId': id,
        'source': 'jmaEew',
        'origin': 1,
        'isEew': eew,
        'isCanceled': cancel,
        'reportNumText': '$report',
      }),
    );
  }

  @override
  void disconnect() {}
}

Future<void> drain() => Future<void>.delayed(Duration.zero);
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final manager = SourceManager();
  late FastWolfx feed;
  late ForegroundFeedBindings bindings;
  late List<String> seen;
  late int waves;
  late List<String> audible;
  void bind({bool ready = false, bool hosted = false}) =>
      bindings.bind(manager, hosted: hosted, ready: ready);
  void connect() =>
      manager.startAll(stagger: Duration.zero, useNativeStart: false);
  setUp(() {
    manager.reset();
    feed = FastWolfx();
    manager.registerSource(feed);
    seen = [];
    waves = 0;
    audible = [];
    bindings = ForegroundFeedBindings(
      sameEew: (a, b) => a.source == b.source && a.eventId == b.eventId,
      onEvent: (event, {required bool suppressEffects}) {
        final report = event.isCanceled ? 'cancel' : event.reportNumText;
        seen.add(report);
        if (!suppressEffects) audible.add(report);
      },
      onTsunami: (_) => waves++,
    );
  });
  tearDown(() {
    bindings.dispose();
    manager.reset();
    feed.dispose();
  });
  test('control: subscribing only after connect misses broadcast', () async {
    connect();
    await drain();
    bind(ready: true);
    await drain();
    expect(feed.connections, 1);
    expect(seen, isEmpty);
    expect(waves, 0);
    feed.send(4);
    await drain();
    expect(seen, ['4']);
  });
  test('slow history retains first, update and cancellation once', () async {
    final history = Completer<void>();
    bind();
    final ready = history.future.whenComplete(() => bind(ready: true));
    connect();
    await drain();
    expect(seen, isEmpty);
    expect(waves, 0);
    history.complete();
    await ready;
    await drain();
    expect(seen, ['1', '2', 'cancel']);
    expect(waves, 1);
    expect(audible, ['cancel']);
    bind(ready: true);
    feed.send(4);
    await drain();
    expect(seen, ['1', '2', 'cancel', '4']);
  });
  test('history recovery on error also resumes delivery', () async {
    bind();
    connect();
    final failed = Future<void>.error(StateError('history'))
        .whenComplete(() => bind(ready: true));
    await expectLater(failed, throwsStateError);
    await drain();
    expect(seen, ['1', '2', 'cancel']);
  });
  test('ready before source startup', () async {
    bind();
    bind(ready: true);
    connect();
    await drain();
    expect(seen, ['1', '2', 'cancel']);
    expect(waves, 1);
    expect(audible, seen);
  });
  test('disposal discards pending reports', () async {
    bind();
    connect();
    bindings.dispose();
    bind(ready: true);
    await drain();
    expect(seen, isEmpty);
    expect(waves, 0);
  });
  test('foreground hosting takes over before ready', () async {
    bind();
    connect();
    bind(ready: true, hosted: true);
    feed.send(4);
    await drain();
    expect(seen, isEmpty);
    expect(waves, 0);
  });
  test('already hosted does not subscribe to local broadcasts', () async {
    bind(hosted: true);
    connect();
    bind(ready: true, hosted: true);
    await drain();
    expect(seen, isEmpty);
    expect(waves, 0);
  });
  test('source replaced during startup drops old backlog', () async {
    bind();
    connect();
    manager.reset();
    final other = FastWolfx();
    manager.registerSource(other);
    bind(ready: true);
    other.send(7);
    await drain();
    expect(seen, ['7']);
    expect(waves, 0);
    other.dispose();
  });
  test('unrelated cancellation cannot silence a live EEW', () async {
    bind();
    feed.send(1);
    feed.send(2, id: 'other');
    feed.send(3, cancel: true);
    await drain();
    bind(ready: true);
    expect(audible, ['2', 'cancel']);
    expect(seen, ['1', '2', 'cancel']);
  });
  test('startup limit evicts ordinary information before EEW', () async {
    bind();
    feed.send(1);
    for (var i = 0; i < ForegroundFeedBindings.startupLimit; i++) {
      feed.send(i + 2, eew: false);
    }
    feed.send(999, cancel: true);
    await drain();
    bind(ready: true);
    expect(seen.length, ForegroundFeedBindings.startupLimit);
    expect(seen.first, '1');
    expect(seen.last, 'cancel');
    expect(audible, isNot(contains('1')));
  });
  test('stop and reconnect do not duplicate bindings', () async {
    bind();
    bind(ready: true);
    connect();
    await drain();
    manager.stopAll();
    connect();
    await drain();
    expect(seen, ['1', '2', 'cancel', '1', '2', 'cancel']);
    expect(waves, 2);
  });
  test('a cancellation survives later live traffic at the limit', () async {
    bind();
    feed.send(3, id: 'victim', cancel: true);
    for (var i = 0; i < ForegroundFeedBindings.startupLimit; i++) {
      feed.send(i + 10, id: 'other-$i');
    }
    await drain();
    bind(ready: true);
    expect(seen, hasLength(ForegroundFeedBindings.startupLimit));
    expect(seen.first, 'cancel');
    expect(audible.where((s) => s == 'cancel'), hasLength(1));
  });
  test('same-event flood cannot evict a separate first or tsunami', () async {
    bind();
    feed.send(1, id: 'only');
    feed.emitTsunami(const TsunamiMessage(source: TsunamiSource.jma));
    for (var i = 0; i < ForegroundFeedBindings.startupLimit; i++) {
      feed.send(i + 10, id: 'flood');
    }
    feed.send(200, cancel: true, id: 'flood');
    await drain();
    bind(ready: true);
    expect(waves, 1);
    expect(seen.first, '1');
    expect(seen.last, 'cancel');
    expect(audible, ['1', 'cancel']);
    expect(seen.length + waves, ForegroundFeedBindings.startupLimit);
  });
  test('removed service cannot crowd out current startup messages', () async {
    bind();
    for (var i = 0; i < ForegroundFeedBindings.startupLimit; i++) {
      feed.send(10 + i, id: 'old-$i', cancel: true);
    }
    await drain();
    manager.reset();
    final other = FastWolfx();
    manager.registerSource(other);
    bind();
    other.send(44, eew: false);
    await drain();
    bind(ready: true);
    expect(seen, ['44']);
    other.dispose();
  });
}
