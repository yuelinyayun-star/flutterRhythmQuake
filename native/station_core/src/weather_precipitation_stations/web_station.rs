//! Web hour/route and JSONP adapter for precipitation point stations.
use super::{point_values, rq_cma_precip_station_policy_v1};
use serde_json::{json, Value};
use std::cell::RefCell;

#[derive(Default)]
struct Buffer {
    input: Vec<u8>,
    floats: Vec<f64>,
    output: Vec<u8>,
}
thread_local! {
    static BUF: RefCell<Buffer> = RefCell::new(Buffer::default());
}
fn civil(days: i64) -> (i64, i64, i64) {
    let z = days + 719468;
    let era = z.div_euclid(146097);
    let doe = z - era * 146097;
    let yo = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let year = yo + era * 400;
    let doy = doe - (365 * yo + yo / 4 - yo / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = mp + if mp < 10 { 3 } else { -9 };
    (year + i64::from(m <= 2), m, d)
}
fn web_hour_stamp(ms:i64)->(i64,i64){
    let hour = ms.div_euclid(3_600_000) + rq_cma_precip_station_policy_v1(1, 0, 0, 0, 0);
    let (y, m, d) = civil(hour.div_euclid(24));
    let hour = hour.rem_euclid(24);
    let stamp = rq_cma_precip_station_policy_v1(2, y, m, d, hour);
    (hour,stamp)
}
#[no_mangle]
pub extern "C" fn rq_precip_station_web_plan(ms:i64)->*const u8 {
    let (hour,stamp)=web_hour_stamp(ms);
    let url =
        format!("https://img.weather.com.cn/newwebgis/sk/{hour:02}/p_r.json?callback=webgisDot");
    BUF.with(|b| {
        let mut b = b.borrow_mut();
        b.output = serde_json::to_vec(&json!([
            url,
            stamp.to_string(),
            rq_cma_precip_station_policy_v1(5, 0, 0, 0, 0)
        ]))
        .unwrap_or_default();
        b.output.as_ptr()
    })
}
#[no_mangle]
pub extern "C" fn rq_precip_station_web_plan_len() -> usize {
    BUF.with(|b| b.borrow().output.len())
}
#[no_mangle]
pub extern "C" fn rq_precip_station_web_reserve(n: usize) -> *mut u8 {
    BUF.with(|b| {
        let mut b = b.borrow_mut();
        b.input.clear();
        if b.input.try_reserve_exact(n).is_err() {
            return std::ptr::null_mut();
        }
        b.input.resize(n, 0);
        b.input.as_mut_ptr()
    })
}
fn decode(raw: &[u8], stamp: &str) -> Option<Vec<f64>> {
    if raw.len() > 512 * 1024 {
        return None;
    }
    let (from, to) = crate::json_envelope::range(raw, 1, b"webgisDot").ok()?;
    let value: Value = serde_json::from_slice(&raw[from..to]).ok()?;
    if value["d3"].as_str() != Some(stamp) {
        return None;
    }
    point_values(value["data"].as_array()?, true)
}
#[no_mangle]
pub extern "C" fn rq_precip_station_web_decode(stamp_len: usize) -> i32 {
    BUF.with(|b| {
        let mut b = b.borrow_mut();
        let input = std::mem::take(&mut b.input);
        b.floats.clear();
        let Some((head, body)) = input.split_at_checked(stamp_len) else {
            return -1;
        };
        let Ok(stamp) = std::str::from_utf8(head) else {
            return -1;
        };
        let Some(floats) = decode(body, stamp) else {
            return -1;
        };
        b.floats = floats;
        b.floats.len() as i32
    })
}
#[no_mangle]
pub extern "C" fn rq_precip_station_web_floats() -> *const f64 {
    BUF.with(|b| b.borrow().floats.as_ptr())
}

// Request-local receive buffer (not shared between concurrent fetches). A JS handle
// is owned only until a terminal response/cancel. Selected station values stay Rust-owned.
#[path = "../jma_tile_directory/web_router.rs"]
mod web_router;
pub struct Ticket {
    path: Vec<u8>, stamp: String, phase: u8, input:Vec<u8>, values:Vec<f64>
}
#[no_mangle]pub extern "C" fn rq_precip_fetch_new(ms:i64)->*mut Ticket{
 let (hour,stamp)=web_hour_stamp(ms);
 let p=web_router::path("img.weather.com.cn",&format!("/newwebgis/sk/{hour:02}/p_r.json"),"callback=webgisDot").expect("fixed precip station route");
 Box::into_raw(Box::new(Ticket{path:p.into_bytes(),stamp:stamp.to_string(),phase:0,input:Vec::new(),values:Vec::new()}))
}
#[no_mangle]pub unsafe extern "C" fn rq_precip_fetch_path(h:*const Ticket)->*const u8{
 unsafe{h.as_ref()}.map_or(std::ptr::null(),|s|s.path.as_ptr())
}
#[no_mangle]pub unsafe extern "C" fn rq_precip_fetch_path_len(h:*const Ticket)->usize{unsafe{h.as_ref()}.map_or(0,|s|s.path.len())}
#[no_mangle]pub extern "C" fn rq_precip_fetch_timeout_ms()->u32{(1000*rq_cma_precip_station_policy_v1(5,0,0,0,0)) as u32}
#[no_mangle]pub unsafe extern "C" fn rq_precip_fetch_admit(h:*mut Ticket,status:i32,known:f64)->i32{
 let Some(s)=(unsafe{h.as_mut()}) else{return 0};
 if s.phase!=0{return 0}
 if !known.is_finite() || rq_cma_precip_station_policy_v1(3,status as i64,known as i64,0,0)!=1{s.phase=3;return 0}
 s.phase=1;1
}
#[no_mangle]pub unsafe extern "C" fn rq_precip_fetch_chunk(h:*mut Ticket,len:usize)->*mut u8{
 let Some(s)=(unsafe{h.as_mut()}) else{return std::ptr::null_mut()};if s.phase!=1{return std::ptr::null_mut()}
 let start=s.input.len();let Some(total)=start.checked_add(len) else {s.phase=3;return std::ptr::null_mut()};
 if rq_cma_precip_station_policy_v1(4,total as i64,0,0,0)!=1{s.phase=3;return std::ptr::null_mut()}
 if total>s.input.capacity(){let cap=total.next_power_of_two();if s.input.try_reserve_exact(cap-start).is_err(){s.phase=3;return std::ptr::null_mut()}}
 s.input.resize(total,0);s.input[start..].as_mut_ptr()
}
#[no_mangle]pub unsafe extern "C" fn rq_precip_fetch_finish(h:*mut Ticket)->i32{
 let Some(s)=(unsafe{h.as_mut()}) else{return -1};if s.phase!=1{return -1}
 s.phase=2;let bytes=std::mem::take(&mut s.input); let Some(vals)=decode(&bytes,&s.stamp) else{return -1};
 s.values=vals;s.values.len() as i32
}
#[no_mangle]pub unsafe extern "C" fn rq_precip_fetch_values(h:*const Ticket)->*const f64{
 unsafe{h.as_ref()}.map_or(std::ptr::null(),|s|s.values.as_ptr())
}
#[no_mangle]pub unsafe extern "C" fn rq_precip_fetch_cancel(h:*mut Ticket)->i32{
 let Some(s)=(unsafe{h.as_mut()}) else{return 0};
 if s.phase>=2{return 0}s.phase=3;s.input=Vec::new();1
}
#[no_mangle]pub unsafe extern "C" fn rq_precip_fetch_free(h:*mut Ticket){if !h.is_null(){drop(unsafe{Box::from_raw(h)})}}
