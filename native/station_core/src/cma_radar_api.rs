#[cfg(target_arch = "wasm32")]
mod web_live;
use serde_json::{json,Value};
fn check(op:u8,bytes:&[u8])->Result<Value,&'static str>{
 if op==2{
  if !(33..=16*1024*1024).contains(&bytes.len()){return Err("Invalid radar image length")}
  if !bytes.starts_with(&[137,80,78,71,13,10,26,10]){return Err("Radar response is not PNG")}
  let w=u32::from_be_bytes(bytes[16..20].try_into().unwrap());
  let h=u32::from_be_bytes(bytes[20..24].try_into().unwrap());
  if w==0||h==0||w>8192||h>8192||w*h>20000000{return Err("Invalid radar dimensions")}
  return Ok(json!([w,h]))
 }
 let raw:Value=serde_json::from_slice(bytes).map_err(|_|"Missing radar list")?;
 let rows=raw["datas"].as_array().ok_or("Missing radar list")?;
 let mut latest:Option<(i64,String)>=None;
 for row in rows {
  let Some(dt)=row["dt"].as_str()else{continue};
  let p=op==1;
  if dt.len()!=if p{10}else{14} || !dt.bytes().all(|c|c.is_ascii_digit()){continue}
  let file=if p{format!("prec_{dt}.png")}else{format!("ACHN_QREF_{}_{}.png",&dt[..8],&dt[8..])};
  if row[if p{"picPath"}else{"fn"}].as_str()!=Some(file.as_str()){continue}
  let stamp=if p{format!("{dt}0000")}else{dt.to_owned()};
  let Some(t)=epoch(&stamp,8)else{continue};
  if latest.as_ref().is_none_or(|(last,_)|t>*last){latest=Some((t,file));}
 }
 latest.map(|(t,f)|json!([t,f])).ok_or("No valid radar frame")
}
#[no_mangle]
pub unsafe extern "C" fn rq_cma_radar_api_v1(op:u8,p:*const u8,n:usize,out:*mut u8,c:usize)->isize{
 if p.is_null(){return -1}
 let val=match check(op,unsafe{std::slice::from_raw_parts(p,n)}){Ok(data)=>json!({"data":data}),Err(error)=>json!({"error":error})};
 let Ok(b)=serde_json::to_vec(&val)else{return -1};
 if !out.is_null()&&c>=b.len(){unsafe{std::ptr::copy_nonoverlapping(b.as_ptr(),out,b.len());}}
 b.len() as isize
}
#[no_mangle]
pub extern "C" fn rq_cma_radar_policy_v1(op:u8,a:i64,b:i64)->i64{
 match op {0=>1,1=>a.max(1),2=>a.saturating_mul(2),3=>i64::from(a!=0&&b!=0),4=>i64::from(a==200),5=>20,6=>i64::from(a<0||(a==0&&b!=0)),_=>-1}
}
fn epoch(s: &str, offset_hours: i64) -> Option<i64> {
    if s.len() != 14 || !s.bytes().all(|b| b.is_ascii_digit()) { return None; }
    let n = |a,b| s[a..b].parse::<i64>().ok();
    let (mut y,m,d,h,mi,se) = (n(0,4)?,n(4,6)?,n(6,8)?,n(8,10)?,n(10,12)?,n(12,14)?);
    let leap = y%4==0 && (y%100!=0 || y%400==0);
    let len = match m {1|3|5|7|8|10|12=>31,4|6|9|11=>30,2=>if leap {29}else{28},_=>return None};
    if d<1 || d>len || h>23 || mi>59 || se>59 {return None;}
    y -= i64::from(m<=2);
    let era=y.div_euclid(400); let yo=y-era*400;
    let mp=m+if m>2 {-3}else{9};
    let days=era*146097+yo*365+yo/4-yo/100+(153*mp+2)/5+d-1-719468;
    Some((days*86400+h*3600+mi*60+se-offset_hours*3600)*1000)
}

