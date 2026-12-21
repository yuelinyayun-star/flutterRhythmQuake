// Web platform adapter for the established flutter_secure_storage_web 1.2.1 format.
// Uses only the system Storage and WebCrypto interfaces; no substitute cipher,
// session cache, permission prompt, or data access happens on module import.
const keyPath=(area,key)=>area+"."+key;
const unpack=s=>Uint8Array.from(atob(s),c=>c.charCodeAt(0));
function pack(bytes) {
  let str=""; const data=new Uint8Array(bytes);
  for(let offset=0;offset<data.length;offset+=8192)str+=String.fromCharCode(...data.subarray(offset,offset+8192));
  return btoa(str);
}
function params(iv){return {name:"AES-GCM",length:256,iv};}
async function platformKey(area,algorithm) {
  const encoded=localStorage.getItem(area);
  if(encoded!==null)return crypto.subtle.importKey("raw",unpack(encoded),algorithm,false,["encrypt","decrypt"]);
  const k=await crypto.subtle.generateKey(algorithm,true,["encrypt","decrypt"]);
  localStorage.setItem(area,pack(await crypto.subtle.exportKey("raw",k)));
  return k;
}
async function openRecord(area,record) {
  if(record===null)return null;
  const parts=record.split(".");
  const alg=params(unpack(parts[0])), key=await platformKey(area,alg);
  return new TextDecoder("utf-8",{fatal:true}).decode(await crypto.subtle.decrypt(alg,key,unpack(parts[1])));
}
export function containsRecord(area,key){return localStorage.getItem(keyPath(area,key))!==null;}
export function deleteRecord(area,key){localStorage.removeItem(keyPath(area,key));}
export function deleteAllRecords(){localStorage.clear();}
export function readRecord(area,key){return openRecord(area,localStorage.getItem(keyPath(area,key)));}
export async function writeRecord(area,key,value) {
  const iv=crypto.getRandomValues(new Uint8Array(12)),alg=params(iv);
  const k=await platformKey(area,alg);
  const buf=await crypto.subtle.encrypt(alg,k,new TextEncoder().encode(value));
  localStorage.setItem(keyPath(area,key),pack(iv)+"."+pack(buf));
}
export async function listRecords(area) {
 const prefix=area+".",out=[];
 for(let j=0;j<localStorage.length;j++){
   const key=localStorage.key(j);
   if(key===null||!key.startsWith(prefix))continue;
   const value=await openRecord(area,localStorage.getItem(key));
   if(value!==null)out.push([key.substring(prefix.length),value]);
 }
 return out;
}
