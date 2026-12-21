#[cfg(target_arch = "wasm32")]
mod web_owner;
use base64::{Engine,engine::general_purpose::{STANDARD,GeneralPurpose,GeneralPurposeConfig}};
use serde_json::{Value,json};
fn number(v:&Value)->Option<f64>{v.as_f64().or_else(||v.as_str()?.trim().parse().ok())}
fn text_num(f:f64)->String { if f.is_nan() {"NaN".into()} else if f==f64::INFINITY {"Infinity".into()} else if f==f64::NEG_INFINITY {"-Infinity".into()} else {f.to_string()} }
fn parse(v:Value)->Option<Value>{
 let age=number(&v["diffTime"])?; if age<0. || age>=30000. {return None}
 let time=v["timeStr"].as_str()?.trim();
 let s=time.strip_suffix(".png")?;
 if s.len()!=12 || !s.bytes().all(|b|b.is_ascii_digit()){return None}
 let n=|a:usize,b:usize|s[a..b].parse::<u32>().ok();
 let (y,m,d,h,i)=(n(0,4)?,n(4,6)?,n(6,8)?,n(8,10)?,n(10,12)?);
 let days=match m {1|3|5|7|8|10|12=>31,4|6|9|11=>30,2 if y%4==0&&(y%100!=0||y%400==0)=>29,2=>28,_=>return None};
 if d<1||d>days||h>23||i>59{return None}
 let (south,north,west,east)=(number(&v["minLat"])?,number(&v["maxLat"])?,number(&v["minLng"])?,number(&v["maxLng"])?);
 if south< -90. || north>90. || south>=north || west< -180. || east>180. || west>=east {return None}
 let encoded=v["cloudname"].as_str()?.strip_prefix("data:image/png;base64,")?.as_bytes();
 let mut normalized=Vec::with_capacity(encoded.len()); let mut j=0;
 while j<encoded.len(){let mut c=encoded[j];j+=1;if c==b'%' {let h=std::str::from_utf8(encoded.get(j..j+2)?).ok()?;c=u8::from_str_radix(h,16).ok()?;j+=2;} normalized.push(match c{b'-'=>b'+',b'_'=>b'/',_=>c});}
 if !normalized.contains(&b'='){match normalized.len()%4{0=>{},2=>normalized.extend(b"=="),3=>normalized.push(b'='),_=>return None}}
 let decoder=GeneralPurpose::new(&base64::alphabet::STANDARD,GeneralPurposeConfig::new().with_decode_allow_trailing_bits(true)); let data=decoder.decode(normalized).ok()?;if data.len()<24||!data.starts_with(b"\x89PNG"){return None}
 Some(json!([y,m,d,h,i,text_num(south),text_num(north),text_num(west),text_num(east),STANDARD.encode(data)]))
}
#[no_mangle]
pub unsafe extern "C" fn rq_fan_cloud_frame_v1(ptr:*const u8,n:usize,out:*mut u8,cap:usize)->isize {
 if ptr.is_null(){return -1}
 let v=serde_json::from_slice(unsafe{std::slice::from_raw_parts(ptr,n)}).ok().and_then(parse).unwrap_or(Value::Null);
 let Ok(bytes)=serde_json::to_vec(&v) else{return -1};
 if !out.is_null()&&cap>=bytes.len(){unsafe{std::ptr::copy_nonoverlapping(bytes.as_ptr(),out,bytes.len())};}
 bytes.len() as isize
}
#[no_mangle]
pub extern "C" fn rq_fan_cloud_policy_v1(op:u8,a:i64,b:i64)->i64{
 match op {0=>1,1=>a.max(1),2=>a.saturating_mul(2),3=>i64::from(a!=0&&b!=0),4=>i64::from(a==200),5=>20,6=>i64::from(a!=0||b==0),_=>-1}
}