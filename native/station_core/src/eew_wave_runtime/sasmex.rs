//! SASMEX display propagation, independently of JMA/JB travel tables.

#[derive(Debug, PartialEq)]
pub(super) struct Frame {
    pub(super) p_km: f64,
    pub(super) s_km: f64,
    pub(super) camera_km: f64,
}

pub(super) fn project(elapsed: f64, severe: bool, cancelled: bool) -> Option<Frame> {
    // Inclusive onset and exclusive end, matching SasmexMapAnimation.
    if cancelled
        || !elapsed.is_finite()
        || elapsed < 0.0
        || elapsed >= if severe { 300.0 } else { 180.0 }
    {
        return None;
    }
    let wave = elapsed.min(243.0);
    Some(Frame {
        p_km: ((wave + 7.0) * 8000.0).max(500.0) / 1000.0,
        s_km: (wave * 5.0 * 1000.0).max(500.0) / 1000.0,
        camera_km: ((wave + 7.0) * 8.0).max(0.5),
    })
}

/// Separate website mask state; the raw relay severity is deliberately not the
/// mapped wave's isWarn flag. Geography and drawing remain outside this rule.
pub(super) fn state_mask(
    elapsed: f64,
    raw_severity: Option<&str>,
    history: bool,
    cancelled: bool,
    lat: f64,
    lng: f64,
) -> Option<bool> {
    if history || !lat.is_finite() || !lng.is_finite() || lat.abs() > 90.0 || lng.abs() > 180.0 {
        return None;
    }
    let severe = raw_severity == Some("Severe");
    project(elapsed, severe, cancelled).map(|_| severe)
}


/// Immediate legacy SASMEX sampling for the common map layer. The caller
/// provides its original elapsed value; no worker or clock is started.
#[no_mangle]
pub unsafe extern "C" fn rq_sasmex_instant_wave(
    elapsed: f64,
    severe: u8,
    cancelled: u8,
    radii: *mut f64,
) -> u8 {
    if radii.is_null() {
        return 0;
    }
    if let Some(frame) = project(elapsed, severe != 0, cancelled != 0) {
        unsafe {
            *radii = frame.p_km;
            *radii.add(1) = frame.s_km;
        }
        1
    } else {
        0
    }
}

#[no_mangle]
pub extern "C" fn rq_sasmex_instant_camera_radius(elapsed: f64, severe: u8, cancelled: u8) -> f64 {
    project(elapsed, severe != 0, cancelled != 0).map_or(0.0, |frame| frame.camera_km)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn state_mask_keeps_raw_severity_separate_from_mapped_wave() {
        let at =
            |raw, history, cancelled, lat| state_mask(200.0, raw, history, cancelled, lat, -98.5);
        assert_eq!(at(Some("Severe"), false, false, 16.5), Some(true));
        assert_eq!(at(Some("severe"), false, false, 16.5), None);
        assert_eq!(at(None, false, false, 16.5), None);
        assert_eq!(at(Some("Severe"), true, false, 16.5), None);
        assert_eq!(at(Some("Severe"), false, true, 16.5), None);
        assert_eq!(at(Some("Severe"), false, false, f64::NAN), None);
        assert!(project(200.0, false, false).is_none());
        assert!(project(200.0, true, false).is_some());
    }

    #[test]
    fn lifecycle_and_geometry_match_sasmex_boundaries() {
        for severe in [false, true] {
            assert!(project(-0.001, severe, false).is_none());
            assert!(project(1.0, severe, true).is_none());
            assert_eq!(
                project(0.0, severe, false),
                Some(Frame {
                    p_km: 56.0,
                    s_km: 0.5,
                    camera_km: 56.0,
                })
            );
            assert!(project(0.125, severe, false).is_some_and(|f| f.s_km == 0.625));
            let end = if severe { 300.0 } else { 180.0 };
            assert!(project(end - 0.001, severe, false).is_some());
            assert!(project(end, severe, false).is_none());
        }
        assert_eq!(
            project(243.0, true, false),
            Some(Frame {
                p_km: 2000.0,
                s_km: 1215.0,
                camera_km: 2000.0,
            })
        );
        assert_eq!(project(243.0, true, false), project(299.999, true, false));
    }
}
