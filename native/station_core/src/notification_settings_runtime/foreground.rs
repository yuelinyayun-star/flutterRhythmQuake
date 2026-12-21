//! Windows foreground preference rules. No SharedPreferences calls here;
//! Android keeps its distinct background board, defaults and write commands.
use super::{stored_bool, Runtime};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::ffi::c_void;

const GROUPS: [&str; 3] = ["onEew", "onEewWarn", "onReport"];
const FIELDS: [&str; 3] = ["notification", "sound", "focus"];
const KEYS: [[&str; 3]; 3] = [
    [
        "notif_settings_onEew_notification",
        "notif_settings_onEew_sound",
        "notif_settings_onEew_focus",
    ],
    [
        "notif_settings_onEewWarn_notification",
        "notif_settings_onEewWarn_sound",
        "notif_settings_onEewWarn_focus",
    ],
    [
        "notif_settings_onReport_notification",
        "notif_settings_onReport_sound",
        "notif_settings_onReport_focus",
    ],
];
const GAME: &str = "notif_settings_gameMode";
const DEFAULTS: [bool; 3] = [false, true, false];
enum Write {
    Group { group: usize, next: usize },
    Game { value: bool, requested: bool },
}
pub(super) struct ForegroundBoard {
    groups: [[bool; 3]; 3],
    game: bool,
    writes: HashMap<u64, Write>,
}
impl Default for ForegroundBoard {
    fn default() -> Self {
        Self {
            groups: [DEFAULTS; 3],
            game: false,
            writes: HashMap::new(),
        }
    }
}
impl ForegroundBoard {
    fn view(&self) -> Value {
        json!({"groups":self.groups,"gameMode":self.game})
    }

    fn restore(&mut self, raw: &Value) -> Result<(), &'static str> {
        for (group, keys) in KEYS.iter().enumerate() {
            for (field, key) in keys.iter().enumerate() {
                self.groups[group][field] = stored_bool(raw, key, DEFAULTS[field])?;
            }
        }
        self.game = stored_bool(raw, GAME, false)?;
        Ok(())
    }

    fn next(&mut self, request: u64) -> Value {
        match self.writes.get_mut(&request) {
            Some(Write::Group { group, next }) if *next < FIELDS.len() => {
                let field = *next;
                *next += 1;
                json!({"write":{"key":KEYS[*group][field],"value":self.groups[*group][field]}})
            }
            Some(Write::Game { value, requested }) if !*requested => {
                *requested = true;
                json!({"write":{"key":GAME,"value":value}})
            }
            _ => {
                let notify = matches!(self.writes.remove(&request), Some(Write::Game { .. }));
                json!({"done":true,"notify":notify})
            }
        }
    }
}

impl Runtime {
    fn windows_request(&mut self, req: &Value) -> Value {
        let board = &mut self.windows_foreground;
        let request = || req["request"].as_u64().unwrap_or(0);
        let mut out = match req["op"].as_str() {
            Some("restore") if req["raw"].is_object() => match board.restore(&req["raw"]) {
                Ok(()) => json!({"notify":true}),
                Err(key) => json!({"readError":key}),
            },
            Some("begin") => {
                let change = &req["change"];
                let (write, notify) = if let Some(name) = req["group"].as_str() {
                    let Some(group) = GROUPS.iter().position(|&g| g == name) else {
                        return json!({"error":"Unknown frontend notification group"});
                    };
                    for (field, key) in FIELDS.iter().enumerate() {
                        if let Some(value) = change[key].as_bool() {
                            board.groups[group][field] = value;
                        }
                    }
                    (Write::Group { group, next: 0 }, true)
                } else if let Some(value) = change["gameMode"].as_bool() {
                    if value == board.game {
                        return json!({"unchanged":true, "snapshot":board.view()});
                    }
                    board.game = value;
                    (
                        Write::Game {
                            value,
                            requested: false,
                        },
                        false,
                    )
                } else {
                    return json!({"error":"Unknown frontend notification change"});
                };
                self.serial += 1;
                board.writes.insert(self.serial, write);
                json!({"request":self.serial,"notify":notify})
            }
            Some("next") => board.next(request()),
            Some("abort") => {
                board.writes.remove(&request());
                json!({"done":true})
            }
            _ => json!({"error":"Unknown frontend notification operation"}),
        };
        out["snapshot"] = board.view();
        out
    }
}

#[no_mangle]
pub extern "C" fn rq_notification_preference_open_v1() -> *mut c_void {
    Box::into_raw(Box::new(Runtime::default())).cast()
}

#[no_mangle]
pub unsafe extern "C" fn rq_notification_preference_close_v1(owner: *mut c_void) {
    if !owner.is_null() {
        drop(unsafe { Box::from_raw(owner.cast::<Runtime>()) });
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_notification_preference_apply_v1(
    owner: *mut c_void,
    input: *const u8,
    len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    if out_len.is_null() {
        return std::ptr::null_mut();
    }
    unsafe {
        *out_len = 0;
    }
    if owner.is_null() || input.is_null() || len > 64 * 1024 {
        return std::ptr::null_mut();
    }
    std::panic::catch_unwind(|| {
        let runtime = unsafe { &mut *owner.cast::<Runtime>() };
        let result = serde_json::from_slice(unsafe { std::slice::from_raw_parts(input, len) })
            .map(|req: Value| {
                if req["op"]
                    .as_str()
                    .is_some_and(|op| op.starts_with("lifecycle:"))
                {
                    runtime.lifecycle_request(&req)
                } else {
                    runtime.windows_request(&req)
                }
            })
            .unwrap_or_else(|err| json!({"error":err.to_string()}));
        let bytes = serde_json::to_vec(&result).unwrap().into_boxed_slice();
        unsafe { *out_len = bytes.len() };
        Box::into_raw(bytes).cast()
    })
    .unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub unsafe extern "C" fn rq_notification_preference_free_v1(ptr: *mut u8, len: usize) {
    if !ptr.is_null() {
        drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(ptr, len)) });
    }
}
