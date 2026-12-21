//! Canonical CWA whole-event county/town forecast. No per-town foreign call.
use std::{collections::{HashMap,VecDeque},sync::{Mutex,OnceLock},ptr,slice,str};
#[path="cwa_township_json.rs"] mod projection;
#[path="cwa_township_data.rs"] mod data;
use data::TOWNS;
const LABELS:[&str;10]=["0","1","2","3","4","5-","5+","6-","6+","7"];
const THRESHOLDS:[f64;9]=[0.8,2.5,8.,25.,80.,140.,250.,440.,800.];
#[derive(Clone)]
struct Geometry{names:Vec<String>,county:Vec<&'static str>,county_index:Vec<usize>,wire:Vec<u8>}
fn meta()->&'static Geometry{
 static META:OnceLock<Geometry>=OnceLock::new();META.get_or_init(||{
  let mut names=Vec::with_capacity(TOWNS.len());let mut county=Vec::new();let mut ids=Vec::with_capacity(TOWNS.len());
  for &(c,t,_,_,_,_) in TOWNS{
   let i=county.iter().position(|&x|x==c).unwrap_or_else(||{county.push(c);county.len()-1});ids.push(i);names.push(format!("{c}{t}"));
  }
  let wire=serde_json::to_vec(&(&names,&county)).expect("static UTF8 CWA town names");Geometry{names,county,county_index:ids,wire}
 })
}
fn county_alias(s:&str)->&str{match s {
 "台北市"=>"臺北市",
"台中市"=>"臺中市",
"台南市"=>"臺南市",
"宜兰县"=>"宜蘭縣",
"桃园市"=>"桃園市",
"嘉义市"=>"嘉義市",
"新竹县"=>"新竹縣",
"苗栗县"=>"苗栗縣",
"南投县"=>"南投縣",
"彰化县"=>"彰化縣",
"云林县"=>"雲林縣",
"嘉义县"=>"嘉義縣",
"屏东县"=>"屏東縣",
"花莲县"=>"花蓮縣",
"台东县"=>"臺東縣",
"澎湖县"=>"澎湖縣",
"金门县"=>"金門縣",
"连江县"=>"連江縣",
 other=>other,
}}
fn parse_rank(s:&str)->Option<u8>{
 let normalized=s.trim_matches(|c:char|c.is_whitespace()||c=='\u{feff}').replace('弱',"-").replace(['強','强'],"+");
 if let Some(rank)=LABELS.iter().position(|s|*s==normalized){return Some(rank as u8);}
 let n: f64=normalized.parse().ok()?;if !n.is_finite()||n.fract()!=0.0{return None;}
 match n{0.0=>Some(0),1.0=>Some(1),2.0=>Some(2),3.0=>Some(3),4.0=>Some(4),5.0=>Some(5),6.0=>Some(7),7.0=>Some(9),_=>None}
}
fn overrides(raw:&str)->HashMap<String,u8>{
 let mut map=HashMap::new();if raw.is_empty(){return map;}
 let parsed=projection::collect(raw,|name,level|{
  if let Some(rank)=parse_rank(level){let v=map.entry(county_alias(name).to_owned()).or_insert(0);*v=(*v).max(rank);}
 });
 if parsed.is_none(){map.clear();}map
}
struct Entry{dimensions:[u64;5],raw:String,wire:Vec<u8>}
#[derive(Default)] struct Lru{next:u64,entries:VecDeque<Entry>}
impl Lru{
 fn copy_hit(&mut self,dims:&[u64;5],raw:&str,out:&mut[u8])->bool{
  let Some(i)=self.entries.iter().position(|e|&e.dimensions==dims&&e.raw==raw)else{return false;};
  let e=self.entries.remove(i).unwrap();out.copy_from_slice(&e.wire);self.entries.push_back(e);true
 }
}
fn cache()->std::sync::MutexGuard<'static,Lru>{
 static OWNER:OnceLock<Mutex<Lru>>=OnceLock::new();OWNER.get_or_init(||Mutex::new(Lru::default())).lock().unwrap_or_else(|e|e.into_inner())
}
fn valid(m:f64,z:f64,lat:f64,lng:f64,adj:f64)->bool{
 m.is_finite()&&m>0.&&z.is_finite()&&z>=0.&&lat.abs()<=90.&&lng.abs()<=180.&&(lat!=0.||lng!=0.)&&adj.is_finite()&&adj>0.
}
fn forecast(m:f64,z:f64,lat:f64,lng:f64,adj:f64,raw:&str,out:&mut[u8])->i32{
 if !valid(m,z,lat,lng,adj){return 0;}
 let g=meta();let need=9+TOWNS.len()+g.county.len();if out.len()<need{return -1;}let out=&mut out[..need];
 // -0 equals +0 in Dart record equality.
 let dims=[m,z,lat,lng,adj].map(|x|if x==0.0{0}else{x.to_bits()});
 if cache().copy_hit(&dims,raw,out){return need as i32;}
 let reports=overrides(raw);let amplitude=1.657*(1.533*m).exp()*adj;let zsq=z*z;
 let mut wire=vec![0u8;need];
 for (i,&(c,_,area,tlat,tlng,site)) in TOWNS.iter().enumerate(){
  let p=super::rq_cwa_predict_pga(amplitude,zsq,lat,lng,tlat,tlng,site.unwrap_or(1.));
  if p.is_nan()||p<0.{return -2;}
  let computed=THRESHOLDS.iter().position(|t|p<*t).unwrap_or(9) as u8;
  let rank=reports.get(&g.names[i]).or_else(||reports.get(area)).or_else(||reports.get(c)).copied().unwrap_or(computed);
  wire[9+i]=rank;let j=9+TOWNS.len()+g.county_index[i];wire[j]=wire[j].max(rank);wire[8]=wire[8].max(rank);
 }
 let mut cache=cache();if cache.copy_hit(&dims,raw,out){return need as i32;}
 let Some(token)=cache.next.checked_add(1) else{return -3;};cache.next=token;wire[..8].copy_from_slice(&token.to_le_bytes());
 out.copy_from_slice(&wire);if cache.entries.len()>=24{cache.entries.pop_front();}
 cache.entries.push_back(Entry{dimensions:dims,raw:raw.to_owned(),wire});need as i32
}
/// Permanent borrowed metadata; output is UTF8 JSON [towns,counties] in original order.
#[no_mangle] pub unsafe extern "C" fn rq_cwa_township_names_v1(len:*mut usize)->*const u8{
 if len.is_null(){return ptr::null();}let b=&meta().wire;unsafe{*len=b.len();}b.as_ptr()
}
/// >0 bytes: u64 cache token LE, max rank u8, town ranks, county ranks.
#[no_mangle] pub unsafe extern "C" fn rq_cwa_township_predict_v1(m:f64,z:f64,lat:f64,lng:f64,adj:f64,raw:*const u8,len:usize,out:*mut u8,cap:usize)->i32{
 if !valid(m,z,lat,lng,adj){return 0;}
 if out.is_null()||cap>isize::MAX as usize||len>isize::MAX as usize||len!=0&&raw.is_null(){return -1;}
 let raw=if len==0{""}else{let Ok(s)=str::from_utf8(unsafe{slice::from_raw_parts(raw,len)})else{return -1;};s};
 forecast(m,z,lat,lng,adj,raw,unsafe{slice::from_raw_parts_mut(out,cap)})
}

#[cfg(target_arch="wasm32")]
thread_local!{
 // The JS facade makes only synchronous, non-reentrant calls. Aligned first
 // word for names length, followed by a result frame and borrowed UTF8 input.
 static WEB_AREA:std::cell::RefCell<Vec<u32>>=const{std::cell::RefCell::new(Vec::new())};
}
#[cfg(target_arch="wasm32")]
#[no_mangle] pub extern "C" fn rq_cwa_township_wasm_scratch_v1(input:usize)->*mut u8{
 let Some(size)=(13+TOWNS.len()+meta().county.len()).checked_add(input).and_then(|x|x.checked_add(3)).map(|x|x/4)else{return ptr::null_mut();};
 WEB_AREA.with(|area|{
  let mut words=area.borrow_mut();
  if size>words.len(){let extra=size-words.len();if words.try_reserve_exact(extra).is_err(){return ptr::null_mut();}words.resize(size,0);}
  words.as_mut_ptr().cast()
 })
}
#[cfg(target_arch="wasm32")]
#[no_mangle] pub extern "C" fn rq_cwa_township_wasm_release_v1(){
 WEB_AREA.with(|a|{let mut v=a.borrow_mut();if v.capacity()>16_384{*v=Vec::new();}})
}
