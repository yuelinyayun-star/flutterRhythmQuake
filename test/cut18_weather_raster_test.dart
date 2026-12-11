import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as im;
import 'package:flutterrhythmquake/widgets/map/weather_raster_pixels.dart';

void main() {
  final archive=Directory('test/radar_fixtures');
  test('official rain hour frames: Web Mercator sample centres in adjacent tiles, bounded native resolution and transparent outside',() async {
    for(final stamp in ['2026120919','2026120920','2026120921']) {
      final bytes=File('${archive.path}/prec_$stamp.png').readAsBytesSync();
      final orig=im.decodePng(bytes)!, frame=ProjectedWeatherPixels(bytes,[73,18,136,55]);
      final z=frame.maxZoom,n=(1<<z)*256;
      // Exercise one tile with nontransparent source pixels rather than a
      // screenshot of an empty/clear region. Pick a pixel exactly as filed.
      final spot=orig.where((p)=>p.a>245 && p.r+p.g+p.b>32 && p.x>3 && p.y>3 && p.x<orig.width-3 && p.y<orig.height-3).first;
      final gx=((frame.west+(spot.x+.5)/orig.width*(frame.east-frame.west))*n).floor();
      final gy=((frame.north+(spot.y+.5)/orig.height*(frame.south-frame.north))*n).floor();
      final tx=gx>>8,ty=gy>>8;
      final out=im.decodePng(frame.tile(z,tx,ty))!, out2=im.decodePng(frame.tile(z,tx+1,ty))!;
      final origRgba=orig.convert(numChannels:4,withPalette:false);
      for(final px in [gx-(tx<<8),254,255,256,257]) {
        final xx=(tx<<8)+px;
        final sx=((xx+.5)/n-frame.west)/(frame.east-frame.west)*orig.width-.5;
        final sy=((gy+.5)/n-frame.north)/(frame.south-frame.north)*orig.height-.5;
        if(sx<0 || sx>orig.width-1 || sy<0 || sy>orig.height-1) continue;
        final p=origRgba.getPixelInterpolate(sx,sy,interpolation:im.Interpolation.linear);
        final o=(px<256?out:out2).getPixel(px%256,gy%256);
        expect([o.r,o.g,o.b,o.a],[p.r,p.g,p.b,p.a]);
      }
      expect(out.getPixel(gx%256,gy%256).a,greaterThan(0));
      final outside=im.decodePng(frame.tile(3,0,0))!;
      expect(outside.every((p)=>p.a==0),true);
      expect(mercatorWeatherY(37),isNot(closeTo((frame.north+frame.south)/2,.001)));
      final worker=await WeatherFrameTileWorker.open(bytes,[73,18,136,55]);
      try{
        final a=worker.load(z,tx,ty);expect(identical(a,worker.load(z,tx,ty)),true);
        expect((await a)!.bytes,frame.tile(z,tx,ty));
      }finally{worker.dispose();}
    }
  },timeout:const Timeout(Duration(minutes:3)));

  test('two real JMA timestamps: z6 untouched, odd z7 reconstructed from exact parent quadrants; no z7 upstream calls',()async {
    for(final stamp in ['20261209133000','20261209133500']){
      final bytes=File('${archive.path}/jma-$stamp-$stamp-6-56-25.png').readAsBytesSync();
      final p=im.decodePng(bytes)!;
      expect(p.any((c)=>c.a>0),true);
      final seen=<String>[];
      final even=await jmaRadarDisplayTile(6,56,25,(z,x,y)async{seen.add('$z/$x/$y');return(bytes:bytes,contentType:'image/png');});
      expect(identical(even!.bytes,bytes),true);
      for(var dy=0;dy<2;dy++)for(var dx=0;dx<2;dx++){
        final r=await jmaRadarDisplayTile(7,112+dx,50+dy,(z,x,y)async{seen.add('$z/$x/$y');return(bytes:bytes,contentType:'image/png');});
        final c=im.decodePng(r!.bytes)!; expect(c.width,p.width~/2);
        for(var j=0;j<c.height;j++)for(var i=0;i<c.width;i++){
          final o=c.getPixel(i,j), ref=p.getPixel(i+dx*c.width,j+dy*c.height);
          if(o.r!=ref.r||o.g!=ref.g||o.b!=ref.b||o.a!=ref.a) fail('quadrant pixel $i/$j mismatch');
        }
      }
      expect(seen,everyElement('6/56/25'));expect(seen.length,5);
    }
  });
}
