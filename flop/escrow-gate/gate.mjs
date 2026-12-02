// FLOP miner dynamic escrow gate: a small HTTP proxy in front of the miner worker's session port.
//
// Why: every session costs the miner (1 + turns) × computeChannel.registerSessionEvidence, and each of
// those costs about FEE_UNIT × TransactionPayment.NextFeeMultiplier FLOP (1.3057 × multiplier, measured
// on Testnet in December 2026). Settlement pays the miner 85% of the escrow. The multiplier moved between
// about 3 and 23 within a day, so a fixed floor such as 3.5 FLOP loses about 5–57 FLOP per session. The worker
// itself only knows a static offer floor (SESSION_OFFER_MIN_ESCROW_FLOP).
//
// What it does. Everything is piped through unchanged (streaming, headers intact, bodies never logged),
// except:
//   POST /session/open   reads the channel on chain (escrow, sla.maxTurns). Budget = how many evidence
//                        registrations PAYOUT × escrow pays for at the pricing multiplier. Answers 402 when
//                        the budget does not cover the open record plus one turn, or when the free balance,
//                        minus the fees still owed by admitted sessions, would fall below RESERVE.
//   POST /session/turn   answers 402 once a channel has used its turn budget.
//   POST /session/offer  answers 503 while the dynamic floor is above the worker's static offer floor.
//   POST /session/close  passed through; the session stops counting against the reserve.
// Pricing multiplier = max(current × MARGIN, highest multiplier of the last PEAK_BLOCKS blocks).
// GATE_MODE=observe logs "would_refuse" and passes everything; GATE_MODE=enforce refuses.
// Refusals are never slashed; they only raise the reputational counters failedOfferOpens / failedAcks.
//
// Required environment: GATE_MINER (miner SS58 address), GATE_UPSTREAM (worker URL as seen from the gate),
// GATE_RPC (WebSocket of an RPC node you trust, ideally your own). See README.md for the rest.
import http from 'node:http';
import fs from 'node:fs';
import { pipeline } from 'node:stream';
import { ApiPromise, WsProvider } from '@polkadot/api';

const E = process.env;
const MODE = E.GATE_MODE === 'enforce' ? 'enforce' : 'observe';
for (const k of ['GATE_MINER', 'GATE_UPSTREAM', 'GATE_RPC']) if (!E[k]) { console.error(`${k} is required`); process.exit(2); }
const UPSTREAM = new URL(E.GATE_UPSTREAM);
const RPC = E.GATE_RPC;
const MINER = E.GATE_MINER;
const PORT = Number(E.GATE_PORT || 8645);
const FEE_UNIT = Number(E.GATE_FEE_UNIT || 1.3057);     // FLOP per evidence registration at multiplier 1
const MARGIN = Number(E.GATE_MARGIN || 1.5);
const PAYOUT = Number(E.GATE_PAYOUT || 0.85);
const OVERHEAD = Number(E.GATE_OVERHEAD || 0.25);       // open/TOPLOC/settle tx fees per session, FLOP
const RESERVE = Number(E.GATE_RESERVE || 40);           // FLOP kept free so the signer never fences on fees
const PEAK_BLOCKS = Number(E.GATE_PEAK_BLOCKS || 1200); // ≈ a session's max duration at ~1 s blocks
const STATIC_FLOOR = Number(E.GATE_STATIC_OFFER_FLOOR || 16);
const STALE_MS = Number(E.GATE_STALE_MS || 60_000);     // no new head for this long → no chain view
const CHAIN_TIMEOUT_MS = Number(E.GATE_CHAIN_TIMEOUT_MS || 3_000);
const TTL_GRACE_MS = Number(E.GATE_TTL_GRACE_MS || 300_000); // kept after sla.maxDuration
const MAX_BODY = Number(E.GATE_MAX_BODY || 8 << 20);    // larger bodies are passed through unparsed
const STATE = E.GATE_STATE || '/state/sessions.json';

const log = (o) => console.log(JSON.stringify({ t: new Date().toISOString(), mode: MODE, ...o }));
const flop = (big) => Number(BigInt(big) / 10n ** 12n) / 1e6;
const withTimeout = (p, ms) => Promise.race([p, new Promise((_, bad) => setTimeout(() => bad(new Error('chain_timeout')), ms))]);

// ---- chain view (never blocks the proxy: decisions pass while there is no fresh view) -----------
let api = null, mult = null, free = null, head = 0, headAt = 0;
const peaks = []; // [block, mult]
async function connect() {
  api = await ApiPromise.create({ provider: new WsProvider(RPC), noInitWarn: true });
  await api.rpc.chain.subscribeNewHeads(async (h) => {
    try {
      const n = h.number.toNumber();
      const at = await api.at(h.hash);
      const [m, a] = await Promise.all([at.query.transactionPayment.nextFeeMultiplier(), at.query.system.account(MINER)]);
      if (n <= head) return; // reads can finish out of order on a slow RPC
      mult = Number(m.toBigInt() / 10n ** 12n) / 1e6;
      const d = a.data, frozen = (d.frozen ?? d.miscFrozen)?.toBigInt?.() ?? 0n;
      free = flop(d.free.toBigInt() - frozen > 0n ? d.free.toBigInt() - frozen : 0n);
      head = n; headAt = Date.now();
      peaks.push([n, mult]);
      while (peaks.length && peaks[0][0] < n - PEAK_BLOCKS) peaks.shift();
    } catch (e) { log({ ev: 'head_read_error', err: String(e.message || e).slice(0, 200) }); }
  });
  log({ ev: 'chain_connected', rpc: RPC.replace(/\/\/.*@/, '//') });
  // Backfill the peak window so a restart does not forget a recent fee spike (sampled every 50 blocks).
  try {
    const top = (await api.rpc.chain.getHeader()).number.toNumber();
    for (let b = Math.max(1, top - PEAK_BLOCKS); b < top; b += 50) {
      const at = await api.at(await api.rpc.chain.getBlockHash(b));
      peaks.push([b, Number((await at.query.transactionPayment.nextFeeMultiplier()).toBigInt() / 10n ** 12n) / 1e6]);
    }
    peaks.sort((x, y) => x[0] - y[0]);
    log({ ev: 'peak_backfilled', samples: peaks.length, peak: peak() });
  } catch (e) { log({ ev: 'peak_backfill_error', err: String(e.message || e).slice(0, 200) }); }
}
const fresh = () => mult != null && Date.now() - headAt < STALE_MS;
const peak = () => peaks.reduce((x, [, m]) => Math.max(x, m), 0);
const pricingMult = () => (mult == null ? null : Math.max(mult * MARGIN, peak()));
const regCost = () => FEE_UNIT * pricingMult();
// Smallest escrow that pays for open + 1 turn at the pricing multiplier.
const dynamicFloor = () => (2 * regCost() + OVERHEAD) / PAYOUT;
const budgetRegs = (escrow) => Math.floor((PAYOUT * escrow - OVERHEAD) / regCost());

// ---- sessions (persisted so a restart keeps the owed-fee reserve) --------------------------------
// Entries are written when a decision admits a request and undone if the worker does not accept it,
// so concurrent requests see each other.
let sessions = {};
try { sessions = JSON.parse(fs.readFileSync(STATE, 'utf8')); } catch {}
for (const s of Object.values(sessions)) s.expires ??= (s.at || Date.now()) + 1_500_000; // state from older gates
const save = () => { try { fs.writeFileSync(STATE + '.tmp', JSON.stringify(sessions)); fs.renameSync(STATE + '.tmp', STATE); } catch (e) { log({ ev: 'state_save_error', err: String(e.message) }); } };
function prune() {
  const now = Date.now();
  for (const [k, s] of Object.entries(sessions)) if (s.closed || now > s.expires) delete sessions[k];
}
// Registrations still owed: the session record plus turns not yet served, for every live session.
function owedRegs() {
  prune();
  return Object.values(sessions).reduce((x, s) => x + 1 + Math.max(0, s.allowedTurns - s.turns), 0);
}

async function readChannel(id) {
  const c = await withTimeout(api.query.computeChannel.channels(id), CHAIN_TIMEOUT_MS);
  if (c.isNone) return null;
  const v = c.unwrap();
  return { escrow: flop(v.escrow.toBigInt()), maxTurns: v.sla.maxTurns.toNumber(), maxDuration: v.sla.maxDuration.toNumber(),
    state: Object.keys(v.state.toJSON() || {})[0] || String(v.state) };
}
const channelIdOf = (text) => { try { const id = JSON.parse(text).channelId; return id == null ? null : String(id); } catch { return null; } };

// ---- decisions (synchronous bookkeeping; `undo` reverts it if the worker refuses) ----------------
async function decideOpen(id) {
  if (!id) return { pass: true, why: 'no_channel_id' };
  if (!api || !fresh()) return { pass: true, why: 'no_chain_view' };
  const known = sessions[id];
  if (known && !known.closed) return { pass: true, why: 'already_admitted', id: id.slice(0, 18) }; // re-open: keep its budget
  let ch;
  try { ch = await readChannel(id); } catch (e) { return { pass: true, why: String(e.message) === 'chain_timeout' ? 'chain_timeout' : 'channel_unreadable', id: id.slice(0, 18) }; }
  if (!ch) return { pass: true, why: 'channel_unreadable', id: id.slice(0, 18) };
  if (sessions[id] && !sessions[id].closed) return { pass: true, why: 'already_admitted', id: id.slice(0, 18) };
  const cost = regCost();
  const owedFlop = owedRegs() * cost;
  const turnsPaid = Math.max(0, budgetRegs(ch.escrow) - 1);
  // Turns the reserve can still carry after the sessions already admitted.
  const turnsAffordable = free == null ? Infinity : Math.floor((free - owedFlop - OVERHEAD - RESERVE) / cost) - 1;
  const allowedTurns = Math.min(ch.maxTurns, turnsPaid, turnsAffordable);
  const base = { id: id.slice(0, 18), escrow: ch.escrow, maxTurns: ch.maxTurns, chState: ch.state, mult, pricing: +pricingMult().toFixed(3),
    floor: +dynamicFloor().toFixed(2), turnsPaid, allowedTurns: Math.max(0, allowedTurns), free, owed: +owedFlop.toFixed(2), active: Object.keys(sessions).length };
  if (turnsPaid < 1) return { pass: false, code: 402, why: 'escrow_below_dynamic_floor', ...base };
  if (allowedTurns < 1) return { pass: false, code: 503, why: 'fee_reserve', ...base };
  sessions[id] = { at: Date.now(), expires: Date.now() + ch.maxDuration * 1000 + TTL_GRACE_MS, allowedTurns, turns: 0 };
  save();
  return { pass: true, why: 'ok', ...base, undo: () => { delete sessions[id]; save(); } };
}
function decideTurn(id) {
  const s = id && sessions[id];
  if (!s || s.closed) return { pass: true, why: 'untracked' };
  if (s.turns >= s.allowedTurns) return { pass: false, code: 402, why: 'turn_budget_used', id: id.slice(0, 18), turns: s.turns, allowedTurns: s.allowedTurns };
  s.turns++; save();
  return { pass: true, why: 'ok', id: id.slice(0, 18), turns: s.turns, allowedTurns: s.allowedTurns, undo: () => { if (sessions[id]) { sessions[id].turns--; save(); } } };
}
function decideOffer() {
  if (!api || !fresh()) return { pass: true, why: 'no_chain_view' };
  const floor = dynamicFloor();
  const base = { mult, pricing: +pricingMult().toFixed(3), floor: +floor.toFixed(2), staticFloor: STATIC_FLOOR, free };
  if (floor > STATIC_FLOOR) return { pass: false, code: 503, why: 'fees_above_offer_floor', ...base };
  if (free != null && free - owedRegs() * regCost() - 2 * regCost() - OVERHEAD < RESERVE) return { pass: false, code: 503, why: 'fee_reserve', ...base };
  return { pass: true, why: 'ok', ...base };
}
const MESSAGES = {
  escrow_below_dynamic_floor: (d) => `escrow too low for current network fees: open with at least ${d.floor} FLOP`,
  fee_reserve: () => 'miner is at its fee reserve; retry later',
  turn_budget_used: () => 'turn budget for this escrow is used; close and settle the session',
  fees_above_offer_floor: () => "offer withheld: network fees are above this miner's offer floor; retry later",
};

// ---- proxy ----------------------------------------------------------------------------------------
function forward(req, res, body, onDone) {
  const headers = { ...req.headers, host: UPSTREAM.host };
  if (body != null) { delete headers['transfer-encoding']; headers['content-length'] = String(body.length); }
  let settled = false;
  const done = (ok) => { if (!settled) { settled = true; onDone?.(ok); } };
  const up = http.request({ hostname: UPSTREAM.hostname, port: UPSTREAM.port, path: req.url, method: req.method, headers }, (ur) => {
    done(ur.statusCode < 300);
    res.writeHead(ur.statusCode, ur.headers);
    pipeline(ur, res, (e) => { if (e) res.destroy(); });
  });
  up.on('error', (e) => {
    done(false);
    if (!res.headersSent) { res.writeHead(502, { 'content-type': 'application/json' }); res.end('{"error":"miner worker unavailable"}'); } else res.destroy();
    log({ ev: 'upstream_error', err: e.code || e.message });
  });
  res.on('close', () => { if (!res.writableFinished) up.destroy(); });
  if (body != null) up.end(body); else req.pipe(up);
}
const refuse = (res, code, msg, extra) => { res.writeHead(code, { 'content-type': 'application/json', 'cache-control': 'no-store' }); res.end(JSON.stringify({ error: msg, ...extra })); };

const GATED = new Set(['/session/open', '/session/turn', '/session/offer', '/session/close']);
const server = http.createServer((req, res) => {
  const path = (req.url || '').split('?')[0];
  if (req.method !== 'POST' || !GATED.has(path)) return forward(req, res, null);
  // Buffer the (small JSON) body; anything larger than MAX_BODY is passed through unparsed.
  const chunks = []; let n = 0, overflow = false;
  req.on('data', (c) => { n += c.length; if (!overflow) { chunks.push(c); if (n > MAX_BODY) overflow = true; } });
  req.on('error', () => res.destroy());
  req.on('end', async () => {
    const raw = Buffer.concat(chunks);
    if (overflow) { log({ ev: path, decision: 'pass', why: 'body_too_large_unparsed' }); return forward(req, res, raw); }
    const id = path === '/session/offer' ? null : channelIdOf(raw.toString('utf8'));
    let d;
    try {
      d = path === '/session/open' ? await decideOpen(id) : path === '/session/turn' ? decideTurn(id)
        : path === '/session/close' ? { pass: true, why: 'close' } : decideOffer();
    } catch (e) { d = { pass: true, why: 'decision_error', err: String(e.message).slice(0, 120) }; }
    const { undo, ...shown } = d;
    if (!d.pass) {
      log({ ev: path, decision: MODE === 'enforce' ? 'refused' : 'would_refuse', ...shown });
      if (MODE === 'enforce') return refuse(res, d.code, MESSAGES[d.why](d), d.why === 'escrow_below_dynamic_floor' ? { minEscrowFlop: d.floor } : {});
    } else if (path === '/session/open' || path === '/session/turn') log({ ev: path, decision: 'pass', ...shown });
    forward(req, res, raw, (ok) => {
      if (!ok) { undo?.(); return; }
      if (path === '/session/close' && id && sessions[id]) { sessions[id].closed = true; prune(); save(); }
    });
  });
});
server.keepAliveTimeout = 65_000;
server.headersTimeout = 70_000;
server.requestTimeout = 0; // turns stream for minutes

// Listen first: the miner stays reachable even while the RPC is down (decisions then pass).
server.listen(PORT, '0.0.0.0', () => log({ ev: 'listening', port: PORT, upstream: UPSTREAM.host, feeUnit: FEE_UNIT, margin: MARGIN, reserve: RESERVE, peakBlocks: PEAK_BLOCKS, staticFloor: STATIC_FLOOR }));
connect().catch((e) => log({ ev: 'chain_connect_error', err: String(e.message || e).slice(0, 200) }));
setInterval(() => {
  prune(); save();
  log({ ev: 'status', head, fresh: fresh(), mult, pricing: mult == null ? null : +pricingMult().toFixed(3), floor: mult == null ? null : +dynamicFloor().toFixed(2),
    free, active: Object.keys(sessions).length, owed: mult == null ? null : +(owedRegs() * regCost()).toFixed(2) });
}, 300_000);
