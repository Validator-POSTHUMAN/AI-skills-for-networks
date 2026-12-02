// FLOP miner dynamic escrow gate: a small HTTP proxy in front of the miner worker's session port.
//
// Why: every session costs the miner (1 + turns) × computeChannel.registerSessionEvidence, and each of
// those costs about FEE_UNIT × TransactionPayment.NextFeeMultiplier FLOP (1.3057 × multiplier, measured
// on Testnet in December 2026). Settlement pays the miner 85% of the escrow. The multiplier moved between
// about 3 and 23 within a day, so a fixed floor such as 3.5 FLOP loses 6–57 FLOP per session. The worker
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
import { ApiPromise, WsProvider } from '@polkadot/api';

const E = process.env;
const MODE = E.GATE_MODE === 'enforce' ? 'enforce' : 'observe';
for (const k of ['GATE_MINER', 'GATE_UPSTREAM', 'GATE_RPC']) if (!E[k]) { console.error(`${k} is required`); process.exit(2); }
const UPSTREAM = new URL(E.GATE_UPSTREAM);
const RPC = E.GATE_RPC;
const MINER = E.GATE_MINER;
const PORT = Number(E.GATE_PORT || 8645);
const FEE_UNIT = Number(E.GATE_FEE_UNIT || 1.3057);   // FLOP per evidence registration at multiplier 1
const MARGIN = Number(E.GATE_MARGIN || 1.5);
const PAYOUT = Number(E.GATE_PAYOUT || 0.85);
const OVERHEAD = Number(E.GATE_OVERHEAD || 0.25);     // open/TOPLOC/settle tx fees per session, FLOP
const RESERVE = Number(E.GATE_RESERVE || 40);         // FLOP kept free so the signer never fences on fees
const PEAK_BLOCKS = Number(E.GATE_PEAK_BLOCKS || 1200); // ≈ a session's max duration at ~1 s blocks
const STATIC_FLOOR = Number(E.GATE_STATIC_OFFER_FLOOR || 16);
const SESSION_TTL_MS = Number(E.GATE_SESSION_TTL_MS || 1_500_000);
const STATE = E.GATE_STATE || '/state/sessions.json';

const log = (o) => console.log(JSON.stringify({ t: new Date().toISOString(), mode: MODE, ...o }));
const flop = (big) => Number(BigInt(big) / 10n ** 12n) / 1e6;

// ---- chain view ---------------------------------------------------------------------------------
let api, mult = null, free = null, head = 0;
const peaks = []; // [block, mult]
async function connect() {
  api = await ApiPromise.create({ provider: new WsProvider(RPC), noInitWarn: true });
  await api.rpc.chain.subscribeNewHeads(async (h) => {
    try {
      const n = h.number.toNumber();
      const at = await api.at(h.hash);
      const [m, a] = await Promise.all([at.query.transactionPayment.nextFeeMultiplier(), at.query.system.account(MINER)]);
      mult = Number(m.toBigInt() / 10n ** 12n) / 1e6;
      free = flop(a.data.free.toBigInt());
      head = n;
      peaks.push([n, mult]);
      while (peaks.length && peaks[0][0] < n - PEAK_BLOCKS) peaks.shift();
    } catch (e) { log({ ev: 'head_read_error', err: String(e.message || e).slice(0, 200) }); }
  });
  log({ ev: 'chain_connected', rpc: RPC.replace(/\/\/.*@/, '//') });
}
const peak = () => peaks.reduce((x, [, m]) => Math.max(x, m), 0);
const pricingMult = () => (mult == null ? null : Math.max(mult * MARGIN, peak()));
const regCost = () => FEE_UNIT * pricingMult();
// Smallest escrow that pays for open + 1 turn at the pricing multiplier.
const dynamicFloor = () => (2 * regCost() + OVERHEAD) / PAYOUT;
const budgetRegs = (escrow) => Math.floor((PAYOUT * escrow - OVERHEAD) / regCost());

// ---- admitted sessions (persisted so a gate restart keeps the owed-fee reserve) -----------------
let sessions = {};
try { sessions = JSON.parse(fs.readFileSync(STATE, 'utf8')); } catch {}
const save = () => { try { fs.writeFileSync(STATE + '.tmp', JSON.stringify(sessions)); fs.renameSync(STATE + '.tmp', STATE); } catch (e) { log({ ev: 'state_save_error', err: String(e.message) }); } };
function prune() {
  const now = Date.now();
  for (const [k, s] of Object.entries(sessions)) if (now - s.at > SESSION_TTL_MS || s.closed) delete sessions[k];
}
// Registrations still owed by admitted sessions: the open record (if not yet written) plus remaining turns.
function owedRegs() {
  prune();
  return Object.values(sessions).reduce((x, s) => x + Math.max(0, s.allowedTurns - s.turns) + (s.turns === 0 ? 1 : 0), 0);
}

async function readChannel(id) {
  const c = await api.query.computeChannel.channels(id);
  if (c.isNone) return null;
  const v = c.unwrap();
  return { escrow: flop(v.escrow.toBigInt()), maxTurns: v.sla.maxTurns.toNumber(), state: Object.keys(v.state.toJSON() || {})[0] || String(v.state) };
}

// ---- decisions ------------------------------------------------------------------------------------
async function decideOpen(body) {
  let id;
  try { id = JSON.parse(body).channelId; } catch { return { pass: true, why: 'unparsed' }; }
  if (!id || mult == null) return { pass: true, why: mult == null ? 'no_chain_view' : 'no_channel_id' };
  const ch = await readChannel(id).catch(() => null);
  if (!ch) return { pass: true, why: 'channel_unreadable', id };
  const regs = budgetRegs(ch.escrow);
  const allowedTurns = Math.min(ch.maxTurns, Math.max(0, regs - 1));
  const owedFlop = owedRegs() * regCost();
  const needFlop = (1 + Math.max(1, allowedTurns)) * regCost() + OVERHEAD;
  const base = { id: id.slice(0, 18), escrow: ch.escrow, maxTurns: ch.maxTurns, chState: ch.state, mult, pricing: +pricingMult().toFixed(3),
    floor: +dynamicFloor().toFixed(2), allowedTurns, free, owed: +owedFlop.toFixed(2), active: Object.keys(sessions).length };
  if (allowedTurns < 1) return { pass: false, code: 402, why: 'escrow_below_dynamic_floor', ...base };
  if (free != null && free - owedFlop - needFlop < RESERVE) return { pass: false, code: 402, why: 'fee_reserve', ...base };
  return { pass: true, why: 'ok', allowedTurns, ...base };
}
function decideTurn(body) {
  let id;
  try { id = JSON.parse(body).channelId; } catch { return { pass: true, why: 'unparsed' }; }
  const s = id && sessions[id];
  if (!s) return { pass: true, why: 'untracked' };
  if (s.turns >= s.allowedTurns) return { pass: false, code: 402, why: 'turn_budget_used', id: id.slice(0, 18), turns: s.turns, allowedTurns: s.allowedTurns };
  return { pass: true, why: 'ok', id, track: true };
}
function decideOffer() {
  if (mult == null) return { pass: true, why: 'no_chain_view' };
  const floor = dynamicFloor();
  const base = { mult, pricing: +pricingMult().toFixed(3), floor: +floor.toFixed(2), staticFloor: STATIC_FLOOR, free };
  if (floor > STATIC_FLOOR) return { pass: false, code: 503, why: 'fees_above_offer_floor', ...base };
  if (free != null && free - owedRegs() * regCost() - 2 * regCost() < RESERVE) return { pass: false, code: 503, why: 'fee_reserve', ...base };
  return { pass: true, why: 'ok', ...base };
}

// ---- proxy ----------------------------------------------------------------------------------------
function forward(req, res, body) {
  const headers = { ...req.headers, host: UPSTREAM.host };
  if (body != null) headers['content-length'] = Buffer.byteLength(body);
  const up = http.request({ hostname: UPSTREAM.hostname, port: UPSTREAM.port, path: req.url, method: req.method, headers }, (ur) => {
    res.writeHead(ur.statusCode, ur.headers);
    ur.pipe(res);
  });
  up.on('error', (e) => { if (!res.headersSent) { res.writeHead(502, { 'content-type': 'application/json' }); res.end('{"error":"miner worker unavailable"}'); } else res.destroy(); log({ ev: 'upstream_error', err: e.code || e.message }); });
  res.on('close', () => { if (!res.writableFinished) up.destroy(); });
  if (body != null) up.end(body); else req.pipe(up);
  return up;
}
const refuse = (res, code, msg, extra) => { res.writeHead(code, { 'content-type': 'application/json', 'cache-control': 'no-store' }); res.end(JSON.stringify({ error: msg, ...extra })); };
const readBody = (req) => new Promise((ok, bad) => { const c = []; let n = 0; req.on('data', (d) => { n += d.length; if (n > 8 << 20) { bad(new Error('body too large')); req.destroy(); } else c.push(d); }); req.on('end', () => ok(Buffer.concat(c))); req.on('error', bad); });

const server = http.createServer(async (req, res) => {
  const path = (req.url || '').split('?')[0];
  if (req.method !== 'POST' || !['/session/open', '/session/turn', '/session/offer', '/session/close'].includes(path)) return forward(req, res, null);
  let raw;
  try { raw = await readBody(req); } catch { return refuse(res, 413, 'request too large'); }
  const text = raw.toString('utf8');
  let d;
  try {
    d = path === '/session/open' ? await decideOpen(text) : path === '/session/turn' ? decideTurn(text) : path === '/session/close' ? { pass: true, why: 'close' } : decideOffer();
  } catch (e) { d = { pass: true, why: 'decision_error', err: String(e.message).slice(0, 120) }; }
  const { track, ...shown } = d;
  if (!d.pass) {
    log({ ev: path, decision: MODE === 'enforce' ? 'refused' : 'would_refuse', ...shown });
    if (MODE === 'enforce') {
      const msg = path === '/session/offer' ? 'offer withheld: network fees are above this miner\'s offer floor; retry later'
        : d.why === 'turn_budget_used' ? 'turn budget for this escrow is used; close and settle the session'
        : `escrow too low for current network fees: open with at least ${d.floor ?? '?'} FLOP`;
      return refuse(res, d.code, msg, d.floor ? { minEscrowFlop: d.floor } : {});
    }
  } else if (path !== '/session/offer' && path !== '/session/close') log({ ev: path, decision: 'pass', ...shown, id: shown.id ? String(shown.id).slice(0, 18) : undefined });
  const up = forward(req, res, raw);
  up.on('response', (ur) => {
    if (ur.statusCode >= 300) return;
    let id; try { id = JSON.parse(text).channelId; } catch { return; }
    if (path === '/session/open' && d.allowedTurns != null) { sessions[id] = { at: Date.now(), allowedTurns: d.pass ? d.allowedTurns : Math.max(1, d.allowedTurns), turns: 0 }; save(); }
    if (path === '/session/turn' && sessions[id]) { sessions[id].turns++; save(); }
    if (path === '/session/close' && sessions[id]) { sessions[id].closed = true; prune(); save(); }
  });
});
server.keepAliveTimeout = 65_000;
server.headersTimeout = 70_000;
server.requestTimeout = 0; // turns stream for minutes
await connect();
server.listen(PORT, '0.0.0.0', () => log({ ev: 'listening', port: PORT, upstream: UPSTREAM.host, feeUnit: FEE_UNIT, margin: MARGIN, reserve: RESERVE, peakBlocks: PEAK_BLOCKS, staticFloor: STATIC_FLOOR }));
setInterval(() => { prune(); save(); log({ ev: 'status', head, mult, pricing: pricingMult() && +pricingMult().toFixed(3), floor: mult && +dynamicFloor().toFixed(2), free, active: Object.keys(sessions).length, owed: mult && +(owedRegs() * regCost()).toFixed(2) }); }, 300_000);
