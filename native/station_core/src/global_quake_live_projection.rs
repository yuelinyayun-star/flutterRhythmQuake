use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
use std::ffi::c_void;

struct FirstReportState {
    threshold: f64,
    seen: HashMap<String, (f64, bool)>,
    order: VecDeque<String>,
}
impl FirstReportState {
    fn configure(&mut self, value: f64) {
        let value = if value.is_finite() {
            value.clamp(0.0, 10.0)
        } else {
            0.0
        };
        if self.threshold != value {
            self.threshold = value;
            self.seen.clear();
            self.order.clear();
        }
    }
    fn decide(&mut self, key: &str, magnitude: f64) -> (f64, u8) {
        // Bit 0 allows publication; bit 1 denotes first report.
        if self.threshold <= 0.0 {
            return (magnitude, 3);
        }
        if let Some((first, allowed)) = self.seen.get(key) {
            return (*first, u8::from(*allowed));
        }
        let allowed = magnitude.is_finite() && magnitude >= self.threshold;
        self.seen.insert(key.to_owned(), (magnitude, allowed));
        self.order.push_back(key.to_owned());
        if self.order.len() > 512 {
            if let Some(old) = self.order.pop_front() {
                self.seen.remove(&old);
            }
        }
        (magnitude, 2 | u8::from(allowed))
    }
}
#[no_mangle]
pub extern "C" fn rq_global_quake_live_first_open() -> *mut c_void {
    Box::into_raw(Box::new(FirstReportState {
        threshold: 0.0,
        seen: HashMap::new(),
        order: VecDeque::new(),
    }))
    .cast()
}
#[no_mangle]
pub unsafe extern "C" fn rq_global_quake_live_first_close(owner: *mut c_void) {
    if !owner.is_null() {
        unsafe {
            drop(Box::from_raw(owner.cast::<FirstReportState>()));
        }
    }
}
#[no_mangle]
pub unsafe extern "C" fn rq_global_quake_live_first_configure(owner: *mut c_void, threshold: f64) {
    if !owner.is_null() {
        unsafe {
            (&mut *owner.cast::<FirstReportState>()).configure(threshold);
        }
    }
}
#[no_mangle]
pub unsafe extern "C" fn rq_global_quake_live_first_decide(
    owner: *mut c_void,
    key: *const u8,
    size: usize,
    mag: f64,
    first: *mut f64,
) -> u8 {
    if owner.is_null() || key.is_null() || first.is_null() || size != 36 {
        return 255;
    }
    let key = unsafe { std::slice::from_raw_parts(key, size) };
    let Ok(key) = std::str::from_utf8(key) else {
        return 255;
    };
    let (initial, flags) = unsafe { (&mut *owner.cast::<FirstReportState>()).decide(key, mag) };
    unsafe { *first = initial };
    flags
}

fn token(v: &Value) -> Option<f64> {
    match v.as_str()? {
        "NaN" => Some(f64::NAN),
        "Infinity" => Some(f64::INFINITY),
        "-Infinity" => Some(f64::NEG_INFINITY),
        t => t.parse().ok(),
    }
}
fn uuid(v: &Value) -> Option<String> {
    let hi = v["high"].as_i64()? as u64;
    let lo = v["low"].as_i64()? as u64;
    let h = format!("{hi:016x}{lo:016x}");
    Some(format!(
        "{}-{}-{}-{}-{}",
        &h[..8],
        &h[8..12],
        &h[12..16],
        &h[16..20],
        &h[20..]
    ))
}
fn mmi(pga: f64) -> usize {
    const FIRST: [f64; 12] = [
        0.5, 1.0, 2.1, 5.0, 11.0, 26.0, 60.0, 140.0, 321.8, 740.0, 1702.0, 3000.0,
    ];
    if !pga.is_finite() {
        return 0;
    }
    FIRST.iter().take_while(|edge| pga >= **edge).count()
}
fn color(level: usize) -> &'static str {
    match level {
        0 => "gray",
        1..=2 => "sky-blue",
        3..=4 => "blue",
        5 => "green",
        6 => "yellow",
        7 => "orange",
        8 => "dark-orange",
        9 => "red",
        _ => "purple",
    }
}
fn ordinal(value: f64, edges: &[f64], lower: bool) -> usize {
    edges
        .iter()
        .filter(|edge| {
            if lower {
                value > **edge
            } else {
                value < **edge
            }
        })
        .count()
        .min(6)
}
fn quality(v: &Value) -> Option<String> {
    let mut grades = Vec::new();
    for (name, edges) in [
        ("errDepth", [8.0, 20.0, 40.0, 100.0, 200.0, 450.0]),
        ("errOrigin", [1.2, 3.0, 9.0, 20.0, 40.0, 100.0]),
        ("errNS", [5.0, 12.0, 24.0, 60.0, 150.0, 400.0]),
        ("errEW", [5.0, 12.0, 24.0, 60.0, 150.0, 400.0]),
    ] {
        if let Some(x) = token(&v[name]) {
            grades.push(ordinal(x, &edges, true));
        }
    }
    let stations = v["stations"].as_i64();
    if let Some(x) = stations {
        grades.push(ordinal(x as f64, &[16.0, 12.0, 9.0, 6.0, 5.0, 4.0], false));
    }
    if let Some(x) = token(&v["pct"]) {
        grades.push(ordinal(x, &[90.0, 80.0, 65.0, 55.0, 50.0, 40.0], false));
    }
    let rank = ["S", "A", "B", "C", "D", "E", "F"][grades.into_iter().max()?];
    Some(if let Some(stations) = stations {
        format!("质量 {rank} / {stations}站")
    } else {
        format!("质量 {rank}")
    })
}
fn command(v: &Value) -> Option<Value> {
    Some(match v["op"].as_str()? {
        "uuid" => json!(uuid(v)),
        "product" => {
            let revision = v["revision"].as_i64().unwrap_or(1);
            let depth = v["depth"].as_str().unwrap_or("-1.0");
            let magnitude = v["magnitude"].as_str().unwrap_or("-1.0");
            let warn = token(&json!(magnitude)).is_some_and(|m| m >= 5.5);
            json!({"revision":revision,"report":"第".to_owned()+&revision.to_string()+"报",
            "depth":depth,"magnitude":magnitude,"lat":v["lat"],"lon":v["lon"],"warn":warn})
        }
        "stamp" => json!(v["millis"].as_i64().filter(|ms| *ms > 0)),
        "quality" => json!(quality(v)),
        "intensity" => {
            let intensity = mmi(token(&v["pga"]).unwrap_or(f64::NAN));
            json!({"maxIntensity":intensity,"className":color(intensity)})
        }
        _ => return None,
    })
}

#[no_mangle]
pub unsafe extern "C" fn rq_global_quake_live_projection_v1(
    input: *const u8,
    size: usize,
    output: *mut u8,
    capacity: usize,
) -> isize {
    if input.is_null() || size > 128 * 1024 * 1024 {
        return -1;
    }
    std::panic::catch_unwind(|| {
        let input = unsafe { std::slice::from_raw_parts(input, size) };
        let value: Value = serde_json::from_slice(input).ok()?;
        let response = serde_json::to_vec(&command(&value)?).ok()?;
        let len = response.len();
        if !output.is_null() && capacity >= len {
            unsafe { std::ptr::copy_nonoverlapping(response.as_ptr(), output, len) };
        }
        Some(len as isize)
    })
    .ok()
    .flatten()
    .unwrap_or(-1)
}
