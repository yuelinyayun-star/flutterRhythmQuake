//! Test-build P-Alert source owner. Detection and SREV association are inputs,
//! not decisions made here. All work runs on the native station actor.
use crate::palert_wavefront_hyp::{Association,DepthStatus,Estimate,HorizontalStatus,WavefrontShadow};
use crate::srev_nied::Pick;
use serde_json::{json,Value};
use std::collections::{BTreeMap,BTreeSet};

const EPOCH_2000_MS:i64=946_684_800_000;
const SUPPORT_TIMEOUT_MS:i64=10_000;
const EVENT_TIMEOUT_MS:i64=120_000;
const ND:usize=141;
const NR:usize=1501;
const WU2007:&[u8;2*ND*NR*4]=include_bytes!("../vendor/srev-detector/src/taiwan_wu2007.bin");
type Key=(u64,i64);

#[inline]
fn wu_cell(p:bool,z:usize,r:usize)->f64{
    let i=((if p{0}else{1})*ND*NR+z*NR+r)*4;
    f32::from_le_bytes(WU2007[i..i+4].try_into().unwrap()) as f64
}
#[inline]
fn wu_row(p:bool,h:f64,r:usize)->f64{
    let z=h.clamp(0.,700.)/5.;
    let i=(z.floor() as usize).min(ND-2);
    let a=wu_cell(p,i,r);
    a+(wu_cell(p,i+1,r)-a)*(z-i as f64)
}
fn taiwan_travel_s(p:bool,depth_km:f64,dist_km:f64)->f64{
    let x=dist_km.max(0.)/2.;
    let i=(x.floor() as usize).min(NR-2);
    let a=wu_row(p,depth_km,i);
    a+(wu_row(p,depth_km,i+1)-a)*(x-i as f64)
}
fn taiwan_radius_km(p:bool,depth_km:f64,elapsed_s:f64)->f64{
    if !elapsed_s.is_finite()||elapsed_s<=wu_row(p,depth_km,0){return 0.}
    let mut lo=0;let mut hi=NR-1;
    while hi-lo>1{
        let mid=(lo+hi)/2;
        if wu_row(p,depth_km,mid)<=elapsed_s{lo=mid}else{hi=mid}
    }
    let a=wu_row(p,depth_km,lo);
    let b=wu_row(p,depth_km,hi);
    let frac=if b>a{(elapsed_s-a)/(b-a)}else{0.};
    2.*(lo as f64+frac.clamp(0.,1.))
}
fn surface_km(lat:f64,lon:f64,xy:[f64;2])->f64{
    let mean=((lat+xy[0])*0.5).abs();
    let lng_scale=(((-0.00010924 * mean - 0.0110443) * mean - 0.088664) * mean + 111.7977).max(1.0);
    let lat_scale=((0.0000614022 * mean - 0.0204) * mean + 0.091614) * mean + 110.44248;
    let dy=(lat-xy[0])*lat_scale;
    let dx=(lon-xy[1])*lng_scale;
    libm::sqrt(dx*dx+dy*dy)
}

#[derive(Clone,Copy)]
struct ActiveHyp{
    lat:f64,
    lon:f64,
    depth_km:f64,
    origin_ms:i64,
}
struct Slot{
    wave:Option<WavefrontShadow>,
    last_support:Option<i64>,
    closed:bool,
    published:Option<Value>,
    hyp:Option<ActiveHyp>,
    peak_pga:BTreeMap<usize,f64>,
    triggers:BTreeMap<usize,i64>,
}
impl Slot{
    fn close(&mut self){
        self.wave=None;
        self.published=None;
        self.hyp=None;
        self.peak_pga.clear();
        self.triggers.clear();
        self.closed=true;
    }
    fn refresh_wave_radii(&mut self,stamp:i64,clock:i64){
        if self.closed{return}
        let (Some(h),Some(val))=(self.hyp,self.published.as_mut())else{return};
        let elapsed_s=((stamp-h.origin_ms) as f64/1000.0).max(0.0);
        let (p_radius,s_radius)=if elapsed_s>=300.0{
            (999999.0,999999.0)
        }else{
            (taiwan_radius_km(true,h.depth_km,elapsed_s),taiwan_radius_km(false,h.depth_km,elapsed_s))
        };
        if let Some(arr)=val.as_array_mut(){
            if arr.len()>2{arr[2]=json!(clock);}
            if let Some(diag)=arr.get_mut(7).and_then(Value::as_object_mut){
                diag.insert("wave_elapsed_s".into(),json!(elapsed_s));
                diag.insert("best_source_p_radius_km".into(),json!(p_radius));
                diag.insert("best_source_s_radius_km".into(),json!(s_radius));
            }
        }
    }
}
pub(crate) struct RouteA{
    points:Vec<[f64;2]>,
    stream:WavefrontShadow,
    slots:BTreeMap<Key,Slot>,
    last:Option<i64>,
}
impl RouteA{
    pub(crate) fn new(points:&[(f64,f64)])->Option<Self>{
        let points=points.iter().map(|&(a,b)|[a,b]).collect::<Vec<_>>();
        let stream=WavefrontShadow::new(true,points.clone())?;
        Some(Self{points,stream,slots:BTreeMap::new(),last:None})
    }
    pub(crate) fn reset(&mut self){
        self.slots.clear();
        self.stream=WavefrontShadow::new(true,self.points.clone()).expect("validated catalogue");
        self.last=None;
    }
    pub(crate) fn events(&self)->Vec<Value>{
        self.slots.values().filter_map(|s|s.published.clone()).collect()
    }
    /// Returns true if a station's trigger timestamp falls within the theoretical
    /// P-wave (±5s) or S-wave (±15s) arrival window of any currently active Route A solution.
    pub(crate) fn matches_wavefront(&self,station:usize,trigger_ms:i64)->bool{
        if station>=self.points.len()||trigger_ms<=0{return false}
        let xy=self.points[station];
        for s in self.slots.values(){
            let Some(h)=s.hyp else{continue};
            let d_km=surface_km(h.lat,h.lon,xy);
            let tp=taiwan_travel_s(true,h.depth_km,d_km);
            let ts=taiwan_travel_s(false,h.depth_km,d_km);
            let dt=(trigger_ms-h.origin_ms) as f64/1000.0;
            if (dt-tp).abs()<=5.0||(dt-ts).abs()<=15.0{
                return true;
            }
        }
        false
    }
    pub(crate) fn frame(&mut self,stamp:i64,clock:i64,pga:&[Option<f64>],
        observation:Option<(&Value,&[Pick],&[usize])>){
        if pga.len()!=self.points.len()||self.last.is_some_and(|t|stamp<=t){return}
        if self.last.is_some_and(|t|stamp-t>EVENT_TIMEOUT_MS){self.reset();}
        if self.stream.ingest(stamp,pga).is_none(){return}
        self.last=Some(stamp);
        // Expiry happens even on a valid scalar frame with no new detector result.
        for (&(_,start),s) in &mut self.slots{
            if stamp-start>=EVENT_TIMEOUT_MS||s.last_support.is_some_and(|t|stamp-t>SUPPORT_TIMEOUT_MS){s.close();}
            if let Some(w)=s.wave.as_mut(){w.ingest(stamp,pga);}
            s.refresh_wave_radii(stamp,clock);
        }
        let Some((rows,picks,confirmed))=observation else{return};
        let confirmed=confirmed.iter().copied().collect::<BTreeSet<_>>();
        let mut active=BTreeSet::new();
        for row in rows.as_array().into_iter().flatten(){
            let (Some(id),Some(start))=(row["id"].as_u64(),row["start"].as_f64())else{continue};
            if !start.is_finite()||start<=0.{continue}
            let start=(start*1000.).round() as i64+EPOCH_2000_MS;
            if start>stamp||stamp-start>=EVENT_TIMEOUT_MS||row["hyp_state"]=="finished"{continue}
            let key=(id,start);active.insert(key);
            let associations=picks.iter().enumerate().filter(|(_,p)|p.active&&p.event_id==id as i64&&p.trigger_ms>0&&p.trigger_ms<=stamp)
                .map(|(station,p)|Association{station,trigger_ms:p.trigger_ms}).collect::<Vec<_>>();
            let Some(earliest)=associations.iter().map(|a|a.trigger_ms).min()else{continue};
            let has_confirmed=associations.iter().any(|a|confirmed.contains(&a.station));
            let slot=self.slots.entry(key).or_insert_with(||Slot{
                wave:Some(self.stream.fork_event(earliest.min(start))),
                last_support:None,closed:false,published:None,hyp:None,
                peak_pga:BTreeMap::new(),triggers:BTreeMap::new()});
            if slot.closed{continue}
            for a in &associations{
                slot.triggers.entry(a.station)
                    .and_modify(|t|if a.trigger_ms<*t{*t=a.trigger_ms})
                    .or_insert(a.trigger_ms);
                if let Some(val)=pga[a.station]{
                    if val.is_finite()&&val>0.{
                        slot.peak_pga.entry(a.station)
                            .and_modify(|m|if val>*m{*m=val})
                            .or_insert(val);
                    }
                }
            }
            let Some(w)=slot.wave.as_mut()else{continue};
            w.observe(stamp,&associations);
            if has_confirmed{
                slot.last_support=Some(stamp);
                if let Some((val,hyp))=w.estimate(stamp).and_then(|e|project(
                    key,stamp,clock,&e,&self.points,&slot.peak_pga,&slot.triggers)){
                    slot.published=Some(val);
                    slot.hyp=Some(hyp);
                }else{
                    slot.published=None;
                    slot.hyp=None;
                }
            }
        }
        // A disappearing/finished slot must not retain its estimate or picks.
        self.slots.retain(|k,_|active.contains(k));
    }
}
/// S-wave-gated, PGA-range-filtered, 10% distance-trimmed median magnitude
/// using the Taiwan PGA attenuation relation.
fn estimate_magnitude(
    lat:f64,lon:f64,depth_km:f64,origin_ms:i64,stamp:i64,
    points:&[[f64;2]],peak_pga:&BTreeMap<usize,f64>
)->(Option<f64>,usize){
    let elapsed_s=((stamp-origin_ms) as f64/1000.0).max(0.0);
    let collect=|cap_upper:bool|->Vec<(f64,f64)>{
        let mut out=Vec::with_capacity(peak_pga.len());
        for (&idx,&pga) in peak_pga{
            if !pga.is_finite()||pga<0.5||(cap_upper&&pga>50.0)||idx>=points.len(){continue}
            let surf=surface_km(lat,lon,points[idx]);
            let ts=taiwan_travel_s(false,depth_km,surf);
            if elapsed_s<ts{continue}
            let dist=surf.hypot(depth_km);
            if !dist.is_finite()||dist<=0.{continue}
            let m=(libm::log(pga/1.657)+1.607*libm::log(dist))/1.533;
            if m.is_finite(){out.push((surf,m));}
        }
        out
    };
    let mut samples=collect(true);
    if samples.len()<5{
        samples=collect(false);
    }
    if samples.len()<5{return (None,samples.len())}
    samples.sort_by(|a,b|a.0.total_cmp(&b.0));
    let trimmed=if samples.len()>=10{
        let lo=(samples.len() as f64*0.1).floor() as usize;
        let hi=(samples.len() as f64*0.9).ceil() as usize;
        &samples[lo..hi.max(lo+1).min(samples.len())]
    }else{
        &samples[..]
    };
    let mut mags=trimmed.iter().map(|x|x.1).collect::<Vec<_>>();
    mags.sort_by(f64::total_cmp);
    let n=mags.len();
    let m=if n%2==1{mags[n/2]}else{(mags[n/2-1]+mags[n/2])*0.5};
    (if m>=0.{Some(m)}else{None},n)
}
fn classify_phases(
    lat:f64,lon:f64,depth_km:f64,origin_ms:i64,points:&[[f64;2]],triggers:&BTreeMap<usize,i64>
)->(usize,usize,usize){
    let (mut p,mut s,mut o)=(0usize,0usize,0usize);
    for (&idx,&trigger_ms) in triggers{
        if idx>=points.len(){o+=1;continue}
        let d_km=surface_km(lat,lon,points[idx]);
        let tp=taiwan_travel_s(true,depth_km,d_km);
        let ts=taiwan_travel_s(false,depth_km,d_km);
        let dt=(trigger_ms-origin_ms) as f64/1000.0;
        if dt<tp-4.0||dt>ts+15.0{
            o+=1;
        }else if (dt-tp).abs()<=(dt-ts).abs(){
            p+=1;
        }else{
            s+=1;
        }
    }
    (p,s,o)
}
fn project(
    (id,start):Key,stamp:i64,clock:i64,e:&Estimate,
    points:&[[f64;2]],peak_pga:&BTreeMap<usize,f64>,triggers:&BTreeMap<usize,i64>
)->Option<(Value,ActiveHyp)>{
    let h_status=match e.horizontal_status{HorizontalStatus::Converged=>"converged",HorizontalStatus::Weak=>"weak"};
    let (working_depth,status,range,origin)=match e.depth_status{
        DepthStatus::Point=>(e.point_km.or(e.depth_km).unwrap_or(e.nuisance_depth_km) as f64,"point",Vec::<[f64;2]>::new(),e.t0_ms),
        DepthStatus::Range=>(e.depth_km.unwrap_or(e.nuisance_depth_km) as f64,"range",e.range_km.clone(),e.horizontal_origin_ms),
        DepthStatus::Weak=>(e.depth_km.unwrap_or(e.nuisance_depth_km) as f64,"weak",vec![],e.horizontal_origin_ms),
    };
    let elapsed_s=((stamp-origin) as f64/1000.0).max(0.0);
    let (p_radius,s_radius)=if elapsed_s>=300.0{
        (999999.0,999999.0)
    }else{
        (taiwan_radius_km(true,working_depth,elapsed_s),taiwan_radius_km(false,working_depth,elapsed_s))
    };
    let (magnitude,mag_count)=estimate_magnitude(e.lat,e.lon,working_depth,origin,stamp,points,peak_pga);
    let (p_cnt,s_cnt,o_cnt)=classify_phases(e.lat,e.lon,working_depth,origin,points,triggers);
    let mut diag=json!({
        "palert_method":"palert_route_a_v1",
        "horizontal_status":h_status,
        "depth_status":status,
        "depth_range_km":range,
        "confidence_available":false,
        "selected_detection_id":id,
        "nied_dart_hyp_selected":true,
        "error_level":e.p90_s,
        "wave_elapsed_s":elapsed_s,
        "best_source_p_radius_km":p_radius,
        "best_source_s_radius_km":s_radius,
        "wave_counts":{"P":p_cnt,"S":s_cnt,"O":o_cnt},
        "horizontal_reasons":e.horizontal_reasons.iter().map(|x|format!("{x:?}")).collect::<Vec<_>>(),
        "depth_reasons":e.depth_reasons.iter().map(|x|format!("{x:?}")).collect::<Vec<_>>(),
        "route_a_p90_s":e.p90_s,
        "route_a_ambiguity_km":e.ambiguity_km,
        "route_a_gap_deg":e.horizontal_gap_deg,
        "route_a_depth_support":e.depth_indices.len()
    });
    if magnitude.is_some(){
        let m=diag.as_object_mut().unwrap();
        m.insert("palert_magnitude_model".into(),json!("taiwan_pga_s_gated_trimmed_median_v1"));
        m.insert("palert_magnitude_preliminary".into(),json!(true));
        m.insert("palert_magnitude_station_count".into(),json!(mag_count));
    }
    let hyp=ActiveHyp{lat:e.lat,lon:e.lon,depth_km:working_depth,origin_ms:origin};
    Some((json!([format!("palert-route-a-{start}:{id}"),origin,clock,
        [json!(e.lat),json!(e.lon),json!(working_depth)],magnitude,0.0,e.horizontal_indices.len(),
        diag,null]),hyp))
}
#[cfg(test)]
mod tests{
    use super::*;
    fn estimate(h:HorizontalStatus,d:DepthStatus)->Estimate{
        Estimate{lat:23.5,lon:121.,depth_km:Some(70),t0_ms:1100,depth_origin_ms:Some(1100),
          horizontal_status:h,depth_status:d,horizontal_reasons:vec![],depth_reasons:vec![],
          range_km:vec![[44.08,129.32]],nominal_profile:vec![[44.08,129.32]],point_km:Some(70),
          p90_s:1.,ambiguity_km:20.,horizontal_gap_deg:180.,horizontal_indices:vec![0,1,2],depth_indices:vec![],
          horizontal_origin_ms:1000,nuisance_depth_km:60,horizontal_cost:1.,depth_costs:vec![]}
    }
    #[test] fn projection_outputs_working_depth_radii_and_pso(){
        let pts=[[23.5,121.0];6];
        let pga=BTreeMap::from([(0,5.0),(1,4.5),(2,4.0),(3,3.8),(4,3.5),(5,3.2)]);
        let trig=BTreeMap::from([(0,11500),(1,12000),(2,12500)]);
        let (weak_p,_)=project((1,1000),30000,30000,&estimate(HorizontalStatus::Weak,DepthStatus::Weak),&pts,&pga,&trig).unwrap();assert_eq!(weak_p[7]["horizontal_status"],"weak");assert_eq!(weak_p[3][0],23.5);
        // Before S-wave arrives at depth=70km (~18s), magnitude stays gated off.
        let (early,_)=project((1,1000),12000,12000,&estimate(HorizontalStatus::Converged,DepthStatus::Point),&pts,&pga,&trig).unwrap();
        assert!(early[4].is_null());
        for d in [DepthStatus::Point,DepthStatus::Range,DepthStatus::Weak]{
            let (p,_)=project((1,1000),30000,30000,&estimate(HorizontalStatus::Converged,d),&pts,&pga,&trig).unwrap();
            assert_eq!(p[3][0],23.5);
            assert_eq!(p[3][2],70.0);
            assert!(p[4].as_f64().is_some());
            assert!(p[7]["best_source_p_radius_km"].as_f64().unwrap()>0.0);
            let wc=&p[7]["wave_counts"];
            assert_eq!(wc["P"].as_u64().unwrap()+wc["S"].as_u64().unwrap()+wc["O"].as_u64().unwrap(),3);
            if d==DepthStatus::Point{assert_eq!(p[1],1100);}else{assert_eq!(p[1],1000);}
            if d==DepthStatus::Range{assert_eq!(p[7]["depth_range_km"],json!([[44.08,129.32]]));}
            else{assert_eq!(p[7]["depth_range_km"],json!([]));}
        }
    }
    #[test] fn lifecycle_releases_slots_and_preserves_stream(){
        let mut r=RouteA::new(&[(23.,121.);8]).unwrap();
        let t=EPOCH_2000_MS+100_000;
        let pga=vec![Some(0.1);8];
        r.frame(t,t,&pga,None);
        let picks=vec![Pick{active:true,event_id:1,trigger_ms:t+1000,permission:4};8];
        let rows=json!([{"id":1,"start":101.,"hyp_state":"pending"}]);
        r.frame(t+1000,t+1000,&pga,Some((&rows,&picks,&[0])));
        assert_eq!(r.slots.len(),1);
        assert!(r.slots.values().next().unwrap().wave.is_some());
        r.frame(t+12_000,t+12_000,&pga,Some((&rows,&picks,&[])));
        assert!(r.slots.values().next().unwrap().closed);
        assert!(r.slots.values().next().unwrap().wave.is_none());
        assert!(r.events().is_empty());
        r.frame(t+13_000,t+13_000,&pga,Some((&json!([]),&picks,&[])));
        assert!(r.slots.is_empty());
        r.reset();assert!(r.last.is_none());assert!(r.events().is_empty());
    }
    #[test] fn tail_frames_advance_wave_radii_without_freezing(){
        let pts=[[23.5,121.0];6];
        let pga=BTreeMap::from([(0,5.0),(1,4.5),(2,4.0),(3,3.8),(4,3.5),(5,3.2)]);
        let trig=BTreeMap::from([(0,11500),(1,12000),(2,12500)]);
        let (val,hyp)=project((1,1000),30000,30000,&estimate(HorizontalStatus::Converged,DepthStatus::Weak),&pts,&pga,&trig).unwrap();
        let mut slot=Slot{
            wave:None,last_support:Some(30000),closed:false,
            published:Some(val),hyp:Some(hyp),peak_pga:BTreeMap::new(),triggers:BTreeMap::new()
        };
        let p0=slot.published.as_ref().unwrap()[7]["best_source_p_radius_km"].as_f64().unwrap();
        let s0=slot.published.as_ref().unwrap()[7]["best_source_s_radius_km"].as_f64().unwrap();
        slot.refresh_wave_radii(35000,35000);
        let p1=slot.published.as_ref().unwrap()[7]["best_source_p_radius_km"].as_f64().unwrap();
        let s1=slot.published.as_ref().unwrap()[7]["best_source_s_radius_km"].as_f64().unwrap();
        assert!(p1>p0 && s1>s0,"wave radii must keep expanding during support tail");
    }
}
