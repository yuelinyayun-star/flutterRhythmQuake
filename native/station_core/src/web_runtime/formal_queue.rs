//! Reentrant delivery owner for the synchronous formal Web client. Commands
//! are run by the existing Session/Engine, not a second event engine.
use super::*;
const MAX_BUFFERED_BYTES: usize = MAX_MESSAGE_BYTES * 2;
struct Entry { value: Value, tokens: Value, bytes: usize }

#[derive(Default)]
pub(super) struct Formal {
    leased: bool,
    delivering: bool,
    waiting: VecDeque<Entry>,
    waiting_bytes: usize,
}

impl Bridge {
    pub(super) fn front(&mut self, wire: &Value) -> Result<Value, &'static str> {
        let wrapped = wire.get("formal");
        let wire = if let Some(w) = wrapped {
            let lease=wire["formalLease"].as_u64().filter(|n|*n!=0);
            if !self.formal.leased || lease!=Some(u64::from(self.generation)) { return Err("Stale formal live lease") }
            if !matches!(s(w,"kind"),"formalOffer"|"formalNext"|"formalQuery"|"formalClose") {return Err("Disallowed formal live operation")}
            w
        } else if matches!(s(wire,"kind"),"formalOffer"|"formalNext"|"formalQuery"|"formalClose") {
            return Err("Missing formal live lease")
        } else {wire};
        match s(wire,"kind") {
            "formalOpen" => {
                if self.formal.leased || self.session.is_some() {return Err("Formal live actor already held")}
                let reply=self.run(&json!({"kind":"start"}))?;
                self.formal.leased=true;
                Ok(reply)
            }
            "formalClose" => {
                self.check_lease()?;
                let reply=self.run(&json!({"kind":"stop"}))?;
                self.formal=Formal::default();
                Ok(reply)
            }
            "formalQuery" => {
                self.check_lease()?;
                let q=&wire["command"];
                if s(q,"op")!="export" {return Err("Disallowed formal live query")}
                self.run(&json!({"kind":"query","command":q}))
            }
            "formalOffer" => {
                self.check_lease()?;
                let item=&wire["item"];
                let tokens=&wire["tokens"];
                if !tokens.as_array().is_some_and(|v| v.iter().all(|t| t.as_u64().is_some())) {
                    return Err("invalid formal token list")
                }
                if self.formal.delivering {
                    // The ABI input size already bounds the complete wire. Do not
                    // reserialize the submitted event to measure the backlog.
                    let bytes=self.input.len();
                    if self.formal.waiting.len()>=INPUT_LIMIT ||
                       self.formal.waiting_bytes.saturating_add(bytes)>MAX_BUFFERED_BYTES {
                        return Ok(json!({"state":"rejected","reason":"Formal live delivery backlog full; resynchronization required"}))
                    }
                    self.formal.waiting.push_back(Entry{value:item.clone(),tokens:tokens.clone(),bytes});
                    self.formal.waiting_bytes+=bytes;
                    return Ok(json!({"state":"queued"}))
                }
                self.formal.delivering=true;
                self.formal_step(item.clone(),tokens.clone(),wire)
            }
            "formalNext" => {
                self.check_lease()?;
                if !self.formal.delivering {return Err("Formal live delivery not outstanding")}
                if let Some(e)=self.formal.waiting.pop_front() {
                    self.formal.waiting_bytes-=e.bytes;
                    self.formal_step(e.value,e.tokens,wire)
                } else {
                    self.formal.delivering=false;
                    Ok(json!({"state":"idle"}))
                }
            }
            _ if self.formal.leased => Err("Formal live actor owns this instance"),
            _ => self.run(wire)
        }
    }
    pub(super) fn pulse_fast(&mut self,id:u32,clock:f64)->*const u8 {
        let ack=if self.check_lease().is_err() || self.generation!=id {
            Err("Stale formal live lease")
        } else if self.formal.delivering {
            // Slow path must queue an actual pulse in FIFO behind the current callback.
            return std::ptr::null()
        } else if !clock.is_finite() || clock.fract()!=0.0 || clock<0.0 || clock>MAX_WEB_CLOCK as f64 {
            Err("Formal live clock out of order")
        } else if !self.session.as_ref().is_some_and(|s|s.ready){
            Err("Formal live actor not restored")
        } else {
            self.formal.delivering=true;
            self.run(&json!({"kind":"pulse","clockUs":clock as i64}))
        };
        let reply=ack.unwrap_or_else(|error|json!({"error":error}));
        self.output.clear();
        serde_json::to_writer(&mut self.output,&reply).expect("serialize pulse result");
        self.output.as_ptr()
    }
    pub(super) fn settle_fast(&mut self,generation:u32)->i32 {
        if self.check_lease().is_err() || self.generation!=generation || !self.formal.delivering { return -1 }
        if !self.formal.waiting.is_empty() {return 0}
        self.formal.delivering=false;
        1
    }
    fn check_lease(&self) -> Result<(), &'static str> {
        if self.formal.leased && self.session.is_some(){Ok(())}else{Err("Formal live actor closed")}
    }
    fn formal_step(&mut self,mut item:Value,tokens:Value,wire:&Value)->Result<Value,&'static str>{
        let session=self.session.as_ref().ok_or("Formal live actor closed")?;
        let clock=wire["clockUs"].as_i64().filter(|n|*n>=session.clock && *n<=MAX_WEB_CLOCK)
            .ok_or("Formal live clock out of order")?;
        let kind=s(&item,"kind");
        let op=s(&item["command"],"op");
        let boot=matches!(op,"startupHistoryBegin"|"startupHistoryAppend"|"startupHistoryFinalize"|"importRows"|"ready");
        if !(kind=="pulse" || kind=="command" && (boot || matches!(op,"admit"|"dismiss"|"webLpgmInput"|"clearJmaLpgm"|"jmaLpgmSpeech"|"replaceProductSlot"|"replay"|"clearReplay"|"expireReplay"|"refreshWaveClock"|"watchWaves"))) {
            return Err("Disallowed formal live operation")
        }
        if !session.ready && (kind=="pulse" || !boot){return Err("Formal live actor not restored")}
        if session.ready && boot{return Err("Formal live actor already restored")}
        item["clockUs"]=json!(clock);
        let mut reply=self.run(&item)?;
        if ["wolfxSocket","wolfxDetail","rawInputs"].iter().any(|k|reply[*k].as_array().is_some_and(|a|!a.is_empty())) || !reply["rawInput"].is_null(){
            return Err("Illegal transport action in formal live carrier")
        }
        reply["state"]=json!("deliver");
        reply["hostTokens"]=tokens;
        Ok(reply)
    }
}
