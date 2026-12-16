import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_native_ffi/maplibre_native_ffi.dart' as n;
import 'package:maplibre_native/src/style_controller.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';

void main(){
  test('C++ renders JMA pixels throughout a delayed frame handover, then releases old XYZ source',()async {
    final folder=Directory('test/radar_fixtures');
    final samples={for(final t in ['20261209133000','20261209133500'])t:File('${folder.path}/jma-$t-$t-6-56-25.png').readAsBytesSync()};
    var requests=0, newRequests=0, delivered=false;
    final blocked=Completer<void>();
    final runtime=n.RuntimeHandle.create();addTearDown(runtime.release);
    await runtime.setResourceProvider(n.ResourceProvider(callback:(request,handle)async{
      final u=Uri.parse(request.resolvedUrl);
      if(u.host!='offline.invalid' || u.pathSegments.length!=4 || !samples.containsKey(u.pathSegments[0]) || u.pathSegments.sublist(1).join('/')!='6/56/25'){
        handle.complete(n.ResourceResponse(status:n.ResourceResponseStatus.noContent));return;
      }
      final stamp=u.pathSegments[0];
      requests++;
      if(stamp=='20261209133500'){newRequests++;await blocked.future;delivered=true;}
      handle.complete(n.ResourceResponse(bytes:samples[stamp]!));
    }));
    final map=runtime.createMap(n.MapOptions(initialExtent:n.LogicalExtent(width:32,height:32,scaleFactor:1),eventMask:n.RuntimeEventFlag.all));
    await map.ready;addTearDown(map.release);
    await map.setStyleJson({'version':8,'sources':<String,dynamic>{},'layers':[{'id':'bg','type':'background','paint':{'background-color':'#000000'}}]});
    final worker=map.attachOffscreen(n.OffscreenDescriptor(logicalSize:n.LogicalSize(width:32,height:32)),const n.RenderSessionAttachOptions(driver:n.RenderDriverKind.coreWorker));
    await worker.ready;addTearDown(worker.release);var token=0;
    final style=StyleControllerNative(map);
    await style.load();final ctrl=VectorBasemapGpuOverlayController(style);addTearDown(ctrl.markDisposed);
    await map.updateCamera(n.CameraUpdate(mode:n.CameraUpdateMode.jump,camera:n.CameraOptions(center:n.LatLng(latitude:32.79651010951669,longitude:138.834228515625),zoom:5)));
    Future<bool> update(String stamp)=>ctrl.upsertRasterTilesGroup(groupId:'jma_radar_test',slot:VectorBasemapGpuLayerSlot.weatherRaster,tiles:['https://offline.invalid/$stamp/{z}/{x}/{y}'],minZoom:6,maxZoom:6,opacity:.58,hasTile:()=>delivered);
    Future<int> lit() async {
      bool rendered=false;
      for(int a=0;a<10 && !rendered;a++) {
        final t=++token;worker.demandFrame(n.FrameDemand(flags:n.FrameDemandFlag.force,token:t));
        for(int i=0;i<60;i++){
          await Future<void>.delayed(const Duration(milliseconds:10));
          final rs=worker.drainFrameResults().where((r)=>r.token==t).toList();
          if(rs.isEmpty)continue;
          rendered=rs.last.disposition==n.RenderResult.rendered;
          if(!rendered)print('native frame ${rs.last}');
          break;
        }
      }
      if(!rendered) throw StateError('offscreen demand timed out');
      final texture=await worker.readTexture();
      final p=texture.data;var count=0;for(var i=0;i<p.length;i+=4)if(p[i]+p[i+1]+p[i+2]>10)count++;
      return count;
    }
    expect(await update(samples.keys.first),true);
    var pixels=0;
    for(var i=0;i<50 && pixels==0;i++){pixels=await lit();await Future<void>.delayed(const Duration(milliseconds:15));}
    expect(requests,greaterThan(0));expect(pixels,greaterThan(0));
    expect(ctrl.hasProjectedWeatherRaster, isTrue,
        reason: 'A visible XYZ layer needs continuous projection even without a release callback');
    bool? received;unawaited(update(samples.keys.last).then((v)=>received=v));
    final retained=<int>[];for(var i=0;i<25 && (newRequests==0 || i<6);i++){retained.add(await lit());await Future<void>.delayed(const Duration(milliseconds:15));}
    expect(received,null);expect(newRequests,greaterThan(0));expect(retained,everyElement(greaterThan(0)));
    blocked.complete();
    for(var i=0;i<100 && received==null;i++){retained.add(await lit());await Future<void>.delayed(const Duration(milliseconds:25));}
    expect(received,true);for(int i=0;i<22;i++){retained.add(await lit());await Future<void>.delayed(const Duration(milliseconds:12));}
    print('THROUGH_RETIRE $retained');
    expect(retained,everyElement(greaterThan(0)));
    expect(style.layers.where((l)=>l.id.startsWith('rq_lyr_')).length,1);
    print('WINDOWS_NATIVE_FRAME_SWAP requests=$requests nextRequests=$newRequests retained=$retained');
    await ctrl.removeGroup('jma_radar_test');
    expect(ctrl.hasProjectedWeatherRaster, isFalse);
  },timeout:const Timeout(Duration(seconds:50)));
}
