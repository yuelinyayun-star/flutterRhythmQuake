
use serde_json::json;
const HOUR_US:i64=3_600_000_000;
fn project(us:i64,period:&mut String,uri:&mut String)->u32 {
    let hour=us.div_euclid(HOUR_US);
    let days=hour.div_euclid(24);
    let h=hour.rem_euclid(24);
    // UTC civil date from epoch day, valid for negative epochs and leap years.
    let z=days+719468;
    let era=z.div_euclid(146097);
    let doe=z-era*146097;
    let yoe=(doe-doe/1460+doe/36524-doe/146096)/365;
    let y=yoe+era*400;
    let doy=doe-(365*yoe+yoe/4-yoe/100);
    let mp=(5*doy+2)/153;
    let d=doy-(153*mp+2)/5+1;
    let m=mp+if mp<10 {3}else{-9};
    let y=y+i64::from(m<=2);
    use std::fmt::Write;
    period.clear();uri.clear();
    write!(period,"{:04}{m:02}{d:02}{h:02}",y.abs()).expect("writing to String cannot fail");
    write!(uri,"https://weathermaps.weatherapi.com/tmp2m/tiles/{period}/{{z}}/{{x}}/{{y}}.png").expect("writing to String cannot fail");
    (HOUR_US-us.rem_euclid(HOUR_US)) as u32
}
#[no_mangle]
pub unsafe extern "C" fn rq_global_temperature_tile_plan_v1(us:i64,out:*mut u8,cap:usize)->isize {
    let (mut period,mut uri)=(String::new(),String::new());
    let remaining=project(us,&mut period,&mut uri);
    let Ok(bytes)=serde_json::to_vec(&json!([period,uri,remaining])) else {return -1};
    if !out.is_null()&&cap>=bytes.len(){unsafe{std::ptr::copy_nonoverlapping(bytes.as_ptr(),out,bytes.len());}}
    bytes.len() as isize
}

// Same civil-date and URL planner, with a synchronous Wasm-owned output buffer.
#[cfg(target_arch = "wasm32")]
mod web {
    use std::cell::RefCell;

    thread_local! {
        static BUFFER: RefCell<([u8; 256], usize)> = const { RefCell::new(([0; 256], 0)) };
    }

    #[no_mangle]
    pub extern "C" fn rq_global_temperature_wasm_plan(us: i64) -> *const u8 {
        BUFFER.with(|state| {
            let mut out = state.borrow_mut();
            let n = unsafe {
                super::rq_global_temperature_tile_plan_v1(us, out.0.as_mut_ptr(), out.0.len())
            };
            if n <= 0 || n as usize > out.0.len() {
                out.1 = 0;
                return std::ptr::null();
            }
            out.1 = n as usize;
            out.0.as_ptr()
        })
    }
    #[no_mangle]
    pub extern "C" fn rq_global_temperature_wasm_output_len() -> usize {
        BUFFER.with(|state| state.borrow().1)
    }
}

#[cfg(target_arch="wasm32")]
mod typed {
    use std::cell::RefCell;
    #[repr(C)]
    #[derive(Default)]
    struct Wire { token_lo:u32, token_hi:u32, remaining_us:u32, ptr:u32, bytes:u32, split:u32 }
    #[derive(Default)]
    struct Projection { hour:Option<i64>, period:String, uri:String, combined:Vec<u8>, wire:Wire }
    // Only one most recent view. This is not another recurring timer or clock.
    thread_local!{static SCRATCH:RefCell<Projection>=RefCell::new(Projection::default());}
    #[no_mangle] pub extern "C" fn rq_global_temperature_wasm_projection_v4(us:i64)->*const u8 {
        SCRATCH.with(|x| {
            let mut ctx=x.borrow_mut();let Projection{hour,period,uri,combined,wire}= &mut *ctx;
            let id=us.div_euclid(super::HOUR_US);
            if *hour!=Some(id) {
                let delay=super::project(us,period,uri);
                combined.clear(); combined.extend_from_slice(period.as_bytes());combined.extend_from_slice(uri.as_bytes());
                *wire=Wire{token_lo:id as u32,token_hi:(id>>32)as u32,remaining_us:delay,
                    ptr:combined.as_ptr()as u32,bytes:combined.len()as u32,split:period.len()as u32};
                *hour=Some(id);
            }else{wire.remaining_us=(super::HOUR_US-us.rem_euclid(super::HOUR_US))as u32;}
            (wire as *const Wire).cast()
        })
    }
    /// The old explicit non-default build used Dart civil time. Always Rust,
    /// but pass milliseconds and sub-millisecond component separately rather
    /// than narrowing an exact date to a JavaScript Number of microseconds.
    #[no_mangle] pub extern "C" fn rq_global_temperature_wasm_projection_parts_v4(ms:i64,sub:u32)->*const u8 {
        const MAX_MS:i64=8_640_000_000_000_000;
        // At the positive SDK endpoint its next UTC hour cannot be represented.
        if !(-MAX_MS..MAX_MS).contains(&ms) || sub>=1000 {return usize::MAX as *const u8;}
        rq_global_temperature_wasm_projection_v4(ms*1000+i64::from(sub))
    }

}
