import 'dart:convert';
import 'dart:io';
import 'dart:math' show max;
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:flutterrhythmquake/services/sources/nied_monitor.dart';
import 'package:flutterrhythmquake/services/sources/nied_source_station_frame.dart';
import 'package:flutterrhythmquake/services/sources/nied_realtime_pipeline.dart';
import 'package:flutterrhythmquake/services/sources/whews_station_service.dart';
import 'package:flutterrhythmquake/services/nied_display_frame.dart';
import 'package:flutterrhythmquake/widgets/map/nied_display_catalogue.dart';

void main(){
  TestWidgetsFlutterBinding.ensureInitialized();
  for(final source in ['whews','jian']){
    test('$source: prepared input, real observation, true clear edge, catalogue view and original archive',()async {
      final base=Platform.environment['RQ_MAIN_FIXTURES']??'test/fixtures';
      final metadata=jsonDecode(File('$base/whews_nied/stations.json').readAsStringSync()) as Map<String,dynamic>;
      final raw=jsonDecode(File('$base/whews_nied/observations.json').readAsStringSync()) as Map<String,dynamic>;
      final geo=File('assets/maps/japan_prefectures.geojson').readAsStringSync();
      final data=raw['Data'] as Map, sites=metadata['stations'] as List;
      final clock=DateTime.parse(data['timestamp'] as String);
      final ingress=clock.add(const Duration(milliseconds:382));
      // WHEWS uses the unchanged 1560-station recorded input. The JIAN
      // case is explicitly a three-row metadata contract/clear fixture, not a real JIAN capture.
      final n=source=='whews'?sites.length:3;
      final frame=WhewsStationFrame(kind:WhewsStationKind.nied,source:source,
        receivedAt:ingress,dataTime:clock,originalJson:{'metadata':metadata,'data':raw},
        coordinates:[for(final row in sites.take(n)) LatLng((row['latitude'] as num).toDouble(),(row['longitude'] as num).toDouble())],
        codes:source=='jian'?['J1','J2','J3']:const [],names:source=='jian'?['a','b','c']:const [],
        regions:source=='jian'?['A','B','C']:const [],stationTypes:source=='jian'?['S1','S2','S3']:const [],
        values:[for(final x in (data['shindo'] as List).take(n)) (x as num).toDouble()],
        pga:[for(final x in (data['pga'] as List).take(n)) (x as num).toDouble()],
        pgv:[for(final x in (data['pgv'] as List).take(n)) (x as num).toDouble()]);
      final owner=NiedRealtimePipeline(externalIngress:true,testMode:true,
        testPrefecturesJson:geo,yahooBridgeGeneration:100);
      final frames=<NiedPipelineFrame>[];
      owner.onFrame=frames.add;
      try{
        await owner.start(source:source,replay:const NiedReplayConfig.disabled(),sensitivity:2,estimate:false);
        await owner.acceptHostedArray(frame,recording:true);
        final got=frames.last;
        if (source == 'whews') {
          expect(got.motion, (frame.pga.reduce(max), frame.pgv.reduce(max), null));
        }
        expect(got.stationCount,n);expect(got.hostedReceipt,ingress);expect(got.dataTime,clock);
        expect(got.yahooArchive!.receivedAt,ingress.toUtc());
        expect(got.yahooArchive!.originalJson,frame.originalJson);
        final rows=HostedNiedRows(got.hostedRows!,n,catalogue:got.hostedCatalogue);
        final rqnd=NiedDisplayFrame.decode(got.yahooDisplay!.$1)!;
        final view=NiedDisplayCatalogue.fromOwnerBytes(got.hostedCatalogue!,rqnd).bind(rqnd,generation:100,
          acceptedFrameStampMicros:clock.microsecondsSinceEpoch,authoritativeLiveVisible:true)!;
        for(var i=0;i<n;i++) {
          expect(rows[i].coordinate,got.stations[i].coordinate);expect(rows[i].code,got.stations[i].code);
          expect(view.codeAt(i),rows[i].code);
          expect(rows[i].lastReceivedAt,ingress);
          expect(rows[i].pgaObservation?.pga,got.stations[i].pgaObservation?.pga);
          expect(rows[i].pgvObservation?.pgv,got.stations[i].pgvObservation?.pgv);
        }
        final end=ingress.add(const Duration(seconds:20));
        await owner.acceptHostedArray(WhewsStationFrame(kind:WhewsStationKind.nied,
          source:source,dataTime:clock,transitionAt:end,coordinates:const [],values:const []),recording:true);
        final clear=frames.last;
        expect(clear.motion, noNiedMotion);
        expect(clear.stationCount,0);expect(clear.hostedReceipt,isNull);expect(clear.hostedTransitionAt,end);
        expect(clear.yahooArchive!.receivedAt,end.toUtc());expect(clear.yahooArchive!.originalJson,isNull);
      } finally{owner.dispose();}
    });
  }
}
