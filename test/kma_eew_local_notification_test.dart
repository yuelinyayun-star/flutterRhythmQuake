import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/providers/background_settings_provider.dart';
import 'package:flutterrhythmquake/services/android_eew_notification.dart';
import 'package:flutterrhythmquake/services/background_service.dart';
import 'package:flutterrhythmquake/services/location_service.dart';
import 'package:flutterrhythmquake/services/quake_event_adapter.dart';
import 'package:flutterrhythmquake/widgets/ui/mobile_eew_card_host.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'KMA notification and popup use one local estimate, never maximum',
    () async {
      final reports = jsonDecode(
        File('test/fixtures/eew_identity_20261013/reports.original.json')
            .readAsStringSync(),
      ) as List;
      final raw = Map<String, dynamic>.from(reports[27]['raw'] as Map);
      final event = QuakeEventAdapter.convertJian('kma-eew', raw)!;
      expect(raw['maxMMI'], 6);

      SharedPreferences.setMockInitialValues({});
      final settings = BackgroundSettingsProvider();
      addTearDown(settings.dispose);
      await settings.load(await SharedPreferences.getInstance());
      await settings.setEnabled(true);
      await settings.setEewMinIntensity(4);
      bool eligible(double intensity) => settings.matchesEewNotificationPolicy(
        source: event.source,
        localIntensity: intensity,
      );

      expect(LocationService().currentPosition, isNull);
      expect(mobileEewLocalIntensity(event), isNull);
      expect(backgroundLocalIntensityForEvent(event), double.negativeInfinity);
      expect(eligible(backgroundLocalIntensityForEvent(event)), isFalse);
      expect(
        AndroidEewNotification.frame(event, latitude: null, longitude: null),
        containsPair('local', '—'),
      );
      final numeric = event.copyWith(maxIntensity: '6.0');
      expect(
        backgroundLocalIntensityForEvent(numeric),
        double.negativeInfinity,
      );
      // Unrelated sources retain their existing behavior.
      expect(
        backgroundLocalIntensityForEvent(numeric.copyWith(source: 'sa')),
        6,
      );

      await settings.setEewNotificationMode(MobileEewNotificationMode.allEew);
      expect(eligible(backgroundLocalIntensityForEvent(event)), isTrue);
      await settings.setEewNotificationSources({'kmaEew'});
      await settings.setEewNotificationMode(
        MobileEewNotificationMode.selectedAgencies,
      );
      expect(eligible(backgroundLocalIntensityForEvent(event)), isTrue);
      await settings.setEewNotificationMode(
        MobileEewNotificationMode.localIntensity,
      );

      final lat = event.lat!, lng = event.lng!;
      LocationService().setCurrentLatLng(lat, lng);
      final intensity = mobileEewLocalIntensity(event)!;
      expect(backgroundLocalIntensityForEvent(event), intensity);
      expect(eligible(intensity), isTrue);
      expect(
        AndroidEewNotification.frame(event, latitude: lat, longitude: lng),
        containsPair('local', intensity.toStringAsFixed(0)),
      );
      expect(
        backgroundLocalIntensityForEvent(event.copyWith(lat: 0, lng: 0)),
        double.negativeInfinity,
      );
    },
  );
}
