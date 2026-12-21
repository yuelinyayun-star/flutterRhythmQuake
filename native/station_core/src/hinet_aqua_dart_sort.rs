//! Index specialization of Dart SDK 3.13 List.sort for the Hi-net parity path.
//! Copyright (c) 2011, the Dart project authors.
//! BSD-3-Clause; see the adjacent hinet_aqua_dart_sort_LICENSE file.
use std::cmp::Ordering::{Equal, Greater, Less};

pub(super) fn permutation(times: &[String]) -> Vec<usize> {
    let mut indices: Vec<usize> = (0..times.len()).collect();
    if !indices.is_empty() {
        sort(&mut indices, times);
    }
    indices
}

fn sort(a: &mut [usize], times: &[String]) {
    let cmp = |a: usize, b: usize| times[b].cmp(&times[a]);
    let len = a.len();
    if len <= 33 {
        for i in 1..len {
            let entry = a[i];
            let mut j = i;
            while j > 0 && cmp(a[j - 1], entry) == Greater {
                a[j] = a[j - 1];
                j -= 1;
            }
            a[j] = entry;
        }
        return;
    }

    let sixth = len / 6;
    let mid = (len - 1) / 2;
    let pos = [sixth, mid - sixth, mid, mid + sixth, len - 1 - sixth];
    let mut sample = pos.map(|i| a[i]);
    for (i, j) in [
        (0, 1),
        (3, 4),
        (0, 2),
        (1, 2),
        (0, 3),
        (2, 3),
        (1, 4),
        (1, 2),
        (3, 4),
    ] {
        if cmp(sample[i], sample[j]) == Greater {
            sample.swap(i, j);
        }
    }
    let lo = sample[1];
    let hi = sample[3];
    for i in [0, 2, 4] {
        a[pos[i]] = sample[i];
    }
    a[pos[1]] = a[0];
    a[pos[3]] = a[len - 1];

    let mut first = 1;
    let mut last = len - 2;
    let same = cmp(lo, hi) == Equal;
    let mut k = first;
    while k <= last {
        let item = a[k];
        match cmp(item, lo) {
            Less => {
                if k != first {
                    a[k] = a[first];
                    a[first] = item;
                }
                first += 1;
            }
            Equal if same => {}
            _ if cmp(item, hi) == Greater => loop {
                let tail = a[last];
                match cmp(tail, hi) {
                    Greater => {
                        last -= 1;
                        if !same && last < k {
                            break;
                        }
                    }
                    _ => {
                        if cmp(tail, lo) == Less {
                            a[k] = a[first];
                            a[first] = tail;
                            first += 1;
                        } else {
                            a[k] = tail;
                        }
                        a[last] = item;
                        last -= 1;
                        break;
                    }
                }
            },
            _ => {}
        }
        k += 1;
    }

    a[0] = a[first - 1];
    a[first - 1] = lo;
    a[len - 1] = a[last + 1];
    a[last + 1] = hi;
    sort(&mut a[..first - 1], times);
    sort(&mut a[last + 2..], times);
    if same {
        return;
    }

    if first < pos[0] && last > pos[4] {
        while cmp(a[first], lo) == Equal {
            first += 1;
        }
        while cmp(a[last], hi) == Equal {
            last -= 1;
        }
        k = first;
        while k <= last {
            let item = a[k];
            if cmp(item, lo) == Equal {
                if k != first {
                    a[k] = a[first];
                    a[first] = item;
                }
                first += 1;
            } else if cmp(item, hi) == Equal {
                loop {
                    let tail = a[last];
                    if cmp(tail, hi) == Equal {
                        last -= 1;
                        if last < k {
                            break;
                        }
                    } else {
                        if cmp(tail, lo) == Less {
                            a[k] = a[first];
                            a[first] = tail;
                            first += 1;
                        } else {
                            a[k] = tail;
                        }
                        a[last] = item;
                        last -= 1;
                        break;
                    }
                }
            }
            k += 1;
        }
    }
    if first <= last {
        sort(&mut a[first..=last], times);
    }
}
