//! P-Alert detection only; PGA/PGV levels and display remain unchanged.
use crate::srev_nied::SrevNied;
use std::collections::VecDeque;
pub(crate) struct PAlertSrev {
    adapter: SrevNied,
    noise: Vec<VecDeque<(i64,f64)>>,
    neighbors: Vec<Vec<usize>>,
    previous_cluster: Vec<bool>,
    last: Option<i64>,
    hyp_gate: Option<crate::palert_hyp_gate::HypGate>,
    #[cfg(any(test,feature="palert-wavefront-shadow"))]
    route_a: Option<crate::palert_route_a::RouteA>,
    #[cfg(any(test,feature="palert-wavefront-shadow"))]
    route_pending: Option<(i64,Vec<crate::srev_nied::Pick>,Vec<usize>)>,
}
impl PAlertSrev {
    pub fn new(points:&[(f64,f64)],names:&[String])->Option<Self>{
        let xy=points.iter().flat_map(|p|[p.0,p.1]).collect::<Vec<_>>();
        let adapter=SrevNied::new_taiwan(&xy,names)?;
        let neighbors=points.iter().map(|a|points.iter().enumerate().filter_map(|(j,b)|{
            let dy=(a.0-b.0)*111.2;
            let dx=(a.1-b.1)*111.2*((a.0+b.0)/2.).to_radians().cos();
            (dy.hypot(dx)<=30.).then_some(j)
        }).collect()).collect();
        Some(Self{adapter,noise:vec![VecDeque::new();points.len()],neighbors,previous_cluster:vec![false;points.len()],last:None,hyp_gate:None,
            #[cfg(any(test,feature="palert-wavefront-shadow"))] route_a:None,
            #[cfg(any(test,feature="palert-wavefront-shadow"))] route_pending:None})
    }
    pub(crate) fn enable_hyp_candidate(&mut self,points:Vec<(f64,f64)>){
        self.adapter.enable_taiwan_hyp();
        self.hyp_gate=Some(crate::palert_hyp_gate::HypGate::new(points));
    }
    #[cfg(any(test,feature="palert-wavefront-shadow"))]
    pub(crate) fn enable_route_a(&mut self,points:&[(f64,f64)]){
        self.route_a=crate::palert_route_a::RouteA::new(points);
    }
    #[cfg(any(test,feature="palert-wavefront-shadow"))]
    pub(crate) fn route_a_frame(&mut self,stamp:i64,clock:i64,pga:&[Option<f64>]){
        let Some(route)=self.route_a.as_mut() else{return};
        let pending=self.route_pending.take().filter(|p|p.0==stamp);
        if let Some((_,picks,confirmed))=pending{
            let slots=self.adapter.source_rows();
            route.frame(stamp,clock,pga,Some((&slots,&picks,&confirmed)));
        }else{route.frame(stamp,clock,pga,None);}
    }
    #[cfg(any(test,feature="palert-wavefront-shadow"))]
    pub(crate) fn route_a_events(&self)->Vec<serde_json::Value>{
        self.route_a.as_ref().map(|r|r.events()).unwrap_or_default()
    }
    pub(crate) fn candidate_snapshot(&self)->Option<serde_json::Value>{self.hyp_gate.as_ref().map(|g|g.snapshot())}
    #[cfg(test)]
    pub(crate) fn enable_hyp_for_audit(&mut self){ self.adapter.enable_taiwan_hyp(); }
    #[cfg(test)]
    pub(crate) fn audit_source_rows(&self)->serde_json::Value{ self.adapter.source_rows() }
    pub fn reset(&mut self){
        if let Some(g)=self.hyp_gate.as_mut(){g.reset();}
        #[cfg(any(test,feature="palert-wavefront-shadow"))]{
            if let Some(r)=self.route_a.as_mut(){r.reset();}
            self.route_pending=None;
        }
        self.adapter.reset();self.noise.iter_mut().for_each(|h|h.clear());
        self.previous_cluster.fill(false);self.last=None;
    }
    pub fn floor(history:&VecDeque<(i64,f64)>)->f64{
        if history.len()<3{return 0.25}
        let mut vals=history.iter().map(|x|x.1).collect::<Vec<_>>();
        let n=vals.len()/4;
        let (_,q,_)=vals.select_nth_unstable_by(n,|a,b|a.total_cmp(b));
        (*q*2.).clamp(0.14,1.4)
    }
    // Preserve the existing sensitivity ordering without exposing ordinary
    // low-PGA quantization/noise to an extra high-sensitivity discount.
    fn floor_for_sensitivity(history:&VecDeque<(i64,f64)>,sensitivity:i32)->f64{
        let base_floor=Self::floor(history);
        if sensitivity==3{(base_floor*0.85).max(0.25).min(base_floor)}else{base_floor}
    }
    // Only current observations. Below-floor valid PGA is quiet, not missing.
    #[cfg(test)]
    pub fn process(&mut self,stamp:i64,samples:&[Option<(f64,i64)>],sensitivity:i32)->Option<Vec<usize>>{
        // Legacy test inputs contain only stored KA bands, not original PGV.
        let fine=vec![f64::NAN;samples.len()];
        self.process_with_intensity(stamp,samples,&fine,sensitivity)
    }
    pub(crate) fn process_with_intensity(&mut self,stamp:i64,samples:&[Option<(f64,i64)>],fine:&[f64],sensitivity:i32)->Option<Vec<usize>>{
        if samples.len()!=self.noise.len()||fine.len()!=samples.len(){return None}
        if self.last.is_some_and(|old|stamp<=old){return None}
        if self.last.is_some_and(|old|stamp-old>120_000){self.reset()}
        let minimum=if sensitivity==1{4}else{3};
        let n=samples.len();
        let mut rows=vec![0i64;n*8];let mut above=vec![false;n];
        let us=stamp.checked_mul(1000)?;
        for (i,sample) in samples.iter().enumerate(){
            let h=&mut self.noise[i];
            while h.front().is_some_and(|x|x.0<stamp-90_000){h.pop_front();}
            let floor=Self::floor_for_sensitivity(h,sensitivity);
            let k=match sample{
                Some((p,k)) if p.is_finite() && *p>=0. && (0..=20).contains(k)=>{
                    let pass=*p>=floor;above[i]=pass;
                    h.push_back((stamp,*p));
                    if pass{*k}else{0}
                },
                _=>-1
            };
            rows[i*8+2]=k;rows[i*8+3]=if above[i]{fine[i]}else{f64::NAN}.to_bits() as i64;
            rows[i*8+5]=us;rows[i*8+7]=if k<0{2}else{0};
        }
        let picks=self.adapter.process(&rows,us).ok()?;
        #[cfg(any(test,feature="palert-wavefront-shadow"))]
        let route_picks=self.route_a.as_ref().map(|_|picks.to_vec());
        let active=picks.iter().enumerate().map(|(i,p)|p.active&&above[i]).collect::<Vec<_>>();
        let mut cluster=vec![false;n];
        let island_pair = |near: &[usize]| -> bool {
            near.len() == 2
                && near.iter().all(|&j| {
                    active[j] && samples[j].is_some_and(|(p, _)| p.is_finite() && p >= 1.5)
                })
        };
        for (i,near) in self.neighbors.iter().enumerate(){
            if active[i] && (near.iter().filter(|&&j|active[j]).count()>=minimum || island_pair(near)){
                for &j in near{if active[j]{cluster[j]=true;}}
            }
        }
        // Local continuity; disjoint clusters cannot share a global event latch.
        let adjacent=self.last.is_some_and(|old|stamp-old<=6000);
        let mut confirmed=vec![false;n];
        if adjacent{
            for (i,near) in self.neighbors.iter().enumerate(){
                if active[i] && (near.iter().filter(|&&j|active[j]).count()>=minimum || island_pair(near))
                    && near.iter().any(|&j|active[j]&&self.previous_cluster[j]){
                    for &j in near{if active[j]{confirmed[j]=true;}}
                }
            }
        }
        // Sparse/island stations (e.g. Lanyu, Green Island with < minimum stations within 30km)
        // cannot form a 3-station local cluster alone, but once an earthquake is already confirmed
        // on the network, absorb active sparse stations linked to the same event or matching the
        // theoretical Route A P/S arrival window so their detection grid lights up cleanly.
        let confirmed_event_ids: std::collections::BTreeSet<i64> = confirmed
            .iter()
            .enumerate()
            .filter_map(|(i, &v)| (v && picks[i].event_id > 0).then_some(picks[i].event_id))
            .collect();
        let has_confirmed = confirmed.iter().any(|&v| v);
        if has_confirmed {
            for i in 0..n {
                if !active[i] || confirmed[i] || self.neighbors[i].len() >= minimum {
                    continue;
                }
                let linked_event = picks[i].event_id > 0 && confirmed_event_ids.contains(&picks[i].event_id);
                #[cfg(any(test, feature = "palert-wavefront-shadow"))]
                let matches_wave = self.route_a.as_ref().is_some_and(|r| r.matches_wavefront(i, picks[i].trigger_ms));
                #[cfg(not(any(test, feature = "palert-wavefront-shadow")))]
                let matches_wave = false;
                if linked_event || matches_wave {
                    confirmed[i] = true;
                }
            }
        }
        self.last=Some(stamp);self.previous_cluster=cluster;
        let confirmed=confirmed.iter().enumerate().filter_map(|(i,v)|v.then_some(i)).collect::<Vec<_>>();
        #[cfg(any(test,feature="palert-wavefront-shadow"))]
        if let Some(picks)=route_picks{self.route_pending=Some((stamp,picks,confirmed.clone()));}
        if let Some(g)=self.hyp_gate.as_mut(){g.update(stamp,&self.adapter.source_rows(),&confirmed,samples);}
        Some(confirmed)
    }
}
#[cfg(test)]
mod tests{
    use super::*;
    #[test] fn archived_five_events_and_quiet_tails(){
        let Ok(path)=std::env::var("RQ_PALERT_REPLAY_INPUT")else{return};
        let input:serde_json::Value=serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
        let mut report=vec![];
        for c in input.as_array().unwrap(){
            let name=c["source"].as_str().unwrap();
            if !name.ends_with("-palert-fixed0.0"){continue}
            let cat=c["stations"].as_array().unwrap();
            let names=cat.iter().map(|s|s["id"].as_str().unwrap().to_owned()).collect::<Vec<_>>();
            let points=cat.iter().map(|s|(s["lat"].as_f64().unwrap(),s["lon"].as_f64().unwrap())).collect::<Vec<_>>();
            let fs=c["frames"].as_array().unwrap();
            for sensitivity in [1,2,3]{
            let mut d=PAlertSrev::new(&points,&names).unwrap();
            let tail=fs.last().unwrap()["time"].as_i64().unwrap()-60_000;
            let mut out=vec![];
            for f in fs{
                let stamp=f["time"].as_i64().unwrap();
                let samples=f["pga"].as_array().unwrap().iter().zip(f["levels"].as_array().unwrap()).map(|(p,k)|Some((p.as_f64()?,k.as_i64()?))).collect::<Vec<_>>();
                let now=std::time::Instant::now();
                let got=d.process(stamp,&samples,sensitivity).unwrap();
                let elapsed_us=now.elapsed().as_micros();
                assert!(d.process(stamp,&samples,sensitivity).is_none(),"duplicate must not advance history");
                if stamp>=tail{assert!(got.is_empty(),"{} late confirmed cluster",name);}
                out.push(serde_json::json!({"time":stamp,"confirmed":got.iter().map(|&i|&names[i]).collect::<Vec<_>>(),"old":f["baseline"],"elapsed_us":elapsed_us}));
            }
            assert!(out.iter().any(|r|!r["confirmed"].as_array().unwrap().is_empty()),"{} missed",name);
            d.reset();
            for f in fs.iter().filter(|f|f["time"].as_i64().unwrap()>=tail){
                let samples=f["pga"].as_array().unwrap().iter().zip(f["levels"].as_array().unwrap()).map(|(p,k)|Some((p.as_f64()?,k.as_i64()?))).collect::<Vec<_>>();
                assert!(d.process(f["time"].as_i64().unwrap(),&samples,sensitivity).unwrap().is_empty(),"{} cold tail",name);
            }
            report.push(serde_json::json!({"case":name,"sensitivity":sensitivity,"frames":out}));
            }
        }
        assert_eq!(report.len(),15);
        std::fs::write(std::env::var("RQ_PALERT_REPLAY_OUTPUT").unwrap(),serde_json::to_string_pretty(&report).unwrap()).unwrap();
    }
    #[test] fn floor_is_causal_and_bounded(){
        let mut h=VecDeque::new();assert_eq!(PAlertSrev::floor(&h),0.25);
        for i in 0..2{h.push_back((i,0.1));}
        assert_eq!(PAlertSrev::floor(&h),0.25);
        h.push_back((2,0.1));
        assert!((PAlertSrev::floor(&h)-0.2).abs()<1e-10);
        h.iter_mut().for_each(|x|x.1=0.01);assert_eq!(PAlertSrev::floor(&h),0.14);
        h.iter_mut().for_each(|x|x.1=10.);assert_eq!(PAlertSrev::floor(&h),1.4);
    }
    #[test] fn high_sensitivity_keeps_low_noise_floor(){
        for v in [0.01,0.1,0.12,0.125,0.14,0.15,0.3,1.,10.]{
            let h=VecDeque::from([(0,v),(1,v),(2,v)]);
            let normal=PAlertSrev::floor_for_sensitivity(&h,2);
            let high=PAlertSrev::floor_for_sensitivity(&h,3);
            assert_eq!(PAlertSrev::floor_for_sensitivity(&h,1),normal);
            assert!(high<=normal && high>=normal.min(0.25));
            if normal<=0.25{assert_eq!(high,normal);}
        }
        let h=VecDeque::from([(0,0.3),(1,0.3),(2,0.3)]);
        assert!((PAlertSrev::floor_for_sensitivity(&h,3)-0.51).abs()<1e-10);
    }
    #[test] fn rejects_outside_catalogue_and_small_catalogue(){
        assert!(PAlertSrev::new(&[(0.,0.);8],&vec!["x".into();8]).is_none());
        assert!(PAlertSrev::new(&[(23.,121.);2],&vec!["x".into();2]).is_none());
    }
}
