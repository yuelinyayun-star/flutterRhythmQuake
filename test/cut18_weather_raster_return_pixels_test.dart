import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre/maplibre.dart' as ml;
import 'package:maplibre_native_ffi/maplibre_native_ffi.dart' as n;
import 'package:maplibre_native/src/style_controller.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';

void main(){
  test('fixed nationwide bounds: update outside then return; readback equals fresh next hour and not old hour',()async{
    final base=Directory('test/radar_fixtures');
    final a=File('${base.path}/prec_2026120920.png').readAsBytesSync(),b=File('${base.path}/prec_2026120921.png').readAsBytesSync();
    final http=HttpClient();addTearDown(()=>http.close(force:true));
    final hits=<String,int>{};
    final rt=n.RuntimeHandle.create();addTearDown(rt.release);
    await rt.setResourceProvider(n.ResourceProvider(callback:(r,h)async{
      void reply(n.ResourceResponse response){
        try { h.complete(response); } on n.MaplibreException catch(e) {
          if(e.status!=n.Status.invalidState) rethrow; // camera/tile cancelled
        }
      }
      try{final u=Uri.parse(r.resolvedUrl);if(u.host!='127.0.0.1')throw StateError('not local');
        final res=await (await http.getUrl(u)).close(),data=await res.fold(BytesBuilder(copy:false),(BytesBuilder b,List<int> c)=>b..add(c)); 
        final buf=data.takeBytes();
        if(buf.isEmpty){reply(n.ResourceResponse(status:n.ResourceResponseStatus.noContent));return;}
        hits.update(u.pathSegments[2],(v)=>v+1,ifAbsent:()=>1);reply(n.ResourceResponse(bytes:buf));
      }catch(e){reply(n.ResourceResponse(status:n.ResourceResponseStatus.error,errorMessage:'$e'));}
    }));
    final map=rt.createMap(n.MapOptions(initialExtent:n.LogicalExtent(width:96,height:96,scaleFactor:1)));await map.ready;addTearDown(map.release);
    final session=map.attachOffscreen(n.OffscreenDescriptor(logicalSize:n.LogicalSize(width:96,height:96)),const n.RenderSessionAttachOptions(driver:n.RenderDriverKind.coreWorker));await session.ready;addTearDown(session.release);
    await map.setStyleJson({'version':8,'sources':<String,dynamic>{},'layers':[{'id':'bg','type':'background','paint':{'background-color':'#000000'}}]});
    final st=StyleControllerNative(map);await st.load();final c=VectorBasemapGpuOverlayController(st);addTearDown(c.markDisposed);
    var seq=0;final ticker=Timer.periodic(const Duration(milliseconds:20),(_){session.drainFrameResults();session.demandFrame(n.FrameDemand(flags:n.FrameDemandFlag.force,token:++seq));});addTearDown(ticker.cancel);
    Future<void> move(double lat,double lon)=>map.updateCamera(n.CameraUpdate(mode:n.CameraUpdateMode.jump,camera:n.CameraOptions(center:n.LatLng(latitude:lat,longitude:lon),zoom:7)));
    const q=ml.LngLatQuad(topLeft:ml.Geographic(lon:73,lat:55),topRight:ml.Geographic(lon:136,lat:55),bottomLeft:ml.Geographic(lon:73,lat:18),bottomRight:ml.Geographic(lon:136,lat:18));
    Future<bool> put(Uint8List bytes)=>c.upsertImageBytesGroup(projectToTiles:true,groupId:'china',slot:VectorBasemapGpuLayerSlot.weatherRaster,bytes:bytes,coordinates:q,opacity:.60);
    Future<String> read(String key)async{
      for(var i=0;i<400 && ((hits[key]??0)==0 || !map.getSnapshot().fullyLoaded);i++){await Future<void>.delayed(const Duration(milliseconds:20));}
      expect(hits[key],greaterThan(0));await Future<void>.delayed(const Duration(milliseconds:120));
      final pixels=(await session.readTexture()).data;
      expect([for(var i=0;i<pixels.length;i+=4)if(pixels[i]!=0 || pixels[i+1]!=0 || pixels[i+2]!=0)i].length,greaterThan(0));
      return sha256.convert(pixels).toString();
    }
    String frameKey() {
      final rs=st.sources.whereType<ml.RasterSourceTiles>().single;
      return Uri.parse(rs.tiles.first).pathSegments[2];
    }
    await move(28.534373841004747,120.25875);expect(await put(a),true);
    final oldKey=frameKey(),before=await read(oldKey);
    await move(32,145);await Future<void>.delayed(const Duration(milliseconds:250));
    final sw=Stopwatch()..start();expect(await put(b),true);sw.stop();
    final newKey=frameKey();expect(newKey,isNot(oldKey));expect(hits.containsKey(newKey),false);
    await move(28.534373841004747,120.25875);final after=await read(newKey);expect(after,isNot(before));
    await c.removeGroup('china');expect(await put(b),true);final fresh=await read(frameKey());expect(after,fresh);
    print('RETURN_READBACK old=$before new=$after fresh21=$fresh updateOutsideMs=${sw.elapsedMilliseconds} key=$oldKey->$newKey hits=$hits');
    await c.removeGroup('china');
  },timeout:const Timeout(Duration(seconds:58)));
}
