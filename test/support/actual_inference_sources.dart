import 'dart:convert';
import 'cut16_r7_inference_raw.dart';
import 'package:flutterrhythmquake/core/source_estimation/source_estimation_models.dart';
import 'package:flutterrhythmquake/services/sources/nied_monitor.dart';
import 'package:flutterrhythmquake/services/sources/nied_realtime_pipeline.dart';
import 'package:flutterrhythmquake/services/sources/nied_source_estimation_worker.dart';
import 'package:flutterrhythmquake/services/sources/palert_source_worker.dart';
import 'package:flutterrhythmquake/services/debug/station_archive_storage.dart';
import 'package:flutterrhythmquake/services/debug/station_replay_blocks.dart';

final r7Nied=<int,NiedSourceEstimationResult>{};
final r7Palert=<int,List<SeismicActiveEvent>>{};
final r7Receipt=<int,DateTime>{};
Future<void> r7Prepare() async {
 if(r7Nied.isNotEmpty && r7Palert.isNotEmpty)return;
 r7Nied.clear();r7Palert.clear();r7Receipt.clear();
 final n=NiedRealtimePipeline(testMode:true);
 NiedSourceEstimationResult? result;
 final errors=<Object>[];
 n.onEstimate=(v)=>result=v;n.onError=errors.add;
 try {
 await n.start(source:'lmoni',replay:const NiedReplayConfig.disabled(),sensitivity:2,estimate:true);
 for(var i=0;i<r7Gifs.length;i++){
 final t=DateTime.utc(2026,6,10,9,1,20+i);result=null;
 await n.injectGif(base64Decode(r7Gifs[i]),t,t);
 if(errors.isNotEmpty) throw StateError(errors.toString());
 if(result?.event?.estimate!=null)r7Nied[i]=result!;
 }
 } finally {n.dispose();}
 final archive=StationReplayFrames.decode({'format':StationReplayFrames.format,'blocks':[
 for(final v in r7Archives) StationReplayFrames.encodeBlock(StationArchiveStorage.decode(v),base64.decode(v.substring(StationArchiveStorage.prefix.length)))]});
 final reader=StationReplayReadCursor(), worker=PAlertSourceWorker();
 try{for(var i=0;i<archive.entries.length;i++) {
 final frame=await reader.loadAsync(archive.entries[i]);
 final out=await worker.processRecordedSnapshot(frame.snapshot,receivedAt:frame.receivedAt);
 if(out!=null && out.any((e)=>e.estimate!=null)){r7Palert[i]=out;r7Receipt[i]=frame.receivedAt;}
 }}finally{reader.dispose();archive.release();worker.dispose();}
 if(r7Palert.isEmpty || r7Nied.isEmpty)throw StateError('no genuine native output for selected archive');
}
