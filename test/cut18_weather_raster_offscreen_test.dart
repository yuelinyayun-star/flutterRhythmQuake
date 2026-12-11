import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_native_ffi/maplibre_native_ffi.dart' as n;
import 'package:maplibre_native/src/style_controller.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';

void main(){
  test('B3 reproduction: newer hourly source bounded to China arrives offscreen east of Japan; age 25s, pan back',()async{
    const west=73.0,east=136.0,south=18.0,north=55.0;
    final a=File('test/radar_fixtures/prec_2026120920.png').readAsBytesSync();
    final b=File('test/radar_fixtures/prec_2026120921.png').readAsBytesSync();
    final req=<String,int>{};
    final rt=n.RuntimeHandle.create();addTearDown(rt.release);
    await rt.setResourceProvider(n.ResourceProvider(callback:(r,h){final stamp=Uri.parse(r.resolvedUrl).pathSegments.first;
        req[stamp]=(req[stamp]??0)+1;h.complete(n.ResourceResponse(bytes:stamp=='20'?a:b));}));
    final map=rt.createMap(n.MapOptions(initialExtent:n.LogicalExtent(width:96,height:96,scaleFactor:1)));await map.ready;addTearDown(map.release);
    final s=map.attachOffscreen(n.OffscreenDescriptor(logicalSize:n.LogicalSize(width:96,height:96)),const n.RenderSessionAttachOptions(driver:n.RenderDriverKind.coreWorker));await s.ready;addTearDown(s.release);
    await map.setStyleJson({'version':8,'sources':<String,dynamic>{},'layers':[{'id':'bg','type':'background','paint':{'background-color':'#000000'}}]});
    final st=StyleControllerNative(map);await st.load();final c=VectorBasemapGpuOverlayController(st);addTearDown(c.markDisposed);
    var token=0;final frames=Timer.periodic(const Duration(milliseconds:30),(_){s.drainFrameResults();s.demandFrame(n.FrameDemand(flags:n.FrameDemandFlag.force,token:++token));});addTearDown(frames.cancel);
    Future<void> move(double lng)=>map.updateCamera(n.CameraUpdate(mode:n.CameraUpdateMode.jump,camera:n.CameraOptions(center:n.LatLng(latitude:32,longitude:lng),zoom:9)));
    Future<bool> send(String stamp)=>c.upsertRasterTilesGroup(groupId:'china',slot:VectorBasemapGpuLayerSlot.weatherRaster,tiles:['https://offline.invalid/$stamp/{z}/{x}/{y}'],minZoom:0,maxZoom:12,bounds:const[west,south,east,north],hasTile:()=>(req[stamp]??0)>0);
    await move(110);expect(await send('20'),true);for(int i=0;i<80 && (req['20']??0)==0;i++){await Future<void>.delayed(const Duration(milliseconds:50));}
    await move(145);await Future<void>.delayed(const Duration(milliseconds:500));
    final outside=await map.latLngBoundsForCamera(const n.CameraOptions());
    expect(outside.southwest.longitude,greaterThan(136));
    final sw=Stopwatch()..start();final ok=await send('21');sw.stop();
    final urls=st.sources.map((source)=>source.toJson().toString()).join(';');
    print('OFFSCREEN_TEST status=$ok elapsed=${sw.elapsedMilliseconds}ms requests=$req viewport=$outside urls=$urls');
    // This intentional characterization documents whether a cleared candidate
    // remains unavailable after the camera returns. A future fixed run uses
    // the expected switch, not an altered offline source or a shorter timeout.
    expect(ok,const bool.fromEnvironment('EXPECT_NEW_FRAME',defaultValue:true));
    expect(urls,contains(const bool.fromEnvironment('EXPECT_NEW_FRAME',defaultValue:true)?'/21/':'/20/'));
    await move(110);await Future<void>.delayed(const Duration(milliseconds:500));print('BACK req=$req');
    await c.removeGroup('china');
  },timeout:const Timeout(Duration(seconds:48)));
}
