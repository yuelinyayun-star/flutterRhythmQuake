import {spawn,spawnSync} from 'node:child_process';
import {mkdtemp,readFile,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import path from 'node:path';
import http from 'node:http';
import {fileURLToPath} from 'node:url';
const root=path.resolve(path.dirname(fileURLToPath(import.meta.url)),'..','web');
const profile=await mkdtemp(path.join(tmpdir(),'rq-wind-web-'));
const html=`<style>html,body,#map{margin:0;width:512px;height:512px}</style><div id="map"></div><script type="module">
import * as ml from './vendor/maplibre/maplibre-gl.mjs';import {createWind} from './gfs_wind.mjs';
window.run=async function(){
 const map=new ml.Map({container:'map',style:{version:8,sources:{},layers:[{id:'bg',type:'background',paint:{'background-color':'#000000'}}]},center:[0,0],zoom:5,attributionControl:false,fadeDuration:0,canvasContextAttributes:{preserveDrawingBuffer:true}});
 await new Promise((ok,no)=>{map.once('load',ok);map.once('error',e=>no(String(e.error)));});
 const errors=[];map.on('error',e=>errors.push(String(e.error)));
 const draw=()=>new Promise(ok=>{map.once('render',ok);map.triggerRepaint();});
 const h=createWind(map,'test-wind'),frame=new Float64Array([.496,.5,.504,.5,192,96]);
 map.addLayer({id:'above',type:'background',paint:{'background-color':'#000000','background-opacity':0}});h.mount('above');h.visible(true);h.submit(frame,.5);await draw();
 const gl=map.getCanvas().getContext('webgl2'),c=map.getCanvas();
 const probe=(lng,lat,radius=2)=>{const p=map.project([lng,lat]),sx=gl.drawingBufferWidth/c.clientWidth,sy=gl.drawingBufferHeight/c.clientHeight;
 const x=Math.round(p.x*sx),y=gl.drawingBufferHeight-Math.round(p.y*sy);const px=new Uint8Array((2*radius+1)**2*4);
 gl.readPixels(x-radius,y-radius,2*radius+1,2*radius+1,gl.RGBA,gl.UNSIGNED_BYTE,px);let v=0;for(let i=2;i<px.length;i+=4)v=Math.max(v,px[i]);return v;};
 const first=probe(0,0);map.jumpTo({center:[.4,.6],zoom:6.4});await draw();const moved=probe(0,0),off=probe(0,.4);
 const order=map.getLayersOrder();const same=order.indexOf('test-wind')>=0&&order.indexOf('test-wind')<order.indexOf('above');
 h.visible(false);await draw();const hidden=probe(0,0);h.visible(true);h.submit(frame,.5);await draw();const resumed=probe(0,0);
 map.jumpTo({center:[179.998,0],zoom:13.75});const mid=(179.999+180)/360;h.submit(new Float64Array([mid-.000009,.5,mid+.000009,.5,192,192]),(179.998+180)/360);await draw();const east=probe(179.999,0);
 map.jumpTo({center:[-179.999,0],zoom:13.75});await draw();const west=probe(-180.001,0);h.remove();await draw();const removed=probe(-180.001,0);const err=gl.getError();map.remove();
 if(!same||first<12||moved<12||off>8||hidden>8||resumed<12||east<12||west<12||removed>8||err!==0||errors.length)throw Error(JSON.stringify({same,first,moved,off,hidden,resumed,east,west,removed,err,errors}));
 return {same,first,moved,off,hidden,resumed,east,west,removed};
};window.run().then(v=>fetch('/result',{method:'POST',body:JSON.stringify(v)})).catch(e=>fetch('/result',{method:'POST',body:JSON.stringify({error:String(e),stack:e.stack})}));</script>`;
let report;const result=new Promise(ok=>report=ok);
const server=http.createServer(async(req,res)=>{try{const u=new URL(req.url,'http://localhost');if(u.pathname==='/result'){let raw='';for await(const part of req)raw+=part;report(JSON.parse(raw));res.end('ok');return;}if(u.pathname==='/'){res.setHeader('Content-Type','text/html');res.end(html);return;}
const file=path.resolve(root,'.'+u.pathname);if(!file.startsWith(root+path.sep))throw Error();res.setHeader('Content-Type',file.endsWith('.mjs')?'text/javascript':file.endsWith('.css')?'text/css':'application/octet-stream');res.end(await readFile(file));}catch{res.writeHead(404);res.end();}});
await new Promise(ok=>server.listen(0,'127.0.0.1',ok));let browser,timer;
try{
 const host='http://127.0.0.1:'+server.address().port+'/';const exe=process.env.CHROME_EXECUTABLE||'C:/Program Files (x86)/Microsoft/Edge/Application/msedge.exe';
 browser=spawn(exe,['--headless=new','--force-device-scale-factor=2','--no-first-run','--no-default-browser-check','--do-not-de-elevate','--disable-background-networking','--use-angle=swiftshader','--enable-unsafe-swiftshader','--user-data-dir='+profile,host],{stdio:['ignore','ignore','inherit']});
 const r=await Promise.race([result,new Promise((_,no)=>timer=setTimeout(()=>no(Error('No MapLibre pixel result')),120000))]);if(r.error)throw Error(JSON.stringify(r));console.log(JSON.stringify(r));
}finally{clearTimeout(timer);if(browser?.pid){if(process.platform==='win32')spawnSync('taskkill',['/PID',String(browser.pid),'/T','/F'],{stdio:'ignore'});else browser.kill();}
 server.closeAllConnections();server.close();await rm(profile,{recursive:true,force:true,maxRetries:1,retryDelay:200}).catch(()=>{});}
