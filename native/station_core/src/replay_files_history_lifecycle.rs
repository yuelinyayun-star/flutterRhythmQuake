use std::time::{Duration, Instant};

/// One persistence lifecycle. A frontend serializes file requests and sends
/// acknowledgments, but cannot own or extend these deadlines independently.
#[derive(Default)]
pub(crate) struct Saves {
    timer: Option<Instant>,
    requested: bool,
    active: Option<u64>,
    ticket: u64,
    closed: bool,
}

#[derive(Clone, Copy)]
pub(crate) enum Signal {
    Report,
    Station,
    Timer,
    Now { cancel_timer: bool, blocked: bool },
    Ack { id: u64, saved: bool },
    Close { blocked: bool },
}

impl Saves {
    pub(crate) fn deadline(&self) -> Option<Instant> {
        self.timer
    }

    pub(crate) fn advance(&mut self, now: Instant, signal: Signal) -> Option<u64> {
        match signal {
            Signal::Ack { id, saved } if self.active == Some(id) => {
                self.active = None;
                // The old save loop stopped on failure even if a new request
                // was made during I/O; a later actual request can retry.
                if saved && self.requested {
                    return self.start();
                }
            }
            Signal::Ack { .. } => {}
            _ if self.closed => {}
            Signal::Report => self.timer = Some(now + Duration::from_millis(250)),
            Signal::Station => {
                self.timer.get_or_insert(now + Duration::from_secs(2));
            }
            Signal::Timer => {
                if self.timer.is_some_and(|due| due <= now) {
                    self.timer = None;
                    return self.advance(
                        now,
                        Signal::Now {
                            cancel_timer: false,
                            blocked: false,
                        },
                    );
                }
            }
            Signal::Now {
                cancel_timer,
                blocked,
            } => {
                if cancel_timer {
                    self.timer = None;
                }
                self.requested = true;
                if !blocked && self.active.is_none() {
                    return self.start();
                }
            }
            Signal::Close { blocked } => {
                let start = self.advance(
                    now,
                    Signal::Now {
                        cancel_timer: true,
                        blocked,
                    },
                );
                self.closed = true;
                return start;
            }
        }
        None
    }

    fn start(&mut self) -> Option<u64> {
        self.ticket = self
            .ticket
            .checked_add(1)
            .expect("history save ticket exhausted");
        self.active = Some(self.ticket);
        self.requested = false;
        self.active
    }
}

#[cfg(test)]
mod tests {
    use super::{Saves, Signal::*};
    use std::time::{Duration, Instant};

    #[test]
    fn two_triggers_share_one_timer_and_report_replaces_station_deadline() {
        let t = Instant::now();
        let at = |ms| t + Duration::from_millis(ms);
        let mut m = Saves::default();
        m.advance(at(0), Station);
        m.advance(at(10), Station);
        assert_eq!(m.deadline(), Some(at(2000)));
        for time in [50, 150, 200, 275] {
            m.advance(at(time), Report);
        }
        m.advance(at(300), Station);
        assert_eq!(m.advance(at(524), Timer), None);
        assert_eq!(m.advance(at(525), Timer), Some(1));
        assert_eq!(m.advance(at(526), Timer), None);
    }

    #[test]
    fn in_flight_coalesces_and_close_flushes_even_if_already_active() {
        let t = Instant::now();
        let mut m = Saves::default();
        assert_eq!(
            m.advance(
                t,
                Now {
                    cancel_timer: false,
                    blocked: false
                }
            ),
            Some(1)
        );
        assert_eq!(m.advance(t, Close { blocked: false }), None);
        assert_eq!(
            m.advance(
                t,
                Ack {
                    id: 999,
                    saved: true
                }
            ),
            None
        );
        assert_eq!(m.advance(t, Ack { id: 1, saved: true }), Some(2));
        assert_eq!(m.advance(t, Ack { id: 2, saved: true }), None);
        assert_eq!(m.advance(t, Report), None);
        assert_eq!(m.deadline(), None);
    }

    #[test]
    fn failure_does_not_invent_retry_and_new_request_can_try_again() {
        let t = Instant::now();
        let mut m = Saves::default();
        assert_eq!(
            m.advance(
                t,
                Now {
                    cancel_timer: false,
                    blocked: false
                }
            ),
            Some(1)
        );
        assert_eq!(
            m.advance(
                t,
                Now {
                    cancel_timer: false,
                    blocked: false
                }
            ),
            None
        );
        assert_eq!(
            m.advance(
                t,
                Ack {
                    id: 1,
                    saved: false
                }
            ),
            None
        );
        assert_eq!(m.advance(t, Timer), None);
        assert_eq!(
            m.advance(
                t,
                Now {
                    cancel_timer: true,
                    blocked: false
                }
            ),
            Some(2)
        );
    }
}

use std::{
    collections::HashMap,
    io,
    sync::{Arc, Condvar, Mutex},
    thread::{self, JoinHandle},
};

type Notify = extern "C" fn(u64, u64);
type Lanes = (bool, HashMap<u64, Saves>);

/// A scheduler attached to the existing file Store. Only work tickets cross
/// the callback; this thread is never a file writer and owns no model payload.
pub(crate) struct Scheduler {
    shared: Arc<(Mutex<Lanes>, Condvar)>,
    thread: Option<JoinHandle<()>>,
    notify: Notify,
}

impl Scheduler {
    pub(crate) fn new(notify: Notify) -> io::Result<Self> {
        let shared = Arc::new((
            Mutex::new((false, HashMap::<u64, Saves>::new())),
            Condvar::new(),
        ));
        let worker = shared.clone();
        let thread = thread::Builder::new()
            .name("replay-history-clock".into())
            .spawn(move || {
                let (lock, wake) = &*worker;
                let mut state = lock.lock().unwrap();
                while !state.0 {
                    let next = state.1.values().filter_map(Saves::deadline).min();
                    match next {
                        None => state = wake.wait(state).unwrap(),
                        Some(at) => {
                            let now = Instant::now();
                            if at > now {
                                state = wake.wait_timeout(state, at - now).unwrap().0;
                                continue;
                            }
                            for (&generation, m) in &mut state.1 {
                                if let Some(id) = m.advance(now, Signal::Timer) {
                                    notify(generation, id);
                                }
                            }
                        }
                    }
                }
            })?;
        Ok(Self {
            shared,
            thread: Some(thread),
            notify,
        })
    }

    pub(crate) fn open(&self, generation: u64) -> io::Result<()> {
        let mut state = self.shared.0.lock().unwrap();
        match state.1.entry(generation) {
            std::collections::hash_map::Entry::Vacant(entry) => {
                entry.insert(Saves::default());
                Ok(())
            }
            _ => Err(io::Error::other("Replay history generation already exists")),
        }
    }

    pub(crate) fn command(&self, generation: u64, signal: Signal) -> io::Result<bool> {
        let mut state = self.shared.0.lock().unwrap();
        let m = state
            .1
            .get_mut(&generation)
            .ok_or_else(|| io::Error::other("Replay history generation unavailable"))?;
        if let Some(id) = m.advance(Instant::now(), signal) {
            (self.notify)(generation, id);
        }
        let active = m.active.is_some();
        if m.closed && !active {
            state.1.remove(&generation);
        }
        self.shared.1.notify_one();
        Ok(active)
    }
}
impl Drop for Scheduler {
    fn drop(&mut self) {
        self.shared.0.lock().unwrap().0 = true;
        self.shared.1.notify_one();
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

#[cfg(test)]
mod scheduler_tests {
    use super::{Scheduler, Signal::*};
    use std::{
        sync::{mpsc, Mutex},
        time::Duration,
    };

    static CALLBACK: Mutex<Option<mpsc::Sender<(u64, u64)>>> = Mutex::new(None);
    extern "C" fn notify(generation: u64, id: u64) {
        if let Some(send) = CALLBACK.lock().unwrap().as_ref() {
            let _ = send.send((generation, id));
        }
    }

    #[test]
    fn real_native_timer_and_close_do_not_cross_generations() {
        let (send, recv) = mpsc::channel();
        *CALLBACK.lock().unwrap() = Some(send);
        let scheduler = Scheduler::new(notify).unwrap();
        scheduler.open(10).unwrap();
        scheduler.open(11).unwrap();
        scheduler.command(10, Station).unwrap();
        scheduler.command(10, Close { blocked: false }).unwrap();
        assert_eq!(recv.recv_timeout(Duration::from_secs(1)).unwrap(), (10, 1));
        assert!(!scheduler.command(10, Ack { id: 1, saved: true }).unwrap());
        assert!(scheduler.command(10, Report).is_err());
        scheduler.command(11, Report).unwrap();
        assert_eq!(recv.recv_timeout(Duration::from_secs(1)).unwrap(), (11, 1));
        assert!(!scheduler
            .command(
                11,
                Ack {
                    id: 1,
                    saved: false
                }
            )
            .unwrap());
        assert!(recv.try_recv().is_err());
        drop(scheduler);
        *CALLBACK.lock().unwrap() = None;
    }
}
