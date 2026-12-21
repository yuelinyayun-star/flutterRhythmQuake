//! Exact JMA2001 / Jeffreys-Bullen curves for display, not the HYP locator.
//! No Dart/FFI entrypoints: all state is owned by the unified event session.
use serde_json::value::RawValue;
use std::{collections::HashMap, sync::OnceLock};

const ASSET: &[u8] = include_bytes!("../../../assets/travel_times.json");
pub(super) const SWITCH_KM: f64 = 2000.0;

pub(super) struct Tables {
    pub jma: Table,
    pub jb: Table,
}

impl Tables {
    pub fn get() -> Result<&'static Self, &'static str> {
        static CACHE: OnceLock<Result<Tables, String>> = OnceLock::new();
        CACHE
            .get_or_init(|| Self::parse(ASSET))
            .as_ref()
            .map_err(String::as_str)
    }

    fn parse(bytes: &[u8]) -> Result<Self, String> {
        type Fields<'a> = HashMap<&'a str, &'a RawValue>;
        let data: HashMap<&str, Fields> =
            serde_json::from_slice(bytes).map_err(|e| e.to_string())?;
        let decode = |name: &str| {
            let fields = data.get(name).ok_or_else(|| format!("missing {name}"))?;
            let field = |k: &str| {
                fields
                    .get(k)
                    .map(|v| v.get())
                    .ok_or_else(|| format!("missing {name}.{k}"))
            };
            let axis = |k: &str| {
                let a: Vec<f64> = serde_json::from_str(field(k)?).map_err(|e| e.to_string())?;
                if a.len() < 2 || !a.windows(2).all(|p| p[0] < p[1]) {
                    return Err(format!("invalid {name}.{k} axis"));
                }
                Ok(a)
            };
            let depths = axis("depths")?;
            let distances = axis("distances")?;
            let rows = |k: &str| {
                let x: Vec<Vec<f64>> =
                    serde_json::from_str(field(k)?).map_err(|e| e.to_string())?;
                if x.len() != depths.len() || x.iter().any(|r| r.len() != distances.len()) {
                    return Err(format!("invalid {name}.{k} dimensions"));
                }
                Ok(x)
            };
            Ok::<_, String>(Table {
                times: [rows("p_times")?, rows("s_times")?],
                depths,
                distances,
            })
        };
        Ok(Self {
            jma: decode("jma2001")?,
            jb: decode("jb")?,
        })
    }

    pub fn arrivals(&self, depth: f64, km: f64) -> [f64; 2] {
        let table = if km <= SWITCH_KM { &self.jma } else { &self.jb };
        [Phase::P, Phase::S].map(|phase| table.curve(phase, depth).arrival(km))
    }
}

#[derive(Clone, Copy)]
pub(super) enum Phase {
    P,
    S,
}

pub(super) struct Table {
    depths: Vec<f64>,
    distances: Vec<f64>,
    times: [Vec<Vec<f64>>; 2],
}

// Only the two input axes are strictly increasing. Interpolated time rows
// may be flat, non-monotone or extrapolated. Never binary-search those.
fn bracket(axis: &[f64], value: f64) -> usize {
    1 + axis[1..axis.len() - 1].partition_point(|&v| v < value)
}

fn nonnegative(value: f64) -> f64 {
    if value < 0.0 {
        0.0
    } else {
        value
    }
}

impl Table {
    pub fn curve(&self, phase: Phase, depth: f64) -> Curve<'_> {
        let depth = nonnegative(depth);
        let i = bracket(&self.depths, depth);
        let rows = &self.times[phase as usize];
        Curve {
            distances: &self.distances,
            lower: &rows[i - 1],
            upper: &rows[i],
            k1: self.depths[i] - depth,
            k2: depth - self.depths[i - 1],
        }
    }
}

pub(super) struct Curve<'a> {
    distances: &'a [f64],
    lower: &'a [f64],
    upper: &'a [f64],
    k1: f64,
    k2: f64,
}

impl<'a> Curve<'a> {
    fn at(&self, j: usize) -> f64 {
        (self.k1 * self.lower[j] + self.k2 * self.upper[j]) / (self.k1 + self.k2)
    }

    pub fn arrival(&self, km: f64) -> f64 {
        let km = nonnegative(km);
        let j = bracket(self.distances, km);
        let upper = self.at(j);
        let k = (upper - self.at(j - 1)) / (self.distances[j] - self.distances[j - 1]);
        let b = upper - k * self.distances[j];
        k * km + b
    }

    pub fn cursor(self) -> Cursor<'a> {
        Cursor::new(self)
    }
}

/// Each cursor belongs to one immutable (table, phase, event depth).
/// For nondecreasing queries every skipped column was strictly below the
/// previous query; ties still pick the first crossing. Seek back resets it.
pub(super) struct Cursor<'a> {
    curve: Curve<'a>,
    first: f64,
    previous: f64,
    j: usize,
    lo: f64,
    hi: f64,
}

impl<'a> Cursor<'a> {
    fn new(curve: Curve<'a>) -> Self {
        let first = curve.at(0);
        let hi = curve.at(1);
        Self {
            curve,
            first,
            previous: 0.0,
            j: 1,
            lo: first,
            hi,
        }
    }

    /// (surface progress, distance in km), preserving Dart arithmetic order.
    pub fn sample(&mut self, time: f64) -> (f64, f64) {
        let time = nonnegative(time);
        if time < self.previous || self.previous.is_nan() || time.is_nan() {
            self.j = 1;
            self.lo = self.first;
            self.hi = self.curve.at(1);
        }
        self.previous = time;
        if time <= self.first {
            return (
                if self.first > 0.0 {
                    time / self.first
                } else {
                    0.0
                },
                0.0,
            );
        }
        let d = self.curve.distances;
        while self.j < d.len() - 1 && self.hi < time {
            self.lo = self.hi;
            self.j += 1;
            self.hi = self.curve.at(self.j);
        }
        let k = (d[self.j] - d[self.j - 1]) / (self.hi - self.lo);
        let b = d[self.j] - k * self.hi;
        (1.0, k * time + b)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // Companion Dart test uses the production TravelTimeService on the same
    // input. Canonicalize only NaN payloads; signed zero must stay distinct.
    #[test]
    fn dart_parity_full_asset_and_edge_cases() {
        use sha2::{Digest, Sha256};
        let tables = Tables::get().unwrap();
        let mut hash = Sha256::new();
        let mut count = 0;
        for t in [&tables.jma, &tables.jb] {
            for phase in [Phase::P, Phase::S] {
                let mut row = |depth: f64, node: Option<usize>| {
                    let mut cursor = t.curve(phase, depth).cursor();
                    let mut check = |km: f64, raw: Option<f64>| {
                        let arrival = cursor.curve.arrival(km);
                        let (progress, km) = cursor.sample(raw.unwrap_or(arrival));
                        for v in [arrival, progress, km] {
                            let bits = if v.is_nan() {
                                0x7ff8000000000000
                            } else {
                                v.to_bits()
                            };
                            hash.update(bits.to_le_bytes());
                        }
                        count += 1;
                    };
                    if let Some(i) = node {
                        for (j, &km) in t.distances.iter().enumerate() {
                            check(km, Some(t.times[phase as usize][i][j]));
                        }
                    } else {
                        for km in [
                            -1.,
                            -0.,
                            t.distances.last().unwrap() + 10.,
                            f64::NAN,
                            f64::INFINITY,
                        ] {
                            check(km, None);
                        }
                        for pair in t.distances.windows(2).step_by(7) {
                            check((pair[0] + pair[1]) / 2., None);
                        }
                    }
                };
                for (i, &depth) in t.depths.iter().enumerate() {
                    row(depth, Some(i));
                }
                for depth in [
                    -1.,
                    -0.,
                    t.depths.last().unwrap() + 10.,
                    f64::NAN,
                    f64::INFINITY,
                ] {
                    row(depth, None);
                }
                for pair in t.depths.windows(2) {
                    row((pair[0] + pair[1]) / 2., None);
                }
            }
        }
        let actual = format!("{:x}", hash.finalize());
        println!("{count} triples: {actual}");
        assert_eq!(
            actual,
            "2cf5060057d680d3f973e5f958fd878419717265cb2a37cbcadb40b204f71c66"
        );
    }

    #[test]
    fn invalid_assets_fail_instead_of_returning_empty_waves() {
        assert!(Tables::parse(b"{}").is_err());
        let malformed =
            br#"{"jma2001":{"depths":[0,1],"distances":[0,1],"p_times":[[1],[1]],"s_times":[]}}"#;
        assert!(Tables::parse(malformed).is_err());
        let duplicate = br#"{"jma2001":{"depths":[0,0],"distances":[0,1]}}"#;
        assert!(Tables::parse(duplicate).is_err());
    }

    #[test]
    fn first_crossing_including_ties_reverse_seek_and_non_monotone_rows() {
        let curve = Curve {
            distances: &[0., 1., 2., 3., 4.],
            lower: &[1., 3., 3., 2., 4.],
            upper: &[1., 3., 3., 2., 4.],
            k1: 1.,
            k2: 0.,
        };
        let mut cursor = curve.cursor();
        for (time, km) in [(3., 1.), (3.5, 3.75), (2., 0.5), (3., 1.), (5., 4.5)] {
            assert_eq!(cursor.sample(time), (1., km));
        }
        assert!(cursor.sample(f64::NAN).1.is_nan());
        assert_eq!(cursor.sample(0.5), (0.5, 0.));
        assert_eq!(cursor.sample(3.), (1., 1.));
    }
}
