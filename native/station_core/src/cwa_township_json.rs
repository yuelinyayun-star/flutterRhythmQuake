//! Projection of the three documented CWA fields. Unused metadata is validated
//! syntactically, never converted to floating-point numbers or Unicode scalars.
//! In particular a non-representable number in an unused field is irrelevant.
use std::borrow::Cow;
#[derive(Clone,Copy)]enum Frame{ArrayFirst,ArrayNext,ArrayEnd,ObjectFirst,ObjectKey,ObjectValue,ObjectEnd}
struct Scan<'a>{s:&'a [u8],i:usize,stack:Vec<Frame>}
impl<'a> Scan<'a>{
 fn ws(&mut self){while matches!(self.s.get(self.i),Some(b' '|b'\t'|b'\r'|b'\n')){self.i+=1;}}
 fn take(&mut self,c:u8)->bool{self.ws();if self.s.get(self.i)==Some(&c){self.i+=1;true}else{false}}
 fn string(&mut self)->Option<&'a [u8]>{
  self.ws();let from=self.i;if self.s.get(self.i)!=Some(&b'"'){return None;}self.i+=1;
  loop{let b=*self.s.get(self.i)?;self.i+=1;match b{b'"'=>return Some(&self.s[from..self.i]),0..=31=>return None,b'\\'=>{
   let e=*self.s.get(self.i)?;self.i+=1;match e{b'"'|b'/'|b'\\'|b'b'|b'f'|b'n'|b'r'|b't'=>{},b'u'=>{let lim=self.i.checked_add(4)?;if !self.s.get(self.i..lim)?.iter().all(u8::is_ascii_hexdigit){return None;}self.i=lim;},_=>return None}
  },_=>{}}}
 }
 fn digits(&mut self)->Option<()>{let from=self.i;while self.s.get(self.i).is_some_and(u8::is_ascii_digit){self.i+=1;}(self.i!=from).then_some(())}
 fn number(&mut self)->Option<()>{
  if self.s.get(self.i)==Some(&b'-'){self.i+=1;}
  match self.s.get(self.i)?{b'0'=>self.i+=1,b'1'..=b'9'=>self.digits()?,_=>return None}
  if self.s.get(self.i)==Some(&b'.'){self.i+=1;self.digits()?;}
  if matches!(self.s.get(self.i),Some(b'e'|b'E')){self.i+=1;if matches!(self.s.get(self.i),Some(b'+'|b'-')){self.i+=1;}self.digits()?;}Some(())
 }
 fn atom(&mut self)->Option<()>{self.ws();match *self.s.get(self.i)?{
  b'{'|b'['=>{let arr=self.s[self.i]==b'[';self.i+=1;self.stack.push(if arr{Frame::ArrayFirst}else{Frame::ObjectFirst});},
  b'"'=>{self.string()?;},b'-'|b'0'..=b'9'=>self.number()?,
  x@(b't'|b'f'|b'n')=>{let expected=match x{b't'=>&b"true"[..],b'f'=>&b"false"[..],_=>&b"null"[..]};if !self.s[self.i..].starts_with(expected){return None;}self.i+=expected.len();},_=>return None
 }Some(())}
 fn value(&mut self)->Option<&'a [u8]>{self.ws();let from=self.i;debug_assert!(self.stack.is_empty());self.atom()?;
  while let Some(f)=self.stack.pop(){match f{
   Frame::ArrayFirst if self.take(b']')=>{},Frame::ArrayFirst|Frame::ArrayNext=>{self.stack.push(Frame::ArrayEnd);self.atom()?;},
   Frame::ArrayEnd=>{if !self.take(b']'){if !self.take(b','){return None;}self.stack.push(Frame::ArrayNext);}},
   Frame::ObjectFirst if self.take(b'}')=>{},Frame::ObjectFirst|Frame::ObjectKey=>{self.string()?;if !self.take(b':'){return None;}self.stack.push(Frame::ObjectValue);},
   Frame::ObjectValue=>{self.stack.push(Frame::ObjectEnd);self.atom()?;},
   Frame::ObjectEnd=>{if !self.take(b'}'){if !self.take(b','){return None;}self.stack.push(Frame::ObjectKey);}}
  }}Some(&self.s[from..self.i])
 }
}
fn string(v:&[u8])->Option<Cow<'_,str>>{if v.len()<2||v[0]!=b'"'{return None;}let inner=&v[1..v.len()-1];if !inner.contains(&b'\\'){return std::str::from_utf8(inner).ok().map(Cow::Borrowed);}
 serde_json::from_slice::<String>(v).ok().map(Cow::Owned)
}
pub(super) fn collect<'a>(raw:&'a str, mut visit:impl FnMut(&str,&str))->Option<()> {
 let mut p=Scan{s:raw.as_bytes(),i:0,stack:Vec::new()};
 if !p.take(b'['){return None;}
 if !p.take(b']'){loop{
  if p.take(b'{'){
   let(mut name,mut intens_to,mut intensity)=(None,None,None);
   if !p.take(b'}'){loop{
    let key=string(p.string()?);if !p.take(b':'){return None;}let value=p.value()?;
    match key.as_deref(){Some("name")=>name=Some(value),Some("intensityTo")=>intens_to=Some(value),Some("intensity")=>intensity=Some(value),_=>{}}
    if p.take(b'}'){break;}if !p.take(b','){return None;}
   }}
   if let (Some(n),Some(v))=(name.and_then(string),intens_to.filter(|v|*v!=b"null").or(intensity)){
    let rank=if v.first()==Some(&b'"'){string(v)}else if matches!(v.first(),Some(b'-'|b'0'..=b'9')){std::str::from_utf8(v).ok().map(Cow::Borrowed)}else{None};
    if let Some(r)=rank{visit(&n,&r);}
   }
  }else{p.value()?;}
  if p.take(b']'){break;}if !p.take(b','){return None;}
 }}
 p.ws();(p.i==p.s.len()).then_some(())
}