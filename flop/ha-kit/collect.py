#!/usr/bin/env python3
"""FLOP Testnet miner status for Home Assistant (ha-kit, POSTHUMAN). Read-only, no secrets.

Runs on the miner host every minute (systemd user timer flop-ha-status.timer) and writes
www/status.json atomically. The flop-status container only serves that file.
Nothing here signs, restarts or reconfigures anything. Unknown values are null.
Error texts are never copied from logs: they are mapped to fixed class names.
Settings: flop-ha-status.env next to this file (written by install.sh), or the environment.
"""
import hashlib, json, os, re, subprocess, time, urllib.request
from datetime import datetime, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "www", "status.json")
STATE = os.path.join(HERE, "state.json")


def _conf():
    c = {}
    try:
        with open(os.path.join(HERE, "flop-ha-status.env")) as f:
            for line in f:
                line = line.strip()
                if line and not line.startswith("#") and "=" in line:
                    k, v = line.split("=", 1)
                    c[k.strip()] = v.strip().strip('"')
    except OSError:
        pass
    get = lambda k, d="": os.environ.get(k, c.get(k, d))  # noqa: E731
    project = get("FLOP_PROJECT", "flop-miner-01")
    return {
        "worker": get("FLOP_WORKER", f"{project}-worker-1"),
        "backend": get("FLOP_BACKEND", f"{project}-backend-1"),
        "rpc_container": get("FLOP_RPC_CONTAINER"),          # optional: your own RPC node container
        "gate": get("FLOP_GATE"),                            # optional: POSTHUMAN escrow gate container
        "rpc": get("FLOP_RPC_URL", "http://127.0.0.1:19944"),  # HTTP JSON-RPC of your node
        "balance_rpc": get("FLOP_BALANCE_RPC_URL"),          # default: FLOP_RPC_URL
        "miner": get("FLOP_MINER_ADDRESS"),                  # default: read from the worker log ("Signer: 5…")
        "gate_state": get("FLOP_GATE_STATE"),                # optional: gate state dir (drain file)
        "watchdog_state": get("FLOP_BACKEND_WATCH_STATE"),   # optional: backend-watch.state
        "drain_max_age": get("FLOP_GATE_DRAIN_MAX_AGE_S", "7200"),
    }


CONF = _conf()
W, B, RPCN, GATE = CONF["worker"], CONF["backend"], CONF["rpc_container"], CONF["gate"]
RPC = CONF["rpc"]
DECIMALS = 18
DRAIN_MAX_AGE_S = int(CONF["drain_max_age"]) if CONF["drain_max_age"].isdigit() else 7200
SLOW_EVERY_S = 900        # 24 h log scan and balance sample
SERVING_WINDOW_S = 1800   # "serving" = acked turns in the last 30 min
WATCHDOG_STALE_S = 600    # backend-watch runs every ~2 min
DEADLINE = time.monotonic() + 95   # the unit allows 120 s

# fixed error classes (no free-form log text leaves this host)
ERROR_CLASSES = [
    ("inference 500 (usually an over-long agent prompt)", re.compile(r"Inference \(\w+\) error 500")),
    ("inference error", re.compile(r"Inference \(\w+\) error")),
    ("inference deadline exceeded", re.compile(r"inference deadline exceeded")),
    ("rpc disconnected", re.compile(r"WebSocket is not connected|API-WS: disconnected")),
    ("settlement repair error", re.compile(r'"event":"settlement_repair_error"')),
    ("settle failed", re.compile(r'"phase":"retirement\.settle","status":"failed"')),
    ("DA registration unresolved", re.compile(r"DA registration attempt unresolved")),
    ("calibration check failed", re.compile(r"\[calibration\] calibration check failed")),
    ("turn failed", re.compile(r"\[session\] turn-failed")),
    ("session error (other)", re.compile(r"\[session\] error:")),
    ("other error", re.compile(r"\b(Error|ERROR)\b[:!]")),
]


def left(cap):
    return max(1.0, min(cap, DEADLINE - time.monotonic()))


def sh(args, timeout=10, merge=True):
    try:
        r = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT if merge else subprocess.DEVNULL,
                           text=True, timeout=left(timeout), errors="replace")
        return r.returncode, r.stdout
    except Exception as e:  # noqa: BLE001
        return 99, type(e).__name__


def rpc(method, params=None, url=None):
    q = json.dumps({"id": 1, "jsonrpc": "2.0", "method": method, "params": params or []}).encode()
    req = urllib.request.Request(url or RPC, q, {"content-type": "application/json"})
    with urllib.request.urlopen(req, timeout=left(5)) as r:
        return json.load(r)["result"]


def local_iso(ts=None):
    return datetime.fromtimestamp(ts if ts is not None else time.time()).astimezone().isoformat(timespec="seconds")


def parse_docker_ts(s):
    try:
        return datetime.strptime(s[:19], "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc).timestamp()
    except ValueError:
        return None


def container(name):
    try:
        p = subprocess.run(["docker", "inspect", "--type", "container", "-f",
                            "{{.State.Running}}|{{.State.StartedAt}}|{{.RestartCount}}", name],
                           capture_output=True, text=True, timeout=left(10), errors="replace")
        rc, out, err = p.returncode, p.stdout, p.stderr
    except Exception:  # noqa: BLE001
        rc, out, err = 99, "", ""
    if rc != 0:  # only "no such object" means the container is gone; a daemon or permission error is unknown
        gone = "no such object" in err.lower() or "no such container" in err.lower()
        return {"running": False if gone else None, "started": None, "uptime_s": None, "restarts": None}
    run, started, restarts = (out.strip().split("|") + ["", "", ""])[:3]
    t0 = parse_docker_ts(started)
    running = run == "true"
    return {"running": running, "started": int(t0) if t0 else None,
            "uptime_s": int(time.time() - t0) if running and t0 else None,
            "restarts": int(restarts) if restarts.isdigit() else None}


def logs(name, since, timeout=30):
    """Lines with docker timestamps, both streams, sorted by time (stdout/stderr are not interleaved)."""
    rc, out = sh(["docker", "logs", "-t", "--since", since, name], timeout=timeout)
    if rc != 0:
        return None
    lines = [l for l in out.splitlines() if l[:4].isdigit()]
    lines.sort(key=lambda l: l.split(" ", 1)[0])
    return lines


def ss58_pubkey(addr):
    a = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
    n = 0
    for c in addr:
        n = n * 58 + a.index(c)
    return n.to_bytes(35, "big")[1:33]


def miner_address(state):
    if CONF["miner"]:
        return CONF["miner"]
    if state.get("miner"):
        return state["miner"]
    if time.time() - state.get("miner_lookup_at", 0) < 6 * 3600:
        return None
    state["miner_lookup_at"] = time.time()
    lines = logs(W, "720h", timeout=30) or []
    for l in lines:
        m = re.search(r"Signer: (5[1-9A-HJ-NP-Za-km-z]{46,47})\b", l)
        if m:
            state["miner"] = m.group(1)
            return m.group(1)
    return None


def balance(addr):
    if not addr:
        return None
    pk = ss58_pubkey(addr)
    key = ("0x26aa394eea5630e07c48ae0c9558cef7b99d880ec681799c0cf30e8886371da9"
           + hashlib.blake2b(pk, digest_size=16).hexdigest() + pk.hex())
    raw = rpc("state_getStorage", [key], CONF["balance_rpc"] or RPC)
    if not raw:
        return None
    b = bytes.fromhex(raw[2:])
    if len(b) < 48:
        return None
    return {"free": int.from_bytes(b[16:32], "little") / 10 ** DECIMALS,
            "reserved": int.from_bytes(b[32:48], "little") / 10 ** DECIMALS}


def gpu():
    rc, out = sh(["nvidia-smi", "--query-gpu=name,utilization.gpu,temperature.gpu,power.draw,memory.used,memory.total",
                  "--format=csv,noheader,nounits"], timeout=10, merge=False)
    if rc != 0:
        return None

    def num(x):
        try:
            return round(float(x))
        except (TypeError, ValueError):
            return None

    res = []
    for line in out.strip().splitlines():
        p = [x.strip() for x in line.split(",")] + [None] * 6
        res.append({"name": p[0] or None, "util_pct": num(p[1]), "temp_c": num(p[2]), "power_w": num(p[3]),
                    "mem_used_mb": num(p[4]), "mem_total_mb": num(p[5])})
    return res or None


def fence_state(state, worker_running):
    """Own read-only GET of /internal/signer-fence inside the worker (the bearer stays in the container).
    A fence is taken for a few seconds around every signature, so one sighting is normal;
    stuck = the same fence in two checks in a row (>= 1 min apart)."""
    if worker_running is None:
        return {"fenced_stuck": None, "worker_api_ok": None}
    if not worker_running:
        state["fence_prev"] = None
        return {"fenced_stuck": None, "worker_api_ok": False}
    js = ('fetch("http://127.0.0.1:"+(process.env.SESSION_PORT||8645)+"/internal/signer-fence",{headers:{authorization:"Bearer "+process.env.SESSION_AUTH_TOKEN},'
          'signal:AbortSignal.timeout(10000)}).then(async r=>{if(!r.ok){console.log(JSON.stringify({error:"http "+r.status}));return}'
          'const g=await r.json();if(typeof g.fenced!=="boolean"){console.log(JSON.stringify({error:"bad shape"}));return}'
          'console.log(JSON.stringify({fenced:g.fenced,sha:typeof g.fenceSha256==="string"?g.fenceSha256:null}))})'
          '.catch(e=>console.log(JSON.stringify({error:"no answer"})))')
    rc, out = sh(["docker", "exec", W, "node", "-e", js], timeout=20, merge=False)
    try:
        g = json.loads(out.strip().splitlines()[-1])
    except (ValueError, IndexError):
        g = {"error": "no answer"}
    prev = state.get("fence_prev") or {}
    state["fence_prev"] = g
    if "error" in g:
        return {"fenced_stuck": None, "worker_api_ok": False}
    if not g["fenced"]:
        return {"fenced_stuck": False, "worker_api_ok": True}
    if not prev.get("fenced"):
        return {"fenced_stuck": False, "worker_api_ok": True}   # first sighting: normal per-signature fence
    if g.get("sha") and prev.get("sha"):
        return {"fenced_stuck": g["sha"] == prev["sha"], "worker_api_ok": True}
    return {"fenced_stuck": None, "worker_api_ok": True}         # fenced twice, digest unreadable: unknown


def classify(msg):
    if "session_phase" in msg and "retirement.settle" not in msg:
        return None
    for name, rx in ERROR_CLASSES:
        if rx.search(msg):
            return name
    return None


def worker_recent(lines):
    now = time.time()
    r = {"acks": 0, "opens": 0, "timeouts": 0, "errors": 0, "error_classes": {}, "last_err": None,
         "last_ack": None, "serving_acks": 0, "calib": None, "offers": None}
    for l in lines:
        ts_s, _, msg = l.partition(" ")
        ts = parse_docker_ts(ts_s)
        if "[session] ack turn=" in msg:
            r["acks"] += 1
            r["last_ack"] = ts
            if ts and now - ts <= SERVING_WINDOW_S:
                r["serving_acks"] += 1
        elif "[session] open " in msg:
            r["opens"] += 1
        if "inference deadline exceeded" in msg:
            r["timeouts"] += 1
        c = classify(msg)
        if c:
            r["errors"] += 1
            r["error_classes"][c] = r["error_classes"].get(c, 0) + 1
            r["last_err"] = c
        if "capacity rate: waiting for an accepted cap" in msg:
            r["calib"] = "renewal_pending"
        elif "capacity rate:" in msg and " fits " in msg:
            r["calib"] = "ok"
        elif "[calibration] lease renewed" in msg or "cap accepted" in msg:
            r["calib"] = "ok"
        if "standing offer diagnostics" in msg:
            m = {k: int(v) for k, v in re.findall(r'"(signed|accepted|calibrationBlocked)":(\d+)', msg)}
            r["offers"] = m or r["offers"]
    return r


def slow(state):
    """24 h numbers and the balance sample, refreshed every SLOW_EVERY_S."""
    now = time.time()
    if now - state.get("slow_at", 0) < SLOW_EVERY_S and "slow" in state:
        return state["slow"]
    s = {"settles_24h": None, "settle_failed_24h": None, "acks_24h": None, "log_from": None}
    lines = logs(W, "24h", timeout=40)
    if lines:
        first = parse_docker_ts(lines[0].split(" ", 1)[0])
        covers = bool(first and now - first >= 23.5 * 3600)
        s["log_from"] = local_iso(first) if first else None
        if covers:  # Docker keeps 3x50 MB; a shorter log would understate the counts
            s["settles_24h"] = sum(1 for l in lines if '"phase":"retirement.settle","status":"completed"' in l)
            s["settle_failed_24h"] = sum(1 for l in lines if '"phase":"retirement.settle","status":"failed"' in l)
            s["acks_24h"] = sum(1 for l in lines if "[session] ack turn=" in l)
    try:
        bal = balance(miner_address(state))
    except Exception:  # noqa: BLE001
        bal = None
    hist = [h for h in state.get("balance_hist", []) if now - h[0] <= 26 * 3600]
    if bal:
        hist.append([now, bal["free"] + bal["reserved"]])
    state["balance_hist"] = hist
    s["balance"] = bal

    def change(min_age):
        old = [h for h in hist if now - h[0] >= min_age]
        return round(hist[-1][1] - old[-1][1], 4) if bal and old else None

    s["balance_change_1h"], s["balance_change_24h"] = change(3300), change(23.5 * 3600)
    state["slow"] = s
    # a failed read is retried after 5 min instead of holding nulls for 15 min (and not every minute: logs are big)
    state["slow_at"] = now if (lines is not None and bal) else now - SLOW_EVERY_S + 300
    return s


def watchdog():
    if not CONF["watchdog_state"]:
        return None, None, None
    try:
        with open(CONF["watchdog_state"]) as f:
            bw = dict(l.strip().split("=", 1) for l in f if "=" in l)
    except OSError:
        return None, None, None
    res = bw.get("last_result", "")
    last = int(bw["last_check"]) if bw.get("last_check", "").isdigit() else 0
    restarts = int(bw["restarts"]) if bw.get("restarts", "").isdigit() else None
    if time.time() - last > WATCHDOG_STALE_S:
        return None, "stale", restarts
    word = res.split(" ", 1)[0]
    if word.startswith("wedged"):
        word = "wedged"
    if word not in ("ok", "maintenance", "wedged", "warming", "worker_down", "not_running"):
        word = "other"
    healthy = True if word in ("ok", "maintenance") else False if word.startswith("wedged") else None
    return healthy, word or None, restarts


def main():
    try:
        with open(STATE) as f:
            state = json.load(f)
    except (OSError, ValueError):
        state = {}
    none = {"running": None, "started": None, "uptime_s": None, "restarts": None}
    wk, be = container(W), container(B)
    rn = container(RPCN) if RPCN else none
    gt = container(GATE) if GATE else none

    r = {"healthy": False, "synced": None, "height": None, "finalized": None, "peers": None}
    try:
        h = rpc("system_health")
        r["peers"], r["synced"] = h["peers"], not h["isSyncing"]
        r["height"] = int(rpc("chain_getHeader")["number"], 16)
        r["finalized"] = int(rpc("chain_getHeader", [rpc("chain_getFinalizedHead")])["number"], 16)
        r["healthy"] = bool(rn["running"] is not False and r["synced"] and r["peers"] > 0
                            and r["height"] - r["finalized"] < 30)
    except Exception:  # noqa: BLE001
        pass

    lines = logs(W, "1h")
    wr = worker_recent(lines) if lines is not None else None
    fence = fence_state(state, wk["running"])

    # calibration: remember the last seen value per worker start (the line can be older than 1 h)
    cal = state.get("calib") or {}
    if wk["running"] is None:
        pass                      # unknown: keep what we had
    elif not wk["running"] or not wk["started"]:
        cal = {}
    else:
        if cal.get("start") != wk["started"]:
            cal = {"start": wk["started"], "value": None, "scanned": False}
        if not cal.get("scanned") and not (wr and wr["calib"]):
            full = logs(W, str(wk["started"]), timeout=40)
            if full is not None:
                cal["value"], cal["scanned"] = worker_recent(full)["calib"], True
    if wr and wr["calib"] and cal:
        cal["value"] = wr["calib"]
    state["calib"] = cal
    calib = cal.get("value")

    sl = slow(state)
    bhealthy, bres, brestarts = watchdog()
    if be["running"] is False:
        bhealthy = False
    elif be["running"] is None:
        bhealthy = None
    drain = False
    if CONF["gate_state"]:
        try:  # the gate ignores a drain file older than GATE_DRAIN_MAX_AGE_MS (default 2 h); so do we
            drain = time.time() - os.stat(os.path.join(CONF["gate_state"], "sessions.json.drain")).st_mtime < DRAIN_MAX_AGE_S
        except OSError:
            drain = False

    serving = None if wr is None else wr["serving_acks"] > 0
    if wk["running"] is False or fence["worker_api_ok"] is False or fence["fenced_stuck"] or calib == "renewal_pending":
        worker_healthy = False
    elif wk["running"] and fence["worker_api_ok"] and fence["fenced_stuck"] is False:
        worker_healthy = True
    else:
        worker_healthy = None
    # "active" = serving now with a usable worker. A stuck fence on one signer lane is reported on its own
    # (worker.fenced, problem "signer fenced") and does not by itself stop serving: on 21 Dec 2026 a miner kept
    # settling at the normal rate for an hour with one lane fenced.
    usable = (False if (wk["running"] is False or fence["worker_api_ok"] is False or calib == "renewal_pending")
              else True if (wk["running"] and fence["worker_api_ok"]) else None)
    active = False if (serving is False or usable is False) else (True if serving and usable else None)
    problems = []
    if wk["running"] is False: problems.append("worker stopped")
    elif fence["worker_api_ok"] is False: problems.append("worker API not answering")
    if fence["fenced_stuck"]: problems.append("signer fenced")
    if calib == "renewal_pending": problems.append("calibration renewal pending")
    if be["running"] is False: problems.append("backend stopped")
    elif bres and bres.startswith("wedged"): problems.append("backend wedged")
    if not r["healthy"]: problems.append("rpc unhealthy")
    if drain: problems.append("maintenance (admissions paused)")
    if wk["running"] and serving is False and not drain: problems.append("no served turns in 30 min")

    bal = sl.get("balance")
    out = {
        "schema": 1,
        "updated": local_iso(),
        "worker": {"running": wk["running"], "healthy": worker_healthy, "uptime_s": wk["uptime_s"],
                   "restarts": wk["restarts"], "api_ok": fence["worker_api_ok"], "fenced": fence["fenced_stuck"],
                   "calibration": calib, "offers_since_start": wr["offers"] if wr else None},
        "backend": {"running": be["running"], "healthy": bhealthy, "uptime_s": be["uptime_s"],
                    "watchdog": bres, "watchdog_restarts": brestarts},
        "gate": {"running": gt["running"], "admissions_paused": drain},
        "rpc": r,
        "mining": {"active": active, "serving": serving,
                   "sessions_1h": wr["opens"] if wr else None, "acks_1h": wr["acks"] if wr else None,
                   "timeouts_1h": wr["timeouts"] if wr else None,
                   "jobs_24h": sl.get("settles_24h"), "settle_failed_24h": sl.get("settle_failed_24h"),
                   "acks_24h": sl.get("acks_24h"), "log_from": sl.get("log_from"),
                   "last_job_at": local_iso(wr["last_ack"]) if wr and wr["last_ack"] else None,
                   "balance": round(bal["free"] + bal["reserved"], 4) if bal else None,
                   "balance_free": round(bal["free"], 4) if bal else None,
                   "balance_change_1h": sl.get("balance_change_1h"),
                   "balance_change_24h": sl.get("balance_change_24h"),
                   "rewards_24h": None, "rewards_total": None, "unit": "FLOP"},
        "gpu": gpu(),
        "problems": problems,
        "errors_1h": wr["errors"] if wr else None,
        "error_classes_1h": wr["error_classes"] if wr else None,
        "last_error": wr["last_err"] if wr else None,
    }
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    for path, data, mode in ((STATE, state, 0o600), (OUT, out, 0o644)):
        tmp = path + ".tmp"
        with open(tmp, "w") as f:
            json.dump(data, f, ensure_ascii=False, indent=1)
        os.chmod(tmp, mode)
        os.replace(tmp, path)


if __name__ == "__main__":
    main()
