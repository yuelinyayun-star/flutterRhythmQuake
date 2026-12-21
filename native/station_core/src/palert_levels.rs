//! P-Alert PGA/PGV thresholds and three-second display history.
//! Original thresholds from kanameishi 8748cf7 (AGPL-3.0), as in Dart.
use std::{
    collections::VecDeque,
    ffi::c_void,
    sync::atomic::{AtomicU64, Ordering},
};

static SESSIONS: AtomicU64 = AtomicU64::new(0);
static CALLS: AtomicU64 = AtomicU64::new(0);
type History = VecDeque<(i64, i32)>;
#[derive(Default)]
pub(crate) struct Levels {
    stations: Vec<History>,
}

// Single source of truth: the existing KA bands, including all six
// sub-zero marker bands. Estimate within each band in log amplitude, at
// SREV's native 0.1-intensity resolution; never round across a map boundary.
const PGA: [f64; 16] = [0.0,0.1,0.14,0.18,0.25,0.33,0.44,0.59,0.8,1.4,2.5,4.4,8.0,14.0,25.0,44.0];
const PGV: [f64; 6] = [0.0,15.0,30.0,50.0,80.0,140.0];

pub(crate) fn intensity(pga:f64,pgv:f64)->f64 {
    if !pga.is_finite() || pga<0. {return f64::NAN}
    let (k,x,lo,hi)=if pga<80. {
        let k=PGA[1..].partition_point(|&t|pga>=t);
        if k==0{return -3.}
        (k,pga,PGA[k],PGA.get(k+1).copied().unwrap_or(80.))
    }else{
        if !pgv.is_finite()||pgv<0.{return 4.}
        let k=PGV[1..].partition_point(|&t|pgv>=t);
        if k==5{return 6.5}
        (15+k,pgv,PGV[k],PGV[k+1])
    };
    let f=if lo>0.{(x/lo).ln()/(hi/lo).ln()}else{x/hi};
    let lower=if k==1{-29}else{(k as i32-7)*5};
    let upper=if k==1{-26}else{lower+4};
    let q=lower+((f.clamp(0.,1.)*(upper-lower+1) as f64).floor() as i32).clamp(0,upper-lower);
    q as f64/10.
}
pub(crate) fn level_from_intensity(v:f64)->i32{
    if !v.is_finite()||v< -3.{return -1}
    let q=(v*10.).round() as i32;
    if q == -30 {0} else if q>=65{20}else{(q+35).div_euclid(5)}
}
pub(crate) fn level(pga:f64,pgv:f64)->i32 {
    level_from_intensity(intensity(pga,pgv))
}

impl Levels {
    pub(crate) fn configure(&mut self, remap: &[i32]) -> Result<(), i32> {
        // Validate before moving any station history; a failed call is atomic.
        let mut used = vec![false; self.stations.len()];
        for &index in remap {
            if index < -1 || index >= self.stations.len() as i32 {
                return Err(2);
            }
            if index >= 0 {
                if used[index as usize] {
                    return Err(2);
                }
                used[index as usize] = true;
            }
        }
        self.stations = remap
            .iter()
            .map(|&index| {
                if index < 0 {
                    History::new()
                } else {
                    std::mem::take(&mut self.stations[index as usize])
                }
            })
            .collect();
        Ok(())
    }

    pub(crate) fn process(&mut self, time: i64, input: &[f64], output: &mut [i32]) {
        let mut fine=vec![f64::NAN;self.stations.len()];
        self.process_with_intensity(time,input,output,&mut fine);
    }

    pub(crate) fn process_with_intensity(&mut self,time:i64,input:&[f64],output:&mut [i32],fine:&mut [f64]){
        let cutoff = time.saturating_sub(3_000_000);
        for (((history, row), out), value) in self
            .stations
            .iter_mut()
            .zip(input.chunks_exact(3))
            .zip(output.chunks_exact_mut(2)).zip(fine.iter_mut())
        {
            out.fill(-1);
            *value=f64::NAN;
            // Missing PGA must not age or otherwise update this station's history.
            if row[0] == 0.0 {
                continue;
            }
            *value=intensity(row[1],row[2]);
            let current=level_from_intensity(*value);
            history.retain(|&(stamp, _)| stamp >= cutoff && stamp <= time);
            if current >= 0 {
                history.push_back((time, current));
            }
            out[0] = current;
            out[1] = history
                .iter()
                .map(|&(_, value)| value)
                .max()
                .unwrap_or(current);
        }
    }
}

#[no_mangle]
pub extern "C" fn rq_palert_levels_abi_version() -> u32 {
    1
}
#[no_mangle]
pub extern "C" fn rq_palert_levels_sessions() -> u64 {
    SESSIONS.load(Ordering::Relaxed)
}
#[no_mangle]
pub extern "C" fn rq_palert_levels_calls() -> u64 {
    CALLS.load(Ordering::Relaxed)
}
#[no_mangle]
pub extern "C" fn rq_palert_levels_create() -> *mut c_void {
    let pointer = Box::into_raw(Box::new(Levels::default())).cast();
    SESSIONS.fetch_add(1, Ordering::Relaxed);
    pointer
}
#[no_mangle]
pub unsafe extern "C" fn rq_palert_levels_configure(
    owner: *mut c_void,
    remap: *const i32,
    count: usize,
) -> i32 {
    if owner.is_null() || remap.is_null() {
        return 1;
    }
    if count > 1_000_000 {
        return 3;
    }
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        unsafe { &mut *owner.cast::<Levels>() }
            .configure(unsafe { std::slice::from_raw_parts(remap, count) })
    }))
    .map_or(5, |result| result.err().unwrap_or(0))
}
#[no_mangle]
pub unsafe extern "C" fn rq_palert_levels_process(
    owner: *mut c_void,
    time: i64,
    input: *const f64,
    count: usize,
    output: *mut i32,
) -> i32 {
    if owner.is_null() || input.is_null() || output.is_null() {
        return 1;
    }
    if count > 1_000_000 {
        return 3;
    }
    let state = unsafe { &mut *owner.cast::<Levels>() };
    if count != state.stations.len() {
        return 2;
    }
    CALLS.fetch_add(1, Ordering::Relaxed);
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        state.process(
            time,
            unsafe { std::slice::from_raw_parts(input, count * 3) },
            unsafe { std::slice::from_raw_parts_mut(output, count * 2) },
        );
    }))
    .map_or(5, |_| 0)
}
#[no_mangle]
pub unsafe extern "C" fn rq_palert_levels_destroy(owner: *mut c_void) {
    if !owner.is_null() {
        unsafe {
            drop(Box::from_raw(owner.cast::<Levels>()));
        }
        SESSIONS.fetch_sub(1, Ordering::Relaxed);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn thresholds_and_missing_values() {
        assert_eq!(level(f64::NAN, 150.0), -1);
        assert_eq!(level(-0.0, 150.0), 0);
        assert_eq!(level(0.8, 150.0), 8);
        assert_eq!(level(79.999, 150.0), 15);
        assert_eq!(level(80.0, f64::NAN), 15);
        assert_eq!(level(80.0, 15.0), 16);
        assert_eq!(level(80.0, 140.0), 20);
    }
    #[test]
    fn unified_intensity_preserves_all_legacy_bands() {
        // Independent frozen old thresholds, not derived from the new implementation.
        let pga=[0.1_f64,0.14,0.18,0.25,0.33,0.44,0.59,0.8,1.4,2.5,4.4,8.,14.,25.,44.];
        let pgv=[15.0_f64,30.,50.,80.,140.];
        let old=|p:f64,v:f64| if !p.is_finite()||p<0.{-1}else if p<80.{pga.iter().filter(|&&t|p>=t).count() as i32}else if !v.is_finite()||v<0.{15}else{15+pgv.iter().filter(|&&t|v>=t).count() as i32};
        for p in [0.0_f64,0.1,0.14,0.18,0.25,0.33,0.44,0.59,0.8,1.4,2.5,4.4,8.,14.,25.,44.,80.,1000.] {
            for v in [f64::NAN,-1.,0.,15.,30.,50.,80.,140.,1000.] {
                for x in [p,f64::from_bits(p.to_bits().saturating_sub(1)),f64::from_bits(p.to_bits()+1)] {
                    for y in [v,f64::from_bits(v.to_bits().saturating_sub(1)),f64::from_bits(v.to_bits()+1)] {
                        let fine=intensity(x,y);
                        let k=old(x,y);
                        assert_eq!(level_from_intensity(fine),k);
                        // SREV must retain exactly the same 0.1-unit observation.
                        let (_,raw)=crate::srev_nied::observation(k as i64,fine);
                        if k>=0{assert!((raw.num()-fine).abs()<1e-9);}
                    }
                }
            }
        }
        assert_eq!(intensity(0.44,0.),-0.5);
        assert_eq!(intensity(0.8,0.),0.5);
        assert_eq!(intensity(80.,f64::NAN),4.);
        assert!(intensity(f64::NAN,0.).is_nan());
    }
    #[test]
    fn inclusive_cutoff_missing_invalid_and_remap() {
        let mut state = Levels::default();
        state.configure(&[-1, -1]).unwrap();
        let mut out = [0; 4];
        state.process(0, &[1.0, 80.0, 140.0, 1.0, 0.8, 0.0], &mut out);
        assert_eq!(out, [20, 20, 8, 8]);
        state.process(3_000_000, &[1.0, 0.0, 0.0, 0.0, 0.0, 0.0], &mut out);
        assert_eq!(out, [0, 20, -1, -1]);
        state.configure(&[1, 0]).unwrap();
        state.process(3_000_001, &[1.0, f64::NAN, 0.0, 1.0, 0.0, 0.0], &mut out);
        assert_eq!(out, [-1, -1, 0, 0]);
        assert!(state.configure(&[0, 0]).is_err());
        assert_eq!(state.stations.len(), 2);
    }
}
