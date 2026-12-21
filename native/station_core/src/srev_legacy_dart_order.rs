// Copyright (c) 2011, the Dart project authors.
// Rust adaptation of Dart SDK 3.13.5 lib/internal/sort.dart. BSD-3-Clause.
// See ../THIRD_PARTY_NOTICES.txt for the full license and disclaimer.
//
// This is compatibility policy, not a sorter choice: the Dart VM list sort
// changes the permutation of comparator-equal candidates above 33 elements.

use std::cmp::Ordering::{self, Equal, Greater, Less};

pub(super) fn sort_indices(a: &mut [usize], compare: impl Fn(usize, usize) -> Ordering) {
    let mut partitions = vec![(0isize, a.len() as isize - 1)];
    while let Some((left, right)) = partitions.pop() {
        if right <= left {
            continue;
        }
        if right - left <= 32 {
            for i in left + 1..=right {
                let el = a[i as usize];
                let mut j = i;
                while j > left && compare(a[(j - 1) as usize], el) == Greater {
                    a[j as usize] = a[(j - 1) as usize];
                    j -= 1;
                }
                a[j as usize] = el;
            }
            continue;
        }

        let sixth = (right - left + 1) / 6;
        let i1 = left + sixth;
        let i5 = right - sixth;
        let i3 = left + (right - left) / 2;
        let i2 = i3 - sixth;
        let i4 = i3 + sixth;
        let mut samples = [i1, i2, i3, i4, i5].map(|i| a[i as usize]);
        for (x, y) in [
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
            if compare(samples[x], samples[y]) == Greater {
                samples.swap(x, y);
            }
        }
        let [el1, pivot1, el3, pivot2, el5] = samples;
        a[i1 as usize] = el1;
        a[i3 as usize] = el3;
        a[i5 as usize] = el5;
        a[i2 as usize] = a[left as usize];
        a[i4 as usize] = a[right as usize];
        let mut less = left + 1;
        let mut great = right - 1;
        let equal = compare(pivot1, pivot2) == Equal;
        let mut k = less;
        while k <= great {
            let ak = a[k as usize];
            let low = compare(ak, pivot1);
            if low == Less {
                if k != less {
                    a[k as usize] = a[less as usize];
                    a[less as usize] = ak;
                }
                less += 1;
            } else if (equal && low == Greater) || (!equal && compare(ak, pivot2) == Greater) {
                loop {
                    let high = compare(a[great as usize], pivot2);
                    if high == Greater {
                        great -= 1;
                        if !equal && great < k {
                            break;
                        }
                    } else {
                        if compare(a[great as usize], pivot1) == Less {
                            a[k as usize] = a[less as usize];
                            a[less as usize] = a[great as usize];
                            less += 1;
                        } else {
                            a[k as usize] = a[great as usize];
                        }
                        a[great as usize] = ak;
                        great -= 1;
                        break;
                    }
                }
            }
            k += 1;
        }

        a[left as usize] = a[(less - 1) as usize];
        a[(less - 1) as usize] = pivot1;
        a[right as usize] = a[(great + 1) as usize];
        a[(great + 1) as usize] = pivot2;
        let left_part = (left, less - 2);
        let right_part = (great + 2, right);
        if !equal {
            // The side partitions do not touch these indices. Operating here
            // first lets the iterative stack retain the SDK recursion order.
            if less < i1 && great > i5 {
                while compare(a[less as usize], pivot1) == Equal {
                    less += 1;
                }
                while compare(a[great as usize], pivot2) == Equal {
                    great -= 1;
                }
                let mut k = less;
                while k <= great {
                    let ak = a[k as usize];
                    if compare(ak, pivot1) == Equal {
                        if k != less {
                            a[k as usize] = a[less as usize];
                            a[less as usize] = ak;
                        }
                        less += 1;
                    } else if compare(ak, pivot2) == Equal {
                        loop {
                            if compare(a[great as usize], pivot2) == Equal {
                                great -= 1;
                                if great < k {
                                    break;
                                }
                            } else {
                                if compare(a[great as usize], pivot1) == Less {
                                    a[k as usize] = a[less as usize];
                                    a[less as usize] = a[great as usize];
                                    less += 1;
                                } else {
                                    a[k as usize] = a[great as usize];
                                }
                                a[great as usize] = ak;
                                great -= 1;
                                break;
                            }
                        }
                    }
                    k += 1;
                }
            }
            partitions.push((less, great));
        }
        partitions.push(right_part);
        partitions.push(left_part);
    }
}
