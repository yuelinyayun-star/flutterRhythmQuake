#[cfg(any(target_arch = "wasm32", windows, target_os = "android"))]
mod web_owner;
use serde_json::{json,Value};
fn val(v:&Value)->Option<f64>{v.as_f64().filter(|f| f.is_finite())}
fn jian(v:&Value,time_ok:bool) -> Result<(&[Value],&[Value]), &'static str> {
 if v["status"]!="success" || v["source"]!="gfs" || v["level"]!="10m" || !v["data"].is_array(){return Err("Invalid Jian wind response")}
 let a=v["data"].as_array().unwrap();
 if a.len()!=2||!a[0].is_object()||!a[1].is_object(){return Err("Invalid Jian wind components")}
 if v["nx"].as_i64()!=Some(360)||v["ny"].as_i64()!=Some(181)||(!v["time"].is_string()||!time_ok){return Err("Invalid Jian wind grid metadata")}
 for (idx,l) in a.iter().enumerate(){
  let h=&l["header"];
  for (k,n) in [("parameterNumber",(idx+2) as f64),("nx",360.),("ny",181.),("lo1",0.),("la1",90.),("dx",1.),("dy",1.)]{
   if val(&h[k])!=Some(n){return Err("Invalid Jian wind grid metadata")}
  }
  if !l["data"].is_array(){return Err("Invalid Jian wind grid metadata")}
 }
 let u=a[0]["data"].as_array().unwrap();let v=a[1]["data"].as_array().unwrap();
 if u.len()!=360*181||v.len()!=360*181{return Err("Incomplete Jian wind grid")}
 Ok((u,v))
}
fn sample(u:&[Value],v:&[Value],lat:f64,lon:f64)->Option<Value>{
 if !lat.is_finite()||!lon.is_finite()||lat< -90.||lat>90.{return None}
 let x=(lon.rem_euclid(360.)+360.).rem_euclid(360.);
 let x0=x.floor() as usize;let x1=(x0+1)%360;
 let y=90.-lat;let y0=(y.floor() as usize).min(179);
 let ix=[y0*360+x0,y0*360+x1,(y0+1)*360+x0,(y0+1)*360+x1];
 let eval=|layer:&[Value]|->Option<f64>{
 let [a,b,c,d]=ix.map(|i|val(&layer[i]));let tx=x-x0 as f64;let ty=y-y0 as f64;
 Some((a?*(1.-tx)+b?*tx)*(1.-ty)+(c?*(1.-tx)+d?*tx)*ty)};
 Some(json!([eval(u)?,eval(v)?]))
}
fn run(op:u8,v:Value)->Result<Value,&'static str>{
 match op {
 1=>{
 let [s,n,w,e]=[0usize,1,2,3].map(|i|v[i].as_f64().unwrap_or(f64::NAN));
 let mut p=Vec::new();
 for y in 0..7 {for x in 0..9 {let lat=s+(n-s)*y as f64/6.;let lon=w+(e-w)*x as f64/8.;p.push(json!([lat,lon,((lon+180.).rem_euclid(360.)+360.).rem_euclid(360.)-180.]));}}
 Ok(json!(p))},
 2=>{
 let a=v.as_array().filter(|a|a.len()==63).ok_or("GFS wind response has an unexpected grid size")?;
 let mut rows=Vec::new();
 for item in a{
 let c=item["current"].as_object().ok_or("GFS wind response is missing current values")?;
 let uv=match (c.get("wind_speed_10m").and_then(val),c.get("wind_direction_10m").and_then(val)){
 (Some(s),Some(d)) if s>=0.=>{let r=d*std::f64::consts::PI/180.;json!([-s*r.sin(),-s*r.cos()])},_=>Value::Null};
 rows.push(json!([c.get("time"),uv]));
 }
 Ok(json!(rows))},
 3=>{jian(&v[0],v[1].as_bool()==Some(true))?;Ok(Value::Null)},
 4=>{
 let (u,w)=jian(&v[0],true)?;
 let mut out=Vec::new();
 for p in v[1].as_array().ok_or("Invalid wind request")?{
 out.push(sample(u,w,p[0].as_f64().unwrap_or(f64::NAN),p[1].as_f64().unwrap_or(f64::NAN)));
 }
 if out.iter().all(Option::is_none){return Err("Jian wind grid has no usable vectors")}
 Ok(json!(out))},
 5=>Ok(v.as_array().and_then(|x|x.iter().filter_map(Value::as_i64).min()).map_or(Value::Null,|x|json!(x))),
 6=>Ok(json!(v.as_i64().is_some_and(|x| (0..1_800_000_000).contains(&x)))),
 _=>Err("Unsupported GFS wind ABI operation")
 }
}
#[no_mangle]
pub unsafe extern "C" fn rq_gfs_wind_source_v1(op:u8,ptr:*const u8,n:usize,out:*mut u8,cap:usize)->isize{
 if ptr.is_null(){return -1}
 let result=serde_json::from_slice(unsafe{std::slice::from_raw_parts(ptr,n)}).map_err(|_|"Invalid wind JSON").and_then(|v|run(op,v));
 let wrapped=match result {Ok(v)=>json!({"data":v}),Err(e)=>json!({"error":e})};
 let Ok(b)=serde_json::to_vec(&wrapped)else{return -1};
 if !out.is_null()&&cap>=b.len(){unsafe{std::ptr::copy_nonoverlapping(b.as_ptr(),out,b.len());}}
 b.len() as isize
}
#[cfg(target_arch = "wasm32")]
mod web {
    use serde_json::{json, Value};
    use std::cell::RefCell;
    #[derive(Default)]
    struct Buffer {
        input: Vec<u8>,
        output: Vec<u8>,
    }
    thread_local! {
        static BUFFER: RefCell<Buffer> = RefCell::new(Buffer::default());
    }
    #[no_mangle]
    pub extern "C" fn rq_gfs_wind_wasm_reserve(n: usize) -> *mut u8 {
        BUFFER.with(|s| {
            let mut b = s.borrow_mut();
            b.input.clear();
            if b.input.try_reserve_exact(n).is_err() {
                return std::ptr::null_mut();
            }
            b.input.resize(n, 0);
            b.input.as_mut_ptr()
        })
    }
    #[no_mangle]
    pub extern "C" fn rq_gfs_wind_wasm_dispatch(op: u32) -> *const u8 {
        BUFFER.with(|s| {
            let mut b = s.borrow_mut();
            let input = std::mem::take(&mut b.input);
            let value = serde_json::from_slice::<Value>(&input)
                .map_err(|_| "Invalid wind JSON")
                .and_then(|v| {
                    u8::try_from(op)
                        .map_err(|_| "Unsupported GFS wind ABI operation")
                        .and_then(|op| super::run(op, v))
                });
            let wrapper = match value {
                Ok(d) => json!({"data":d}),
                Err(e) => json!({"error":e}),
            };
            b.output = serde_json::to_vec(&wrapper).unwrap_or_default();
            b.output.as_ptr()
        })
    }
    #[no_mangle]
    pub extern "C" fn rq_gfs_wind_wasm_output_len() -> usize {
        BUFFER.with(|s| s.borrow().output.len())
    }
}
