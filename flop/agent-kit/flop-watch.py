#!/usr/bin/env python3
"""FLOP Testnet watcher (agent-kit 1.0, POSTHUMAN) — no AI model, no LLM tokens. Run every 15 min from a systemd timer or cron.

Telegram message ONLY when something changes:
  * problem appears / clears: public miner endpoint down, gateway quote for your miner missing, worker stopped,
    signer fenced, mailbox endpoint ad not published, chain not advancing, miner free balance below a floor;
  * agent-loop events: session ok/fail, faucet grant, non-retryable faucet failure, start/stop, container state;
  * one daily summary after DAILY_HOUR_UTC: balances, vouchers, loop state.
Optional: AUTO_RECONCILE=1 clears a signer fence with the worker's own recovery call (POST /internal/signer-fence:
the in-process form when the worker reports the failure as recoverable in process, otherwise mode=reconcile), once
per fence. It only resolves the outcome of the already signed tx; it never restarts the worker, deletes the fence
file or signs anything new. Every attempt is reported; anything but finalized_success with the fence gone stays an alert.

Config: environment variables (put them in a systemd EnvironmentFile, see README). Secrets are read from files.
  TG_BOT_TOKEN_FILE  file with the Telegram bot token            (required unless --dry-run)
  TG_CHAT_ID         chat id, e.g. -100...                       (required unless --dry-run)
  TG_THREAD_ID       forum topic id; empty for no topic
  AGENT              agent SS58 address                          (required)
  LOOP_DIR           host path of the loop state dir (…/state/loop)        default: empty = no loop checks
  LOOP_CONTAINER     docker name of the agent loop                          default: flop-agent-loop
  MINER              your miner SS58 (optional: enables miner checks)
  MODEL              model slug your miner serves, e.g. qwen/qwen3-4b
  ENDPOINT_URL       your public session endpoint + /ready (any JSON answer, even 401, = reachable)
  WORKER_CONTAINER   docker name of the miner worker on THIS host (optional: fence + mailbox ad checks)
  AUTO_RECONCILE     1 to auto-reconcile a fenced signer (default 0); every attempt is reported to Telegram
  SESSION_PORT       the worker's session port inside its container (default 8645)
  MINER_FLOOR        alert when the miner has less free FLOP (default 150)
  RPC                default https://testnet.flop.network
  DOCKER             docker command, e.g. "sudo -n docker" (default "docker")
"""
import argparse, hashlib, json, os, shlex, subprocess, sys, time, urllib.request
from datetime import datetime, timezone

E = os.environ.get
STATE = os.path.expanduser(E("WATCH_STATE", "~/.flop-watch-state.json"))
RPC = E("RPC", "https://testnet.flop.network")
GATEWAY_MODELS = "https://gateway.testnet.flop.network/v1/models"
DOCKER = shlex.split(E("DOCKER", "docker"))
AGENT, MINER, MODEL = E("AGENT", ""), E("MINER", ""), E("MODEL", "")
ENDPOINT = E("ENDPOINT_URL", "")
WORKER = E("WORKER_CONTAINER", "")
LOOP_DIR, LOOP_CONTAINER = E("LOOP_DIR", ""), E("LOOP_CONTAINER", "flop-agent-loop")
MINER_FLOOR = float(E("MINER_FLOOR", "150"))
DAILY_HOUR_UTC = int(E("DAILY_HOUR_UTC", "8"))
CONFIRM = {"endpoint": 2, "gateway": 2, "chain": 2, "gateway_check": 4}  # consecutive runs before a flaky check counts
DRY_RUN = False  # set by --dry-run: no Telegram, no state, and no action on the worker (no reconcile POST)
# Storage prefixes: twox128("System")+twox128("Account"), twox128("Assets")+twox128("Account");
# voucher asset id and its blake2_128concat.
SYS_ACCOUNT = "26aa394eea5630e07c48ae0c9558cef7b99d880ec681799c0cf30e8886371da9"
ASSETS_ACCOUNT = "682a59d51ab9e48a8c8cc418ff9708d2b99d880ec681799c0cf30e8886371da9"
VOUCHER_ID = "9eeb574d95c5fec6786b691f65a4b78ca519c5241883113a15418f44f7f076ee"
B58 = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"


def pubkey(ss58):
    """32-byte public key of a prefix-42 SS58 address; raises ValueError on a bad character or checksum."""
    n = 0
    for ch in ss58:
        if ch not in B58:
            raise ValueError(f"not an SS58 address: {ss58}")
        n = n * 58 + B58.index(ch)
    raw = n.to_bytes(35, "big")  # 1-byte prefix (42) + 32-byte key + 2-byte checksum
    if raw[0] != 42 or hashlib.blake2b(b"SS58PRE" + raw[:33], digest_size=64).digest()[:2] != raw[33:]:
        raise ValueError(f"bad SS58 address or checksum (prefix 42 expected): {ss58}")
    return raw[1:33]


def b2c(b):
    return hashlib.blake2b(b, digest_size=16).digest().hex() + b.hex()


def http(url, data=None, timeout=45):
    req = urllib.request.Request(url, data=json.dumps(data).encode() if data else None,
                                 headers={"content-type": "application/json", "user-agent": "flop-watch"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()
    except Exception as e:
        return None, str(e).encode()


FAIL = object()  # rpc() result when the RPC could not be read (distinct from a null storage value)


def rpc(method, params=None):
    for _ in range(3):  # the public RPC can take 10-15 s per call
        st, body = http(RPC, {"id": 1, "jsonrpc": "2.0", "method": method, "params": params or []})
        if st == 200:
            try:
                return json.loads(body).get("result")
            except Exception:
                pass
        time.sleep(3)
    return FAIL


def u128_at(hexstr, off):
    if not hexstr or hexstr is FAIL:
        return None
    b = bytes.fromhex(hexstr[2:])
    return int.from_bytes(b[off:off + 16], "little") / 1e18 if len(b) >= off + 16 else None


def free_of(ss58):
    return u128_at(rpc("state_getStorage", ["0x" + SYS_ACCOUNT + b2c(pubkey(ss58))]), 16)


def vouchers_of(ss58):
    v = rpc("state_getStorage", ["0x" + ASSETS_ACCOUNT + b2c(bytes.fromhex(VOUCHER_ID)) + b2c(pubkey(ss58))])
    if v is FAIL:
        return None
    return u128_at(v, 0) if v else 0.0


def sh(cmd, timeout=60):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout, r.stderr
    except Exception as e:
        return -1, "", str(e)


def read_file(path):
    try:
        return open(path).read()
    except PermissionError:
        rc, out, _ = sh(["sudo", "-n", "cat", path])
        return out if rc == 0 else None
    except Exception:
        return None


# GET the fence; with AUTO_RECONCILE=1 and a fence present: POST {expectedFenceSha256} when the worker says the failure is
# recoverable in process, otherwise {mode:"reconcile"}; record the outcome and re-read the fence (worker's own docs).
# One POST per fence: after a definitive answer (a parsed outcome or a 4xx) the same fence is not POSTed again; only a
# timeout or network error is retried on the next run. The alert stays raised until the fence is gone.
FENCE_JS = r'''
const port=process.argv[2]||"8645",t=process.env.SESSION_AUTH_TOKEN,u=`http://127.0.0.1:${port}/internal/signer-fence`,H={authorization:"Bearer "+t,"content-type":"application/json"};
const get=async()=>(await fetch(u,{headers:H,signal:AbortSignal.timeout(15000)})).json();
const lastSha=process.argv[3]||"";  // a definitive answer was already received for this fence: do not POST again
(async()=>{const g=await get();
if(g.fenced&&g.fenceSha256&&process.argv[1]==="1"&&g.fenceSha256===lastSha){g.reconcileSkipped=true;}
else if(g.fenced&&g.fenceSha256&&process.argv[1]==="1"){
 const body=g.recoverableInProcess?{expectedFenceSha256:g.fenceSha256}:{mode:"reconcile",expectedFenceSha256:g.fenceSha256};
 let rec={mode:body.mode||"in-process"};
 try{const r=await fetch(u,{method:"POST",headers:H,signal:AbortSignal.timeout(300000),body:JSON.stringify(body)});const txt=await r.text();
  rec.status=r.status;try{rec.outcome=JSON.parse(txt)?.resolution?.outcome??null}catch{rec.outcome=null}if(rec.outcome==null)rec.body=txt.slice(0,200);}
 catch(e){rec.error=e.message}
 try{rec.after=await get()}catch(e){rec.after={error:e.message}}
 g.reconcile=rec;}
console.log(JSON.stringify(g));})().catch(e=>console.log(JSON.stringify({error:e.message})));'''


def worker_status(last_sha=""):
    if not WORKER:
        return None
    rc, out, _ = sh(DOCKER + ["inspect", "-f", "{{.State.Running}}", WORKER])
    w = {"running": out.strip() == "true"}
    if not w["running"]:
        return w
    rc, out, err = sh(DOCKER + ["exec", WORKER, "node", "-e", FENCE_JS, "1" if E("AUTO_RECONCILE") == "1" and not DRY_RUN else "0",
                                E("SESSION_PORT", "8645"), last_sha or ""], 420)
    try:
        w["fence"] = json.loads(out.strip().splitlines()[-1])
    except Exception:
        w["fence"] = {"error": (err or out)[:200]}
    rc, out, err = sh(DOCKER + ["logs", WORKER], 120)
    ads = [l for l in (out + err).splitlines() if "Endpoint ad (" in l]
    w["endpointAd"] = ads[-1].split("): ", 1)[-1].strip()[:200] if ads else None
    return w


def collect(s):
    d = {"head": None, "agent_free": None, "vouchers": None, "miner_free": None}
    h = rpc("chain_getHeader")
    d["head"] = int(h["number"], 16) if isinstance(h, dict) else None
    if d["head"] is not None:  # RPC down: skip the balance reads so one run stays well inside its systemd timeout
        d["agent_free"], d["vouchers"] = free_of(AGENT), vouchers_of(AGENT)
        d["miner_free"] = free_of(MINER) if MINER else None
    if ENDPOINT:
        st, body = http(ENDPOINT, timeout=20)
        try:
            json.loads(body)
            d["endpoint_ok"] = st in (200, 401)
        except Exception:
            d["endpoint_ok"] = False
        d["endpoint_detail"] = f"HTTP {st}" if st else body.decode(errors="replace")[:80]
    if MINER and MODEL:
        # gateway_ok: True = quoted, False = a valid catalogue lists the model but not this miner,
        # None = the check itself failed (gateway down, bad JSON, model not in the catalogue): that is not "missing".
        st, body = http(GATEWAY_MODELS, timeout=45)
        d["gateway_ok"], d["gateway_detail"] = None, f"HTTP {st}" if st else body.decode(errors="replace")[:80]
        if st == 200:
            try:
                models = json.loads(body)["data"]
                entry = next((m for m in models if m.get("id") == MODEL), None)
                if entry is None:
                    d["gateway_detail"] = f"model {MODEL} not in the catalogue ({len(models)} models)"
                else:
                    srcs = (entry.get("x-flop") or {}).get("price_sources") or []
                    d["gateway_ok"] = any(s.get("miner_address") == MINER for s in srcs)
                    d["gateway_detail"] = f"{len(srcs)} sources for {MODEL}"
            except Exception as e:
                d["gateway_detail"] = f"parse error {e}"[:80]
    d["worker"] = worker_status((s.get("reconcile") or {}).get("definitiveSha", ""))
    if LOOP_DIR:
        rc, out, _ = sh(DOCKER + ["inspect", "-f", "{{.State.Status}}", LOOP_CONTAINER])
        d["loop"] = out.strip() if rc == 0 else "absent"
        try:
            d["loop_state"] = json.loads(read_file(os.path.join(LOOP_DIR, "state.json")) or "null")
        except Exception:
            d["loop_state"] = None
    return d


def problems(d, prev_head):
    p = {}
    if d["head"] is None or (prev_head and d["head"] <= prev_head):
        p["chain"] = f"chain not advancing (block {d['head']}, was {prev_head})"
    if "endpoint_ok" in d and not d["endpoint_ok"]:
        p["endpoint"] = f"public miner endpoint not answering ({d['endpoint_detail']})"
    if d.get("gateway_ok") is False:
        p["gateway"] = f"gateway's catalogue does not quote your miner for {MODEL} ({d['gateway_detail']})"
    elif "gateway_ok" in d and d["gateway_ok"] is None:
        p["gateway_check"] = f"gateway quote check unavailable for about an hour ({d['gateway_detail']}); visibility unknown"
    w = d.get("worker")
    if w is not None:
        if not w["running"]:
            p["worker"] = "miner worker is not running"
        else:
            f = w.get("fence") or {}
            rec = f.get("reconcile") or {}
            cleared = rec.get("outcome") == "finalized_success" and (rec.get("after") or {}).get("fenced") is False
            if f.get("error"):
                p["fence"] = f"cannot read the signer fence: {f['error']}"
            elif f.get("fenced") and not cleared:
                p["fence"] = "miner signer is FENCED" + (
                    f" (auto-reconcile: HTTP {rec.get('status')}, outcome {rec.get('outcome') or rec.get('error') or rec.get('body')}; stop and investigate)" if rec else "")
            ad = w.get("endpointAd")  # None = no log line (rotated logs): unknown, not a problem
            if ad is not None and ad != "published to the mailbox":
                p["mailbox"] = f"mailbox endpoint ad: {ad}"
    if d.get("miner_free") is not None and d["miner_free"] < MINER_FLOOR:
        p["balance"] = f"miner has {d['miner_free']:.2f} FLOP free (< {MINER_FLOOR:.0f})"
    return p


def loop_events(offset):
    raw = read_file(os.path.join(LOOP_DIR, "sessions.jsonl")) if LOOP_DIR else None
    if raw is None:
        return offset, []
    data = raw.encode()
    end = data.rfind(b"\n") + 1  # only complete lines; a half-written last line is read next run
    if offset is None or offset > len(data):
        return end, []  # first run / rotated file: do not replay history
    out = []
    for l in data[offset:end].decode(errors="replace").splitlines():
        try:
            e = json.loads(l)
        except Exception:
            continue
        ev, ts = e.get("event"), (e.get("ts") or "")[11:16]
        if ev == "session":
            if e.get("ok"):
                out.append(f"✅ {ts} session to {str(e.get('miner'))[:8]}: {e.get('escrow')} FLOP, {e.get('tokens')} tokens")
            else:
                out.append(f"❌ {ts} session failed: {e.get('code')} {str(e.get('message') or '')[:120]} channel {str(e.get('channel'))[:12]}")
        elif ev == "faucet-credited":
            out.append(f"💧 {ts} faucet grant credited on chain: +{e.get('amount')} FLOP")
        elif ev == "faucet":
            if e.get("ok"):
                pass  # accepted by the CLI; reported once the grant shows on chain (faucet-credited)
            elif e.get("uncredited"):
                out.append(f"⚠️ {ts} faucet: claim accepted but no grant on chain after ~3 h (nonce kept)")
            elif not e.get("retryable"):
                out.append(f"⚠️ {ts} faucet: non-retryable failure (exit {e.get('exit')})")
        elif ev in ("stop", "start"):
            out.append(f"{'⏹' if ev == 'stop' else '▶️'} {ts} loop {ev} {e.get('reason') or e.get('version') or ''}")
    return end, out


def fmt(v, n=3):
    return "?" if v is None else f"{v:.{n}f}"


def daily(d):
    ls, w = d.get("loop_state") or {}, d.get("worker") or {}
    lines = ["📊 FLOP Testnet daily",
             f"• agent: {fmt(d['agent_free'])} FLOP free, vouchers {fmt(d['vouchers'], 2)}"]
    if LOOP_DIR:
        lines.append(f"• loop: {d.get('loop')}; faucet busy retries: {ls.get('faucetBusy', '?')}")
    if MINER:
        lines.append(f"• miner: {fmt(d['miner_free'], 2)} FLOP free; gateway quote: {({True: 'yes', False: 'no', None: 'unknown'})[d.get('gateway_ok')]}; "
                     f"endpoint: {'ok' if d.get('endpoint_ok', True) else 'down'}")
    if w:
        lines.append(f"• mailbox ad: {w.get('endpointAd')}; fenced: {(w.get('fence') or {}).get('fenced')}")
    lines.append(f"• block {d['head']}")
    return "\n".join(lines)


def send(text, dry):
    if dry:
        print(text)
        return True
    token = open(os.path.expanduser(E("TG_BOT_TOKEN_FILE"))).read().strip()
    params = {"chat_id": E("TG_CHAT_ID"), "text": text, "disable_web_page_preview": True}
    if E("TG_THREAD_ID"):
        params["message_thread_id"] = E("TG_THREAD_ID")
    st, body = http(f"https://api.telegram.org/bot{token}/sendMessage", params, timeout=20)
    if st != 200:
        print(f"telegram error {st}: {body[:200]!r}", file=sys.stderr)
    return st == 200


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--daily", action="store_true", help="force the daily summary")
    a = ap.parse_args()
    global DRY_RUN
    DRY_RUN = a.dry_run
    if not AGENT:
        sys.exit("set AGENT")
    try:
        pubkey(AGENT)
        if MINER:
            pubkey(MINER)
    except ValueError as e:
        sys.exit(str(e))
    try:
        s = json.load(open(STATE))
    except Exception:
        s = {"active": {}, "streak": {}, "offset": None, "head": None, "loop": None, "daily": None}
    d = collect(s)
    raw = problems(d, s.get("head"))
    streak = {k: s["streak"].get(k, 0) + 1 for k in raw}
    cur = {k: v for k, v in raw.items() if streak[k] >= CONFIRM.get(k, 1)}
    msgs = []
    new = [cur[k] for k in cur if k not in s["active"]]
    gone = [s["active"][k] for k in s["active"] if k not in raw]
    if new:
        msgs.append("⚠️ FLOP: " + "; ".join(new))
    if gone:
        msgs.append("✅ FLOP recovered: " + "; ".join(gone))
    new_offset, ev = loop_events(s.get("offset"))
    fence = (d.get("worker") or {}).get("fence") or {}
    rec, new_rec_state = fence.get("reconcile"), s.get("reconcile") or {}
    if rec:
        st = rec.get("status")
        definitive = rec.get("outcome") is not None or (isinstance(st, int) and 400 <= st < 500)
        key = f"{fence.get('fenceSha256')}|{rec.get('outcome') or st or rec.get('error')}"
        if key != new_rec_state.get("lastKey"):  # notify only when (fence, outcome) changes
            after = (rec.get("after") or {}).get("fenced")
            msgs.append(f"🔧 FLOP: auto-reconcile of the signer fence ({rec.get('mode')}): HTTP {st}, "
                        f"outcome {rec.get('outcome') or rec.get('error') or rec.get('body')}; fenced after: {after}")
        new_rec_state = {"lastKey": key, "definitiveSha": fence.get("fenceSha256") if definitive else ""}
    if LOOP_DIR and s.get("loop") and d.get("loop") != s["loop"]:
        ev.append(f"loop container: {s['loop']} → {d.get('loop')}")
    if ev:
        msgs.append("FLOP agent loop:\n" + "\n".join(ev[-15:]))
    now = datetime.now(timezone.utc)
    today = now.strftime("%Y-%m-%d")
    daily_due = a.daily or (now.hour >= DAILY_HOUR_UTC and s.get("daily") != today)
    if daily_due:
        msgs.append(daily(d))
    ok = True
    for m in msgs:  # try every message; one failure must not swallow the rest
        ok = send(m, a.dry_run) and ok
    if ok:  # commit what was reported only when it was delivered; otherwise it is re-sent next run
        if daily_due:
            s["daily"] = today
        s["active"] = {**{k: v for k, v in s["active"].items() if k in raw}, **cur}
        s["offset"], s["loop"], s["reconcile"] = new_offset, d.get("loop"), new_rec_state
    s["streak"] = streak
    if d["head"]:
        s["head"] = d["head"]
    if not a.dry_run:
        json.dump(s, open(STATE + ".tmp", "w"))
        os.replace(STATE + ".tmp", STATE)
    return 0 if ok else 2


if __name__ == "__main__":
    sys.exit(main())
