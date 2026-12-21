//! Typed WASM ingress only. The existing Admission owns the only dedupe table.
use super::Admission;
struct WebOwner { gate: Admission, units: Vec<u16> }
#[no_mangle] pub extern "C" fn rq_source_admission_web_open_v1()->*mut std::ffi::c_void {
 Box::into_raw(Box::new(WebOwner{gate: Admission::default(), units:Vec::new()})).cast()
}
/// # Safety `p` is a live per-host handle. Reuse this pointer only until the next reserve.
#[no_mangle] pub unsafe extern "C" fn rq_source_admission_web_reserve_v1(p:*mut std::ffi::c_void,len:usize)->*mut u16{
 let Some(w)=(unsafe{p.cast::<WebOwner>().as_mut()})else{return std::ptr::null_mut()};
 if len>isize::MAX as usize/2{return std::ptr::null_mut()}
 if len>w.units.len(){if w.units.try_reserve_exact(len-w.units.len()).is_err(){return std::ptr::null_mut()}w.units.resize(len,0);}
 w.units.as_mut_ptr()
}
/// # Safety only after reserving and initializing len code units; no reentrant calls.
#[no_mangle]pub unsafe extern "C" fn rq_source_admission_web_accept_v1(p:*mut std::ffi::c_void,source:u32,len:usize,report:f64,has_report:u32,history:u32,info:u32,now_us:i64)->i32{
 let Some(w)=(unsafe{p.cast::<WebOwner>().as_mut()})else{return -1};
 let Some(id)=w.units.get(..len)else{return -1};
 // JS Dart int is represented by a JS Number: (1e30 is int) and (-0.0 is int) both true.
 // Original key interpolation under dart2js aliases -0.0 with 0 and null with -1. It
 // keeps distinct exactly representable integer-valued doubles above signed i64.
 let n=if has_report==0{-1.0}else if report==0.0{0.0}else if report.is_nan(){f64::NAN}else{report};
 w.gate.accept(source,id,Some(n.to_bits()as i64),history!=0,info!=0,now_us)as i32
}
/// # Safety `p` must have been opened by this ABI and must be closed only once.
#[no_mangle]pub unsafe extern "C" fn rq_source_admission_web_close_v1(p:*mut std::ffi::c_void){if !p.is_null(){drop(unsafe{Box::from_raw(p.cast::<WebOwner>())});}}
