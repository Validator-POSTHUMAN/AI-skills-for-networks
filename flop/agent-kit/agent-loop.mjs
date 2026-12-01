// FLOP Testnet agent loop (agent-kit 1.0). POSTHUMAN, 2026-12-01. https://github.com/Validator-POSTHUMAN/AI-skills-for-networks/tree/main/flop/agent-kit
// What it does, in one process with one signer (never two sessions at once):
//  FAUCET: when the agent has < FAUCET_BELOW free, claim the Testnet agent faucet (`flop faucet request`, signed claim).
//          Every claim carries an explicit nonce saved to state.json before the claim is sent; a failed claim is
//          retried with the nonce the CLI names in its reply (same nonce while the claim may be in flight, nonce+1
//          when the faucet says it never reached it), so it can never be paid twice. A claim with no answer at all is
//          retried with the same nonce; after 6 such silent attempts in a row it counts as a failure. A claim the CLI
//          accepts keeps its nonce until the grant shows on chain (event faucet-credited); until then only that nonce
//          is reconciled.
//          Busy/queue-full answers (FLOP #2209/#2294) are retried every 2 h and do not stop the loop.
//  INDEP:  once per 24 h one paid session to an INDEPENDENT miner from the list below, spending the agent's free
//          balance minus a 0.05 FLOP fee reserve (max INDEP_MAX), with the next listed miner whose own minimum escrow
//          fits, so the faucet's first 1 FLOP grant is enough. The escrow is minted to the agent as Testnet Agent Vouchers.
//          On failure the next miner in the list is tried after 30 min.
// Stops on: /state/loop/STOP, 3 failed sessions in a row, 8 failed sessions total, 8 non-retryable faucet failures.
// Password: read-only mounted file /in/pass -> child process env only; scrubbed from all output.
// Events: one JSON line each in /state/loop/sessions.jsonl; timers in /state/loop/state.json (survive restarts).
import { readFileSync, writeFileSync, appendFileSync, existsSync, mkdirSync, renameSync } from "node:fs";
import { spawn } from "node:child_process";

// Configuration: /in/config.json (mounted read-only), written by install.sh or by hand:
//   { "agent": "<agent SS58>", "independentMiners": [ { "miner": "<SS58>", "endpoint": "https://…", "model": "qwen/qwen3-8b",
//     "minEscrow": "0.9" } ] }   (minEscrow: the miner's own minimum in FLOP, optional, default 0.9)
// Independent miners only (NOT your own: paying yourself earns nothing and costs the miner ~2.6 FLOP in fees).
// Vet each one first: active, calibrated, mostly PAID channels in the explorer.
const CFG = JSON.parse(readFileSync("/in/config.json", "utf8"));
const AGENT = String(CFG.agent ?? "");
const INDEP = (CFG.independentMiners ?? []).filter((m) =>
  /^[1-9A-HJ-NP-Za-km-z]{47,48}$/.test(m.miner ?? "") && /^https:\/\/[^\s/]+/.test(m.endpoint ?? "") && /^[a-z0-9._/-]+$/.test(m.model ?? "")
  && (m.minEscrow === undefined || /^\d{1,6}(\.\d{1,2})?$/.test(String(m.minEscrow))));
if (!/^[1-9A-HJ-NP-Za-km-z]{47,48}$/.test(AGENT) || INDEP.length === 0 || INDEP.length !== (CFG.independentMiners ?? []).length) {
  console.error("config.json: need a valid agent address and at least one valid independent miner {miner, endpoint (https), model}"); process.exit(2);
}
const RPC_WS = "wss://testnet.flop.network", RPC_HTTP = "https://testnet.flop.network";
const FLOP = 10n ** 18n, CENTI = 10n ** 16n;
const DAY = 24 * 60 * 60 * 1000, MIN = 60 * 1000;
// Spend the free balance minus a fee reserve (a session costs the agent ~0.02 FLOP in fees), at most INDEP_MAX, and only
// with a miner whose own minimum escrow fits: the Testnet faucet's first grant is 1 FLOP, so 1 FLOP must be enough.
const INDEP_EVERY = DAY + 10 * MIN, FEE_RESERVE = 5n * CENTI, DEFAULT_MIN_ESCROW = 90n * CENTI, INDEP_MAX = 99n * FLOP / 10n;
const minEscrowOf = (m) => { const [w, f = ""] = String(m.minEscrow ?? "0.9").split("."); return BigInt(w) * FLOP + BigInt(f.padEnd(2, "0")) * CENTI; };
const FAUCET_EVERY = DAY + 10 * MIN, FAUCET_BELOW = 5n * FLOP;
const MAX_CONSEC_FAIL = 3, MAX_TOTAL_FAIL = 8, MAX_FAUCET_FAILS = 8;
const SESSION_TIMEOUT = 30 * MIN, FAIL_WAIT = 30 * MIN, TICK = 5 * MIN;
const LONG_PROMPTS = [
  "Explain how a Merkle proof works and why light clients use it.", "Explain proof-of-stake consensus to a software engineer in a few paragraphs.",
  "Describe the trade-offs between optimistic and zero-knowledge rollups.", "Explain how transformers use attention, step by step.",
];

const DIR = "/state/loop", LOG = DIR + "/sessions.jsonl", STOP = DIR + "/STOP", ST = DIR + "/state.json";
mkdirSync(DIR, { recursive: true, mode: 0o700 });
mkdirSync("/state/home", { recursive: true, mode: 0o700 });
const pass = readFileSync("/in/pass", "utf8").replace(/\r?\n$/, "");
if (!pass) { console.error("/in/pass is empty"); process.exit(2); }
const scrub = (s) => s.split(pass).join("<pw>");
const say = (m) => console.error(`[loop ${new Date().toISOString()}] ${m}`);
const sleep = async (ms) => { // returns early when the STOP file appears, so a graceful stop never waits long
  for (const end = Date.now() + ms; Date.now() < end && !existsSync(STOP);) await new Promise((r) => setTimeout(r, Math.min(15000, end - Date.now())));
};
const record = (o) => appendFileSync(LOG, JSON.stringify({ ts: new Date().toISOString(), ...o }, (k, v) => typeof v === "string" ? scrub(v) : v) + "\n");
const FRESH = { lastIndep: 0, indepIdx: 0, lastFaucet: 0, faucetNonce: null, faucetFails: 0, n: 0 };
const load = () => { // a damaged state file stops the loop: silently starting fresh could re-claim with a new nonce
  if (!existsSync(ST)) return { ...FRESH };
  try { return JSON.parse(readFileSync(ST, "utf8")); }
  catch (e) { say(`state.json is unreadable (${e.message}); stopping, fix or move it by hand`); record({ event: "stop", reason: "state-corrupt" }); process.exit(2); }
};
const save = (s) => { writeFileSync(ST + ".tmp", JSON.stringify(s)); renameSync(ST + ".tmp", ST); }; // atomic replace
const fmt = (b) => b === null ? "?" : (Number(b) / 1e18).toFixed(6);
const flopStr = (b) => { const c = b / CENTI; return `${c / 100n}.${String(c % 100n).padStart(2, "0")}`; };

function run(args, { withPass = false, timeoutMs = 120000, stream = false } = {}) {
  return new Promise((resolve) => {
    const env = { PATH: process.env.PATH, HOME: "/state/home" };
    if (withPass) env.FLOP_KEY_PASSWORD = pass;
    const c = spawn("node", ["dist/cli.js", "--network", "testnet", "--rpc", RPC_WS, "--rpc-timeout", "60000", ...args], { cwd: "/app", env, stdio: ["ignore", "pipe", "pipe"] });
    let out = "", err = "";
    c.stdout.setEncoding("utf8"); c.stderr.setEncoding("utf8");
    c.stdout.on("data", (d) => { out += d; if (stream) process.stdout.write(scrub(d)); });
    c.stderr.on("data", (d) => { err += d; if (stream) process.stderr.write(scrub(d)); });
    const t = setTimeout(() => { say("child timeout, SIGTERM"); c.kill("SIGTERM"); }, timeoutMs);
    // Parse the raw output (scrubbing first could corrupt JSON, e.g. with a short or numeric password);
    // everything printed or recorded goes through scrub().
    c.on("error", (e) => { clearTimeout(t); resolve({ code: -1, out, err: err + e.message }); });
    c.on("close", (code) => { clearTimeout(t); resolve({ code, out, err }); });
  });
}
const lastJson = (s) => { // last top-level JSON object: a one-line {..} or a block from a line "{" to a line "}"
  const L = (s || "").split("\n");
  for (let e = L.length - 1; e >= 0; e--) {
    if (/^\{.*\}\s*$/.test(L[e])) { try { return JSON.parse(L[e]); } catch { continue; } }
    if (!/^\}\s*$/.test(L[e])) continue;
    for (let b = e - 1; b >= 0; b--) if (L[b].startsWith("{")) { try { return JSON.parse(L.slice(b, e + 1).join("\n")); } catch { break; } }
  }
  return null;
};
const resJson = (r) => lastJson(r.out) || lastJson(r.err);
async function free(addr) { const r = await run(["--json", "balance", addr]); const j = lastJson(r.out); return j?.free ? BigInt(j.free) : null; }
async function head() { try { const r = await fetch(RPC_HTTP, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ id: 1, jsonrpc: "2.0", method: "chain_getHeader", params: [] }), signal: AbortSignal.timeout(45000) }); return parseInt((await r.json()).result.number, 16); } catch { return null; } }
async function chainMoving() { const h1 = await head(); await sleep(MIN); const h2 = await head(); return h1 !== null && h2 !== null && h2 - h1 >= 8; }

async function session(leg, m, escrow, prompt, maxTokens) {
  const a = await free(AGENT);
  say(`${leg} session -> ${m.miner.slice(0, 8)} escrow ${escrow}`);
  const r = await run(["--keystore", "/ks/keystore.json", "--password-env", "FLOP_KEY_PASSWORD",
    "session", "run", "--miner", m.miner, "--model", m.model, "--prompt", prompt,
    "--max-flop", escrow, "--max-tokens", String(maxTokens), "--via", "auto", "--endpoint", m.endpoint, "--json"],
    { withPass: true, timeoutMs: SESSION_TIMEOUT, stream: true });
  const j = resJson(r) || {};
  const ok = r.code === 0 && j.ok !== false && !!j.settle_tx;
  const a2 = await free(AGENT);
  record({ event: "session", leg, ok, miner: m.miner, escrow, exit: r.code, channel: j.channel ?? null, settle_tx: j.settle_tx ?? null,
    verified_turns: j.verified_turns ?? null, tokens: j.completion_tokens ?? null, code: j.code ?? null, message: j.message ?? null,
    agentFree: fmt(a2), agentSpent: a !== null && a2 !== null ? fmt(a - a2) : "?" });
  return ok;
}

async function faucet(s, balance) {
  // Always pass an explicit nonce, persisted BEFORE the claim: without --nonce the CLI picks Date.now(), so a claim
  // that timed out or crashed without output would be followed by a second claim with a different nonce.
  const fresh = !s.faucetNonce;
  if (fresh) { s.faucetNonce = String(Date.now()); save(s); }
  const args = ["--keystore", "/ks/keystore.json", "--password-env", "FLOP_KEY_PASSWORD", "faucet", "request", "--json", "--nonce", String(s.faucetNonce)];
  say(`faucet claim (${fresh ? "new" : "reconcile"} nonce ${s.faucetNonce})`);
  const r = await run(args, { withPass: true, timeoutMs: 10 * MIN });
  const ok = r.code === 0;
  const j = resJson(r) || {};
  s.lastFaucet = Date.now();
  // The CLI names the nonce to use next in its message (same nonce while a claim may be in flight;
  // nonce+1 when the faucet says the attempt never reached it, e.g. "claim queue is full ... nothing was paid").
  const hinted = String(j.message ?? "").match(/--nonce (\d+)/)?.[1];
  // A claim the CLI reports as done keeps its nonce until the grant is seen on chain (free balance above the balance
  // before the claim); until then the same nonce is reconciled, never replaced.
  if (ok) s.faucetCredit = { nonce: s.faucetNonce, before: String(balance), at: Date.now(), checks: (s.faucetCredit?.checks ?? 0) };
  else s.faucetNonce = hinted ?? j.nonce ?? j.claim?.nonce ?? s.faucetNonce;
  const silent = !ok && Object.keys(j).length === 0; // no answer (timeout/crash): the outcome is unknown, retry the same nonce
  s.faucetSilent = silent ? (s.faucetSilent ?? 0) + 1 : 0;
  if (silent && s.faucetSilent < 6) j.retryable = true; // a lasting cause (bad password, old CLI) must not retry silently forever
  if (!ok && !j.retryable && (j.action === "retry_later" || ["faucet_busy", "signing_held", "indexer_unavailable"].includes(j.reason))) j.retryable = true;
  s.faucetRetryAt = ok ? s.lastFaucet + FAUCET_EVERY
    : s.lastFaucet + (j.retryable ? Math.max(2 * 60 * MIN, (j.retry_after_seconds ?? 0) * 1000) : 6 * 60 * MIN);
  s.faucetFails = ok ? 0 : (j.retryable ? (s.faucetFails ?? 0) : (s.faucetFails ?? 0) + 1);
  s.faucetBusy = ok ? 0 : (j.retryable ? (s.faucetBusy ?? 0) + 1 : (s.faucetBusy ?? 0));
  save(s);
  record({ event: "faucet", ok, accepted: ok, exit: r.code, retryable: !!j.retryable, faucetBusy: s.faucetBusy, faucetFails: s.faucetFails, result: JSON.stringify(j).slice(0, 600) });
}

let consec = 0, failed = 0;
say("start: faucet when low, one session to an independent miner per 24 h");
record({ event: "start", version: "agent-kit-1.0", miners: INDEP.length });
while (true) {
  if (existsSync(STOP)) { say("STOP file present"); record({ event: "stop", reason: "stop-file" }); break; }
  if (consec >= MAX_CONSEC_FAIL || failed >= MAX_TOTAL_FAIL) { record({ event: "stop", reason: "session-failures", consec, failed }); break; }
  const s = load();
  if (s.faucetFails >= MAX_FAUCET_FAILS) { record({ event: "stop", reason: "faucet-failures" }); break; }
  const now = Date.now();
  const a = await free(AGENT);
  if (a === null) { say("balance read failed"); await sleep(10 * MIN); continue; }

  // 1. faucet: first confirm an accepted claim on chain, then claim again only when due
  if (s.faucetCredit) {
    const before = BigInt(s.faucetCredit.before);
    if (a > before) {
      record({ event: "faucet-credited", nonce: s.faucetCredit.nonce, amount: fmt(a - before), agentFree: fmt(a) });
      s.faucetNonce = null; s.faucetCredit = null; s.faucetRetryAt = now + FAUCET_EVERY; save(s);
    } else if (now - s.faucetCredit.at > 30 * MIN) {
      s.faucetCredit.checks++;
      if (s.faucetCredit.checks > 6) { // accepted but never credited: report and keep the nonce (never re-claim with a new one)
        record({ event: "faucet", ok: false, retryable: false, uncredited: true, nonce: s.faucetCredit.nonce, result: "claim accepted but no grant seen on chain after ~3 h" });
        s.faucetFails = (s.faucetFails ?? 0) + 1; s.faucetCredit.at = now; s.faucetCredit.checks = 0; save(s);
      } else { save(s); await faucet(s, before); await sleep(5 * MIN); continue; } // reconcile the same nonce
    }
  }
  const faucetDue = s.faucetRetryAt ?? (s.faucetNonce ? 0 : s.lastFaucet + FAUCET_EVERY);
  if (!s.faucetCredit && a < FAUCET_BELOW && now >= faucetDue) { await faucet(s, a); await sleep(5 * MIN); continue; }

  // 2. independent leg (vouchers)
  let spend = a - FEE_RESERVE; if (spend > INDEP_MAX) spend = INDEP_MAX;
  spend = spend / CENTI * CENTI; // whole cents, as passed to --max-flop
  // the next miner in rotation whose own minimum fits the spend
  const pick = [...INDEP.keys()].map((k) => (s.indepIdx + k) % INDEP.length).find((k) => minEscrowOf(INDEP[k]) <= spend);
  if (now - s.lastIndep >= INDEP_EVERY && spend > 0n && pick !== undefined) {
    if (!(await chainMoving())) { say("chain not progressing"); await sleep(10 * MIN); continue; }
    if (pick !== s.indepIdx % INDEP.length) { s.indepIdx = pick; save(s); }
    const m = INDEP[pick];
    const ok = await session("indep", m, flopStr(spend), LONG_PROMPTS[s.n % LONG_PROMPTS.length], 512);
    const s2 = load(); s2.n++;
    if (ok) { s2.lastIndep = Date.now(); consec = 0; } else { s2.indepIdx++; consec++; failed++; } // on failure try the next miner next time
    save(s2); await sleep(ok ? 2 * MIN : FAIL_WAIT); continue;
  }

  await sleep(TICK);
}
say(`end: ${failed} failed sessions`);
