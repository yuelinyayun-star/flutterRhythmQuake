//! The sole authority for a hosted retry/reload batch. Replacing a request
//! never queues another work item: each handle has one deadline and one worker.
use std::sync::{Arc, Condvar, Mutex};
use std::sync::atomic::{AtomicU64,Ordering};
use std::time::{Duration,Instant};

const RETRY:u8=1;
const RELOAD:u8=2;
const FORCE:u8=3;
#[derive(Default)]
struct Slot { item:Option<Request>, closed:bool }
struct Request { token:u64, kind:u8, when:Instant, notified:bool }
impl Slot {
    fn replace(&mut self,token:u64,kind:u8,now:Instant)->bool{
        if self.closed || token==0 || !matches!(kind, RETRY|RELOAD|FORCE){return false;}
        let delay=if kind==RETRY{Duration::from_secs(30)}else{Duration::from_millis(50)};
        let Some(when)=now.checked_add(delay) else{return false;};
        let kind=if kind==RELOAD && self.item.as_ref().is_some_and(|x|x.kind==FORCE){FORCE}else{kind};
        self.item=Some(Request{token,kind,when,notified:false});true
    }
    fn ready(&mut self,now:Instant)->Option<u64>{
        let item=self.item.as_mut()?;
        if self.closed || item.notified || now<item.when{return None;}
        item.notified=true;Some(item.token)
    }
    fn consume(&mut self,id:u64)->u8{
        if self.closed || !self.item.as_ref().is_some_and(|x|x.token==id && x.notified){return 0;}
        self.item.take().unwrap().kind
    }
    fn remaining(&self,now:Instant)->Option<Duration>{
        self.item.as_ref().filter(|x|!x.notified).map(|x|x.when.saturating_duration_since(now))
    }
}
type State=(Mutex<Slot>,Condvar);
pub struct ActionClock{state:Arc<State>,worker:std::thread::JoinHandle<()>}
fn next_token()->u64{
    static LAST:AtomicU64=AtomicU64::new(0);
    LAST.fetch_update(Ordering::Relaxed,Ordering::Relaxed,|v|v.checked_add(1)).map(|v|v+1).unwrap_or(0)
}
#[no_mangle]
pub extern "C" fn rq_hosted_action_clock_open_v1(cb:Option<extern "C" fn(u64)>)->*mut ActionClock{
    let Some(cb)=cb else{return std::ptr::null_mut();};
    let state=Arc::new((Mutex::new(Slot::default()),Condvar::new()));let pair=state.clone();
    let worker=std::thread::Builder::new().name("hosted-action-clock".into()).spawn(move||{
        let (m,cv)=&*pair;let mut s=m.lock().unwrap_or_else(|e|e.into_inner());
        loop{
            if s.closed{return;}
            let now=Instant::now();
            if let Some(id)=s.ready(now){drop(s);cb(id);s=m.lock().unwrap_or_else(|e|e.into_inner());continue;}
            s=match s.remaining(now){
                Some(d)=>cv.wait_timeout(s,d).unwrap_or_else(|e|e.into_inner()).0,
                None=>cv.wait(s).unwrap_or_else(|e|e.into_inner())
            };
        }
    });
    match worker{Ok(worker)=>Box::into_raw(Box::new(ActionClock{state,worker})),Err(_)=>std::ptr::null_mut()}
}
/// kind=1 retry, 2 reload, 3 forced reload. Only an outstanding force in the
/// same batch is sticky. Tokens are process-unique, so a posted async callback
/// cannot claim a successor request or a recreated session.
#[no_mangle]
pub unsafe extern "C" fn rq_hosted_action_clock_request_v1(ptr:*mut ActionClock,kind:u8)->u32{
    let Some(c)=(unsafe{ptr.as_ref()})else{return 0;};
    let (m,cv)=&*c.state;let mut s=m.lock().unwrap_or_else(|e|e.into_inner());
    let old=s.item.as_ref().filter(|i|!i.notified).map(|i|i.when);
    if !s.replace(next_token(),kind,Instant::now()){return 0;}
    if old.is_none_or(|prev|s.item.as_ref().is_some_and(|i|i.when<prev)){cv.notify_one();} 1
}
#[no_mangle]
pub unsafe extern "C" fn rq_hosted_action_clock_take_v1(ptr:*mut ActionClock,id:u64)->u8{
    let Some(c)=(unsafe{ptr.as_ref()})else{return 0;};
    c.state.0.lock().unwrap_or_else(|e|e.into_inner()).consume(id)
}
#[no_mangle]
pub unsafe extern "C" fn rq_hosted_action_clock_cancel_v1(ptr:*mut ActionClock){
    if let Some(c)=unsafe{ptr.as_ref()}{let(m,cv)=&*c.state;m.lock().unwrap_or_else(|e|e.into_inner()).item=None;cv.notify_one();}
}
/// Must not be called from the worker callback itself; production uses a
/// NativeCallable.listener (posts to its isolate and returns immediately).
#[no_mangle]
pub unsafe extern "C" fn rq_hosted_action_clock_close_v1(ptr:*mut ActionClock){
    if ptr.is_null(){return;}
    let c=unsafe{Box::from_raw(ptr)};let(m,cv)=&*c.state;
    {let mut s=m.lock().unwrap_or_else(|e|e.into_inner());s.closed=true;s.item=None;cv.notify_one();}
    let _=c.worker.join();
}
#[cfg(test)]
mod tests{
 use super::*;
 #[test]fn deadline_replace_force_and_late_fifo(){let now=Instant::now();let mut s=Slot::default();assert!(s.replace(1,FORCE,now));
  assert_eq!(s.ready(now+Duration::from_millis(49)),None);assert_eq!(s.ready(now+Duration::from_millis(50)),Some(1));assert_eq!(s.ready(now+Duration::from_millis(51)),None);
  assert!(s.replace(2,RELOAD,now));assert_eq!(s.consume(1),0);assert_eq!(s.consume(2),0);assert_eq!(s.ready(now+Duration::from_millis(50)),Some(2));
  assert_eq!(s.consume(2),FORCE);assert_eq!(s.consume(2),0);assert!(s.replace(3,RELOAD,now));assert_eq!(s.ready(now+Duration::from_millis(50)),Some(3));assert_eq!(s.consume(3),RELOAD);}
 #[test]fn retry_and_cancel(){let now=Instant::now();let mut s=Slot::default();s.replace(10,RETRY,now);assert_eq!(s.ready(now+Duration::from_millis(29999)),None);
  assert_eq!(s.ready(now+Duration::from_secs(30)),Some(10));s.item=None;assert_eq!(s.consume(10),0);s.replace(11,RETRY,now);
  assert_eq!(s.ready(now+Duration::from_secs(30)),Some(11));assert_eq!(s.consume(11),RETRY);}
 #[test]fn one_slot_under_burst(){let now=Instant::now();let mut s=Slot::default();for token in 1..=30_000{s.replace(token,if token==90{FORCE}else{RELOAD},now);}
   assert_eq!(s.ready(now+Duration::from_millis(51)),Some(30_000));assert_eq!(s.consume(29_999),0);assert_eq!(s.consume(30_000),FORCE);}
}
