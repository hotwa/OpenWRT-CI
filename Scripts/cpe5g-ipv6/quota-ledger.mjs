// Persist cellular usage on OpenWrt; never modify modem counters or billing rows.
import fs from 'node:fs';
import path from 'node:path';
const decimal=x=>typeof x==='string'&&/^(0|[1-9][0-9]*)$/.test(x)&&x.length<=30;
const uuid=x=>typeof x==='string'&&/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(x);
export function counters(raw){
 const rows=Object.fromEntries(String(raw).trim().split('\n').map(l=>l.split('|')));
 if(!uuid(rows.boot)||!decimal(rows.rx)||!decimal(rows.tx))throw Error('Cellular kernel counters unavailable');
 return {boot:rows.boot,rx:rows.rx,tx:rows.tx};
}
function valid(state){
 return state?.version===1&&uuid(state.boot)&&decimal(state.rx)&&decimal(state.tx)&&decimal(state.used);
}
export function advance(previous,sample,vendorUsed){
 if(!uuid(sample?.boot)||!decimal(sample.rx)||!decimal(sample.tx)||!decimal(vendorUsed))throw Error('Invalid quota accounting sample');
 const rx=BigInt(sample.rx),tx=BigInt(sample.tx);
 let used;
 // Start a new, explicitly separate native accounting period. Vendor totals
 // may contain disputed history; importing them would undo a user's clear.
 if(previous===null)used=rx+tx;
 else{
  if(!valid(previous))throw Error('Invalid persistent quota ledger');
  if(previous.boot===sample.boot){
   if(rx<BigInt(previous.rx)||tx<BigInt(previous.tx))throw Error('Cellular counters regressed within one boot');
   used=BigInt(previous.used)+rx-BigInt(previous.rx)+tx-BigInt(previous.tx);
  }else used=BigInt(previous.used)+rx+tx;
 }
 return {version:1,...sample,used:used.toString()};
}
function safeDirectory(dir){
 const s=fs.lstatSync(dir);
 if(!s.isDirectory()||s.isSymbolicLink()||s.uid!==0||(s.mode&0o022))throw Error('Unsafe quota directory');
}
// Optional fail-soft official 10001 SMS carrier-pool guard.
// Tightens the effective limit to min(local_limit, dynamic_limit) when fresh and
// valid; missing, corrupted, disabled, or expired snapshots always fall back to
// the existing local quota limit (never causing a false disconnect).
export function applyCarrierGuard(quota,{file='/data/cpe5g-quota/carrier-guard.json',now=Math.floor(Date.now()/1000)}={}){
 if(!quota||!quota.enabled)return quota;
 let g;
 try{
  const s=fs.lstatSync(file);
  if(!s.isFile()||s.isSymbolicLink()||(s.mode&0o777)!==0o600||s.nlink!==1||s.size>4096)return quota;
  const fd=fs.openSync(file,fs.constants.O_RDONLY|fs.constants.O_NOFOLLOW);
  try{g=JSON.parse(fs.readFileSync(fd,'utf8'));}finally{fs.closeSync(fd);}
 }catch{return quota;}
 if(!g||g.version!==1||g.enabled!==true||!decimal(g.dynamic_limit)||!Number.isSafeInteger(g.updated)||!Number.isSafeInteger(g.expires_at))return quota;
 if(now>g.expires_at||g.updated>now+300)return quota;
 const localLimit=BigInt(quota.limit),dynLimit=BigInt(g.dynamic_limit),used=BigInt(quota.used);
 let effectiveLimit=dynLimit<localLimit?dynLimit:localLimit;
 if(g.carrier_blocked===true&&used<effectiveLimit)effectiveLimit=used;
 const blocked=effectiveLimit===0n||used>=effectiveLimit||g.carrier_blocked===true;
 return {
  ...quota,
  local_limit:quota.limit,
  limit:effectiveLimit.toString(),
  blocked,
  carrier_guard:{
   source:g.source||'china-telecom-10001-sms',
   remaining_gb:typeof g.remaining_gb==='number'?g.remaining_gb:null,
   buffer_gb:typeof g.buffer_gb==='number'?g.buffer_gb:null,
   carrier_blocked:g.carrier_blocked===true,
   expires_at:g.expires_at,
  },
 };
}
export class QuotaLedger{
 constructor({directory='/data/cpe5g-quota',mounts=()=>fs.readFileSync('/proc/mounts','utf8'),guardFile=null,now=()=>Math.floor(Date.now()/1000)}={}){
  this.directory=directory;this.mounts=mounts;this.guardFile=guardFile||path.join(directory,'carrier-guard.json');this.now=now;
 }
 account(quota,sample){
  if(!quota||typeof quota.enabled!=='boolean'||!decimal(quota.limit)||!decimal(quota.used))throw Error('Invalid modem quota');
  if(!this.mounts().split('\n').some(l=>{const p=l.split(' ');return p[1]==='/data'&&p[0].startsWith('/dev/')&&['ext4','f2fs'].includes(p[2])&&p[3]?.split(',').includes('rw');}))throw Error('Quota persistence requires writable eMMC');
  safeDirectory(path.dirname(this.directory));
  try{fs.mkdirSync(this.directory,{mode:0o700});}catch(e){if(e.code!=='EEXIST')throw e;}
  safeDirectory(this.directory);
  const file=path.join(this.directory,'ledger.json');let previous=null;
  try{
   const s=fs.lstatSync(file);
   if(!s.isFile()||s.isSymbolicLink()||s.uid!==0||(s.mode&0o777)!==0o600||s.nlink!==1||s.size>4096)throw Error('Unsafe quota ledger');
   const fd=fs.openSync(file,fs.constants.O_RDONLY|fs.constants.O_NOFOLLOW);
   try{previous=JSON.parse(fs.readFileSync(fd,'utf8'));}finally{fs.closeSync(fd);}
  }catch(e){if(e.code!=='ENOENT')throw e;}
  const next=advance(previous,sample,quota.used);
  if(JSON.stringify(previous)!==JSON.stringify(next)){
   const temporary=file+'.'+process.pid+'.new';
   const fd=fs.openSync(temporary,fs.constants.O_WRONLY|fs.constants.O_CREAT|fs.constants.O_EXCL|fs.constants.O_NOFOLLOW,0o600);
   try{fs.writeFileSync(fd,JSON.stringify(next)+'\n');fs.fsyncSync(fd);}finally{fs.closeSync(fd);}
   try{fs.renameSync(temporary,file);const dir=fs.openSync(this.directory,fs.constants.O_RDONLY);try{fs.fsyncSync(dir);}finally{fs.closeSync(dir);}}
   catch(e){try{fs.unlinkSync(temporary);}catch{}throw e;}
  }
  const base={...quota,vendor_used:quota.used,used:next.used,source:'emmc-cellular-counters',blocked:quota.enabled&&(BigInt(quota.limit)===0n||BigInt(next.used)>=BigInt(quota.limit))};
  return applyCarrierGuard(base,{file:this.guardFile,now:this.now()});
 }
}
