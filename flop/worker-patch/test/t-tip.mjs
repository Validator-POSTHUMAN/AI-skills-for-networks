// Offline tests for hook-tip.js (no chain, no keys, no network). node test/t-tip.mjs
import fs from "node:fs"; import path from "node:path"; import assert from "node:assert/strict";
const src = fs.readFileSync(path.join(import.meta.dirname, "..", "hooks", "hook-tip.js"), "utf8");
const F = 10n ** 18n, fl = (x) => BigInt(Math.round(x * 1e6)) * 10n ** 12n; let pass = 0; const ok = (m) => { pass++; console.log("ok", m); };
const quiet = console.log;
function load(env = {}) { for (const k of Object.keys(process.env)) if (k.startsWith("FLOP_TX_TIP_")) delete process.env[k]; Object.assign(process.env, env);
  const log = []; console.log = (x) => log.push(x); (0, eval)(src); const tip = globalThis.__flopTip;
  return { log, tip: async (...a) => { console.log = (x) => log.push(x); try { return await tip(...a); } finally { console.log = quiet; } } }; }
// fake chain: k(single) = 490, k(batch of n) = floor(490 / n); tips = registration tips per block
function chain({ tips = (n) => Array(5).fill(0.2), best = 100, fail = {} } = {}) { const c = { best, blocks: 0, infos: 0, spec: 1 };
  const x = (t, n = 1) => ({ isSigned: true, n, encodedLength: 190, tip: { toBigInt: () => fl(t) }, method: { section: "computeChannel", method: "registerSessionEvidence" }, toU8a: () => ({ n, ref: true, length: 190 }) });
  const noise = { isSigned: true, tip: { toBigInt: () => 9n * F }, method: { section: "utility", method: "forceBatch" } };
  c.api = { genesisHash: "g", get runtimeVersion() { return { specVersion: c.spec }; }, registry: { signedExtensions: [] },
    consts: { system: { blockWeights: { maxBlock: { refTime: { toBigInt: () => 490_000n } } }, blockLength: { max: { normal: { toBigInt: () => 10n ** 9n } } } } },
    createType: (t, v) => t.startsWith("(Bytes") ? { toHex: () => v[0] } : [{ unwrap: () => ({ toBigInt: () => v }) }],
    tx: (m) => ({ signFake() {}, encodedLength: 190, toU8a: () => ({ n: m.n, length: 190 }) }),
    rpc: { state: { call: async (_, u) => { c.infos++; if (fail.infoHang) await new Promise(() => {}); if (fail.info || (fail.ref && u.ref)) throw new Error("no info"); return BigInt(u.n) * 1000n; } },
      chain: { getHeader: async () => { if (fail.hang) await new Promise(() => {}); if (fail.head) throw new Error("rpc down"); return { number: { toNumber: () => c.best } }; }, getBlockHash: async (n) => n,
        getBlock: async (n) => { if (fail.block === n) throw new Error("no block"); c.blocks++; return { block: { extrinsics: [noise, { isSigned: false }, ...tips(n).map((t) => x(t))] } }; } } } };
  return c; }
const one = { method: { section: "computeChannel", method: "registerSessionEvidence", n: 1 } }, batch = (n) => ({ method: { section: "utility", method: "forceBatch", n, args: [Array(n)] } });
const go = (h, c, tx = one) => h.tip(c.api, tx, "addr", 1n, "era", "0x");
{ const h = load(), c = chain({ tips: () => [0.1, 0.15, 0.2, 0.3, 0.9] }); assert.equal(await go(h, c), fl(0.2)); assert.equal(c.blocks, 8); ok("median of the last 8 blocks, other calls ignored"); }
{ const h = load({ FLOP_TX_TIP_PERCENTILE: "0" }), c = chain({ tips: () => [0.1, 0.15, 0.2, 0.3, 0.4] }); assert.equal(await go(h, c), fl(0.1)); ok("percentile setting"); }
{ const h = load(), c = chain(); assert.equal(await go(h, c, batch(2)), fl(0.4)); const t = await go(h, c, batch(8)); assert.ok(t >= fl(1.6) && t < fl(1.65)); ok("batch tip scales so that its priority equals a single's"); }
{ const h = load(), c = chain({ tips: () => Array(5).fill(3) }); assert.equal(await go(h, c), fl(0.5)); ok("price never above the per-registration max"); }
{ const h = load({ FLOP_TX_TIP_CAP_FLOP: "1" }), c = chain(); assert.equal(await go(h, c, batch(10)), F); assert.match(h.log.at(-1), /capped/); ok("per-transaction cap"); }
{ const h = load({ FLOP_TX_TIP_HOURLY_MAX_FLOP: "0.5" }), c = chain(); await go(h, c); await go(h, c); assert.equal(await go(h, c), 0n); assert.match(h.log.at(-1), /hourly limit reached/); ok("hourly budget"); }
{ const h = load(), c = chain({ fail: { head: true } }); assert.equal(await go(h, c), fl(0.2)); assert.match(h.log.at(-1), /fallback price: rpc down/); ok("RPC failure: fallback price"); }
{ const h = load({ FLOP_TX_TIP_FALLBACK_FLOP: "0.1" }), c = chain({ tips: () => [0.4, 0.4] }); assert.equal(await go(h, c), fl(0.1)); assert.match(h.log.at(-1), /only 16 registrations/); ok("too few samples: fallback price"); }
{ const h = load(), c = chain({ tips: () => Array(5).fill(0.3), fail: { info: true } }); assert.equal(await go(h, c, batch(4)), fl(1.2)); assert.match(h.log.at(-1), /4 x price, not scaled/); ok("query_info failure: price times the number of items"); }
{ const h = load(), c = chain({ tips: (n) => Array(5).fill(n > 100 ? 0.4 : 0.1) }); assert.equal(await go(h, c), fl(0.1)); const now = Date.now;
  await go(h, c); assert.equal(c.blocks, 8); c.best = 106; Date.now = () => now() + 3000; try { assert.equal(await go(h, c), fl(0.4)); } finally { Date.now = now; } assert.equal(c.blocks, 14); ok("follows the market, fetches only new blocks, at most every 2 s"); }
{ const h = load(), c = chain(); await Promise.all([go(h, c), go(h, c), go(h, c)]); assert.equal(c.blocks, 8); ok("concurrent calls share one scan"); }
{ const h = load(), c = chain(); await go(h, c); const n = c.infos; await go(h, c); assert.equal(c.infos, n + 1); c.spec = 2; const now = Date.now; Date.now = () => now() + 3000; try { await go(h, c); } finally { Date.now = now; } assert.equal(c.infos, n + 3); ok("reference weight re-read after a runtime upgrade"); }
{ const h = load(), fail = {}, c = chain({ fail }); await go(h, c); c.spec = 2; fail.ref = true; const now = Date.now; Date.now = () => now() + 3000; try { await go(h, c); assert.equal(await go(h, c, batch(2)), fl(0.4)); } finally { Date.now = now; }
  assert.match(h.log.at(-1), /2 x price, not scaled: no reference for this runtime/); ok("reference of an older runtime is never used"); }
{ const h = load(), c = chain({ fail: { head: true } }); assert.equal(await go(h, c, batch(24)), fl(4.8)); ok("batch before any reference: fallback price times the number of items"); }
{ const h = load(), fail = { hang: true }, c = chain({ fail }), t0 = Date.now(); const [a, b] = await Promise.all([go(h, c), go(h, c, batch(3))]); const ms = Date.now() - t0;
  assert.equal(a, fl(0.2)); assert.equal(b, fl(0.6)); assert.ok(ms >= 3900 && ms < 5000, `${ms} ms`); ok("hanging RPC: 4 s in total, then the fallback"); }
{ const h = load(), fail = { infoHang: true }, c = chain({ fail }), t0 = Date.now(); await go(h, c); assert.ok(Date.now() - t0 < 5000); ok("hanging query_info: 4 s in total"); }
{ const h = load(), fail = {}, c = chain({ tips: () => Array(5).fill(0.3), fail }); await go(h, c); const now = Date.now; let d = 3000; Date.now = () => now() + d; try {
    c.best = 101; fail.block = 101; assert.equal(await go(h, c), fl(0.3)); assert.match(h.log.at(-1), /last known price: no block/);
    d = 70000; assert.equal(await go(h, c), fl(0.2)); assert.match(h.log.at(-1), /fallback price/);
    fail.block = 0; assert.equal(await go(h, c), fl(0.3)); assert.match(h.log.at(-1), /\(market/); } finally { Date.now = now; } ok("failed scan: last price up to 60 s, then fallback, then recovery"); }
{ const h = load({ FLOP_TX_TIP_HOURLY_MAX_FLOP: "1" }), c = chain(); const r = await Promise.all(Array.from({ length: 9 }, () => go(h, c))); assert.equal(r.reduce((a, b) => a + b, 0n), F); ok("concurrent calls cannot pass the hourly limit"); }
{ const h = load({ FLOP_TX_TIP_CAP_FLOP: "x", FLOP_TX_TIP_UNIT_MAX_FLOP: "-1", FLOP_TX_TIP_PERCENTILE: "500", FLOP_TX_TIP_FALLBACK_FLOP: "Infinity" }), c = chain({ tips: () => [0.1, 0.15, 0.2, 0.3, 0.9] });
  assert.equal(h.log.filter((x) => /using/.test(x)).length, 4); assert.equal(await go(h, c), fl(0.2)); ok("invalid settings: defaults and a warning"); }
{ const h = load({ FLOP_TX_TIP_MODE: "off" }), c = chain(); assert.equal(await go(h, c), 0n); assert.equal(c.blocks, 0); assert.equal(h.log.length, 0); ok("off: tip 0, no RPC"); }
console.log(`PASS ${pass}`);
