// Offline tests for the worker patch hooks (no chain, no keys, no network). node test/t-patch.mjs
import fs from "node:fs"; import os from "node:os"; import path from "node:path"; import crypto from "node:crypto"; import assert from "node:assert/strict";
process.env.FLOP_REG_BATCH_WINDOW_MS = "30"; process.env.FLOP_REG_BATCH = "on";
const dir = path.resolve(import.meta.dirname, "..");
for (const f of ["hook-era.js", "hook-dead.js", "hook-regbatch.js"]) (0, eval)(fs.readFileSync(path.join(dir, "hooks", f), "utf8"));
const B = globalThis.__flopRegBatch, sleep = (ms) => new Promise((r) => setTimeout(r, ms));
let pass = 0; const ok = (m) => { pass++; console.log("ok", m); };
const h = (s) => "0x" + crypto.createHash("sha256").update(s).digest("hex");
const mkApi = () => ({ tx: { utility: { forceBatch: (calls) => ({ calls, method: { hash: { toHex: () => h(JSON.stringify(calls)) } } }) },
  computeChannel: { registerSessionEvidence: (...a) => ({ a: JSON.stringify(a) }) } } });
const mkLane = (o = {}) => ({ sent: [], ready: () => o.ready ?? true, attempts: o.attempts ?? [], retryableAttempt: async () => o.retry ?? false,
  async submitTransaction(tx, obs) { this.sent.push(tx); const id = crypto.randomUUID(); obs(id); await sleep(o.delay ?? 40); if (o.fail) throw new Error("Transaction outcome unconfirmed (Invalid, 0x1)"); return {}; } });
const item = (c, t) => ({ channelId: "0x" + String(c).padStart(64, "0"), turnIndex: t, commitment: "0x" + String(c * 1000 + (t ?? 999)).padStart(64, "0"), sizeBytes: 10 });
const mk = (api, lane, it, present = true, single) => { const st = { ids: [], single: 0 }; const p = B.add(api, lane, it, (a) => st.ids.push(a), async () => present, async () => { st.single++; if (single) return single(); });
  return { st, p }; };
// 1 batch of 3 across channels
{ const api = mkApi(), lane = mkLane(); const xs = [mk(api, lane, item(1, 0)), mk(api, lane, item(2, 0)), mk(api, lane, item(1, 1))];
  await Promise.all(xs.map((x) => x.p)); assert.equal(lane.sent.length, 1); assert.equal(lane.sent[0].calls.length, 3);
  for (const x of xs) { assert.equal(x.st.single, 0); assert.match(x.st.ids[0], /^fb1:[0-9a-f-]{36}:0x[0-9a-f]{64}$/); }
  assert.ok(B.isBatchId(xs[0].st.ids[0])); ok("3 registrations -> one forceBatch, fb1 ids"); }
// order inside batch: channel then turn, transcript last
{ const api = mkApi(), lane = mkLane(); const xs = [mk(api, lane, item(2, null)), mk(api, lane, item(2, 5)), mk(api, lane, item(1, 7)), mk(api, lane, item(2, 3))];
  await Promise.all(xs.map((x) => x.p)); const turns = lane.sent[0].calls.map((c) => JSON.parse(c.a)[1]);
  assert.deepEqual(turns, [{ Activation: 7 }, { Activation: 3 }, { Activation: 5 }, "Transcript"]); ok("sorted by channel, turn; transcript last"); }
// 2 single item -> stock path
{ const api = mkApi(), lane = mkLane(); const x = mk(api, lane, item(3, 0)); await x.p; assert.equal(x.st.single, 1); assert.equal(lane.sent.length, 0); ok("single registration uses stock path"); }
// 3 partial failure
{ const api = mkApi(), lane = mkLane(); const a = mk(api, lane, item(4, 0), true), b = mk(api, lane, item(4, 1), false);
  await a.p; await assert.rejects(b.p, /not registered at finality/); assert.equal(b.st.ids.at(-1), null); assert.notEqual(a.st.ids.at(-1), null); ok("absent item rejected, its attempt id reset to null"); }
// 3b presence check throws after a final batch -> id cleared
{ const api = mkApi(), lane = mkLane(); const st = { ids: [] }; const a = mk(api, lane, item(41, 0));
  const b = B.add(api, lane, item(41, 1), (v) => st.ids.push(v), async () => { throw new Error("rpc blip"); }, async () => {});
  await a.p; await assert.rejects(b, /rpc blip/); assert.equal(st.ids.at(-1), null); ok("presence check error after final batch clears the id"); }
// 3c a throwing save does not abort the observe loop
{ const api = mkApi(), lane = mkLane(); const st = { ids: [] }; const a = B.add(api, lane, item(42, 0), () => { throw new Error("disk"); }, async () => true, async () => {});
  const b = B.add(api, lane, item(42, 1), (v) => st.ids.push(v), async () => true, async () => {}); await Promise.all([a, b]); assert.ok(B.isBatchId(st.ids[0])); ok("save error on one item does not break the others"); }
// 4 batch not confirmed -> all reject, ids kept for recovery
{ const api = mkApi(), lane = mkLane({ fail: true }); const a = mk(api, lane, item(5, 0)), b = mk(api, lane, item(5, 1));
  await assert.rejects(a.p, /unconfirmed/); await assert.rejects(b.p, /unconfirmed/); assert.ok(B.isBatchId(a.st.ids[0]) && a.st.ids[0] === b.st.ids[0]); ok("unconfirmed batch rejects all, keeps shared fb1 id"); }
// 5 one in flight, rest collect
{ const api = mkApi(), lane = mkLane({ delay: 150 }); const first = [mk(api, lane, item(6, 0)), mk(api, lane, item(7, 0))]; await sleep(60);
  const second = [mk(api, lane, item(6, 1)), mk(api, lane, item(7, 1)), mk(api, lane, item(8, 0))]; await sleep(20); assert.equal(lane.sent.length, 1);
  await Promise.all([...first, ...second].map((x) => x.p)); assert.equal(lane.sent.length, 2); assert.equal(lane.sent[1].calls.length, 3); ok("one batch in flight, next collects"); }
// 6 cap 24
{ const api = mkApi(), lane = mkLane(); const xs = Array.from({ length: 30 }, (_, i) => mk(api, lane, item(9, i))); await Promise.all(xs.map((x) => x.p));
  assert.deepEqual(lane.sent.map((t) => t.calls.length), [24, 6]); ok("cap 24 per batch"); }
// 7 dedupe same commitment while queued
{ const api = mkApi(), lane = mkLane(); const a = mk(api, lane, item(10, 0)), b = mk(api, lane, item(10, 0)), c = mk(api, lane, item(10, 1));
  await Promise.all([a.p, b.p, c.p]); assert.equal(lane.sent[0].calls.length, 2); ok("duplicate queued registration shares one item"); }
// 8 chan: activations concurrent, transcript waits
{ const log = []; const act = (n, ms) => B.chan("0xc", async () => { log.push("s" + n); await sleep(ms); log.push("e" + n); }, n);
  const p1 = act(1, 60), p2 = act(2, 30); const pt = B.chan("0xc", async () => { log.push("T"); }, null); await Promise.all([p1, p2, pt]);
  assert.deepEqual(log.slice(0, 2), ["s1", "s2"]); assert.equal(log.at(-1), "T"); assert.ok(log.indexOf("T") > log.indexOf("e1")); ok("activations concurrent, transcript after them");
  const pf = B.chan("0xd", async () => { throw new Error("x"); }, 1); const pt2 = B.chan("0xd", async () => "t", null); await assert.rejects(pf); assert.equal(await pt2, "t"); ok("failed activation does not block transcript chain"); }
// 9 retryable
{ const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "rb-")); const ff = path.join(tmp, "signer.fence"); fs.mkdirSync(ff + ".history");
  const att = crypto.randomUUID(), hash = h("batch"), id = `fb1:${att}:${hash}`;
  const put = (fence, res) => { const raw = JSON.stringify(fence); const sha = crypto.createHash("sha256").update(raw).digest("hex");
    fs.writeFileSync(path.join(ff + ".history", sha + ".json"), JSON.stringify({ version: 1, fenceSha256: sha, originalFence: raw, resolution: res })); return sha; };
  assert.equal(await B.retryable(mkLane({ ready: false }), id), false); ok("lane not ready -> not retryable");
  assert.equal(await B.retryable(mkLane({ retry: true }), id), true); ok("expired/failed batch attempt -> retryable");
  assert.equal(await B.retryable(mkLane({ attempts: [{ fenceFile: ff }] }), id), true); ok("no archive and no live fence (removed on success) -> retryable");
  fs.writeFileSync(ff, JSON.stringify({ version: 3, attemptId: att })); assert.equal(await B.retryable(mkLane({ attempts: [{ fenceFile: ff }] }), id), false); ok("live fence holds the attempt -> not retryable"); fs.unlinkSync(ff);
  const s1 = put({ attemptId: att, signed: { callHash: hash } }, { outcome: "expired" });
  assert.equal(await B.retryable(mkLane({ attempts: [{ fenceFile: ff }] }), id), false); ok("archive non-success and lane says no -> not retryable");
  fs.unlinkSync(path.join(ff + ".history", s1 + ".json")); put({ attemptId: att, signed: { callHash: hash } }, { outcome: "finalized_success" });
  assert.equal(await B.retryable(mkLane({ attempts: [{ fenceFile: ff }] }), id), true); ok("batch finalized_success with absent item -> retryable");
  const att2 = crypto.randomUUID(); put({ attemptId: att2, signed: { callHash: h("other") } }, { outcome: "finalized_success" });
  await assert.rejects(B.retryable(mkLane({ attempts: [{ fenceFile: ff }] }), `fb1:${att2}:${hash}`), /binding differs/); ok("archive call hash mismatch -> error");
  await assert.rejects(B.retryable(mkLane(), "fb1:bad"), /malformed/); ok("malformed id -> error");
  fs.rmSync(tmp, { recursive: true, force: true }); }
// 10 era
{ const api = (best) => ({ rpc: { chain: { getHeader: async () => ({ number: { toNumber: () => best } }) } } }); const E = globalThis.__flopEra;
  const cases = [[3, 16], [4, 16], [5, 32], [11, 32], [20, 32], [21, 64], [52, 64], [53, 128], [112, 128], [116, 128], [117, 256], [500, 256], [-1, 64]];
  for (const [lag, want] of cases) assert.equal(await E(api(1000 + lag), 1000), want, `lag ${lag}`);
  assert.equal(await E({ rpc: { chain: { getHeader: () => new Promise(() => {}) } } }, 1), 64); ok("era: pow2 >= lag+12 within 16..256, 64 on error/timeout"); }
// 11 allocator (exact replacement text from the build)
{ const src = fs.readFileSync(path.join(dir, "build.sh"), "utf8"); const m = /let o=\(s,b\)=>\{.*?return c\};/.exec(src); assert.ok(m);
  const self = { floor: 0n, active: new Set(), attempts: [] }; const mkA = (nonce, death, ready = false) => ({ ready: () => ready, reserved: nonce === null ? undefined : { nonce: String(nonce), death: String(death), txHash: "0x" + nonce } });
  const alloc = new Function("self", `return (function(){ ${m[0]} return o; }).call(self)`)(self);
  self.attempts = [mkA(10, 100), mkA(11, 300)]; assert.equal(alloc(10n, 200n), 10n); ok("dead fenced nonce (death <= finalized) reused");
  assert.equal(alloc(10n, 50n), 12n); ok("live fenced nonces kept reserved");
  assert.equal(alloc(10n), 12n); ok("no block number -> stock behaviour");
  self.active.add(self.attempts[0]); assert.equal(alloc(10n, 200n), 12n); ok("active attempt never skipped"); self.active.clear();
  self.attempts = [mkA(10, 100, true)]; assert.equal(alloc(10n, 200n), 11n); ok("ready (in-flight reserved) attempt never skipped"); }
// 12 three unconfirmed batches -> singles for a while
{ const api = mkApi(), lane = mkLane({ fail: true }); for (let r = 0; r < 3; r++) { const xs = [mk(api, lane, item(60 + r, 0)), mk(api, lane, item(60 + r, 1))]; await Promise.allSettled(xs.map((x) => x.p)); }
  const n0 = lane.sent.length; const xs = [mk(api, lane, item(70, 0)), mk(api, lane, item(70, 1))]; await Promise.allSettled(xs.map((x) => x.p));
  assert.equal(lane.sent.length, n0); assert.equal(xs[0].st.single + xs[1].st.single, 2); ok("after 3 failed batches in a row items go singly"); }
console.log("PASS", pass); process.exit(0);
