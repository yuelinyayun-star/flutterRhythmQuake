//! Live JMA volcano map browser owner; trusted host handles only HTTP and DateTime conversion.
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};
type Rows = BTreeMap<String, Value>;
const RETRIES: [u64; 5] = [5000, 15000, 30000, 60000, 120000];

fn raw_text(value: &Value) -> String {
    match value {
        Value::String(s) => s.clone(),
        Value::Null => String::new(),
        Value::Number(n) if n.is_f64() => {
            crate::unified_event_policy::dart_double(n.as_f64().unwrap_or_default())
        }
        v => v.to_string(),
    }
}
fn text(value: &Value) -> String {
    raw_text(value).trim().to_owned()
}
fn event(row: &Value) -> String {
    text(&row["eventId"])
}
fn rows(v: &Value) -> impl Iterator<Item = &Value> {
    v.as_array().into_iter().flatten().filter(|v| v.is_object())
}
fn time<'a>(v: &Value, dates: &'a Value) -> &'a Value {
    dates
        .get(text(&v["reportDatetime"]))
        .unwrap_or(&Value::Null)
}
fn micros(v: &Value) -> Option<i64> {
    v.get(0).and_then(Value::as_i64)
}
fn event_reports(raw: &Value, dates: &Value) -> Rows {
    let mut by = Rows::new();
    for row in rows(raw) {
        let key = event(row);
        if key.is_empty() {
            continue;
        }
        let next = micros(time(row, dates));
        if by
            .get(&key)
            .is_none_or(|old| next.is_some_and(|n| micros(time(old, dates)).is_none_or(|o| n > o)))
        {
            by.insert(key, row.clone());
        }
    }
    by
}
fn warning(row: &Value, dates: &Value) -> Option<(String, Value)> {
    let key = event(row);
    if key.is_empty() {
        return None;
    }
    let mut kind = None;
    let mut alarm = None;
    for info in rows(&row["volcanoInfos"]) {
        let Some(item) = info["items"]
            .as_array()
            .and_then(|x| x.first())
            .filter(|v| v.is_object())
        else {
            continue;
        };
        let Some(area) = item["areas"]
            .as_array()
            .and_then(|x| x.first())
            .filter(|v| v.is_object())
        else {
            continue;
        };
        if text(&area["code"]) == key && kind.is_none() {
            kind = Some((text(&item["code"]), text(&item["name"])));
        } else if alarm.is_none() {
            alarm = Some(text(&item["name"]));
        }
    }
    let (code, name) = kind?;
    let level = match code.as_str() {
        "15" | "25" => 5,
        "14" => 4,
        "13" | "23" | "36" => 3,
        "12" | "22" => 2,
        "11" | "21" | "35" => 1,
        _ => 0,
    };
    Some((
        key,
        json!({"alertLevel":level,"warningKindCode":code,"warningKindName":name,
        "warningAlarm":alarm,"warningReportTime":time(row,dates)}),
    ))
}
fn aggregate(list: &Value, products: &[Value; 3], retained: &[Value], dates: &Value) -> Vec<Value> {
    let mut warnings = rows(&products[0])
        .filter_map(|r| warning(r, dates))
        .collect::<Rows>();
    for value in retained {
        let key = text(&value["code"]);
        warnings.insert(key, value.clone());
    }
    let eruption = event_reports(&products[1], dates);
    let info = event_reports(&products[2], dates);
    let coordinate = |v: &Value| {
        v.as_f64()
            .or_else(|| v.as_str()?.trim().parse::<f64>().ok())
            .filter(|x| x.is_finite())
    };
    let mut sites = vec![];
    for raw in rows(list) {
        let code = text(&raw["code"]);
        if code.is_empty() {
            continue;
        }
        let Some(lat) = coordinate(&raw["latlon"][0]) else {
            continue;
        };
        let Some(lon) = coordinate(&raw["latlon"][1]) else {
            continue;
        };
        let warning = warnings.get(&code);
        let i = info.get(&code);
        let e = eruption.get(&code);
        let title = i.map(|row| raw_text(&row["headTitle"]));
        let default = Value::Null;
        let w = warning.unwrap_or(&default);
        sites.push(json!({"code":code,"nameJp":raw_text(&raw["name_jp"]),"nameEn":raw_text(&raw["name_en"]),
            "latitude":lat,"longitude":lon,"levelOperation":raw["levelOperation"]==true,
            "alertLevel":w["alertLevel"].as_u64().unwrap_or(0),"hasWarning":warning.is_some(),
            "hasRecentInfo":i.is_some_and(|row|row["within120"]==true),"hasRecentEruption":e.is_some(),
            "warningKindCode":w["warningKindCode"],"warningKindName":w["warningKindName"],
            "warningAlarm":w["warningAlarm"],"warningReportTime":w["warningReportTime"],
            "infoHeadTitle":title,"infoReportTime":i.map(|r|time(r,dates)),"eruptionReportTime":e.map(|r|time(r,dates)),
            "hasProvisionalInfo":title.as_deref().is_some_and(|t|t.contains("臨時")||t.contains("临时"))}));
    }
    fn latest(row: &Value) -> Option<i64> {
        ["warningReportTime", "infoReportTime", "eruptionReportTime"]
            .into_iter()
            .filter_map(|k| micros(&row[k]))
            .max()
    }
    sites.sort_by(|a, b| {
        b["alertLevel"]
            .as_u64()
            .cmp(&a["alertLevel"].as_u64())
            .then_with(|| latest(b).cmp(&latest(a)))
            .then_with(|| a["code"].as_str().cmp(&b["code"].as_str()))
    });
    sites
}
struct Cycle {
    token: u64,
    calls: Vec<u64>,
    pending: BTreeSet<u32>,
    list: Value,
    replies: [Value; 3],
    waiting_clock: bool,
}
#[derive(Default)]
pub struct Owner {
    started: bool,
    interval: u64,
    now: u64,
    poll: Option<u64>,
    retry: Option<u64>,
    failures: usize,
    serial: u64,
    cycle: Option<Cycle>,
    cache: [Value; 3],
    sites: Vec<Value>,
    events: Vec<Value>,
    input: Vec<u8>,
    output: Vec<u8>,
}
impl Owner {
    fn request(&mut self, call: u64) {
        if let Some(c) = self.cycle.as_mut() {
            if call != 0 {
                c.calls.push(call);
            }
            return;
        }
        self.serial += 1;
        self.cycle = Some(Cycle {
            token: self.serial,
            calls: (call != 0).then_some(call).into_iter().collect(),
            pending: BTreeSet::from([0]),
            list: Value::Null,
            replies: std::array::from_fn(|_| Value::Null),
            waiting_clock: false,
        });
        self.effect(0, self.serial);
    }
    fn effect(&mut self, product: u32, token: u64) {
        let mut out = [0u8; 512];
        let n = unsafe {
            super::rq_jma_volcano_map_http_request_v1(product as u8, out.as_mut_ptr(), out.len())
        };
        let len = usize::try_from(n).unwrap_or(0);
        let Some(plan) = out
            .get(..len)
            .and_then(|bytes| serde_json::from_slice::<Value>(bytes).ok())
        else {
            return;
        };
        self.events
            .push(json!({"type":"get","product":product,"token":token,"plan":plan}));
    }
    fn done(&mut self) {
        if let Some(c) = self.cycle.take() {
            for call in c.calls {
                self.events.push(json!({"type":"done","call":call}));
            }
        }
    }
    fn tick(&mut self, now: u64) {
        self.now = self.now.max(now);
        let mut should = false;
        if self.retry.is_some_and(|t| t <= self.now) {
            self.retry = None;
            should = true;
        }
        if let Some(t) = self.poll.filter(|t| *t <= self.now) {
            self.poll = Some(t.saturating_add(
                ((self.now - t) / self.interval + 1).saturating_mul(self.interval),
            ));
            should = true;
        }
        if should {
            self.request(0);
        }
    }
    fn reply(&mut self, token: u64, product: u32, status: u64, bytes: &[u8]) {
        let Some(c) = self.cycle.as_mut() else {
            return;
        };
        if c.token != token || !c.pending.remove(&product) {
            return;
        }
        let raw = if super::rq_jma_volcano_map_http_policy_v1(1, status as i32) == 1 {
            let data = bytes.strip_prefix(&[0xef, 0xbb, 0xbf]).unwrap_or(bytes);
            serde_json::from_str(&String::from_utf8_lossy(data)).unwrap_or(Value::Null)
        } else {
            Value::Null
        };
        if product == 0 {
            if !raw.is_array() {
                if self.started && self.retry.is_none() {
                    self.failures = (self.failures + 1).min(5);
                    self.retry = Some(self.now.saturating_add(RETRIES[self.failures - 1]));
                }
                self.done();
                return;
            }
            self.failures = 0;
            self.retry = None;
            c.list = raw;
            c.pending = BTreeSet::from([1, 2, 3]);
            for id in 1..=3 {
                self.effect(id, token);
            }
        } else {
            c.replies[product as usize - 1] = raw;
            if c.pending.is_empty() {
                let ignored = c.replies[0].is_null();
                for i in 0..3 {
                    if !c.replies[i].is_null() {
                        self.cache[i] = c.replies[i].clone();
                    }
                }
                let dates: BTreeSet<_> = self
                    .cache
                    .iter()
                    .flat_map(rows)
                    .map(|row| text(&row["reportDatetime"]))
                    .filter(|s| !s.is_empty())
                    .collect();
                c.waiting_clock = true;
                self.events
                    .push(json!({"type":"clock","token":token,"dates":dates,"retained":ignored}));
            }
        }
    }
    fn clock(&mut self, token: u64, dates: &Value, external: &Value) {
        let Some(c) = self
            .cycle
            .as_ref()
            .filter(|c| c.token == token && c.waiting_clock)
        else {
            return;
        };
        let retain = if c.replies[0].is_null() {
            external
                .as_array()
                .map_or(self.sites.as_slice(), Vec::as_slice)
        } else {
            &[]
        };
        self.sites = aggregate(&c.list, &self.cache, retain, dates);
        self.events
            .push(json!({"type":"sites","value":&self.sites}));
        self.done();
    }
    fn act(&mut self, v: &Value, bytes: &[u8]) {
        self.tick(v["now"].as_u64().unwrap_or(self.now));
        let token = v["token"].as_u64().unwrap_or(0);
        match v["op"].as_str() {
            Some("start") if !self.started => {
                self.started = true;
                self.failures = 0;
                self.interval = v["interval"].as_u64().unwrap_or(1).max(1);
                self.poll = Some(self.now.saturating_add(self.interval));
                self.request(0);
            }
            Some("stop") => {
                self.started = false;
                self.poll = None;
                self.retry = None;
            }
            Some("fetch") => self.request(v["call"].as_u64().unwrap_or(0)),
            Some("reply") => self.reply(
                token,
                v["product"].as_u64().unwrap_or(999) as u32,
                v["status"].as_u64().unwrap_or(0),
                bytes,
            ),
            Some("clock") => self.clock(token, &v["dates"], &v["retained"]),
            _ => {}
        }
    }
    fn deadline(&self) -> Option<u64> {
        self.poll.into_iter().chain(self.retry).min()
    }
}
#[no_mangle]
pub extern "C" fn rq_volcano_web_owner_open() -> *mut Owner {
    Box::into_raw(Box::new(Owner::default()))
}
#[no_mangle]
pub unsafe extern "C" fn rq_volcano_web_owner_close(h: *mut Owner) {
    if !h.is_null() {
        drop(unsafe { Box::from_raw(h) });
    }
}
#[no_mangle]
pub unsafe extern "C" fn rq_volcano_web_owner_reserve(h: *mut Owner, n: usize) -> *mut u8 {
    let Some(h) = (unsafe { h.as_mut() }) else {
        return std::ptr::null_mut();
    };
    h.input.clear();
    if h.input.try_reserve_exact(n).is_err() {
        return std::ptr::null_mut();
    }
    h.input.resize(n, 0);
    h.input.as_mut_ptr()
}
#[no_mangle]
pub unsafe extern "C" fn rq_volcano_web_owner_dispatch(h: *mut Owner, head: usize) -> *const u8 {
    let Some(h) = (unsafe { h.as_mut() }) else {
        return std::ptr::null();
    };
    let input = std::mem::take(&mut h.input);
    let Some((header, body)) = input.split_at_checked(head) else {
        return std::ptr::null();
    };
    let Ok(c) = serde_json::from_slice::<Value>(header) else {
        return std::ptr::null();
    };
    h.act(&c, body);
    h.output = serde_json::to_vec(
        &json!({"events":std::mem::take(&mut h.events),"deadline":h.deadline()}),
    )
    .unwrap_or_default();
    h.output.as_ptr()
}
#[no_mangle]
pub unsafe extern "C" fn rq_volcano_web_owner_output_len(h: *const Owner) -> usize {
    unsafe { h.as_ref() }.map_or(0, |h| h.output.len())
}
