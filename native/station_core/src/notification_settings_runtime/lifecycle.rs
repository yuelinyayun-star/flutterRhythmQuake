//! Existing background lifecycle preference keys; Android service IO stays
//! in its existing listener and does not run in this settings runtime.
use super::{stored_bool, Pending, Runtime, ENABLED};
use serde_json::{json, Value};

const BOOT: &str = "background_auto_start_on_boot";
const RECENTS: &str = "background_hide_from_recents";

const fn exclude_from_recents(enabled: bool, hide: bool) -> bool {
    enabled && hide
}

// JNI jboolean is an unsigned 8-bit value, and JNIEnv*/jobject are opaque.
// Both preferences have already been read with their original typed OS APIs.
#[cfg(target_os = "android")]
#[no_mangle]
pub extern "system" fn Java_com_example_flutterrhythmquake_MainActivity_nativeExcludeFromRecents(
    _env: *mut core::ffi::c_void,
    _instance: *mut core::ffi::c_void,
    enabled: u8,
    hide: u8,
) -> u8 {
    u8::from(exclude_from_recents(enabled != 0, hide != 0))
}

impl Runtime {
    pub(super) fn lifecycle_request(&mut self, req: &Value) -> Value {
        let mut out = match req["op"].as_str() {
            Some("lifecycle:restore") => {
                let raw = &req["raw"];
                let result = (|| {
                    self.editor.enabled = stored_bool(raw, ENABLED, false)?;
                    self.auto_start_on_boot = stored_bool(raw, BOOT, false)?;
                    self.hide_from_recents = stored_bool(raw, RECENTS, false)?;
                    Ok::<(), &'static str>(())
                })();
                match result {
                    Ok(()) => json!({}),
                    Err(key) => json!({"readError":key}),
                }
            }
            Some("lifecycle:begin") => {
                let Some(value) = req["value"].as_bool() else {
                    return json!({"error":"Invalid lifecycle boolean"});
                };
                let (key, setting) = match req["key"].as_str() {
                    Some(ENABLED) => (ENABLED, &mut self.editor.enabled),
                    Some(BOOT) => (BOOT, &mut self.auto_start_on_boot),
                    Some(RECENTS) => (RECENTS, &mut self.hide_from_recents),
                    _ => return json!({"error":"Unknown lifecycle setting"}),
                };
                if *setting != value {
                    *setting = value;
                    self.serial += 1;
                    self.pending.insert(
                        self.serial,
                        Pending {
                            phase: 1,
                            resume_min: None,
                        },
                    );
                    Self::write(self.serial, 1, key, json!(value))
                } else {
                    json!({"unchanged":true})
                }
            }
            Some("lifecycle:ack") => {
                let Some(id) = req["request"].as_u64() else {
                    return json!({"error":"Missing lifecycle request"});
                };
                let result = self.acknowledge(id, 1, req["returned"] == true);
                json!({"notify":result["changed"].as_u64()==Some(id)})
            }
            _ => return json!({"error":"Invalid lifecycle operation"}),
        };
        out["snapshot"] = json!({
            "enabled":self.editor.enabled,
            "autoStartOnBoot":self.auto_start_on_boot,
            "hideFromRecents":self.hide_from_recents,
            "excludeFromRecents":exclude_from_recents(self.editor.enabled, self.hide_from_recents),
        });
        out
    }
}
