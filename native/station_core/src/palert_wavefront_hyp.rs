//! Explicit opt-in P-Alert Route A shadow. No production caller, no S/P switch,
//! amplitude inversion, quiet loss or modification of existing detection.
use crate::palert_srev::PAlertSrev;
use std::collections::{VecDeque,HashSet};
const TABLE:&[u8;2*141*1501*4]=include_bytes!("../vendor/srev-detector/src/taiwan_wu2007.bin");
const H:[usize;7]=[5,20,40,60,100,150,200];
const SNR:f64=1.25;
type XY=[f64;2];type Cell=(i32,i32);
#[derive(Clone,Copy,Debug)] pub struct Association { pub station:usize,pub trigger_ms:i64 }
#[derive(Clone,Copy,Debug)] struct Pick { j:usize,lo:i64,hi:i64,seen:i64,pga:f64,floor:f64 }
#[derive(Clone)]
struct Frame { t:i64,values:Vec<Option<f64>>,floor:Vec<f64> }
#[derive(Debug,Clone,Copy,PartialEq,Eq)] pub enum HorizontalStatus { Converged,Weak }
#[derive(Debug,Clone,Copy,PartialEq,Eq)] pub enum DepthStatus { Point,Range,Weak }
#[derive(Debug,Clone,Copy,PartialEq,Eq)] pub enum Reason { Cells,Ambiguity,HorizontalResidual,HorizontalGap,HorizontalWeak,DepthPicks,DepthGap,NearShaken,NoProfile,Boundary,DepthRms,AbsoluteSpan,RelativeSpan }
#[derive(Debug)] pub struct Estimate {
 pub lat:f64,pub lon:f64,pub depth_km:Option<usize>,pub t0_ms:i64,
 pub depth_origin_ms:Option<i64>,pub horizontal_status:HorizontalStatus,pub depth_status:DepthStatus,
 pub horizontal_reasons:Vec<Reason>,pub depth_reasons:Vec<Reason>,
 pub range_km:Vec<[f64;2]>,pub nominal_profile:Vec<[f64;2]>,
 pub point_km:Option<usize>,pub p90_s:f64,pub ambiguity_km:f64,pub horizontal_gap_deg:f64,
 pub horizontal_indices:Vec<usize>,pub depth_indices:Vec<usize>,pub horizontal_origin_ms:i64,
 pub nuisance_depth_km:usize,pub horizontal_cost:f64,pub depth_costs:Vec<f64>,
}
/// One instance per event/catalogue. Feed actual scalar frames, then visible associations.
/// Caller must explicitly enable; no instance is constructed by default runtime.
pub struct WavefrontShadow {
 stations:Vec<XY>,noise:Vec<VecDeque<(i64,f64)>>,frames:VecDeque<Frame>,
 last:Option<i64>,seen:HashSet<usize>,first:Vec<Pick>,late:Vec<(Cell,Vec<Pick>)>,
 start:Option<i64>,shaken:Vec<bool>,
}
fn cell(x:XY)->Cell{((x[0]/0.2).floor() as i32,(x[1]/0.2).floor() as i32)}
impl WavefrontShadow {
 pub fn new(enabled:bool,stations:Vec<XY>)->Option<Self>{
  if !enabled||stations.is_empty()||stations.iter().any(|s|!s[0].is_finite()||!s[1].is_finite()||s[0].abs()>90.||s[1].abs()>180.){return None}
  let n=stations.len();Some(Self{stations,noise:vec![VecDeque::new();n],frames:VecDeque::new(),last:None,seen:HashSet::new(),first:vec![],late:vec![],start:None,shaken:vec![false;n]})
 }
 /// Fork a clean event from the causal stream. No prior event picks or peak
 /// flags survive; pre-trigger raw frames/floors remain available to observe.
 pub(crate) fn fork_event(&self,since:i64)->Self{
  let n=self.stations.len();let mut shaken=vec![false;n];
  for f in self.frames.iter().filter(|f|f.t>=since){
   for (j,v) in f.values.iter().enumerate(){if v.is_some_and(|v|v>=(SNR*f.floor[j]).max(0.40)){shaken[j]=true;}}
  }
  Self{stations:self.stations.clone(),noise:self.noise.clone(),frames:self.frames.clone(),last:self.last,
   seen:HashSet::new(),first:vec![],late:vec![],start:None,shaken}
 }
 /// Pre-insertion floor, ordinary sensitivity. None/nonfinite/negative is missing.
 pub fn ingest(&mut self,t:i64,pga:&[Option<f64>])->Option<Vec<f64>>{
  if pga.len()!=self.stations.len()||self.last.is_some_and(|x|t<=x){return None}
  if self.last.is_some_and(|x|t-x>120_000){self.noise.iter_mut().for_each(|h|h.clear());}
  let mut f=Vec::with_capacity(pga.len());let mut values=Vec::with_capacity(pga.len());
  for (j,v) in pga.iter().enumerate(){let h=&mut self.noise[j];while h.front().is_some_and(|x|x.0<t-90_000){h.pop_front();}
   let floor=PAlertSrev::floor(h);f.push(floor);
   let v=v.filter(|x|x.is_finite()&&*x>=0.);
   if let Some(x)=v{h.push_back((t,x));if x>=(SNR*floor).max(0.40){self.shaken[j]=true}}
   values.push(v);
  }
  self.last=Some(t);self.frames.push_back(Frame{t,values,floor:f.clone()});
  // Bounded raw scalar history; accepted trigger intervals are retained separately.
  while self.frames.front().is_some_and(|x|x.t<t-180_000){self.frames.pop_front();}
  Some(f)
 }
 pub fn observe(&mut self,stamp:i64,associations:&[Association]){
  let mut new=vec![];
  for a in associations {
   if a.station>=self.stations.len()||!self.seen.insert(a.station)||a.trigger_ms>stamp{continue}
   let Some(i)=self.frames.iter().position(|f|f.t==a.trigger_ms) else{continue};
   if i==0{continue}
   let f=&self.frames[i];let prev=&self.frames[i-1];if f.t-prev.t>6000{continue}
   let (Some(pga),Some(_))=(f.values[a.station],prev.values[a.station])else{continue};
   let p=Pick{j:a.station,lo:prev.t,hi:f.t,seen:stamp,pga,floor:f.floor[a.station]};
   self.first.push(p);new.push(p);
  }
  if self.start.is_none(){self.start=new.iter().map(|p|p.hi).min()}
  let Some(start)=self.start else{return};
  new.sort_by_key(|p|(p.hi,p.j));
  for p in new{let dt=p.hi-start;if dt<=10_000||dt>35_000{continue}
   let c=cell(self.stations[p.j]);if let Some((_,v))=self.late.iter_mut().find(|(k,_)|*k==c){
    if v.len()<2&&(p.hi-v[0].hi).abs()<=2000&&p.seen-v[0].seen<=2000{v.push(p)}
   }else{self.late.push((c,vec![p]))}
  }
 }
 fn support(&self,stamp:i64)->Option<(Vec<Pick>,Vec<Pick>,i64)>{
  let start=self.start?;let cut=stamp.min(start+10_000);
  let mut h=self.first.iter().copied().filter(|p|p.hi<=start+10_000&&p.seen<=stamp).collect::<Vec<_>>();
  let cells=h.iter().map(|p|cell(self.stations[p.j])).collect::<HashSet<_>>();
  for (c,ps) in &self.late {if !cells.contains(c){h.extend(ps.iter().copied().filter(|p|p.seen<=stamp));}}
  let e=self.first.iter().copied().filter(|p|p.hi<=cut&&p.seen<=cut).collect::<Vec<_>>();Some((h,e,start))
 }
 pub fn estimate(&self,stamp:i64)->Option<Estimate>{
  let (h,e,start)=self.support(stamp)?;if h.len()<3{return None}
  solve(&self.stations,&h,&e,start,&self.shaken)
 }
}
fn distance(a:XY,b:XY)->f64{
 let (a0,a1,b0,b1)=(a[0].to_radians(),a[1].to_radians(),b[0].to_radians(),b[1].to_radians());
 6378.137*(a0.sin()*b0.sin()+a0.cos()*b0.cos()*(b1-a1).cos()).clamp(-1.,1.).acos()
}
fn az(a:XY,b:XY)->f64{let (a0,a1,b0,b1)=(a[0].to_radians(),a[1].to_radians(),b[0].to_radians(),b[1].to_radians());let q=b1-a1;(q.sin()*b0.cos()).atan2(a0.cos()*b0.sin()-a0.sin()*b0.cos()*q.cos()).to_degrees().rem_euclid(360.)}
fn gap(a:XY,points:&[XY])->f64{if points.is_empty(){return 360.}let mut v=points.iter().map(|&b|az(a,b)).collect::<Vec<_>>();v.sort_by(f64::total_cmp);v.windows(2).map(|x|x[1]-x[0]).fold(v[0]+360.-v[v.len()-1],f64::max)}
fn tt(h:usize,d:f64)->f64{let x=d/2.;let i=(x.floor() as usize).min(1499);let off=(h/5*1501+i)*4;let a=f32::from_le_bytes(TABLE[off..off+4].try_into().unwrap()) as f64;let b=f32::from_le_bytes(TABLE[off+4..off+8].try_into().unwrap()) as f64;a+(b-a)*(x-i as f64)}
fn percentile(mut a:Vec<f64>,p:f64)->f64{a.sort_by(f64::total_cmp);let j=p*(a.len()-1)as f64;let i=j.floor() as usize;let f=j-i as f64;a[i]+(a[(i+1).min(a.len()-1)]-a[i])*f}
struct Fit { mid:Vec<f64>,scale:Vec<f64>,epoch:i64,upper:f64 }
impl Fit {
 fn new(p:&[Pick],start:i64)->Self{let epoch=p.iter().map(|x|x.hi).min().unwrap();Self{mid:p.iter().map(|x|((x.hi-epoch)+(x.lo-epoch))as f64/2000.).collect(),scale:p.iter().map(|x|(1.+((x.hi-x.lo)as f64/1000.).powi(2)/12.).sqrt()).collect(),epoch,upper:(start-epoch)as f64/1000.+1.}}
 fn cost(&self,h:usize,d:&[f64])->(f64,f64){
  let t:Vec<f64>=d.iter().map(|&x|tt(h,x)).collect();let targets:Vec<f64>=self.mid.iter().zip(&t).map(|(m,t)|m-t).collect();let n=t.len();
  let mut knots=Vec::with_capacity(n*2);let mut grad=0.;
  for (i,&a) in targets.iter().enumerate(){let s=self.scale[i];let z=1.5*s;let dc=2./(s*s);knots.push((a-z,dc));knots.push((a+z,-dc));grad-=3./s;}
  knots.sort_by(|a,b|a.0.total_cmp(&b.0));let mut prev=knots[0].0.min(self.upper);let mut curv=0.;let mut origin=self.upper;
  for (x,dc) in knots{let end=x.min(self.upper);let dt=end-prev;if curv>1e-10&&grad+curv*dt>=0.{origin=prev-grad/curv;break}grad+=curv*dt;prev=end;if end>=self.upper{break}curv+=dc;if grad>=0.{origin=prev;break}}
  origin=origin.min(self.upper);let co=targets.iter().zip(&self.scale).map(|(t,s)|{let a=((origin-t)/s).abs();if a<=1.5{a*a}else{3.*a-2.25}}).sum();(co,origin)
 }
 fn residuals(&self,h:usize,d:&[f64],o:f64)->Vec<f64>{d.iter().zip(&self.mid).map(|(&d,m)|o+tt(h,d)-m).collect()}
 fn ms(&self,o:f64)->i64{(self.epoch as f64+o*1000.).round_ties_even() as i64}
}
fn add(x:XY,d:XY,a:f64)->XY{[x[0]+a*d[0],x[1]+a*d[1]]}
fn line_bounds(x:XY,d:XY,b:[XY;2])->(f64,f64){let(mut l,mut u)=(f64::NEG_INFINITY,f64::INFINITY);for i in 0..2{if d[i]!=0.{let a=(b[i][0]-x[i])/d[i];let z=(b[i][1]-x[i])/d[i];l=l.max(a.min(z));u=u.min(a.max(z));}}if l>u{(0.,0.)}else{(l,u)}}
// Bounded Brent line minimization with the frozen Python tolerances.
fn brent(f:impl Fn(f64)->f64,mut a:f64,mut b:f64)->(f64,f64){
 let golden=0.5*(3.-5_f64.sqrt());let eps=2.2e-16_f64.sqrt();
 let mut xf=a+golden*(b-a);let(mut nfc,mut fulc)=(xf,xf);let mut fx=f(xf);let(mut fnfc,mut ffulc)=(fx,fx);let(mut rat,mut e)=(0_f64,0_f64);
 for _ in 1..500{let xm=0.5*(a+b);let tol1=eps*xf.abs()+1e-4/3.;let tol2=2.*tol1;if (xf-xm).abs()<=tol2-0.5*(b-a){break}
  let mut gold=true;if e.abs()>tol1{let mut r=(xf-nfc)*(fx-ffulc);let mut q=(xf-fulc)*(fx-fnfc);let mut p=(xf-fulc)*q-(xf-nfc)*r;q=2.*(q-r);if q>0.{p=-p}q=q.abs();r=e;e=rat;if p.abs()<(0.5*q*r).abs()&&p>q*(a-xf)&&p<q*(b-xf){rat=p/q;let x=xf+rat;if x-a<tol2||b-x<tol2{rat=if xm>=xf{tol1}else{-tol1}}gold=false;}}
  if gold{e=if xf>=xm{a-xf}else{b-xf};rat=golden*e}
  let x=xf+if rat>=0.{1.}else{-1.}*rat.abs().max(tol1);let fu=f(x);
  if fu<=fx{if x>=xf{a=xf}else{b=xf}fulc=nfc;ffulc=fnfc;nfc=xf;fnfc=fx;xf=x;fx=fu;}
  else{if x<xf{a=x}else{b=x}if fu<=fnfc||nfc==xf{fulc=nfc;ffulc=fnfc;nfc=x;fnfc=fu}else if fu<=ffulc||fulc==xf||fulc==nfc{fulc=x;ffulc=fu}}
 }(xf,fx)
}
fn line(f:&impl Fn(XY)->f64,x:XY,d:XY,b:[XY;2],fv:f64)->(f64,XY,XY){if d==[0.,0.]{return(fv,x,d)}let(l,u)=line_bounds(x,d,b);let(a,c)=brent(|t|f(add(x,d,t)),l,u);let dd=[a*d[0],a*d[1]];(c,add(x,dd,1.),dd)}
fn powell(f:impl Fn(XY)->f64,mut x:XY,b:[XY;2])->(f64,XY){
 let mut dir=[[1.,0.],[0.,1.]];let mut fval=f(x);let mut x1=x;
 for i in 0..80{let fx=fval;let mut big=0;let mut delta=0.;for j in 0..2{let fx2=fval;(fval,x,_)=line(&f,x,dir[j],b,fval);if fx2-fval>delta{delta=fx2-fval;big=j}}
  if 2.*(fx-fval)<=1e-6*(fx.abs()+fval.abs())+1e-20||i==79{break}
  let d=[x[0]-x1[0],x[1]-x1[1]];x1=x;let lmax=line_bounds(x,d,b).1;let fx2=f(add(x,d,lmax.min(1.)));if fx>fx2{let t=2.*(fx+fx2-2.*fval)*(fx-fval-delta).powi(2)-delta*(fx-fx2).powi(2);if t<0.{let dd;(fval,x,dd)=line(&f,x,d,b,fval);if dd!=[0.,0.]{dir[big]=dir[1];dir[1]=dd}}}
 }(fval,x)
}
fn ranges(c:&[f64],min:f64)->Vec<[f64;2]>{let y=c.iter().map(|x|x-min-4.).collect::<Vec<_>>();let mut o=vec![];let mut start=None;for i in 0..y.len(){let h=(i+1)as f64*5.;if y[i]<=0.&&start.is_none(){start=Some(if i==0{h}else{h-5.+5.*y[i-1]/(y[i-1]-y[i])})}if y[i]<=0.&&(i==y.len()-1||y[i+1]>0.){let end=if i==y.len()-1{h}else{h+5.*(-y[i])/(y[i+1]-y[i])};o.push([start.take().unwrap(),end]);}}o}
fn solve(st:&[XY],h:&[Pick],early:&[Pick],start:i64,shaken:&[bool])->Option<Estimate>{
 let bounds=std::array::from_fn(|j|[st.iter().map(|p|p[j]).fold(f64::INFINITY,f64::min)-3.,st.iter().map(|p|p[j]).fold(f64::NEG_INFINITY,f64::max)+3.]);
 let mut grid=vec![];let mut a=bounds[0][0];while a<=bounds[0][1]+1e-9{let mut b=bounds[1][0];while b<=bounds[1][1]+1e-9{grid.push([a,b]);b+=0.25;}a+=0.25}
 let points=h.iter().map(|p|st[p.j]).collect::<Vec<_>>();let dists=grid.iter().map(|&x|points.iter().map(|&s|distance(x,s)).collect::<Vec<_>>()).collect::<Vec<_>>();
 let fit=Fit::new(h,start);let mut gridmin=vec![f64::INFINITY;grid.len()];let mut candidates=vec![];
 for z in H{let c=dists.iter().map(|d|fit.cost(z,d).0).collect::<Vec<_>>();for (m,&v) in gridmin.iter_mut().zip(&c){*m=m.min(v)}
  let mut order=(0..grid.len()).collect::<Vec<_>>();order.sort_by(|&i,&j|c[i].total_cmp(&c[j]));let j=order[0];let mut seeds=vec![j];if let Some(&k)=order.iter().find(|&&k|(grid[k][0]-grid[j][0]).hypot(grid[k][1]-grid[j][1])>=0.5){seeds.push(k)}
  for k in seeds{let(co,x)=powell(|x|fit.cost(z,&points.iter().map(|&s|distance(x,s)).collect::<Vec<_>>()).0,grid[k],bounds);candidates.push((co,x,z));candidates.push((c[k],grid[k],z));}
 }
 let &(best,x,z)=candidates.iter().min_by(|a,b|a.0.total_cmp(&b.0))?;let dd=points.iter().map(|&p|distance(x,p)).collect::<Vec<_>>();let(co,t)=fit.cost(z,&dd);let p90=percentile(fit.residuals(z,&dd,t).iter().map(|v|v.abs()).collect(),0.9);
 let mut amb=(111.2_f64.hypot(111.2*x[0].to_radians().cos()))*0.125;
 for (&c,&p) in gridmin.iter().zip(&grid){if c<=best+4.{amb=amb.max(distance(x,p))}}for &(c,p,_) in &candidates{if c<=best+4.{amb=amb.max(distance(x,p))}}
 let mut cells:Vec<(Cell,XY,usize)>=vec![];for &p in &points{let c=cell(p);if let Some((_,s,n))=cells.iter_mut().find(|(k,_,_)|*k==c){s[0]+=p[0];s[1]+=p[1];*n+=1}else{cells.push((c,p,1))}}
 let centroids=cells.iter().map(|(_,s,n)|[s[0]/ *n as f64,s[1]/ *n as f64]).collect::<Vec<_>>();let hg=gap(x,&centroids);let mut hr=vec![];
 if cells.len()<6{hr.push(Reason::Cells)}if amb>50.{hr.push(Reason::Ambiguity)}if p90>4.{hr.push(Reason::HorizontalResidual)}if hg>240.{hr.push(Reason::HorizontalGap)}
 let hs=if hr.is_empty(){HorizontalStatus::Converged}else{HorizontalStatus::Weak};
 let e=early.iter().copied().filter(|p|distance(x,st[p.j])<=100.&&p.pga/p.floor>=SNR).collect::<Vec<_>>();let ep=e.iter().map(|p|st[p.j]).collect::<Vec<_>>();
 let mut dr=vec![];if hs==HorizontalStatus::Weak{dr.push(Reason::HorizontalWeak)}if e.len()<8{dr.push(Reason::DepthPicks)}if gap(x,&ep)>220.{dr.push(Reason::DepthGap)}if !st.iter().zip(shaken).any(|(&p,&s)|s&&distance(x,p)<=50.){dr.push(Reason::NearShaken)}
 let(mut depth,mut dt,mut ints,mut costs)=(None,None,vec![],vec![]);let mut width=vec![];
 if e.len()<3{dr.push(Reason::NoProfile)}else{let f=Fit::new(&e,start);let ds=ep.iter().map(|&p|distance(x,p)).collect::<Vec<_>>();let fits=(1..=40).map(|j|f.cost(j*5,&ds)).collect::<Vec<_>>();costs=fits.iter().map(|x|x.0).collect();let (j,&(c,t))=fits.iter().enumerate().min_by(|a,b|a.1.0.total_cmp(&b.1.0)).unwrap();let h=(j+1)*5;depth=Some(h);dt=Some(f.ms(t));ints=ranges(&costs,c);let rms=(f.residuals(h,&ds,t).iter().map(|x|x*x).sum::<f64>()/e.len()as f64).sqrt();if ints[0][0]==5.||ints.last().unwrap()[1]==200.{dr.push(Reason::Boundary)}if rms>2.{dr.push(Reason::DepthRms)}let span=ints.last().unwrap()[1]-ints[0][0];if span>80.{width.push(Reason::AbsoluteSpan)}if span/(h.max(30)as f64)>1.2{width.push(Reason::RelativeSpan)}}
 let status=if !dr.is_empty(){DepthStatus::Weak}else if !width.is_empty(){DepthStatus::Range}else{DepthStatus::Point};dr.extend(width);
 Some(Estimate{lat:x[0],lon:x[1],depth_km:depth,t0_ms:dt.unwrap_or(fit.ms(t)),depth_origin_ms:dt,horizontal_origin_ms:fit.ms(t),horizontal_status:hs,depth_status:status,horizontal_reasons:hr,depth_reasons:dr,range_km:if status==DepthStatus::Weak{vec![[5.,200.]]}else{ints.clone()},nominal_profile:ints,point_km:if status==DepthStatus::Point{depth}else{None},p90_s:p90,ambiguity_km:amb,horizontal_gap_deg:hg,horizontal_indices:h.iter().map(|p|p.j).collect(),depth_indices:e.iter().map(|p|p.j).collect(),nuisance_depth_km:z,horizontal_cost:co,depth_costs:costs})
}
#[cfg(test)] mod tests{
 use super::*;
 #[test] fn disabled_and_floor(){assert!(WavefrontShadow::new(false,vec![[24.,121.]]).is_none());let mut s=WavefrontShadow::new(true,vec![[24.,121.]]).unwrap();for t in [0,1000,2000]{assert_eq!(s.ingest(t,&[Some(0.1)]).unwrap(),vec![0.25])}assert_eq!(s.ingest(3000,&[None]).unwrap(),vec![0.2]);assert!(s.ingest(3000,&[Some(5.)]).is_none());assert_eq!(s.ingest(124001,&[Some(0.1)]).unwrap(),vec![0.25]);}
 #[test] fn causal_pick_and_window(){let mut s=WavefrontShadow::new(true,vec![[24.,121.];4]).unwrap();s.ingest(0,&[Some(0.1);4]);s.ingest(1000,&[Some(1.);4]);s.observe(1000,&[Association{station:0,trigger_ms:1000},Association{station:1,trigger_ms:1000},Association{station:2,trigger_ms:1000}]);assert_eq!(s.support(1000).unwrap().0.len(),3);s.observe(1000,&[Association{station:3,trigger_ms:2000}]);assert_eq!(s.support(1000).unwrap().0.len(),3);}
 #[test] fn fit_causal(){let f=Fit{mid:vec![2.,2.,2.],scale:vec![1.;3],epoch:0,upper:1.};let(_,o)=f.cost(5,&[0.,0.,0.]);assert!(o<=1.);}
 #[test] fn frozen_replay(){
  let Ok(path)=std::env::var("RQ_ROUTE_A_FIXTURE")else{return};
  let cases:serde_json::Value=serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();let mut out=vec![];
  for c in cases.as_array().unwrap(){let st=c["stations"].as_array().unwrap().iter().map(|x|[x[0].as_f64().unwrap(),x[1].as_f64().unwrap()]).collect();let mut s=WavefrontShadow::new(true,st).unwrap();let fs=c["frames"].as_array().unwrap();let mut i=0;let mut frames_us=vec![];let mut rows=vec![];
   for g in c["logs"].as_array().unwrap(){let stamp=g["time"].as_i64().unwrap();while i<fs.len()&&fs[i]["time"].as_i64().unwrap()<=stamp{let p=fs[i]["pga"].as_array().unwrap().iter().map(|x|x.as_f64()).collect::<Vec<_>>();let t=std::time::Instant::now();let floor=s.ingest(fs[i]["time"].as_i64().unwrap(),&p).unwrap();frames_us.push(t.elapsed().as_secs_f64()*1e6);if let Some(v)=fs[i]["floor"].as_array(){for (j,a) in v.iter().enumerate(){assert!((a.as_f64().unwrap()-floor[j]).abs()<1e-12,"floor parity")}}i+=1;}
    let a=g["associations"].as_array().unwrap().iter().map(|x|Association{station:x[0].as_u64().unwrap() as usize,trigger_ms:x[1].as_i64().unwrap()}).collect::<Vec<_>>();s.observe(stamp,&a);
    if let Some(label)=g["cut"].as_str(){let t=std::time::Instant::now();let r=s.estimate(stamp).unwrap();let us=t.elapsed().as_secs_f64()*1e6;rows.push(serde_json::json!({"cut":label,"lat":r.lat,"lon":r.lon,"depth":r.depth_km,"origin_ms":r.horizontal_origin_ms,"depth_origin_ms":r.depth_origin_ms,"horizontal_status":format!("{:?}",r.horizontal_status).to_lowercase(),"depth_status":format!("{:?}",r.depth_status).to_lowercase(),"range":r.range_km,"profile":r.nominal_profile,"horizontal_indices":r.horizontal_indices,"depth_indices":r.depth_indices,"p90":r.p90_s,"ambiguity":r.ambiguity_km,"gap":r.horizontal_gap_deg,"cost":r.horizontal_cost,"depth_costs":r.depth_costs,"nuisance_depth":r.nuisance_depth_km,"horizontal_reasons":format!("{:?}",r.horizontal_reasons),"depth_reasons":format!("{:?}",r.depth_reasons),"elapsed_us":us}));}
   }out.push(serde_json::json!({"case":c["case"],"rows":rows,"ingest_us":frames_us}));}
  std::fs::write(std::env::var("RQ_ROUTE_A_OUTPUT").unwrap(),serde_json::to_string_pretty(&out).unwrap()).unwrap();
 }
}
