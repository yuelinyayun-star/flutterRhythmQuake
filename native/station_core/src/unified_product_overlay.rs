//! Rebind a stale presentation snapshot after a synchronous display-only replacement.
//! Never regenerate ordinary events, ACKs, history or side effects from current state.
use crate::unified_event_policy::{absolute,b,i,s};
use serde_json::{json, Value};
use std::{cmp::Ordering,collections::{HashMap,HashSet}};

pub(super) fn display_order(a:&Value,bv:&Value,offset:i64,now:i64)->Ordering {
    let ar=!s(a,"$replaySessionId").is_empty();
    let br=!s(bv,"$replaySessionId").is_empty();
    if b(a,"isEew")&&!ar&&br { return Ordering::Less; }
    if b(bv,"isEew")&&!br&&ar { return Ordering::Greater; }
    b(bv,"isEew").cmp(&b(a,"isEew")).then_with(|| {
        absolute(s(bv,"arrivedAt"),offset).unwrap_or(now)
            .cmp(&absolute(s(a,"arrivedAt"),offset).unwrap_or(now))
    })
}

#[derive(Default)]
pub(super) struct Overlay {
    revision:u64,
    // At most two validated product slots. Only their token and rank facts are
    // retained here; full products remain in Engine::active, not copied here.
    slots:Vec<(String,Value)>,
}
impl Overlay {
    pub(super) fn replace(&mut self,source:&str,event:&Value,revision:u64)->Value {
        self.slots.retain(|(s,_)|s!=source);
        if !event.is_null(){
            self.slots.push((source.to_owned(),json!({"$token":event["$token"],
                "isEew":event["isEew"],"$replaySessionId":event["$replaySessionId"],
                "arrivedAt":event["arrivedAt"]})));
        }
        self.revision=revision;
        json!({"revision":revision,"pins":self.slots.iter().map(|(_,e)|i(e,"$token")).collect::<Vec<_>>()})
    }
    pub(super) fn project(&self,c:&Value,offset:i64,now:i64)->Option<Value>{
        // No stale caller may apply a snapshot against a different replacement.
        if c["currentRevision"].as_u64()!=Some(self.revision) ||
           c["frameRevision"].as_u64()? >= self.revision {return None;}
        let ids=|field:&str| c[field].as_array()?.iter().map(Value::as_i64).collect::<Option<Vec<_>>>();
        let old=ids("oldProducts")?.into_iter().collect::<HashSet<_>>();
        let visible=ids("visible")?.into_iter().filter(|id|!old.contains(id)).collect::<HashSet<_>>();
        let mut tokens=ids("active")?.into_iter().filter(|id|!old.contains(id)).collect::<Vec<_>>();
        let mut show=visible;
        for (_,current) in &self.slots{
            let token=i(current,"$token"); tokens.push(token);show.insert(token);
        }
        let reordered = !self.slots.is_empty() && tokens.len()>1;
        if reordered {
            let mut ranks=HashMap::new();
            for v in c["ranks"].as_array()? {ranks.insert(v["$token"].as_i64()?,v);}
            for (_,v) in &self.slots {ranks.insert(i(v,"$token"),v);}
            if tokens.iter().any(|t|!ranks.contains_key(t)){return None;}
            tokens.sort_by(|a,b|display_order(ranks[a],ranks[b],offset,now));
        }
        let projected=tokens.iter().copied().filter(|t|show.contains(t)).collect::<Vec<_>>();
        Some(json!({"active":tokens,"visible":projected,"sortFence":reordered}))
    }
}
