//! One Windows host session per Flutter engine. The host holds reply sinks,
//! never the authoritative busy/cancel/finish decision.
use std::{collections::HashMap, sync::{Arc,Mutex,OnceLock,atomic::{AtomicBool,Ordering}}};
#[derive(Default)] struct Slot { next:u64, active:Option<(u64,Arc<AtomicBool>)> }
#[derive(Default)] struct Book { next:u64,sessions:HashMap<u64,Slot> }
impl Book {
    fn open(&mut self)->u64 {
        let Some(id)=self.next.checked_add(1) else{return 0;};
        self.next=id; self.sessions.insert(id,Slot::default()); id
    }
    fn begin(&mut self,id:u64)->u64{
        let Some(s)=self.sessions.get_mut(&id) else{return 0;};
        if s.active.is_some(){return 0;}
        let Some(t)=s.next.checked_add(1) else{return 0;};s.next=t;
        s.active=Some((t,Arc::new(AtomicBool::new(true))));t
    }
    fn lease(&self,id:u64,t:u64)->Option<Arc<AtomicBool>>{
        let (token,lease)=self.sessions.get(&id)?.active.as_ref()?;
        (*token==t).then(||Arc::clone(lease))
    }
    fn finish(&mut self,id:u64,t:u64)->bool{
        let Some(slot)=self.sessions.get_mut(&id) else{return false;};
        if !slot.active.as_ref().is_some_and(|(a,_)| *a==t){return false;}
        if let Some((_,lease))=slot.active.take(){lease.store(false,Ordering::Release);}
        true
    }
    fn abort(&mut self,id:u64)->u64{
        let Some((t,lease))=self.sessions.get_mut(&id).and_then(|s|s.active.take()) else{return 0;};
        lease.store(false,Ordering::Release);t
    }
    fn close(&mut self,id:u64)->u64{let active=self.abort(id);self.sessions.remove(&id);active}
}
fn lock()->std::sync::MutexGuard<'static,Book>{
    static ALL:OnceLock<Mutex<Book>>=OnceLock::new();
    ALL.get_or_init(||Mutex::new(Book::default())).lock().unwrap_or_else(|e|e.into_inner())
}
pub(super) fn lease(id:u64,token:u64)->Option<Arc<AtomicBool>>{lock().lease(id,token)}
#[no_mangle] pub extern "C" fn rq_windows_sapi_session_open_v1()->u64{lock().open()}
#[no_mangle] pub extern "C" fn rq_windows_sapi_session_begin_v1(id:u64)->u64{lock().begin(id)}
#[no_mangle] pub extern "C" fn rq_windows_sapi_session_finish_v1(id:u64,t:u64)->u32{u32::from(lock().finish(id,t))}
#[no_mangle] pub extern "C" fn rq_windows_sapi_session_cancel_v1(id:u64)->u64{lock().abort(id)}
#[no_mangle] pub extern "C" fn rq_windows_sapi_session_close_v1(id:u64)->u64{lock().close(id)}

#[cfg(test)] mod tests {
 use super::*;
 #[test] fn interleaved_sessions_cancel_only_self(){
  let mut b=Book::default();let a=b.open();let z=b.open();let x=b.begin(a);let y=b.begin(z);
  let lx=b.lease(a,x).unwrap();let ly=b.lease(z,y).unwrap();
  assert_eq!(b.begin(a),0);assert_eq!(b.abort(a),x);
  assert!(!lx.load(Ordering::Acquire));assert!(ly.load(Ordering::Acquire));
  let xx=b.begin(a);assert_ne!(x,xx);assert!(!b.finish(a,x));assert!(b.finish(z,y));assert!(b.finish(a,xx));assert!(!b.finish(a,xx));
 }
 #[test] fn repeated_cancel_close_and_late_callbacks(){
  let mut b=Book::default();let a=b.open();let x=b.begin(a);let l=b.lease(a,x).unwrap();
  assert_eq!(b.close(a),x);assert_eq!(b.close(a),0);assert_eq!(b.abort(a),0);assert_eq!(b.begin(a),0);assert!(!l.load(Ordering::Acquire));assert!(!b.finish(a,x));assert!(b.sessions.is_empty());
 }
 #[test] fn stale_ids_cannot_reactivate(){let mut b=Book::default();let a=b.open();let x=b.begin(a);
  assert_eq!(b.abort(a),x);assert_eq!(b.abort(a),0);assert!(b.lease(a,x).is_none());assert_eq!(b.begin(0),0);}
}
