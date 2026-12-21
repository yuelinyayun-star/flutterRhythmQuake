// Phone screenshots of the redesigned UI, rendered with the app's real
// presentation code and fonts. Not part of the normal test run:
//
//   RQ_SCREENSHOTS=1 flutter test --update-goldens \
//       test/mobile/screenshots/mobile_screenshots_test.dart
//
// writes PNGs to docs/mobile-redesign/screenshots/. The map is a dark
// placeholder here (the real MapLibre map needs a device).
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/mobile/live/alert_view_data.dart';
import 'package:flutterrhythmquake/mobile/live/live_overlay.dart';
import 'package:flutterrhythmquake/mobile/reports/report_detail_page.dart';
import 'package:flutterrhythmquake/mobile/reports/reports_page.dart';
import 'package:flutterrhythmquake/mobile/reports/report_actions.dart';
import 'package:flutterrhythmquake/mobile/shell/alert_tab_linker.dart';
import 'package:flutterrhythmquake/mobile/shell/mobile_shell.dart';
import 'package:flutterrhythmquake/mobile/state/mobile_feed_scope.dart';
import 'package:flutterrhythmquake/models/eew_event_group.dart';
import 'package:flutterrhythmquake/models/jma_tsunami_list.dart';
import 'package:flutterrhythmquake/models/quake_message.dart';
import 'package:flutterrhythmquake/models/unified_quake_data.dart';
import 'package:flutterrhythmquake/providers/page_background_provider.dart';
import 'package:flutterrhythmquake/widgets/ui/app_page_background.dart';
import 'package:flutterrhythmquake/widgets/ui/station_dashboard.dart';
import 'package:flutterrhythmquake/widgets/ui/mobile_eew_card_presentation.dart';
import 'package:provider/provider.dart';

import '../support/fake_feed.dart';

const _out = '../../../docs/mobile-redesign/screenshots';
final _enabled = Platform.environment['RQ_SCREENSHOTS'] == '1';

Future<void> _loadFonts() async {
  Future<void> family(String name, List<Future<ByteData>> faces) async {
    final loader = FontLoader(name);
    for (final f in faces) {
      loader.addFont(f);
    }
    await loader.load();
  }

  ByteData file(String path) =>
      ByteData.sublistView(File(path).readAsBytesSync());
  final sdk = Platform.environment['FLUTTER_ROOT'] ?? '/opt/sdk/flutter';
  await family('MPLUSRounded1c', [
    rootBundle.load('assets/fonts/MPLUSRounded1c-Regular.ttf'),
    rootBundle.load('assets/fonts/MPLUSRounded1c-Medium.ttf'),
    rootBundle.load('assets/fonts/MPLUSRounded1c-Bold.ttf'),
  ]);
  // Simplified Chinese glyphs missing from M PLUS come from the system font,
  // as they would on a phone.
  const wqy = '/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc';
  if (File(wqy).existsSync()) {
    await family('CJKFallback', [Future.value(file(wqy))]);
  }
  await family('MaterialIcons', [
    Future.value(
      file('$sdk/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf'),
    ),
  ]);
}

// ---- scenario data -------------------------------------------------------

final _origin = DateTime(2026, 12, 21, 16, 10, 22);

UnifiedQuakeData _jmaWarning() => UnifiedQuakeData(
  source: 'jmaEew',
  origin: 1,
  eventId: '20261221161022',
  isEew: true,
  timeZone: 9,
  titleText: '日本气象厅紧急地震速报（警报）',
  reportNumText: '第8报',
  useShindo: true,
  maxIntensity: '6+',
  className: 'dark-red',
  hypocenter: '石川县能登地方',
  originTime: _origin,
  magnitude: 7.4,
  depth: 10,
  depthText: '10km',
  lat: 37.5,
  lng: 137.2,
  isWarn: true,
  warnArea: '石川县能登 富山县东部 新潟县上中越',
);

UnifiedQuakeData _scForecast() => UnifiedQuakeData(
  source: 'scEew',
  origin: 1,
  eventId: 'sc-202612211608',
  isEew: true,
  timeZone: 8,
  titleText: '四川地震局地震预警',
  reportNumText: '第3报',
  useShindo: false,
  maxIntensity: '6',
  className: 'orange',
  hypocenter: '四川甘孜州泸定县',
  originTime: DateTime(2026, 12, 21, 15, 8, 40),
  magnitude: 5.1,
  depth: 12,
  depthText: '12km',
  lat: 29.6,
  lng: 102.1,
);

UnifiedQuakeData _cwaForecast() => UnifiedQuakeData(
  source: 'cwaEew',
  origin: 1,
  eventId: 'cwa-1608',
  isEew: true,
  timeZone: 8,
  titleText: '台湾中央气象署地震预警',
  reportNumText: '第2报',
  useShindo: true,
  maxIntensity: '4',
  className: 'yellow',
  hypocenter: '花莲县近海',
  originTime: DateTime(2026, 12, 21, 15, 9, 2),
  magnitude: 5.6,
  depth: 20,
  depthText: '20km',
  lat: 23.9,
  lng: 121.7,
);

JmaTsunamiListGroup _majorTsunami() => JmaTsunamiListGroup.fromMap({
  'key': 'jma-202612211620',
  'grade': 'majorWarning',
  'pinned': true,
  'label': '大海啸警报',
  'caption': '日本气象厅',
  'className': 'purple',
  'reportTime': '2026-12-21T16:20:00+09:00',
  'headline': '能登半岛沿岸 大海啸警报',
  'regionCount': 7,
  'rows': [
    for (final (name, height, time) in const [
      ('石川县能登', '5m', '已到达'),
      ('石川县加贺', '3m', '16:22'),
      ('新潟县上中下越', '3m', '16:30'),
      ('佐渡', '3m', '16:31'),
      ('富山县', '3m', '16:40'),
    ])
      {
        'name': name,
        'height': height,
        'arrivalTime': time,
        'condition': '',
        'arrivalLabel': '',
      },
  ],
});

Map<String, List<QuakeMessage>> _catalog() => {
  'cencEqlist': [
    QuakeMessage(
      source: QuakeSourceType.cenc,
      eventId: 'CC20261221150840',
      location: '四川甘孜州泸定县',
      magnitude: 5.1,
      latitude: 29.6,
      longitude: 102.1,
      depth: 12,
      originTime: DateTime(2026, 12, 21, 15, 8, 40),
      maxIntensity: 6,
    ),
    QuakeMessage(
      source: QuakeSourceType.cenc,
      eventId: 'CC20261221081211',
      location: '新疆喀什地区伽师县',
      magnitude: 3.4,
      latitude: 39.9,
      longitude: 77.1,
      depth: 10,
      originTime: DateTime(2026, 12, 21, 8, 12, 11),
    ),
  ],
  'jmaEqlist': [
    QuakeMessage(
      source: QuakeSourceType.jma_fan,
      eventId: 'JMA20261221134502',
      location: '茨城县南部',
      magnitude: 4.3,
      latitude: 36.1,
      longitude: 140.0,
      depth: 50,
      originTime: DateTime(2026, 12, 21, 13, 45, 2),
      jmaShindo: '3',
    ),
  ],
  'usgsEqlist': [
    QuakeMessage(
      source: QuakeSourceType.usgs,
      eventId: 'us7000abcd',
      location: 'Tonga Islands',
      magnitude: 6.1,
      latitude: -20.1,
      longitude: -174.3,
      depth: 35,
      originTime: DateTime(2026, 12, 21, 2, 3, 51),
    ),
  ],
  'cwaEqlist': [
    QuakeMessage(
      source: QuakeSourceType.cwa,
      eventId: 'CWA-1150',
      location: '花莲县政府东南方 25.4 公里',
      magnitude: 4.8,
      latitude: 23.8,
      longitude: 121.8,
      depth: 18,
      originTime: DateTime(2026, 12, 21, 11, 50, 33),
      jmaShindo: '3',
    ),
  ],
};

// ---- harness ------------------------------------------------------------

/// Same as the app resolver, with a fixed location estimate and countdown.
AlertViewData _resolve(BuildContext context, MobileAlert alert) {
  if (alert case EewAlert(:final event)) {
    final local = switch (event.source) {
      'jmaEew' => (label: '本地预估震度', value: '5+', accent: 0xFFFF4F00),
      'cwaEew' => (label: '本地预估震度', value: '2', accent: 0xFF3FAFFF),
      _ => (label: '本地预估烈度', value: '4', accent: 0xFFF7E757),
    };
    final countdown = switch (event.source) {
      'jmaEew' => 18,
      'cwaEew' => 41,
      _ => 9,
    };
    final frame = MobileEewCardPresentation(event)
        .frame(local: local, sCountdown: countdown);
    String text(String key) => (frame[key] as String?) ?? '';
    return AlertViewData(
      level: alert.level,
      title: text('title'),
      place: text('place'),
      magnitude: text('magnitude').isEmpty
          ? text('parameters')
          : text('magnitude'),
      depth: text('depth'),
      maximumLabel: text('maximumLabel'),
      maximum: text('maximum'),
      accent: Color(frame['accent'] as int),
      localLabel: local.label,
      local: local.value,
      localAccent: Color(local.accent),
      time: text('time'),
      countdownSeconds: countdown,
    );
  }
  return resolveAppAlert(context, alert);
}

class _MapPlaceholder extends StatelessWidget {
  const _MapPlaceholder();
  @override
  Widget build(BuildContext context) =>
      CustomPaint(painter: _GridPainter(), child: const SizedBox.expand());
}

class _GridPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xFF0A1424), Color(0xFF050A14)],
        ).createShader(Offset.zero & size),
    );
    final line = Paint()
      ..color = const Color(0x1482B1FF)
      ..strokeWidth = 1;
    for (var x = 0.0; x < size.width; x += 48) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), line);
    }
    for (var y = 0.0; y < size.height; y += 48) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), line);
    }
    final land = Paint()..color = const Color(0xFF16233A);
    canvas.drawPath(
      Path()
        ..moveTo(size.width * .55, size.height * .18)
        ..quadraticBezierTo(
          size.width * .85,
          size.height * .35,
          size.width * .7,
          size.height * .62,
        )
        ..quadraticBezierTo(
          size.width * .45,
          size.height * .5,
          size.width * .55,
          size.height * .18,
        ),
      land,
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// Stand-in for the app's information carousel (built in main_screen from
/// live services), drawn with the same frame: black 45%, radius 10.
class _InfoPanelStandIn extends StatelessWidget {
  const _InfoPanelStandIn();

  @override
  Widget build(BuildContext context) {
    // The real carousel hides itself when it has nothing to show.
    if (context.select<ActiveAlertsModel, bool>((m) => m.isEmpty)) {
      return const SizedBox.shrink();
    }
    const head = TextStyle(
      fontSize: 13,
      fontWeight: FontWeight.w700,
      color: Colors.white,
    );
    const row = TextStyle(fontSize: 12, color: Colors.white70, height: 1.6);
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 8),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: .45),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.white12, width: .5),
      ),
      child: const Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('地震检出', style: head),
          SizedBox(height: 8),
          Text(
            '強い揺れを検出',
            style: TextStyle(fontSize: 12, color: Color(0xFFFF4545)),
          ),
          Text('石川县（5弱）', style: row),
          SizedBox(height: 6),
          Text(
            '揺れを検出',
            style: TextStyle(fontSize: 12, color: Color(0xFFFF8F00)),
          ),
          Text('富山县（3）\n新潟县（3）\n福井县（2）', style: row),
          Divider(color: Colors.white24, height: 14),
          Text(
            'NIED 检出  1 / 2   (示意)',
            style: TextStyle(fontSize: 10, color: Colors.white38),
          ),
        ],
      ),
    );
  }
}

Widget _phoneApp(FakeSource source, MobileShellController shell) {
  return ChangeNotifierProvider(
    create: (_) => PageBackgroundProvider(),
    child: _app(source, shell),
  );
}

Widget _app(FakeSource source, MobileShellController shell) {
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      brightness: Brightness.dark,
      fontFamily: 'MPLUSRounded1c',
      fontFamilyFallback: const ['CJKFallback'],
      scaffoldBackgroundColor: const Color(0xFF020208),
    ),
    home: Scaffold(
      body: MobileFeedScope(
        source: source,
        builder: (context) => AlertTabLinker(
          controller: shell,
          resolver: _resolve,
          preference: ValueNotifier(AlertAutoSwitch.warnings),
          child: MobileShell(
            controller: shell,
            reportsBadge: context.read<ReportFeedModel>().unread,
            live: Stack(
              children: [
                const _MapPlaceholder(),
                LiveOverlay(
                  stations: StationDashboard(
                    data: StationSummaryData(),
                    phoneMode: true,
                  ),
                  infoPanel: const _InfoPanelStandIn(),
                  onOpenSources: () {},
                  onRecenter: () {},
                  onOpenHistory: () {},
                  sourceRevision: ValueNotifier(0),
                  connectedSources: () => 12,
                  resolver: _resolve,
                ),
              ],
            ),
            reportsBuilder: (_) => ReportsPage(
              actions: MobileReportActions(
                showOnMap: (_, _) {},
                renderImage: (_, _) {},
              ),
            ),
            weather: const ColoredBox(color: Color(0xFF020208)),
            settingsBuilder: (_) => const ColoredBox(color: Color(0xFF020208)),
          ),
        ),
      ),
    ),
  );
}

/// The page background image loads and decodes asynchronously; let it finish
/// so screenshots match the device.
Future<void> _settle(WidgetTester tester) async {
  await tester.pumpAndSettle();
  await tester.runAsync(() async {
    await AppPageBackground.cachedBytes();
    await Future<void>.delayed(const Duration(milliseconds: 300));
  });
  await tester.pump();
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 300)),
  );
  await tester.pumpAndSettle();
}

void main() {
  setUpAll(() async {
    if (_enabled) await _loadFonts();
  });

  late FakeSource source;
  late MobileShellController shell;

  setUp(() {
    source = FakeSource()..catalogBySource = _catalog();
    shell = MobileShellController();
  });

  Future<void> shot(WidgetTester tester, String name) async {
    tester.view.physicalSize = const Size(1170, 2532); // 390 x 844 @3x
    tester.view.devicePixelRatio = 3;
    tester.view.padding = const FakeViewPadding(top: 141, bottom: 102);
    tester.view.viewPadding = const FakeViewPadding(top: 141, bottom: 102);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_phoneApp(source, shell));
    await _settle(tester);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('$_out/$name.png'),
    );
  }

  testWidgets('1 live calm', (t) => shot(t, '1_live_calm'), skip: !_enabled);

  testWidgets('2 live forecast, two events', (t) async {
    source.liveEvents = [_scForecast(), _cwaForecast()];
    await shot(t, '2_live_forecast_multi');
  }, skip: !_enabled);

  testWidgets('3 live warning (large quake, several EEWs)', (t) async {
    source.liveEvents = [_jmaWarning(), _scForecast()];
    await shot(t, '3_live_warning');
  }, skip: !_enabled);

  testWidgets('3b live warning, card pulled up', (t) async {
    source.liveEvents = [_jmaWarning(), _scForecast()];
    t.view.physicalSize = const Size(1170, 2532);
    t.view.devicePixelRatio = 3;
    t.view.padding = const FakeViewPadding(top: 141, bottom: 102);
    t.view.viewPadding = const FakeViewPadding(top: 141, bottom: 102);
    addTearDown(t.view.reset);
    await t.pumpWidget(_phoneApp(source, shell));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('alert-expand')).first);
    await t.pumpAndSettle();
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('$_out/3b_live_warning_details.png'),
    );
  }, skip: !_enabled);

  testWidgets('4 live tsunami warning', (t) async {
    source.jmaTsunami.value = [_majorTsunami()];
    await shot(t, '4_live_tsunami_warning');
  }, skip: !_enabled);

  testWidgets('5 reports list (information only, no alert)', (t) async {
    source.liveEvents = [];
    source.eewHistory = [
      EewEventGroup(
        eventId: 'cwa-1608',
        reports: [_cwaForecast()],
        firstArrivedAt: DateTime.now().subtract(const Duration(minutes: 20)),
      ),
    ];
    source.jmaTsunami.value = [
      JmaTsunamiListGroup.fromMap({
        ..._majorTsunami().toMap(),
        'key': 'jma-info',
        'grade': 'forecast',
        'pinned': false,
        'label': '海啸预报（若干海面变动）',
        'className': 'blue',
        'headline': '伊豆群岛 海啸预报',
        'regionCount': 2,
        'reportTime': '2026-12-21T14:02:00+09:00',
      }),
    ];
    shell.value = MobileTab.reports;
    await shot(t, '5_reports_list');
  }, skip: !_enabled);

  testWidgets('6 report detail', (t) async {
    t.view.physicalSize = const Size(1170, 2532);
    t.view.devicePixelRatio = 3;
    t.view.padding = const FakeViewPadding(top: 141, bottom: 102);
    addTearDown(t.view.reset);
    final report = CatalogReport(_catalog()['cencEqlist']!.first, 'cencEqlist');
    await t.pumpWidget(
      ChangeNotifierProvider(
        create: (_) => PageBackgroundProvider(),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(
            brightness: Brightness.dark,
            fontFamily: 'MPLUSRounded1c',
            fontFamilyFallback: const ['CJKFallback'],
          ),
          home: ReportDetailPage(
            report: report,
            actions: MobileReportActions(
              showOnMap: (_, _) {},
              renderImage: (_, _) {},
            ),
          ),
        ),
      ),
    );
    await _settle(t);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('$_out/6_report_detail.png'),
    );
  }, skip: !_enabled);

  testWidgets('7 forecast banner while reading reports', (t) async {
    shell.value = MobileTab.reports;
    t.view.physicalSize = const Size(1170, 2532);
    t.view.devicePixelRatio = 3;
    t.view.padding = const FakeViewPadding(top: 141, bottom: 102);
    addTearDown(t.view.reset);
    await t.pumpWidget(_phoneApp(source, shell));
    await t.pumpAndSettle();
    source.liveEvents = [_scForecast()];
    source.catalogBySource = {
      ..._catalog(),
      'cencEqlist': [
        QuakeMessage(
          source: QuakeSourceType.cenc,
          eventId: 'CC-new',
          location: '云南大理州漾濞县',
          magnitude: 4.2,
          latitude: 25.6,
          longitude: 99.9,
          depth: 8,
          originTime: DateTime(2026, 12, 21, 15, 30),
        ),
        ..._catalog()['cencEqlist']!,
      ],
    };
    source.tick();
    await _settle(t);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('$_out/7_banner_on_reports.png'),
    );
  }, skip: !_enabled);
}
