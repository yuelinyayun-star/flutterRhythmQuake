import 'dart:isolate';

import '../models/quake_message.dart';
import '../models/source_status.dart';
import 'debug/map_drag_trace.dart';
import 'epicenter_region_service.dart';
import 'quake_event_adapter.dart';
import 'hosted_catalogue_trace.dart';
import 'sources/emsc_eqlist_service.dart';
import 'sources/eqlist/cenc_eqlist_service.dart';
import 'sources/eqlist/cwa_eqlist_service.dart';
import 'sources/eqlist/jma_eqlist_service.dart';
import 'sources/usgs_eqlist_service.dart';

// The Android hosted list writer owns the actual pollers. HTTP, EMSC socket,
// raw decoding, adapters, encoding, cache and native publication stay there.
// A new configuration gets *new* service instances: an old HTTP completion
// cannot dispatch through another generation's mutable singleton callbacks.
class HostedCataloguePollers {
  HostedCataloguePollers(this.events, this.publish);
  final SendPort events;
  final void Function(String, List<QuakeMessage>) publish;
  final usgs = UsgsEqlistService.hosted();
  final emsc = EmscEqlistService.hosted();
  final cwa = CwaEqlistService.hosted();
  final cenc = CencEqlistService.hosted();
  final jma = JmaEqlistService.hosted();
  bool _live = true;

  Future<void> start(Set<String> enabled) async {
    // The host has already loaded these native tables; each isolate needs
    // its own resolver binding to retain regional names (USGS/EMSC).
    await EpicenterRegionService.instance.load();
    if (!_live) return;
    void list(String key, List<QuakeMessage> rows) {
      if (!_live) return;
      try {
        publish(key, rows);
      } catch (e, st) {
        events.send(('error', '$key: $e\n$st'));
      }
    }
    void current(String source, Map<String, dynamic> data) {
      if (!_live) return;
      // Detach native-backed containers in the worker. No FFI owner crosses
      // an isolate, including CWA detail's nested towns.
      final event = QuakeEventAdapter.convert(
        source, plainCatalogueValue(data) as Map<String, dynamic>, 0);
      if (event != null) events.send(('current', event));
    }
    if (enabled.contains('usgs')) {
      usgs.onCurrentUpdated = (d) => current('usgsEqlist', d);
      usgs.onListUpdated = (r) => list('usgs', r);
      inHostedCatalogue(usgs.start);
    }
    if (enabled.contains('emsc')) {
      emsc.onCurrentUpdated = (d) => current('emsc', d);
      emsc.onStatusChanged = (connected) {
        if (_live) events.send(('status', connected ? SourceStatus.connected
            : emsc.isRunning ? SourceStatus.error : SourceStatus.disconnected));
      };
      emsc.onListUpdated = (r) => list('emsc', r);
      inHostedCatalogue(emsc.start);
    }
    if (enabled.contains('cwa')) {
      cwa.onCurrentUpdated = (d) => current('cwaEqlist', d);
      cwa.onListUpdated = (r) => list('cwa', r);
      inHostedCatalogue(cwa.start);
    }
    if (enabled.contains('cenc')) {
      cenc.onListUpdated = (r) => list('cenc', r);
      inHostedCatalogue(cenc.start);
    }
    if (enabled.contains('jma')) {
      jma.onListUpdated = (r) => list('jma', r);
      inHostedCatalogue(jma.start);
    }
    MapDragTrace.mark('RQ/sourceList.owner.started');
  }

  void stop() {
    _live = false;
    usgs.stop(); emsc.stop(); cwa.stop(); cenc.stop(); jma.stop();
  }
}

Object? plainCatalogueValue(Object? value) => switch (value) {
  Map m => <String, dynamic>{
    for (final e in m.entries) e.key as String: plainCatalogueValue(e.value)
  },
  List l => [for (final e in l) plainCatalogueValue(e)],
  _ => value,
};
