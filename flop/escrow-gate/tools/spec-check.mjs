import { ApiPromise, WsProvider } from '@polkadot/api';
const api = await ApiPromise.create({ provider: new WsProvider(process.env.RPC), noInitWarn: true });
const top = (await api.rpc.chain.getHeader()).number.toNumber();
const spec = async (b) => (await api.rpc.state.getRuntimeVersion(await api.rpc.chain.getBlockHash(b))).specVersion.toNumber();
const now = await spec(top); console.log('head', top, 'spec', now);
let lo = top - 200000, hi = top;
if (await spec(lo) === now) { console.log('same spec 200k blocks ago'); } else {
  while (hi - lo > 1) { const m = (lo + hi) >> 1; if (await spec(m) === now) hi = m; else lo = m; }
  const h = await api.rpc.chain.getBlockHash(hi); const ts = (await (await api.at(h)).query.timestamp.now()).toNumber();
  console.log('upgrade at block', hi, new Date(ts).toISOString(), 'from', await spec(lo));
}
const multAt = async (b) => Number((await (await api.at(await api.rpc.chain.getBlockHash(b))).query.transactionPayment.nextFeeMultiplier()).toBigInt() / 10n ** 12n) / 1e6;
for (const d of [0, 300, 1000, 3000, 6000, 10000]) console.log('mult at head-' + d, (await multAt(top - d)).toFixed(3));
const at = await api.at(await api.rpc.chain.getBlockHash(top));
console.log('pallets with fee/ceiling consts:', Object.entries(api.consts).flatMap(([p, c]) => Object.keys(c).filter(k => /fee|ceil|multiplier|cap/i.test(k)).map(k => p + '.' + k + '=' + String(c[k]).slice(0, 60))).join('\n'));
await api.disconnect();
