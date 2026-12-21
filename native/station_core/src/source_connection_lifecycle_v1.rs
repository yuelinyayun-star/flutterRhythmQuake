//! Connection gate for all Dart host entrypoints. Fixed ABI: the caller owns
//! a zeroed 5-word scratch state for this connection; Rust is its only writer.
//! No retained pointers, allocations, global lock, timers or per-event JSON.
const DATE_LIMIT:i128=8_640_000_000_000_000_000;
fn state(a:&[i64;5])->i64 {if a[0]!=0 {1} else if a[1]!=0 {2} else {0}}
fn date_sum(x:i64,y:i64)->Option<i64>{let sum=x as i128+y as i128;if(-DATE_LIMIT..=DATE_LIMIT).contains(&sum){Some(sum as i64)}else{None}}
pub fn transition(a:&mut[i64;5],op:u32,x:i64,y:i64,z:i64)->i64{match op{
 0=>1,
 1=>{let Some(n)=a[0].checked_add(1)else{return -3};a[0]=n;1}
 2=>{if a[0]<=0{return -2}a[0]-=1;if x!=0{a[1]=1}state(a)}
 3=>state(a),
 4=>{a[2]=x;a[3]=0;a[4]=1;1}
 5=>{let old=a[2];let flags=a[4];a[2]=x;a[4]|=1;
     if flags&1!=0 && x as i128-old as i128>y as i128*2{
       let Some(resume)=date_sum(x,z)else{return -3};a[3]=resume;a[4]|=2;
     }
     i64::from(a[4]&2==0||x>=a[3])}
 6=>{let Some(deadline)=date_sum(x,y)else{return -3};a[2]=deadline;a[4]|=4;1}
 7=>{if a[4]&4==0{return -2}if x as i128-a[2] as i128>5_000_000 {2_000_000}else{0}}
 _=>-1,
}}
#[no_mangle]pub extern "C" fn rq_source_connection_lifecycle_word_count_v1()->u32{5}
/// # Safety
/// A live 8-byte-aligned, zero-initialized 5-i64 array exclusive to this call.
/// No access to its contents by any other thread until this synchronous return.
#[no_mangle]pub unsafe extern "C" fn rq_source_connection_lifecycle_v1(p:*mut[i64;5],op:u32,x:i64,y:i64,z:i64)->i64{let Some(s)=(unsafe{p.as_mut()})else{return -1};transition(s,op,x,y,z)}
#[cfg(target_arch="wasm32")]static mut SCRATCH:[i64;5]=[0;5];
#[cfg(target_arch="wasm32")]#[no_mangle]pub extern "C" fn rq_source_connection_lifecycle_scratch_v1()->*mut[i64;5]{&raw mut SCRATCH}
#[cfg(test)]mod tests{use super::*;
 #[test]fn barrier(){let mut a=[0;5];assert_eq!(transition(&mut a,3,0,0,0),0);transition(&mut a,1,0,0,0);transition(&mut a,1,0,0,0);assert_eq!(transition(&mut a,2,1,0,0),1);assert_eq!(transition(&mut a,2,0,0,0),2);transition(&mut a,1,0,0,0);assert_eq!(transition(&mut a,2,0,0,0),2);assert_eq!(transition(&mut a,2,0,0,0),-2);}
 #[test]fn wake(){let mut a=[0;5];transition(&mut a,4,0,0,0);for (n,w) in [(20,1),(41,0),(44,0),(46,1),(40,0)]{assert_eq!(transition(&mut a,5,n,10,5),w)}transition(&mut a,4,40,0,0);assert_eq!(transition(&mut a,5,41,10,5),1);}
 #[test]fn timeout(){let mut a=[0;5];transition(&mut a,6,-100,90,0);assert_eq!(transition(&mut a,7,4_999_990,0,0),0);assert_eq!(transition(&mut a,7,4_999_991,0,0),2_000_000);assert_eq!(transition(&mut a,6,DATE_LIMIT as i64,1,0),-3);}
}