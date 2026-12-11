import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/core/utils/quake_time.dart';
import 'package:flutterrhythmquake/core/utils/topojson_loader.dart';
import 'package:flutterrhythmquake/models/quake_message.dart';
import 'package:flutterrhythmquake/models/unified_quake_data.dart';
import 'package:flutterrhythmquake/providers/map_state_provider.dart';
import 'package:flutterrhythmquake/providers/quake_provider.dart';
import 'package:flutterrhythmquake/services/quake_event_adapter.dart';
import 'package:flutterrhythmquake/services/sources/nowquake_cenc_intensity_service.dart';
import 'package:flutterrhythmquake/models/cenc_ir_data.dart';
import 'package:flutterrhythmquake/services/native_camera_focus.dart';
import 'package:flutterrhythmquake/services/sources/usgs_eqlist_service.dart';
import 'package:flutterrhythmquake/widgets/map/cenc_ir_focus.dart';
import 'package:flutterrhythmquake/widgets/map/eew_information_focus.dart';
import 'package:flutterrhythmquake/widgets/map/intensity_fill_layer.dart';
import 'package:flutterrhythmquake/widgets/map/nied_intensity_layer.dart';
import 'package:flutterrhythmquake/widgets/map/quake_map_view.dart';
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Feed original accepted snapshots to the real map independently of live
// expiry. Only the existing transient replay clock changes; raw bodies stay
// unchanged. The two historical reports are separate earthquakes.
class _MapReports extends QuakeProvider {
  _MapReports()
    : super(startCatalogServices: false, nativeUnifiedEvents: false);
  final reports = <UnifiedQuakeData>[];
  UnifiedQuakeData? focus;
  CencIrData? details;
  @override
  CencIrData? get cencIrData => details;
  @override
  CencIrData? get realtimeCencIrData => details;
  @override
  List<UnifiedQuakeData> get unifiedEvents => List.unmodifiable(reports);
  @override
  List<QuakeMessage> get unifiedMapEvents => [
    for (final e in reports) unifiedToQuakeMessageForTest(e),
  ];
  @override
  UnifiedQuakeData? get currentUnifiedEvent => reports.firstOrNull;
  @override
  void setMobileCameraInfoFocus(UnifiedQuakeData? event) {
    focus = event;
    super.setMobileCameraInfoFocus(event);
  }

  void show(UnifiedQuakeData event) {
    reports.add(event.copyWith(arrivedAt: DateTime.now()));
    notifyListeners();
  }

  void updateEew(UnifiedQuakeData event) {
    final index = reports.indexWhere(
      (item) => item.source == event.source && item.eventId == event.eventId,
    );
    expect(index, greaterThanOrEqualTo(0));
    reports[index] = event;
    notifyListeners();
  }
}

dynamic _original(String name) =>
    jsonDecode(File('test/fixtures/$name').readAsStringSync(encoding: utf8));

List<UnifiedQuakeData> _globalQuakeReports() =>
    (_original('global_quake/captured_report_only_20261018.json')['reports']
            as List)
        .cast<Map<String, dynamic>>()
        .map(UnifiedQuakeData.fromMap)
        .toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('raw bulletin types determine EEW information pairing and hold', () {
    final captures =
        _original('eew_identity_20261013/reports.original.json') as List;
    Map<String, dynamic> capture(String api, String source) =>
        captures.firstWhere(
              (row) => row['api'] == api && row['source'] == source,
            )['raw']
            as Map<String, dynamic>;
    final jma = QuakeEventAdapter.convertJian(
      'jma-eew',
      capture('jian', 'jma-eew'),
    )!;
    final sa = QuakeEventAdapter.convertJian('sa', capture('jian', 'sa'))!;
    final jian = _original('jian/all.json');
    for (final agency in ['cwa', 'kma']) {
      final eew = QuakeEventAdapter.convertJian(
        '$agency-eew',
        capture('jian', '$agency-eew'),
      )!;
      final info = QuakeEventAdapter.convertJian(
        agency,
        jian['source：$agency']['Data'],
      )!;
      expect(
        selectEewInformationFocus([eew, info], [1])?.hold.inMilliseconds,
        6500,
      );
      expect(selectEewInformationFocus([jma, info], [1]), isNull);
    }
    final p2p =
        _original('jma_camera_20261030/p2p_history.original.json') as List;
    for (final (type, seconds) in [
      ('ScalePrompt', 3),
      ('Destination', 3),
      ('DetailScale', 6.5),
    ]) {
      final raw = p2p.firstWhere((row) => row['issue']['type'] == type);
      final info = QuakeEventAdapter.convert('jmaEqlist', raw, 2)!;
      final calls = NativeCameraFocus.supported ? NativeCameraFocus.calls : 0;
      expect(
        selectEewInformationFocus([jma, info], [1])?.hold.inMilliseconds,
        seconds * 1000,
      );
      if (NativeCameraFocus.supported) {
        expect(NativeCameraFocus.calls, calls + 1);
      }
      expect(selectEewInformationFocus([sa, info], [1]), isNull);
    }
    final usgsRaw = _original(
      'usgs_shakemap/us6000u0xi.detail.original.geojson',
    );
    final usgs = QuakeEventAdapter.convert(
      'usgsEqlist',
      UsgsEqlistService().normalizeFeatureForUnifiedUi(usgsRaw)!,
      0,
    )!;
    expect(usgs.reviewType, 'reviewed');
    expect(
      selectEewInformationFocus([sa, usgs], [1])?.hold.inMilliseconds,
      6500,
    );
    final usgsAutomatic = QuakeEventAdapter.convert(
      'usgsEqlist',
      UsgsEqlistService().normalizeFeatureForUnifiedUi(
        _original('usgs_shakemap/ci41345415.detail.original.geojson'),
      )!,
      0,
    )!;
    expect(usgsAutomatic.reviewType, 'automatic');
    expect(
      selectEewInformationFocus([sa, usgsAutomatic], [1])?.hold.inMilliseconds,
      3000,
    );
    final detail = QuakeEventAdapter.convert(
      'jmaEqlist',
      p2p.firstWhere((row) => row['issue']['type'] == 'DetailScale'),
      2,
    )!;
    expect(
      selectEewInformationFocus([jma, usgsAutomatic, detail], [1, 2])?.index,
      2,
    );
    expect(
      selectEewInformationFocus([_globalQuakeReports().first, usgs], [1]),
      isNull,
    );
    final latest = _original(
      'cenc_history_20261014/wolfx.original.json',
    )['No1'];
    final cenc = QuakeEventAdapter.convert('cencEqlist', latest, 0)!;
    final cencAutomatic = QuakeEventAdapter.convert(
      'cencEqlist',
      _original('event_render_20261104/wolfx-cenc.original.json')['No1'],
      0,
    )!;
    expect(cencAutomatic.reviewType, 'automatic');
    for (final (wire, source) in [
      ('cenc_eew', 'ceaEew'),
      ('sc_eew', 'scEew'),
      ('cq_eew', 'cqEew'),
      ('fj_eew', 'fjEew'),
    ]) {
      final eew = QuakeEventAdapter.convert(
        source,
        capture('wolfx-http', wire),
        0,
      )!;
      expect(
        selectEewInformationFocus([eew, cenc], [1])?.hold.inMilliseconds,
        6500,
      );
      expect(
        selectEewInformationFocus(
          [eew, cencAutomatic],
          [1],
        )?.hold.inMilliseconds,
        3000,
      );
    }
  });
  testWidgets('EEW yields to visible information and returns after the hold', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'weather_alarm_local_only': false,
      'api_source_nied_monitor_enabled': false,
      'api_source_nied_lpgm_enabled': false,
      'api_source_kma_pews_enabled': false,
      'api_source_palert_enabled': false,
      'api_source_wolfx_seisjs_enabled': false,
      'api_source_snet_enabled': false,
      'trem_station_enabled': false,
    });
    final cache = Directory('tmp/eew_info_focus_20261029/widget-cache')
      ..createSync(recursive: true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => cache.absolute.path,
        );
    QuakeMapView.niedMonitorEnabledNotifier.value = false;
    QuakeMapView.niedLpgmEnabledNotifier.value = false;
    QuakeMapView.kmaPewsEnabledNotifier.value = false;
    QuakeMapView.pAlertEnabledNotifier.value = false;
    QuakeMapView.wolfxSeisJsEnabledNotifier.value = false;
    QuakeMapView.snetEnabledNotifier.value = false;
    QuakeMapView.tremStationEnabledNotifier.value = false;
    final raw = jsonDecode(
      File('test/fixtures/catalog_20260917/jian_all.json')
          .readAsStringSync(encoding: utf8),
    ) as Map;
    final eew = QuakeEventAdapter.convertJian(
      'jma-eew',
      Map<String, dynamic>.from(raw['source：jma-eew']['Data'] as Map),
    )!;
    final info = QuakeEventAdapter.convertJian(
      'jma',
      Map<String, dynamic>.from(raw['source：jma']['Data'] as Map),
    )!;
    final before = jsonEncode([eew.sourcePayload, info.sourcePayload]);
    final replayEew = eew.copyWith(
      replaySessionId: 'original-camera-regression',
      replayClockOffset: DateTime.now().toUtc().difference(
        QuakeTime.unifiedInstantUtc(eew),
      ),
    );
    tester.view.physicalSize = const Size(1584, 892);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final provider = _MapReports();
    await tester.runAsync(() => TopoJsonLoader.loadJpEew());
    final map = MapStateProvider();
    final controller = MapController();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 300));
      provider.dispose();
      map.dispose();
    });
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<QuakeProvider>.value(value: provider),
          ChangeNotifierProvider<MapStateProvider>.value(value: map),
        ],
        child: MaterialApp(
          home: Scaffold(body: QuakeMapView(mapController: controller)),
        ),
      ),
    );
    map.setController(controller, const TestVSync());
    await tester.pump(const Duration(milliseconds: 50));
    provider.show(replayEew);
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1400)),
    );
    await tester.pump();
    final context = tester.element(find.byType(QuakeMapView));
    expect(
      tester
          .widget<NiedIntensityLayer>(find.byType(NiedIntensityLayer))
          .informationFocusDotsOnly,
      false,
    );
    expect(
      map.isPointInEventViewport(
        LatLng(info.lat!, info.lng!),
        padding: cencIrViewportPadding(context)!,
      ),
      true,
    );
    final p2p =
        _original('jma_camera_20261030/p2p_history.original.json') as List;
    final observedRaw = p2p.firstWhere(
      (row) => row['issue']['type'] == 'DetailScale',
    );
    final observed = QuakeEventAdapter.convert('jmaEqlist', observedRaw, 2)!;
    final observedPayload = jsonEncode(observed.sourcePayload);
    provider.show(observed);
    await tester.pump();
    await tester.pump();
    // The NIED style follows the fill layer's post-frame geometry publication.
    await tester.pump();
    await tester.pump();
    expect(provider.focus?.isEew, false);
    expect(provider.focus?.eventId, observed.eventId);
    expect(
      tester
          .widget<NiedIntensityLayer>(find.byType(NiedIntensityLayer))
          .informationFocusDotsOnly,
      true,
    );
    expect(
      tester
          .widgetList<IntensityFillLayer>(find.byType(IntensityFillLayer))
          .where((layer) => layer.source == 'jp')
          .single
          .hypoLng,
      observed.lng,
    );
    await tester.pump(const Duration(milliseconds: 6400));
    expect(provider.focus?.eventId, observed.eventId);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    expect(provider.focus?.isEew, true);
    expect(
      tester
          .widget<NiedIntensityLayer>(find.byType(NiedIntensityLayer))
          .informationFocusDotsOnly,
      false,
    );
    expect(
      tester
          .widgetList<IntensityFillLayer>(find.byType(IntensityFillLayer))
          .where((layer) => layer.source == 'jp')
          .single
          .hypoLng,
      eew.lng,
    );
    final gq = _globalQuakeReports();
    provider.show(gq.first);
    await tester.pump();
    final beforeFocus = p2p.firstWhere(
      (row) => row['issue']['type'] == 'Destination',
    );
    final preliminary = QuakeEventAdapter.convert('jmaEqlist', beforeFocus, 2)!;
    provider.show(preliminary);
    await tester.pump();
    expect(provider.focus?.eventId, preliminary.eventId);
    for (final update in gq.skip(1)) {
      provider.updateEew(update);
      await tester.pump(const Duration(milliseconds: 150));
      expect(
        provider.focus?.eventId,
        preliminary.eventId,
        reason: update.reportNumText,
      );
    }
    await tester.pump(const Duration(milliseconds: 400));
    expect(provider.focus?.eventId, preliminary.eventId);
    await tester.pump(const Duration(milliseconds: 100));
    expect(provider.focus?.isEew, true);

    final detailRaw = p2p.firstWhere(
      (row) =>
          row['issue']['type'] == 'DetailScale' &&
          row['id'] != observedRaw['id'],
    );
    final detail = QuakeEventAdapter.convert('jmaEqlist', detailRaw, 2)!;
    provider.show(detail);
    await tester.pump();
    expect(provider.focus?.eventId, detail.eventId);
    final newEew = UnifiedQuakeData.fromMap(
      _original('eew_camera_20261101/gq_jan_mayen_report4.original.json'),
    );
    expect(newEew.eventId, isNot(gq.first.eventId));
    provider.show(newEew);
    await tester.pump();
    expect(provider.focus?.isEew, true);

    final irRaw = jsonDecode(
      File('test/fixtures/cenc_ir_mojiang_20260914170727.json')
          .readAsStringSync(encoding: utf8),
    ) as Map<String, dynamic>;
    final irData = CencIrData.fromNowQuakeJson(irRaw);
    final irEvent = NowQuakeCencIntensityService.unifiedInfoFromJson(irRaw)!;
    provider.details = irData;
    provider.show(irEvent);
    await tester.pump();
    await tester.pump();
    expect(provider.focus?.isEew, true);
    Future<void> expectCencCentered(String entry) async {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1400)),
      );
      await tester.pump(const Duration(milliseconds: 30));
      final size = tester.view.physicalSize;
      final padding =
          cencIrViewportPadding(context) ?? const EdgeInsets.all(50);
      final center = padding.deflateRect(Offset.zero & size).center;
      final pixel = controller.camera.latLngToScreenOffset(
        LatLng(irData.epiLat, irData.epiLon),
      );
      debugPrint(
        'CENC_ENTRY $entry size=$size errorPx=${(pixel - center).distance}',
      );
      expect((pixel - center).distance, lessThan(1), reason: entry);
    }

    expect(
      tester
          .widget<NiedIntensityLayer>(find.byType(NiedIntensityLayer))
          .informationFocusDotsOnly,
      false,
    );
    provider.reports.clear();
    provider.show(irEvent);
    await tester.pump();
    await tester.pump();
    await expectCencCentered('desktop information');

    map.selectHistoryEvent(provider.unifiedToQuakeMessageForTest(irEvent));
    await tester.pump();
    await tester.pump();
    await expectCencCentered('desktop history');
    expect(map.isHistoryEventSelected, true);
    map.clearSelectedHistoryEvent();

    tester.view.physicalSize = const Size(430, 900);
    await tester.pump();
    map.pauseAutoZoom();
    map.resumeAutoZoom();
    await tester.pump();
    await tester.pump();
    await expectCencCentered('phone information');
    expect(jsonEncode([eew.sourcePayload, info.sourcePayload]), before);
    expect(jsonEncode(observed.sourcePayload), observedPayload);
  }, timeout: const Timeout(Duration(seconds: 45)));
}
