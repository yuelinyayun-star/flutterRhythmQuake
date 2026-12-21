use std::cmp::Reverse;

#[derive(Clone, Copy)]
struct Alert {
    regional: bool,
    warning: bool,
    local_grade: Option<i64>,
    eta: Option<i64>,
    arrived_at: Option<i64>,
}

impl Alert {
    fn from_row(row: &[i64]) -> Self {
        Self {
            regional: row[0] != 0,
            warning: row[1] != 0,
            local_grade: (row[2] >= 0).then_some(row[2]),
            eta: (row[3] > 0).then_some(row[3]),
            arrived_at: (row[4] >= 0).then_some(row[4]),
        }
    }

    fn can_replace(self, current: Self) -> bool {
        if self.regional != current.regional {
            return self.regional;
        }
        match (self.local_grade, current.local_grade) {
            (Some(new), Some(old)) => new > old,
            _ => self.warning && !current.warning,
        }
    }
}

fn select(incoming: &[Alert], current: Option<Alert>) -> Option<usize> {
    let can_show = |alert: &Alert| current.is_none_or(|shown| alert.can_replace(shown));
    let regional = incoming.iter().any(|a| a.regional && can_show(a));
    let eligible = incoming
        .iter()
        .enumerate()
        .filter(|(_, a)| a.regional == regional && can_show(a));
    // Use one scale for the whole competition. When the estimates are missing
    // for any candidate in this group, compare their agency alert levels.
    let compare_local = eligible
        .clone()
        .all(|(_, alert)| alert.local_grade.is_some());
    eligible
        .max_by_key(|(index, alert)| {
            (
                if compare_local {
                    alert.local_grade.unwrap()
                } else {
                    0
                },
                if compare_local {
                    alert.eta.map(Reverse)
                } else {
                    None
                },
                alert.warning,
                Reverse(alert.arrived_at.unwrap_or(i64::MAX)),
                Reverse(*index),
            )
        })
        .map(|(index, _)| index)
}

/// Caller-owned i64 rows (regional, warning, local grade, S-wave seconds,
/// arrival epoch in microseconds). Negative values mark missing estimates.
/// When present, the currently displayed alert is the last row.
#[no_mangle]
pub unsafe extern "C" fn rq_mobile_eew_popup_select(
    rows: *const i64,
    count: usize,
    has_current: u32,
) -> isize {
    let Some(words) = count.checked_mul(5) else {
        return -1;
    };
    if rows.is_null() || count == 0 || words > isize::MAX as usize / size_of::<i64>() {
        return -1;
    }
    let mut rows: Vec<_> = unsafe { std::slice::from_raw_parts(rows, words) }
        .chunks_exact(5)
        .map(Alert::from_row)
        .collect();
    let current = if has_current != 0 { rows.pop() } else { None };
    select(&rows, current).map_or(-1, |index| index as isize)
}

/// Common local intensity used by this popup. Preserve its previous
/// magnitude/distance relation and never substitute a reported maximum.
pub(crate) fn popup_local_intensity(
    magnitude: f64,
    user_lat: f64,
    user_lon: f64,
    event_lat: f64,
    event_lon: f64,
) -> f64 {
    if magnitude <= 0.0
        || ![magnitude, user_lat, user_lon, event_lat, event_lon]
            .into_iter()
            .all(f64::is_finite)
    {
        return f64::NAN;
    }
    let lat = ((event_lat - user_lat).to_radians() / 2.0).sin();
    let lon = ((event_lon - user_lon).to_radians() / 2.0).sin();
    let a = (lat * lat + user_lat.to_radians().cos() * event_lat.to_radians().cos() * lon * lon)
        .clamp(0.0, 1.0);
    let distance = (6371.0 * 2.0 * a.sqrt().atan2((1.0 - a).sqrt())).max(1.0);
    (0.92 + 1.63 * magnitude - 3.49 * (distance + 7.0).ln() / std::f64::consts::LN_10).max(0.0)
}

#[no_mangle]
pub extern "C" fn rq_mobile_eew_popup_local_intensity(
    magnitude: f64,
    user_lat: f64,
    user_lon: f64,
    event_lat: f64,
    event_lon: f64,
) -> f64 {
    popup_local_intensity(magnitude, user_lat, user_lon, event_lat, event_lon)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn selects_regional_then_local_grade_eta_or_agency_warning() {
        let global = Alert::from_row(&[0, 1, 8, 1, 0]);
        let weak = Alert::from_row(&[1, 0, 3, 4, 1]);
        let strong = Alert::from_row(&[1, 0, 4, 25, 2]);
        let earlier_s = Alert::from_row(&[1, 0, 4, 8, 3]);
        let warning = Alert::from_row(&[1, 1, -1, -1, 4]);
        let earlier_alert = Alert::from_row(&[1, 1, -1, -1, 3]);
        assert_eq!(select(&[global], None), Some(0));
        assert_eq!(select(&[global, weak, strong, earlier_s], None), Some(3));
        assert_eq!(select(&[strong, warning], None), Some(1));
        assert_eq!(select(&[warning, earlier_alert], None), Some(1));
        assert_eq!(select(&[strong, strong], None), Some(0));
    }

    #[test]
    fn replaces_only_for_the_higher_source_group_or_higher_risk() {
        let global = Alert::from_row(&[0, 1, 8, 1, 1]);
        let regional = Alert::from_row(&[1, 0, 4, 20, 2]);
        let similar = Alert::from_row(&[1, 0, 4, 2, 3]);
        let stronger = Alert::from_row(&[1, 0, 5, 30, 4]);
        assert_eq!(select(&[regional], Some(global)), Some(0));
        assert_eq!(select(&[global, similar], Some(regional)), None);
        assert_eq!(select(&[stronger], Some(regional)), Some(0));
    }
}
