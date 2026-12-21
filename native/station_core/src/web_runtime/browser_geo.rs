//! Browser geolocation request ownership; no browser, clocks or OS calls here.
//! Can be included unchanged in the application Wasm or native fixture tests.
use std::{cell::RefCell,collections::HashMap};
const CHECK:u32=1; const CURRENT:u32=2; const REQUEST:u32=3; const WATCH:u32=4;
const OK:u32=1; const IGNORED:u32=0; const DENIED:u32=2; const FOREVER:u32=3;
const WHILE:u32=4; const UNKNOWN:u32=5; const INVALID_PERMISSION:u32=6;
const UPDATE_ERROR:u32=7; const TIMEOUT:u32=8; const PLATFORM_ERROR:u32=9;
#[derive(Default)]
struct Owner {next:u32, active:HashMap<u32,u32>, coords:[f64;9]}
impl Owner{
 fn open(&mut self,kind:u32)->u32{
   if !(CHECK..=WATCH).contains(&kind) || self.active.len()>=1024 {return 0}
   let Some(id)=self.next.checked_add(1) else {return 0};
   self.next=id;self.active.insert(id,kind);id
 }
 fn finish(&mut self,id:u32,tag:u32,code:i32)->u32{
   let Some(&kind)=self.active.get(&id) else {return IGNORED};
   let result=match (kind,tag){
    (CHECK,1)=>match code{0=>UNKNOWN,1=>WHILE,2|4=>DENIED,3=>FOREVER,_=>INVALID_PERMISSION},
    (CHECK,2)=>PLATFORM_ERROR,
    (REQUEST,3)=>WHILE,(REQUEST,2|4)=>FOREVER,
    (CURRENT|WATCH,3)=>OK,
    (CURRENT|WATCH,4)=>UPDATE_ERROR,
    (CURRENT|WATCH,2)=>match code {1=>DENIED,2=>UPDATE_ERROR,3=>TIMEOUT,_=>PLATFORM_ERROR},
    _=>return IGNORED,
   };
   if kind!=WATCH {self.active.remove(&id);}
   result
 }
 fn cancel(&mut self,id:u32)->u32{u32::from(self.active.remove(&id).is_some())}
}
thread_local!{static GEO:RefCell<Owner>=RefCell::new(Owner::default());}
#[no_mangle]pub extern "C" fn rq_browser_geo_v1()->u32{1}
#[no_mangle]pub extern "C" fn rq_browser_geo_open(kind:u32)->u32{GEO.with_borrow_mut(|s|s.open(kind))}
#[no_mangle]pub extern "C" fn rq_browser_geo_finish(id:u32,tag:u32,code:i32)->u32{GEO.with_borrow_mut(|s|s.finish(id,tag,code))}
#[no_mangle]pub extern "C" fn rq_browser_geo_cancel(id:u32)->u32{GEO.with_borrow_mut(|s|s.cancel(id))}
#[no_mangle]pub extern "C" fn rq_browser_geo_high_accuracy(a:u32)->u32{u32::from(matches!(a,3|4|5))}
/// valid mask is explicit: null fields default to zero; actual NaN stays NaN.
/// Timestamp defaults only when absent; epoch zero is a valid value.
#[no_mangle]pub extern "C" fn rq_browser_geo_fix(id:u32,mask:u32,lat:f64,lon:f64,stamp:f64,now:f64,alt:f64,alt_acc:f64,acc:f64,heading:f64,speed:f64)->*const f64{
 GEO.with_borrow_mut(|s|{
  if !matches!(s.active.get(&id),Some(&CURRENT|&WATCH)) {return std::ptr::null()}
  let val=|bit:u32,v:f64|if mask&(1<<bit)!=0{v}else{0.0};
  s.coords=[lat,lon,if mask&1!=0{stamp}else{now},val(1,alt),val(2,alt_acc),val(3,acc),val(4,heading),val(5,speed),0.0];
  // Ninth scalar is reserved for schema extension.
  s.coords.as_ptr()
 })
}


// Frontend-visible state used by the Web branch of LocationService. Native/IP
// fallback is never selected by the Web branch because a proxy sees server IP.
#[derive(Default)]
struct View { status:u32, source:u32, revision:u32, current:Option<[f64;8]>,ext:[f64;4],flags:u32,floor:i64,micros:i32 }
thread_local!{static VIEW:RefCell<View>=RefCell::new(View::default());}
#[no_mangle] pub extern "C" fn rq_location_web_begin()->u32 {
    VIEW.with_borrow_mut(|v| {v.status=1;v.revision=v.revision.wrapping_add(1);v.revision})
}
#[no_mangle] pub extern "C" fn rq_location_web_error(error:u32){
    // permissionDenied=4; serviceDisabled=3; everything else failed=5.
    VIEW.with_borrow_mut(|v|{v.status=match error {2=>4,10=>3,_=>5};v.revision=v.revision.wrapping_add(1);});
}
#[no_mangle] pub extern "C" fn rq_location_web_store(source:u32,lat:f64,lon:f64,t:f64,alt:f64,aa:f64,acc:f64,h:f64,speed:f64)->u32{
    if !matches!(source,1|3){return 0}
    rq_location_web_store_extended(source,lat,lon,t,alt,aa,acc,h,speed,0.0,0.0,0.0,0.0,0,0,0)
}
#[no_mangle] pub extern "C" fn rq_location_web_view()->*const f64{VIEW.with_borrow(|v|v.current.as_ref().map_or(std::ptr::null(),|x|x.as_ptr()))}
#[no_mangle] pub extern "C" fn rq_location_web_state(which:u32)->u32{VIEW.with_borrow(|v|match which{0=>v.status,1=>v.source,2=>v.revision,_=>0})}

#[no_mangle] pub extern "C" fn rq_location_web_option(which:u32)->u32 { match which {0=>3,1=>15_000,_=>0} }

#[no_mangle]pub extern "C" fn rq_location_web_store_extended(source:u32,lat:f64,lon:f64,t:f64,alt:f64,aa:f64,acc:f64,heading:f64,speed:f64,heading_acc:f64,speed_acc:f64,vertical:f64,vertical_acc:f64,flags:u32,floor:i64,micros:i32)->u32 {
    if !matches!(source,1|3){return 0}
    VIEW.with_borrow_mut(|v|{v.current=Some([lat,lon,t,alt,aa,acc,heading,speed]);v.ext=[heading_acc,speed_acc,vertical,vertical_acc];v.flags=flags;v.floor=floor;v.micros=micros;v.source=source;v.status=2;v.revision=v.revision.wrapping_add(1);1})
}
#[no_mangle]pub extern "C" fn rq_location_web_extended()->*const f64{VIEW.with_borrow(|v|v.ext.as_ptr())}
#[no_mangle]pub extern "C" fn rq_location_web_flags()->u32{VIEW.with_borrow(|v|v.flags)}
#[no_mangle]pub extern "C" fn rq_location_web_floor()->i64{VIEW.with_borrow(|v|v.floor)}
#[no_mangle]pub extern "C" fn rq_location_web_micros()->i32{VIEW.with_borrow(|v|v.micros)}
