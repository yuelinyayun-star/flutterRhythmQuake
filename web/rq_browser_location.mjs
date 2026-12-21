// Only the user agent can present geolocation consent or deliver/finalize a
// navigator.geolocation watch. Inject `caps` in tests; no live browser calls occur on creation.
export function createBrowserLocation(wasm,caps) {
 if(wasm.rq_browser_geo_v1?.()!==1)throw Error('Rust browser geolocation unavailable');
 const nav=caps.navigator,stamp=()=>caps.now(), handles=new Map();
 const open=kind=>{const id=wasm.rq_browser_geo_open(kind);if(!id)throw Error('Browser geolocation owner capacity exhausted');return id;};
 const finish=(id,tag,code)=>wasm.rq_browser_geo_finish(id,tag,code);
 const perm=state=>({granted:1,prompt:2,denied:3}[state]??(state==null?4:5));
 const permText=v=>({2:'denied',3:'deniedForever',4:'whileInUse',5:'unableToDetermine'}[v]??null);
 const failure=(kind,error)=>Object.assign(Error(error?.message??'Received invalid position result.'),{name:({2:'PermissionDeniedException',7:'PositionUpdateException',8:'TimeoutException',9:'PlatformException'})[kind]??'Error',code:error?.code});
 function fix(id,p){
  if(!p?.coords||typeof p.coords.latitude!=='number'||typeof p.coords.longitude!=='number')return null;
  const c=p.coords,raw=[p.timestamp,c.altitude,c.altitudeAccuracy,c.accuracy,c.heading,c.speed];
  let mask=0;raw.forEach((n,i)=>{if(n!=null)mask|=1<<i});
  const ptr=wasm.rq_browser_geo_fix(id,mask,c.latitude,c.longitude,raw[0]??0,stamp(),...raw.slice(1).map(n=>n??0));
  if(!ptr)return null;
  const v=new Float64Array(wasm.memory.buffer,ptr,8);
  return {latitude:v[0],longitude:v[1],timestamp:v[2],altitude:v[3],altitudeAccuracy:v[4],accuracy:v[5],heading:v[6],headingAccuracy:0,floor:null,speed:v[7],speedAccuracy:0,isMocked:false};
 }
 function invoke(kind,settings,ok,bad){
  const id=open(kind),o={enableHighAccuracy:!!wasm.rq_browser_geo_high_accuracy(settings.accuracy??1)};
  if(settings.timeoutMs!=null)o.timeout=settings.timeoutMs;
  const good=p=>{if(kind===3){const c=p?.coords;const r=finish(id,c && typeof c.latitude==='number' && typeof c.longitude==='number'?3:4,0);if(r)ok(permText(r));return}
   const pos=fix(id,p);const r=finish(id,pos?3:4,0);if(r===1)ok(pos);else if(r)bad(failure(r));};
  const fail=e=>{const r=finish(id,2,e?.code??-1);if(!r)return;if(kind===3)ok(permText(r));else bad(failure(r,e))};
  try{
   if(kind===4){const osId=nav.geolocation.watchPosition(good,fail,o);handles.set(id,osId);}
   else nav.geolocation.getCurrentPosition(good,fail,o);
  }catch(e){if(kind===4){wasm.rq_browser_geo_cancel(id);throw e}if(kind===3)fail(e);else{wasm.rq_browser_geo_cancel(id);bad(e)}}
  return ()=>{if(!wasm.rq_browser_geo_cancel(id))return;if(handles.has(id)){const osId=handles.get(id);handles.delete(id);nav.geolocation.clearWatch(osId)}};
 }
 const transport=Object.freeze({
  isLocationServiceEnabled:()=>true,
  async checkPermission(){const id=open(1);if(!nav.permissions)return permText(finish(id,1,0));try{const s=await nav.permissions.query({name:'geolocation'});const r=finish(id,1,perm(s?.state));const p=permText(r);if(p)return p;throw TypeError('unknown geolocation permission state')}
   catch(e){wasm.rq_browser_geo_cancel(id);throw e}},
  requestPermission:()=>new Promise((resolve,reject)=>invoke(3,{},resolve,reject)),
  getCurrentPosition:(settings={})=>new Promise((resolve,reject)=>invoke(2,settings,resolve,reject)),
  watchPosition:(settings,onPosition,onError)=>invoke(4,settings??{},onPosition,onError),
  getLastKnownPosition(){throw Object.assign(Error('getLastKnownPosition is not supported on the web platform.'),{code:'UNSUPPORTED_OPERATION'})},
  openAppSettings(){throw Object.assign(Error('openAppSettings is not supported on the web platform.'),{code:'UNSUPPORTED_OPERATION'})},
  openLocationSettings(){throw Object.assign(Error('openLocationSettings is not supported on the web platform.'),{code:'UNSUPPORTED_OPERATION'})}
 });
 // These view callbacks pass immutable presentations; Rust holds the actual
 // location and keeps it when later requests fail. Do not cache in JS.
 const snapshot=()=>{const ptr=wasm.rq_location_web_view()>>>0;
  const row=ptr?Array.from(new Float64Array(wasm.memory.buffer,ptr,8)):null;
  return {status:['idle','locating','available','serviceDisabled','permissionDenied','failed'][wasm.rq_location_web_state(0)],source:['unknown','native','ipFallback','manual'][wasm.rq_location_web_state(1)],row,revision:wasm.rq_location_web_state(2)};
 };

 const projection=()=>{const v=snapshot(),e=wasm.rq_location_web_extended()>>>0;
   return {...v,extra:Array.from(new Float64Array(wasm.memory.buffer,e,4)),flags:wasm.rq_location_web_flags()>>>0,
      floorText:wasm.rq_location_web_floor().toString(),micros:wasm.rq_location_web_micros()};
 };
 const setNative=(data,flags,floor,micros)=>{
   if(data.length!==12)throw TypeError('Expected complete Position projection');
   if(!wasm.rq_location_web_store_extended(1,...data,flags,BigInt(floor),micros))throw Error('Rust rejected native position');
 };
 return Object.freeze({...transport,snapshot,projection,setNative,
  async requestCurrent(publish){wasm.rq_location_web_begin();publish(snapshot());
   try {const p=await transport.getCurrentPosition({accuracy:wasm.rq_location_web_option(0),timeoutMs:wasm.rq_location_web_option(1)});
    wasm.rq_location_web_store(1,p.latitude,p.longitude,p.timestamp,p.altitude,p.altitudeAccuracy,p.accuracy,p.heading,p.speed);
    publish(snapshot());return p;
   } catch(e) {wasm.rq_location_web_error(e.name==='PermissionDeniedException'?2:e.name==='LocationServiceDisabledException'?10:9);publish(snapshot());return null;}
  },
  manual(lat,lon,publish){wasm.rq_location_web_store(3,lat,lon,stamp(),0,0,0,0,0);publish(snapshot());}
 });

}