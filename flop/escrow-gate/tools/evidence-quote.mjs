// Read-only: for sampled registerSessionEvidence extrinsics, the up-front quote (TransactionPaymentApi at the parent block), the charged fee and the multiplier; plus a linear fit fee = a + b*mult.
import { ApiPromise, WsProvider } from '@polkadot/api';
const api = await ApiPromise.create({ provider: new WsProvider(process.env.RPC), noInitWarn: true });
const top = (await api.rpc.chain.getHeader()).number.toNumber();
const FROM = Number(process.env.FROM), STEP = Number(process.env.STEP || 20);
const F = (x) => Number(BigInt(x) / 10n ** 12n) / 1e6; const out = [];
for (let b = FROM; b <= top; b += STEP) {
  const h = await api.rpc.chain.getBlockHash(b), ph = await api.rpc.chain.getBlockHash(b - 1);
  const [blk, at, pat] = await Promise.all([api.rpc.chain.getBlock(h), api.at(h), api.at(ph)]);
  const ev = await at.query.system.events();
  const mult = Number((await pat.query.transactionPayment.nextFeeMultiplier()).toBigInt() / 10n ** 12n) / 1e6;
  for (const [i, x] of blk.block.extrinsics.entries()) {
    if (x.method.section !== 'computeChannel' || !['registerSessionEvidence', 'settle', 'submitToplocEvidence'].includes(x.method.method)) continue;
    const paid = ev.find((e) => e.phase.isApplyExtrinsic && e.phase.asApplyExtrinsic.toNumber() === i && e.event.method === 'TransactionFeePaid');
    if (!paid) continue;
    let quote = null; try { quote = F((await pat.call.transactionPaymentApi.queryInfo(x, x.encodedLength)).partialFee.toBigInt()); } catch (e) { quote = NaN; }
    out.push({ m: x.method.method, mult, fee: F(paid.event.data[1].toBigInt()), quote });
    break;
  }
}
for (const name of ['registerSessionEvidence', 'settle', 'submitToplocEvidence']) {
  const r = out.filter((o) => o.m === name); if (!r.length) continue;
  const n = r.length, mx = r.reduce((s, o) => s + o.mult, 0) / n, my = r.reduce((s, o) => s + o.fee, 0) / n;
  const b = r.reduce((s, o) => s + (o.mult - mx) * (o.fee - my), 0) / r.reduce((s, o) => s + (o.mult - mx) ** 2, 0), a = my - b * mx;
  const qr = r.filter((o) => Number.isFinite(o.quote)).map((o) => o.quote / o.mult).sort((p, q) => p - q);
  console.log(name, 'n', n, 'fit fee = ', a.toFixed(4), '+', b.toFixed(5), '* mult', '| quote/mult min', qr[0]?.toFixed(4), 'p50', qr[qr.length >> 1]?.toFixed(4), 'max', qr.at(-1)?.toFixed(4), '| quote max', Math.max(...r.map((o) => o.quote)).toFixed(4));
  console.log('  samples mult/quote/fee:', r.filter((_, i) => i % Math.ceil(n / 10) === 0).map((o) => `${o.mult.toFixed(1)}/${o.quote.toFixed(3)}/${o.fee.toFixed(3)}`).join(' '));
}
await api.disconnect();
