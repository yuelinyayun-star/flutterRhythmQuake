import 'dart:async';
import 'debug/map_drag_trace.dart';

const _catalogueZone = #rhythmQuakeHostedCatalogue;
T inHostedCatalogue<T>(T Function() action) => runZoned(action,
    zoneValues: {_catalogueZone: true});
T measureCatalogueParse<T>(String source, T Function() parse) =>
    Zone.current[_catalogueZone] == true
        ? MapDragTrace.measure('RQ/sourceList.parse.worker.$source', parse)
        : parse();
