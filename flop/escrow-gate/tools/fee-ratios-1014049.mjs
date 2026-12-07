// Read-only: miner call fees since FROM block (set FROM to the upgrade block from spec-check.mjs): absolute fee and fee / multiplier.
import { ApiPromise, WsProvider } from '@polkadot/api';
const api = await ApiPromise.create({ provider: new WsProvider(process.env.RPC), noInitWarn: true });
const top = (await api.rpc.chain.getHeader()).number.toNumber();
const FROM = Number(process.env.FROM), STEP = Number(process.env.STEP || 1);
const want = new Set(['computeChannel.settle', 'computeChannel.registerSessionEvidence', 'computeChannel.submitToplocEvidence', 'computeChannel.forceAck', 'computeChannel.ack', 'computeChannel.openChannelWithProfiledOffer', 'computeChannel.timeout']);
const rows = {}; const F = (x) => Number(BigInt(x) / 10n ** 12n) / 1e6;
for (let b = FROM; b <= top; b += STEP) {
  const h = await api.rpc.chain.getBlockHash(b); const ph = await api.rpc.chain.getBlockHash(b - 1);
  const [blk, at, pat] = await Promise.all([api.rpc.chain.getBlock(h), api.at(h), api.at(ph)]);
  const ev = await at.query.system.events();
  let mult = null;
  for (const [i, x] of blk.block.extrinsics.entries()) {
    const call = `${x.method.section}.${x.method.method}`;
    if (!want.has(call)) continue;
    const paid = ev.find((e) => e.phase.isApplyExtrinsic && e.phase.asApplyExtrinsic.toNumber() === i && e.event.section === 'transactionPayment' && e.event.method === 'TransactionFeePaid');
    if (!paid) continue;
    mult ??= Number((await pat.query.transactionPayment.nextFeeMultiplier()).toBigInt() / 10n ** 12n) / 1e6;
    const fee = F(paid.event.data[1].toBigInt());
    (rows[call] ??= []).push({ b, mult, fee });
  }
}
const q = (a, p) => a[Math.min(a.length - 1, Math.floor(p * (a.length - 1)))];
for (const [call, r] of Object.entries(rows)) {
  const fees = r.map((x) => x.fee).sort((a, b) => a - b), ratios = r.map((x) => x.fee / x.mult).sort((a, b) => a - b), mults = r.map((x) => x.mult).sort((a, b) => a - b);
  console.log(call, 'n', r.length, '| fee p50', q(fees, .5).toFixed(5), 'p90', q(fees, .9).toFixed(5), 'max', fees.at(-1).toFixed(5), '| fee/mult p50', q(ratios, .5).toFixed(5), 'p90', q(ratios, .9).toFixed(5), 'p99', q(ratios, .99).toFixed(5), '| mult', mults[0].toFixed(2), '-', mults.at(-1).toFixed(2));
}
await api.disconnect();
