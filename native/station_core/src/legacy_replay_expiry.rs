use std::{collections::HashMap, slice};

fn segment<'a>(packet: &'a [u32], position: &mut usize) -> Option<&'a [u32]> {
    let count = *packet.get(*position)? as usize;
    let begin = position.checked_add(1)?;
    let end = begin.checked_add(count)?;
    let data = packet.get(begin..end)?;
    if data.iter().any(|&word| word > u16::MAX as u32) {
        return None;
    }
    *position = end;
    Some(data)
}

fn project(packet: &[u32], reports: usize, out: &mut [usize]) -> Option<usize> {
    if reports > out.len() || reports > packet.len() / 2 {
        return None;
    }
    let mut slots = HashMap::new();
    let mut next = 0;
    let mut position = 0;
    for row in 0..reports {
        let source = segment(packet, &mut position)?;
        let event = segment(packet, &mut position)?;
        let index = *slots.entry((source, event)).or_insert_with(|| {
            let first_seen = next;
            next += 1;
            first_seen
        });
        // Keep first key order while replacing with the latest encountered row.
        out[index] = row;
    }
    (position == packet.len()).then_some(next)
}

#[no_mangle]
pub unsafe extern "C" fn rq_legacy_replay_expiry_reports(
    packet: *const u32,
    words: usize,
    reports: usize,
    out: *mut usize,
    capacity: usize,
) -> isize {
    if packet.is_null()
        || out.is_null()
        || words > isize::MAX as usize / std::mem::size_of::<u32>()
        || capacity > isize::MAX as usize / std::mem::size_of::<usize>()
    {
        return -1;
    }
    let data = unsafe { slice::from_raw_parts(packet, words) };
    let target = unsafe { slice::from_raw_parts_mut(out, capacity) };
    project(data, reports, target)
        .map(|count| count as isize)
        .unwrap_or(-1)
}

#[no_mangle]
pub extern "C" fn rq_legacy_replay_expiry_delay_micros(raw: i64) -> i64 {
    raw.max(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tuple_identity_preserves_first_order_and_last_report() {
        let mut packet = Vec::new();
        // Distinct sources, delimiter-looking strings, and unpaired UTF-16
        // units remain distinct just as the original Dart JSON tuple did.
        let units: &[(&[u32], &[u32])] = &[
            (&[65], &[66, 44, 67]),
            (&[65, 44, 66], &[67]),
            (&[65], &[66, 44, 67]),
            (&[0xd800], &[]),
            (&[0xd801], &[]),
            (&[65, 44, 66], &[67]),
        ];
        for (source, event) in units {
            packet.push(source.len() as u32);
            packet.extend_from_slice(source);
            packet.push(event.len() as u32);
            packet.extend_from_slice(event);
        }
        let mut out = [0; 6];
        assert_eq!(project(&packet, units.len(), &mut out), Some(4));
        assert_eq!(&out[..4], &[2, 5, 3, 4]);
        assert_eq!(
            project(&packet[..packet.len() - 1], units.len(), &mut out),
            None
        );
    }

    #[test]
    fn host_negative_timer_delay_still_becomes_zero() {
        assert_eq!(rq_legacy_replay_expiry_delay_micros(-1), 0);
        assert_eq!(rq_legacy_replay_expiry_delay_micros(0), 0);
        assert_eq!(rq_legacy_replay_expiry_delay_micros(1), 1);
    }
}
