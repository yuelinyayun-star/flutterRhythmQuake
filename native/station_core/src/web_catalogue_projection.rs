//! Official dart2js catalogue projection. No event owner, network or native-policy change.
use serde_json::{json, Value};
use std::collections::HashMap;

fn s(v:&Value,k:&str)->i64 {
    v[k].as_str().and_then(|t|t.parse().ok()).unwrap_or_default()
}
fn num(v:&Value)->f64 {
    v.as_f64().unwrap_or_else(||match v.as_str(){Some("Infinity")=>f64::INFINITY,Some("-Infinity")=>f64::NEG_INFINITY,_=>f64::NAN})
}
fn arr(v:&Value)->&[Value] { v.as_array().map(Vec::as_slice).unwrap_or_default() }
fn u16s(v:&Value)->Vec<u16> { arr(v).iter().filter_map(|t|t.as_u64().and_then(|t|u16::try_from(t).ok())).collect() }
fn flag(v:&Value,k:&str)->bool { v[k].as_bool().unwrap_or(false) }

fn js_regex_space(c:u16)->bool {
    matches!(c,0x9..=0xD|0x20|0xA0|0x1680|0x2000..=0x200A|0x2028|0x2029|0x202F|0x205F|0x3000|0xFEFF)
}
fn location_key(v:&Value)->Vec<u16> {
    let a=u16s(v);
    let non_trim=|c:&u16| !js_regex_space(*c)&&*c!=0x85;
    let Some(start)=a.iter().position(non_trim) else{return Vec::new()};
    let end=a.iter().rposition(non_trim).unwrap();
    a[start..=end].iter().copied().filter(|c|!js_regex_space(*c)).collect()
}
fn round_bits(v:f64)->Result<u64,()> {
    if !v.is_finite(){return Err(())}
    let r=v.round(); Ok(if r==0.0{0}else{r.to_bits()})
}
type JmaKey=(i64,Vec<u16>,u64,u64);
fn jma(v:&Value, clock:&str)->Result<Option<JmaKey>,()> {
    if !flag(v,"jma"){return Ok(None)}
    let location=location_key(&v["place"]);
    if location.is_empty(){return Ok(None)}
    Ok(Some((s(v,clock)/60_000,location,round_bits(num(&v["mag"])*10.0)?,round_bits(num(&v["depth"]))?)))
}
fn reviewed(v:&Value)->bool {
    let text=String::from_utf16_lossy(&u16s(&v["reviewText"])).to_lowercase();
    ["reviewed","confirmed","正式","確定","已核实"].iter().any(|needle|text.contains(needle))
}
fn prefer(a:&Value,b:&Value)->bool {
    let (a_rev,b_rev)=(reviewed(a),reviewed(b));
    if a_rev!=b_rev{return b_rev}
    a["reportUs"].is_string()&&b["reportUs"].is_string()&&s(b,"reportUs")>s(a,"reportUs")
}
fn flat(c:&Value)->Result<Value,()> {
    let rows=arr(&c["rows"]); let enabled=arr(&c["enabled"]); let filter=num(&c["mag"]);
    let mut selected=Vec::new();
    let mut seen=HashMap::<JmaKey,usize>::new();
    for (i,v) in rows.iter().enumerate(){
        let m=num(&v["mag"]);let threshold=num(&v["threshold"]);
        if !enabled.contains(&v["bucket"]) || threshold<0.0 || (threshold>0.0&&m<threshold)
            || (filter>0.0&&m<filter){continue}
        let Some(key)=jma(v,"flatMs")? else{selected.push(i);continue};
        if let Some(&slot)=seen.get(&key){
            if prefer(&rows[selected[slot]],v){selected[slot]=i;}
        }else{seen.insert(key,selected.len()); selected.push(i);}
    }
    // dart2js JSArray.sort delegates to the stable native JS sort.
    selected.sort_by_key(|&i| std::cmp::Reverse(s(&rows[i],"flatUs")));
    selected.truncate(100);
    Ok(json!(selected))
}
fn bucket_jma(c:&Value)->Result<Value,()> {
    let (a,b)=(&c["a"],&c["b"]);
    if !flag(a,"jma")||!flag(b,"jma"){return Ok(json!(false));}
    if s(a,"bucketMs")/1000==s(b,"bucketMs")/1000{return Ok(json!(true));}
    let Some(a)=jma(a,"bucketMs")? else{return Ok(json!(false));};
    Ok(json!(Some(a)==jma(b,"bucketMs")?))
}
fn observed(c:&Value)->Value {
    let summaries=arr(&c["summaries"]);let reports=arr(&c["reports"]);
    let official=|x:&[u16]|x.len()==14&&x.iter().all(|x|(48..=57).contains(x));
    json!(summaries.iter().map(|a|{
        let id=u16s(&a["id"]);
        if !id.is_empty(){if let Some(i)=reports.iter().position(|b|u16s(&b["id"])==id){return Some(i)}}
        let place=u16s(&a["place"]);
        let mut valid=reports.iter().enumerate().filter(|(_,b)| {
            !(official(&id)&&official(&u16s(&b["id"]))) &&
            s(a,"bucketMs")/1000==s(b,"bucketMs")/1000 &&
            !place.is_empty()&&place==u16s(&b["place"]) &&
            ["lat","lon","mag","depth"].iter().all(|p|num(&a[p]).is_finite()&&num(&a[p])==num(&b[p]))
        });
        let (i,_)=valid.next()?; valid.next().is_none().then_some(i)
    }).collect::<Vec<_>>())
}
fn bucket_sort(c:&Value)->Value {
    let rows=arr(&c["rows"]);let mut order=(0..rows.len()).collect::<Vec<_>>();
    order.sort_by_key(|&i|std::cmp::Reverse(s(&rows[i],"bucketUs")));
    order.truncate(50);json!(order)
}
fn run(op:u32,c:&Value)->Result<Value,()> {
    match op {0=>flat(c),1=>bucket_jma(c),2=>Ok(observed(c)),3=>Ok(bucket_sort(c)),4=>bucket_upsert(c),_=>Err(())}
}
#[no_mangle]
pub unsafe extern "C" fn rq_web_catalogue_projection_v1(
    op:u32,input:*const u8,size:usize,output:*mut u8,capacity:usize
)->isize {
    if input.is_null()||size>128*1024*1024{return -1}
    let input=unsafe{std::slice::from_raw_parts(input,size)};
    let Ok(c)=serde_json::from_slice(input) else{return -1};
    let Ok(v)=run(op,&c) else{return -1};
    let Ok(bytes)=serde_json::to_vec(&v) else{return -1};
    if !output.is_null()&&capacity>=bytes.len(){unsafe{std::ptr::copy_nonoverlapping(bytes.as_ptr(),output,bytes.len())};}
    isize::try_from(bytes.len()).unwrap_or(-1)
}


type Units=Vec<u16>;
type RowAlias=(Units,Units);
fn raw(v:&Value)->Units{u16s(&v["id"])}
fn txt(v:&Value,k:&str)->String {String::from_utf16_lossy(&u16s(&v[k]))}
fn digits(v:&str,n:usize)->bool{v.len()==n&&v.bytes().all(|b|b.is_ascii_digit())}
fn dlex(v:&str)->bool{!v.is_empty()&&v.bytes().all(|b|b.is_ascii_digit())}
fn bulletin(id:&str,kind:&str)->Option<String> {
    let mut p=id.split('.');
    let mark=p.next()?; let clock=p.next()?; let tail=p.next()?;
    (mark==kind&&digits(clock,14)&&dlex(tail)&&p.next().is_none()).then(||clock.into())
}
fn cc(id:&str)->bool {bulletin(id,"CD").is_some()||bulletin(id,"CC").is_some()}
fn id_for(bucket:&str,v:&Value)->Units {
    let u=raw(v);
    let Ok(id)=String::from_utf16(&u) else{return u};
    if bucket=="cencEqlist" {
        return id.strip_suffix("_M").filter(|id|cc(id)).map(|s|s.encode_utf16().collect()).unwrap_or(u);
    }
    if bucket=="whews_ingv" {
        let n=num(&v["ingvId"]);
        if n.is_finite()&&n>0.0&&n<=9007199254740991.0&&n.trunc()==n {
            return format!("{n:.0}").encode_utf16().collect();
        }
        return u;
    }
    if matches!(bucket,"cwaEqlist"|"whews_gsras"|"earlyEst") {
        return crate::unified_event_policy::catalog_id(bucket,&id).encode_utf16().collect();
    }
    u
}
fn valid_pos(v:&Value)->bool {
    let (lat,lon)=(num(&v["lat"]),num(&v["lon"]));
    lat.is_finite()&&lon.is_finite()&&lat.abs()<=90.0&&lon.abs()<=180.0&&(lat!=0.0||lon!=0.0)
}
fn nonneg(v:&Value,k:&str)->bool {let n=num(&v[k]);n.is_finite()&&n>=0.0}
fn equal_bits_text(a:&Value,b:&Value,keys:&[&str])->bool {
    keys.iter().all(|k|a[k]==b[k])
}
fn norm_review(v:&Value)->&'static str {
    let text=(txt(v,"review")+" "+&txt(v,"infoType")).to_lowercase();
    if text.contains("正式")||text.contains("reviewed"){"reviewed"}
    else if text.contains("自动")||text.contains("automatic"){"automatic"}
    else{""}
}
fn audited_cenc(v:&Value)->Option<bool> {
    if norm_review(v)!="reviewed"||u16s(&v["place"]).is_empty()
        ||!valid_pos(v)||!nonneg(v,"mag")||!nonneg(v,"depth"){return None}
    let id=String::from_utf16(&raw(v)).ok()?;
    let api=txt(v,"api");
    if api=="Jian Project" && id.strip_suffix("_M").and_then(|p|bulletin(p,"CD")).is_some()
        && flag(v,"utcMinute"){return Some(true);}
    if !matches!(api.as_str(),"Wolfx"|"FAN"|"WHEWS")||flag(v,"utcSecondZero"){return None}
    (bulletin(&id,"AU")?==v["utcPlus8Clock"].as_str()?).then_some(false)
}
fn cenc_precision(a:&Value,b:&Value)->Option<i32> {
    if !flag(a,"cenc")||!flag(b,"cenc")
        || ["lat","lon","mag","depth"].iter().any(|k|num(&a[k])!=num(&b[k])){return None}
    let aid=id_for("cencEqlist",a);
    let id=String::from_utf16(&aid).ok();
    if !id.as_deref().is_some_and(cc)||aid!=id_for("cencEqlist",b) {
        let (a_min,b_min)=(audited_cenc(a)?,audited_cenc(b)?);
        return (a_min!=b_min&&s(a,"agencyUs")/60_000_000==s(b,"agencyUs")/60_000_000
            && equal_bits_text(a,b,&["latText","lonText","magText","depthText","place"]))
            .then_some(if a_min{1}else{-1});
    }
    if norm_review(a)!=norm_review(b)||s(a,"agencyMs")/60_000!=s(b,"agencyMs")/60_000{return None}
    let copy=|v:&Value| txt(v,"api")=="Jian Project"&&raw(v).ends_with(&[95,77])&&flag(v,"wallMinute");
    if copy(a)&&raw(b)==aid&&!flag(b,"utcSecondZero"){Some(1)}
    else if copy(b)&&raw(a)==aid&&!flag(a,"utcSecondZero"){Some(-1)}
    else{None}
}
fn ga_id(v:&Value)->bool {
    let Ok(id)=String::from_utf16(&raw(v)) else{return false};
    let api=txt(v,"api");
    if api=="WHEWS" {
        return id.get(2..6).is_some_and(|s|digits(s,4))
            &&id.starts_with("ga")&&id.get(6..).is_some_and(|s|!s.is_empty()&&s.bytes().all(|b|b.is_ascii_lowercase()));
    }
    if api!="Jian Project"{return false}
    let t=id.split('_').collect::<Vec<_>>();
    if t.len()!=5||t[0]!="ga"{return false}
    let token=|s:&str,sep, lens:[usize;3]|{
        let p=s.split(sep).collect::<Vec<_>>();
        p.len()==3&&p.iter().zip(lens).all(|(v,n)|digits(v,n))
    };
    let decimal=|s:&str|{
        let s=s.strip_prefix('-').unwrap_or(s);
        if let Some((a,b))=s.split_once('.') {dlex(a)&&dlex(b)} else {dlex(s)}
    };
    token(t[1],'-',[4,2,2])&&token(t[2],':',[2,2,2])&&decimal(t[3])&&decimal(t[4])
}
fn same_agency(bucket:&str,a:&Value,b:&Value,alias:bool,unified:bool)->bool{
    let first=id_for(bucket,a);
    if bucket=="cencEqlist"&&flag(a,"cenc")&&flag(b,"cenc"){
        return (!first.is_empty()&&first==id_for(bucket,b))||cenc_precision(a,b).is_some()
            ||(valid_pos(a)&&valid_pos(b)&&a["agencyUs"]==b["agencyUs"]&&equal_bits_text(a,b,&["latText","lonText"]));
    }
    if !flag(a,"agency")||!flag(b,"agency"){return false}
    if !first.is_empty()&&first==id_for(bucket,b){return true}
    let positions=valid_pos(a)&&valid_pos(b)&&nonneg(a,"depth")&&nonneg(b,"depth");
    let depth=if bucket=="whews_ga"{"depthRound"}else{"depth1"};
    if alias&&positions&&s(a,"agencyMs")/1000==s(b,"agencyMs")/1000
        && equal_bits_text(a,b,&["lat3","lon3",depth]){return true}
    let exact=unified&&positions&&nonneg(a,"mag")&&nonneg(b,"mag")&&a["agencyUs"]==b["agencyUs"];
    if exact&&equal_bits_text(a,b,&["latText","lonText","magText","depthText"]){return true}
    exact&&bucket=="whews_ga"&&a["api"]!=b["api"]&&ga_id(a)&&ga_id(b)
        &&equal_bits_text(a,b,&["lat3","lon3","magText","depthRound"])
}
fn optional(v:&Value,k:&str)->Option<i64>{v[k].as_str()?.parse().ok()}
fn report_num(v:&Value)->Option<f64> {
    let u=u16s(&v["reportText"]);
    let start=u.iter().position(|x| !js_regex_space(*x)&&*x!=0x85)?;
    let u=&u[start..];if u.first()!=Some(&0x7B2C){return None}
    let mut j=1;while j<u.len()&&js_regex_space(u[j]){j+=1}
    let begin=j;while j<u.len()&&(48..=57).contains(&u[j]){j+=1}
    let n=String::from_utf16(&u[begin..j]).ok()?.parse::<f64>().ok()?;
    while j<u.len()&&js_regex_space(u[j]){j+=1}
    (n>0.0&&n.is_finite()&&matches!(u.get(j).copied(),Some(0x5831|0x62A5))).then_some(n)
}
fn numbered(a:&Value,b:&Value)->Option<i32>{
    match (report_num(a),report_num(b)){
        (Some(a),Some(b)) if a!=b=>return Some(if b>a{1}else{-1}),
        (Some(_),None)=>return Some(-1),_=>{}
    }
    match (optional(a,"agencyReport"),optional(b,"agencyReport")){
        (Some(a),Some(b))=>Some(if b>a{1}else if b<a{-1}else{0}),
        (Some(_),None)=>Some(-1),_=>None
    }
}
fn alias_get(rules:&[RowAlias],id:Units)->Units{
    rules.iter().find(|(a,_)|*a==id).map(|(_,b)|b.clone()).unwrap_or(id)
}
fn alias_put(rows:&mut Vec<RowAlias>,a:Units,b:Units){
    if let Some((_,v))=rows.iter_mut().find(|(x,_)|*x==a){*v=b}
    else{rows.push((a,b))}
}
fn matches_row(bucket:&str,aliases:&[RowAlias],has_alias:bool,unified:bool,ambiguous:bool,a:&Value,b:&Value)->Result<bool,()>{
    if raw(a)==raw(b){return Ok(true)}
    if has_alias{
        let id=alias_get(aliases,id_for(bucket,a));
        if !id.is_empty()&&id==alias_get(aliases,id_for(bucket,b)){return Ok(true)}
    }
    if same_agency(bucket,a,b,has_alias&&bucket!="cencEqlist",unified)
        && (!ambiguous||cenc_precision(a,b).is_none()){return Ok(true)}
    if bucket=="jmaEqlist"{
        return bucket_jma(&json!({"a":a,"b":b})).map(|v|v.as_bool().unwrap_or(false));
    }
    Ok(false)
}
fn bucket_upsert(c:&Value)->Result<Value,()> {
    use std::collections::HashSet;
    let bucket=c["bucket"].as_str().ok_or(())?;
    let incoming=&c["incoming"];let rows=arr(&c["rows"]);
    let has_alias=flag(c,"aliasesEnabled");let unified=flag(c,"unifiedAgency");
    let mut aliases:Vec<RowAlias>=arr(&c["aliases"]).iter().map(|x|(u16s(&x[0]),u16s(&x[1]))).collect();
    let same_id=id_for(bucket,incoming);
    let ambiguous=bucket=="cencEqlist"&&rows.iter().filter_map(|a|{
        let id=id_for(bucket,a);
        (id!=same_id&&cenc_precision(a,incoming).is_some()).then_some(id)
    }).collect::<HashSet<_>>().len()>1;
    let same=|i:usize,rules:&[RowAlias]|matches_row(bucket,rules,has_alias,unified,ambiguous,&rows[i],incoming);
    let mut indices=(0..rows.len()).collect::<Vec<_>>();
    let mut old=None;
    for i in indices.iter().copied(){if same(i,&aliases)?{old=Some(i);break}}
    let mut pruned=None;
    if let Some(mut best)=old {
        if matches!(bucket,"earlyEst"|"cencEqlist"|"cwaEqlist"){
            for i in best+1..rows.len(){
                if !same(i,&aliases)?{continue}
                let newer=if bucket=="cencEqlist"{cenc_precision(&rows[best],&rows[i])}
                else{numbered(&rows[best],&rows[i])};
                if newer==Some(1){best=i;}
            }
            let mut retain=Vec::new();
            for i in indices.iter().copied(){
                if rows[i]["ref"]==rows[best]["ref"]||!same(i,&aliases)?{retain.push(i);}
            }
            if indices.len()!=retain.len(){pruned=Some(retain.clone());}
            indices=retain;
            old=Some(best);
        }
    }
    let result=|pruned:Option<Vec<usize>>,updated:Option<Vec<i64>>,aliases:Vec<RowAlias>|
        json!({"pruned":pruned,"updated":updated,"aliases":aliases});
    if let Some(i)=old {
        let prev=&rows[i];
        let formal=|e:&Value|matches!(txt(e,"review").as_str(),"reviewed"|"formal"|"正式测定");
        let auto=|e:&Value|matches!(txt(e,"review").as_str(),"automatic"|"auto"|"自动测定");
        if formal(prev)&&auto(incoming){return Ok(result(pruned,None,aliases))}
        let upgrade=auto(prev)&&formal(incoming);
        let precision=if bucket=="cencEqlist"{cenc_precision(prev,incoming)}else{None};
        if has_alias {
            let (first,second)=(id_for(bucket,prev),id_for(bucket,incoming));
            let (root,other)=(alias_get(&aliases,first.clone()),alias_get(&aliases,second.clone()));
            if !root.is_empty()&&!other.is_empty(){
                for (_,x) in &mut aliases{if *x==other{*x=root.clone();}}
                alias_put(&mut aliases,first,root.clone());alias_put(&mut aliases,second,root);
                if aliases.len()>1000 {aliases.drain(..aliases.len()-1000);}
            }
        }
        if precision==Some(-1){return Ok(result(pruned,None,aliases))}
        let seq=if bucket=="earlyEst"{numbered(prev,incoming)}else{None};
        let (a,b)=(optional(prev,"agencyReport"),optional(incoming,"agencyReport"));
        if seq==Some(-1)||(seq!=Some(1)&&precision!=Some(1)&&!upgrade&&(
            (flag(c,"replay")&&(b.is_none()||a.zip(b).is_some_and(|(a,b)|b<=a)))||
             a.is_some_and(|a|b.is_none_or(|b|b<a))
        )) {return Ok(result(pruned,None,aliases))}
    }
    let mut retained=vec![-1];
    for i in indices{if !same(i,&aliases)?{retained.push(i as i64);}}
    let lookup=|i:i64|if i==-1{incoming}else{&rows[i as usize]};
    retained.sort_by_key(|&i|std::cmp::Reverse(s(lookup(i),"bucketUs")));
    retained.truncate(50);
    if has_alias{
        let kept=retained.iter().map(|&i|alias_get(&aliases,id_for(bucket,lookup(i)))).collect::<HashSet<_>>();
        aliases.retain(|(_,root)|kept.contains(root));
    }
    Ok(result(pruned,Some(retained),aliases))
}
