// Read-only: per-call miner fee divided by the fee multiplier at the parent block, over sampled recent blocks.
import { ApiPromise, WsProvider } from '@polkadot/api';
const api = await ApiPromise.create({ provider: new WsProvider(process.env.RPC), noInitWarn: true });
const top = (await api.rpc.chain.getHeader()).number.toNumber();
const SPAN = Number(process.env.SPAN || 6000), STEP = Number(process.env.STEP || 6);
const want = new Set(['computeChannel.settle', 'computeChannel.registerSessionEvidence', 'computeChannel.submitToplocEvidence', 'computeChannel.forceAck', 'computeChannel.ack']);
const rows = {};
for (let b = top - SPAN; b <= top; b += STEP) {
  const h = await api.rpc.chain.getBlockHash(b); const ph = await api.rpc.chain.getBlockHash(b - 1);
  const [blk, at, pat] = await Promise.all([api.rpc.chain.getBlock(h), api.at(h), api.at(ph)]);
  const [ev, m] = await Promise.all([at.query.system.events(), pat.query.transactionPayment.nextFeeMultiplier()]);
  const mult = Number(m.toBigInt() / 10n ** 12n) / 1e6;
  blk.block.extrinsics.forEach((x, i) => {
    const call = `${x.method.section}.${x.method.method}`;
    if (!want.has(call)) return;
    const paid = ev.find((e) => e.phase.isApplyExtrinsic && e.phase.asApplyExtrinsic.toNumber() === i && e.event.section === 'transactionPayment' && e.event.method === 'TransactionFeePaid');
    if (!paid) return;
    const fee = Number(paid.event.data[1].toBigInt() / 10n ** 12n) / 1e6;
    (rows[call] ??= []).push([fee / mult, mult, fee]);
  });
}
const q = (a, p) => a[Math.min(a.length - 1, Math.floor(p * (a.length - 1)))];
for (const [call, r] of Object.entries(rows)) {
  const ratios = r.map((x) => x[0]).sort((a, b) => a - b); const mults = r.map((x) => x[1]).sort((a, b) => a - b);
  console.log(call, 'n', r.length, 'fee/mult p50', q(ratios, .5).toFixed(5), 'p90', q(ratios, .9).toFixed(5), 'p99', q(ratios, .99).toFixed(5), 'mult range', mults[0].toFixed(1), '-', mults.at(-1).toFixed(1));
}
await api.disconnect();
