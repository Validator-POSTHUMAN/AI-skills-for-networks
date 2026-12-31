globalThis.__flopTip=(()=>{
// Runtime 1014062 (31 Dec 2026): pool priority = tip * k, k = how many such transactions fit into a block. Nothing saturates,
// so block space is an auction. Price = percentile of the tips on single registerSessionEvidence transactions in the last 8 blocks.
// The era is already fixed when this runs, so all lookups together get DEADLINE ms; then the last price (up to 60 s old) or the fallback.
const E=process.env,W=10n**12n,WIN=8,MIN=20,DEADLINE=4e3,off=E.FLOP_TX_TIP_MODE==="off";
const num=(k,d,max=1e6)=>{const r=E[k];if(r===undefined||r.trim()==="")return d;const v=Number(r);if(Number.isFinite(v)&&v>=0&&v<=max)return v;if(!off)console.log(`[tip] ${k} is not a number from 0 to ${max}: using ${d}`);return d};
const f=v=>BigInt(Math.round(v*1e6))*W,fmt=v=>(Number(v/W)/1e6).toFixed(4);
const cap=f(num("FLOP_TX_TIP_CAP_FLOP",12)),hourMax=f(num("FLOP_TX_TIP_HOURLY_MAX_FLOP",60)),unitMax=f(num("FLOP_TX_TIP_UNIT_MAX_FLOP",.5)),
  fb=f(num("FLOP_TX_TIP_FALLBACK_FLOP",.2)),P=num("FLOP_TX_TIP_PERCENTILE",50,100),hist=[];
let blocks=new Map(),ref=null,refSpec=null,sample=null,last=null,at=0,busy=null;
if(!off)console.log(`[tip] enabled (POSTHUMAN worker patch): p${P} of registration tips in the last ${WIN} blocks, max ${fmt(unitMax)} FLOP per registration, cap ${fmt(cap)} FLOP/tx, ${fmt(hourMax)} FLOP/h, fallback ${fmt(fb)}`);
const limit=(p,ms,what)=>new Promise((ok,no)=>{const h=setTimeout(()=>no(new Error(`${what} timeout`)),Math.max(1,ms));p.then(v=>{clearTimeout(h);ok(v)},e=>{clearTimeout(h);no(e)})});
const msg=e=>String(e?.message??e).split("\n")[0].slice(0,80);
const fits=async(api,u8,len)=>{const raw=await api.rpc.state.call("TransactionPaymentApi_query_info",api.createType("(Bytes,u32)",[u8,u8.length]).toHex());
  const rt=api.createType("(Compact<u64>,Compact<u64>,u8,u128)",raw)[0].unwrap().toBigInt(),mb=api.consts.system.blockWeights.maxBlock.refTime.toBigInt(),ml=api.consts.system.blockLength.max.normal.toBigInt();
  let n=rt>0n?mb/rt:1n;const nl=ml/BigInt(len);if(nl<n)n=nl;return n<1n?1n:n};
const scan=async api=>{const best=(await api.rpc.chain.getHeader()).number.toNumber(),next=new Map(),want=[];let seen=null;for(let n=best;n>best-WIN&&n>0;n--)want.push(n);
  await Promise.all(want.map(async n=>{if(blocks.has(n)){next.set(n,blocks.get(n));return}const b=await api.rpc.chain.getBlock(await api.rpc.chain.getBlockHash(n)),t=[];
    for(const x of b.block.extrinsics)if(x.isSigned&&x.method.section==="computeChannel"&&x.method.method==="registerSessionEvidence"){t.push(x.tip.toBigInt());seen=x}
    next.set(n,t)}));return{next,seen}};
const refresh=async api=>{const{next,seen}=await limit(scan(api),1e4,"block scan");blocks=next;if(seen)sample=seen;
  const a=[...blocks.values()].flat().sort((x,y)=>x<y?-1:x>y?1:0);if(a.length<MIN)throw new Error(`only ${a.length} registrations in the last ${WIN} blocks`);
  last=a[Math.floor((a.length-1)*P/100)];at=Date.now();
  const spec=String(api.runtimeVersion.specVersion);if(sample&&refSpec!==spec){ref=await limit(fits(api,sample.toU8a(),sample.encodedLength),1e4,"query_info");refSpec=spec}};
return async(api,tx,addr,nonce,era,blockHash)=>{if(off)return 0n;const t0=Date.now(),left=()=>DEADLINE-(Date.now()-t0);let name="?",unit=fb,how="market",n=1n,tip;
  try{name=`${tx.method.section}.${tx.method.method}`;if(tx.method.method==="forceBatch")n=BigInt(Math.max(1,tx.method.args?.[0]?.length??1));
    const own=(async()=>{const fk=api.tx(tx.method);fk.signFake(addr,{nonce,era,blockHash,genesisHash:api.genesisHash,runtimeVersion:api.runtimeVersion,signedExtensions:api.registry.signedExtensions});return fits(api,fk.toU8a(),fk.encodedLength+16)})();own.catch(()=>{});
    try{if(Date.now()-at>2e3){busy??=refresh(api).finally(()=>{busy=null});await limit(busy,left(),"price")}unit=last}
    catch(e){if(last!==null&&Date.now()-at<6e4){unit=last;how=`last known price: ${msg(e)}`}else how=`fallback price: ${msg(e)}`}
    if(unit>unitMax){unit=unitMax;how+=", at the per-registration max"}
    if(ref===null||refSpec!==String(api.runtimeVersion.specVersion))throw new Error("no reference for this runtime yet");
    const k=await limit(own,left(),"query_info");tip=(unit*ref+k-1n)/k}
  catch(e){if(unit>unitMax)unit=unitMax;tip=unit*n;how+=`; ${n} x price, not scaled: ${msg(e)}`}
  if(tip>cap){tip=cap;how+=", capped"}
  const now=Date.now();while(hist.length&&hist[0][0]<now-36e5)hist.shift();const spent=hist.reduce((s,x)=>s+x[1],0n);
  if(spent+tip>hourMax){console.log(`[tip] ${name}: hourly limit reached (${fmt(spent)} FLOP in the last hour, this one needs ${fmt(tip)}), tip 0`);return 0n}
  hist.push([now,tip]);console.log(`[tip] ${name} tip ${fmt(tip)} FLOP (${how}, ${fmt(unit)} per registration; last hour ${fmt(spent+tip)})`);return tip}})();
