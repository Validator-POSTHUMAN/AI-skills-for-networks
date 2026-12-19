#!/usr/bin/env bash
# Switch a FLOP Testnet miner between price modes: aggressive | cautious | profit | greedy (miner-kit 1.2, POSTHUMAN).
#
#   sudo bash miner-mode.sh <mode> [--dir /opt/flop-miner] [--gate-state <escrow-gate>/state] [--gate flop-escrow-gate]
#   bash miner-mode.sh <mode> --gate-only --gate-state <escrow-gate>/state      # the gate only, no root needed
#
# Self-contained: the profiles and the env editor are in this file, so it can be downloaded alone (no secrets).
#   worker: SESSION_OFFER_MIN_ESCROW_FLOP, SESSION_OFFER_BASE_MINER_FEES_FLOP, SESSION_OFFER_FEE_COVERAGE_MULTIPLE,
#           MINER_MAX_CONCURRENT_SESSIONS, set wherever your compose files define them (set-worker-env.py);
#   gate:   GATE_SUBSIDY_FLOP, GATE_SUBSIDY_MIN_FREE, GATE_STATIC_OFFER_FLOOR, written to <gate state>/price-mode.json,
#           which the escrow gate re-reads without a restart (flop/escrow-gate README, Price modes).
#
# Safety:
#   - recreates ONLY the worker (`compose.sh up -d --no-deps worker`); the gpu-inventory init container does not run,
#     and the script checks it did not;
#   - never while the signer is fenced; waits for 90 s without session activity (up to 10 min), then, if a gate is
#     given, turns on the gate's drain switch and waits up to 45 min more; the drain file is always removed;
#   - backs up every file it edits (*.bak-pre-mode-<UTC>) and restores them if a check fails;
#   - a new slot count makes the worker send one capacity-rate transaction (a small fee); it does not redeclare the GPU.
# Lowering prices: gate first, then worker. Raising prices: worker now, the gate 25 min later (systemd timer), so
# channels opened on offers signed at the low price are not refused.
# Without a gate, aggressive and cautious modes lose fees on every cheap session with nothing to cap the turns:
# run them only behind the escrow gate.
set -euo pipefail
MODE=${1:-}; shift || true
mode_profile() { # the profiles; keep in sync with install.sh mode_values (test-profile.sh checks)
  case "$1" in
    aggressive) cat <<'P'
SESSION_OFFER_MIN_ESCROW_FLOP=0.1
SESSION_OFFER_BASE_MINER_FEES_FLOP=0
SESSION_OFFER_FEE_COVERAGE_MULTIPLE=
MINER_MAX_CONCURRENT_SESSIONS=32
GATE_SUBSIDY_FLOP=7.5
GATE_SUBSIDY_MIN_FREE=30000
GATE_STATIC_OFFER_FLOOR=0.1
P
    ;;
    cautious) cat <<'P'
SESSION_OFFER_MIN_ESCROW_FLOP=5
SESSION_OFFER_BASE_MINER_FEES_FLOP=0
SESSION_OFFER_FEE_COVERAGE_MULTIPLE=
MINER_MAX_CONCURRENT_SESSIONS=32
GATE_SUBSIDY_FLOP=3
GATE_SUBSIDY_MIN_FREE=30000
GATE_STATIC_OFFER_FLOOR=5
P
    ;;
    profit) cat <<'P'
SESSION_OFFER_MIN_ESCROW_FLOP=8.5
SESSION_OFFER_BASE_MINER_FEES_FLOP=0
SESSION_OFFER_FEE_COVERAGE_MULTIPLE=
MINER_MAX_CONCURRENT_SESSIONS=32
GATE_SUBSIDY_FLOP=0
GATE_SUBSIDY_MIN_FREE=30000
GATE_STATIC_OFFER_FLOOR=8.5
P
    ;;
    greedy) cat <<'P'
SESSION_OFFER_MIN_ESCROW_FLOP=10
SESSION_OFFER_BASE_MINER_FEES_FLOP=
SESSION_OFFER_FEE_COVERAGE_MULTIPLE=
MINER_MAX_CONCURRENT_SESSIONS=16
GATE_SUBSIDY_FLOP=0
GATE_SUBSIDY_MIN_FREE=30000
GATE_STATIC_OFFER_FLOOR=10
P
    ;;
    *) return 1 ;;
  esac
}
if [ "$MODE" = --print-mode ]; then mode_profile "${1:-}" || { echo "unknown mode"; exit 2; }; exit 0; fi
DIR=/opt/flop-miner; GSTATE=""; G=flop-escrow-gate; GATE_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dir) DIR=${2:-}; shift 2 ;;
    --gate-state) GSTATE=${2:-}; shift 2 ;;
    --gate) G=${2:-}; shift 2 ;;
    --gate-only) GATE_ONLY=1; shift ;;
    *) echo "unknown option $1"; exit 2 ;;
  esac
done
WKEYS="SESSION_OFFER_MIN_ESCROW_FLOP SESSION_OFFER_BASE_MINER_FEES_FLOP SESSION_OFFER_FEE_COVERAGE_MULTIPLE MINER_MAX_CONCURRENT_SESSIONS"
GKEYS="GATE_SUBSIDY_FLOP GATE_SUBSIDY_MIN_FREE GATE_STATIC_OFFER_FLOOR"
TS=$(date -u +%Y%m%dT%H%M%SZ)
log(){ echo "[$(date -u +%T)] $*"; }

mode_profile "$MODE" >/dev/null 2>&1 || { echo "usage: $0 aggressive|cautious|profit|greedy [--dir D] [--gate-state S] [--gate NAME] [--gate-only]"; exit 2; }
declare -A V
while IFS= read -r line; do
  [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
  [[ "$line" =~ ^([A-Z_]+)=([0-9.]*)$ ]] || { echo "bad profile line: $line"; exit 2; }
  V[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}
done < <(mode_profile "$MODE")
for k in $WKEYS $GKEYS; do [ -n "${V[$k]+x}" ] || { echo "profile misses $k"; exit 2; }; done
for k in GATE_SUBSIDY_FLOP GATE_SUBSIDY_MIN_FREE GATE_STATIC_OFFER_FLOOR SESSION_OFFER_MIN_ESCROW_FLOP MINER_MAX_CONCURRENT_SESSIONS; do
  [ -n "${V[$k]}" ] || { echo "$k must not be empty"; exit 2; }; done
[ "${V[MINER_MAX_CONCURRENT_SESSIONS]}" -ge 1 ] && [ "${V[MINER_MAX_CONCURRENT_SESSIONS]}" -le 64 ] || { echo "sessions must be 1..64"; exit 2; }
[ -z "$GSTATE" ] || [ -d "$GSTATE" ] || { echo "--gate-state $GSTATE is not a directory"; exit 2; }

PRICE=${GSTATE:+$GSTATE/price-mode.json}
price_json(){ printf '{"name":"%s","subsidy":%s,"subsidyMinFree":%s,"staticFloor":%s}\n' "$MODE" "${V[GATE_SUBSIDY_FLOP]}" "${V[GATE_SUBSIDY_MIN_FREE]}" "${V[GATE_STATIC_OFFER_FLOOR]}"; }
own_like_dir(){ chown "$(stat -c %u:%g "$GSTATE")" "$1" 2>/dev/null || true; }
gate_has_price_file(){ docker logs "$G" 2>&1 | grep '"listening"' | tail -1 | grep -q '"priceFile"'; }
switch_gate(){
  [ -n "$GSTATE" ] || { log "no --gate-state: gate not changed"; return 0; }
  gate_has_price_file || log "WARNING: gate $G does not log a priceFile; update gate.mjs (flop/escrow-gate) and restart it once"
  price_json > "$PRICE.tmp"; own_like_dir "$PRICE.tmp"; mv -f "$PRICE.tmp" "$PRICE"
  log "gate price file: $(cat "$PRICE")"
  local i; for i in $(seq 1 10); do
    docker logs --since 2m "$G" 2>&1 | grep -q "\"ev\":\"price_mode\",\"name\":\"$MODE\"" && { log "gate applied mode $MODE"; return 0; }; sleep 3; done
  log "the gate has not logged mode $MODE yet (it re-reads the file on its next decision or 5-minute status line)"
}
if [ "$GATE_ONLY" = 1 ]; then switch_gate; exit 0; fi

[ "$(id -u)" -eq 0 ] || { echo "run with sudo"; exit 1; }
[ -x "$DIR/compose.sh" ] || { echo "$DIR/compose.sh not found (made by install.sh); use --dir"; exit 2; }
cd "$DIR"
C=("$DIR/compose.sh")
W=$("${C[@]}" ps -q worker); [ -n "$W" ] || { echo "the worker is not running"; exit 2; }
GI=$("${C[@]}" ps -a -q gpu-inventory 2>/dev/null || true)
gi_state(){ [ -n "$GI" ] && docker inspect "$GI" --format '{{.State.FinishedAt}}' || echo none; }
DRAIN=${GSTATE:+$GSTATE/sessions.json.drain}; DRAINED=0
undrain(){ if [ "$DRAINED" = 1 ]; then rm -f "$DRAIN"; log "drain switch removed"; fi; DRAINED=0; return 0; }
trap undrain EXIT
fence_clear(){
  docker exec "$W" node -e 'fetch("http://127.0.0.1:"+(process.env.SESSION_PORT||8645)+"/internal/signer-fence",{headers:{authorization:"Bearer "+process.env.SESSION_AUTH_TOKEN},signal:AbortSignal.timeout(15000)}).then(r=>r.json()).then(j=>console.log(j.fenced===false&&j.fencePresent===false?"clear":"FENCED")).catch(()=>console.log("unknown"))' 2>/dev/null || echo unknown
}
quiet_window(){
  log "waiting: signer not fenced and 90 s without session activity"
  local i f n
  for i in $(seq 1 220); do
    if [ "$i" -eq 41 ] && [ "$DRAINED" = 0 ]; then
      [ -n "$DRAIN" ] || { log "no quiet window in 10 min and no --gate-state for the drain switch"; return 1; }
      [ -e "$DRAIN" ] && { log "a drain file already exists (someone else's maintenance?): stopping"; return 1; }
      touch "$DRAIN"; own_like_dir "$DRAIN"; DRAINED=1; log "no quiet window in 10 min: gate drain switch on"
    fi
    f=$(fence_clear); n=$(docker logs --since 90s "$W" 2>&1 | grep -c -E 'session_phase|\[session\] (open|ack)' || true)
    [ "$f" = clear ] && [ "$n" -eq 0 ] && { log "safe window"; return 0; }
    sleep 15
  done
  log "no safe window (fence=$f, events=$n)"; return 1
}

SET_WORKER_ENV=$(cat <<'PY'
# Set worker env keys wherever the miner's compose files define them. Run by miner-mode.sh as root. Works on the kit layout and on hand-made ones.
# usage: python3 -I set-worker-env.py <dir> '<json {key: value}>'
# - a literal in a compose file (KEY: "x" or - KEY=x) is replaced in place;
# - a pass-through (KEY: ${KEY:-}) is set in miner.env;
# - a key defined nowhere is added to services.worker.environment in docker-compose.local.yml.
# Prints only these keys (none of them is secret). The caller verifies the merged result with compose config.
import json, os, re, sys
D, want = sys.argv[1], json.loads(sys.argv[2])
FILES = ['docker-compose.miner.yml', 'docker-compose.backend.yml', 'docker-compose.local.yml']
txt = {f: open(os.path.join(D, f)).read().split('\n') for f in FILES}
envp = os.path.join(D, 'miner.env'); env = open(envp).read().split('\n')
if env and env[-1] == '': env.pop()
def add_worker_env(L, k, v):
    """Insert KEY: "v" into services.worker.environment of a compose file (map form)."""
    ind = lambda l: len(l) - len(l.lstrip(' '))
    svc = next((i for i, l in enumerate(L) if l.rstrip() == 'services:'), None)
    if svc is None:
        L[:] = [l for l in L if l.strip()] + ['services:', '  worker:', '    environment:', f'      {k}: "{v}"', '']; return
    w = next((i for i in range(svc + 1, len(L)) if L[i].strip() == 'worker:' and ind(L[i]) > 0 and
              all(not (L[j].strip() and ind(L[j]) <= ind(L[i]) and not L[j].lstrip().startswith('#')) or j == i for j in range(svc + 1, i + 1))), None)
    if w is None:
        L.insert(svc + 1, '  worker:'); L.insert(svc + 2, '    environment:'); L.insert(svc + 3, f'      {k}: "{v}"'); return
    wi = ind(L[w]); end = next((j for j in range(w + 1, len(L)) if L[j].strip() and not L[j].lstrip().startswith('#') and ind(L[j]) <= wi), len(L))
    e = next((j for j in range(w + 1, end) if L[j].strip() == 'environment:'), None)
    if e is None:
        L.insert(w + 1, ' ' * (wi + 2) + 'environment:'); L.insert(w + 2, ' ' * (wi + 4) + f'{k}: "{v}"'); return
    items = [j for j in range(e + 1, end) if L[j].strip() and ind(L[j]) > ind(L[e])]
    if items and L[items[0]].lstrip().startswith('- '):
        sys.exit(f'cannot place {k}: services.worker.environment in docker-compose.local.yml is a list; use the map form')
    L.insert(e + 1, ' ' * (ind(L[items[0]]) if items else ind(L[e]) + 2) + f'{k}: "{v}"')
def setenv(k, v):
    for i, l in enumerate(env):
        if l.startswith(k + '='): env[i] = f'{k}={v}'; return
    env.append(f'{k}={v}')
for k, v in want.items():
    hit = False
    for f, L in txt.items():
        for i, l in enumerate(L):
            m = re.match(r'^(\s*)(-\s*)?("?)' + re.escape(k) + r'("?)\s*([:=])\s*(.*)$', l)
            if not m: continue
            hit = True
            ind, dash, q1, q2, sep, val = m.groups()
            if '${' + k in val:
                setenv(k, v); print(f'  {k}: {f}:{i+1} passes ${{{k}}} -> miner.env')
            else:
                L[i] = f'{ind}{dash}{k}={v}' if dash else f'{ind}{q1}{k}{q2}: "{v}"'
                print(f'  {k}: {f}:{i+1} literal {val.strip()} -> "{v}"')
    if any(l.startswith(k + '=') for l in env):
        setenv(k, v)
    if not hit:
        L = txt['docker-compose.local.yml']
        add_worker_env(L, k, v); print(f'  {k}: added to docker-compose.local.yml')
for f, L in txt.items():
    open(os.path.join(D, f), 'w').write('\n'.join(L))
open(envp, 'w').write('\n'.join(env) + '\n')
PY
)
log "== mode $MODE in $DIR"
OLD_SUB=0; [ -n "$PRICE" ] && [ -f "$PRICE" ] && OLD_SUB=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["subsidy"])' "$PRICE" 2>/dev/null || echo 0)
LOWER=$(python3 -I -c "print(1 if float('${V[GATE_SUBSIDY_FLOP]}') >= float('$OLD_SUB') else 0)")
GI0=$(gi_state); log "gpu-inventory init container finished: $GI0"

BK="miner.env docker-compose.miner.yml docker-compose.backend.yml docker-compose.local.yml"
for f in $BK; do [ -f "$f" ] || { echo "$DIR/$f not found; a kit install with --posthuman-profile writes docker-compose.local.yml"; exit 2; }; done
for f in $BK; do cp -p "$f" "$f.bak-pre-mode-$TS"; done
restore(){ for f in $BK; do cp -p "$f.bak-pre-mode-$TS" "$f"; done; log "files restored, worker untouched"; }
J="{"; for k in $WKEYS; do J+="\"$k\":\"${V[$k]}\","; done; J="${J%,}}"
python3 -I -c "$SET_WORKER_ENV" "$DIR" "$J" || { log "could not place the mode keys"; restore; exit 1; }
CFG=$("${C[@]}" config --format json 2>/dev/null) || { log "compose config failed"; restore; exit 1; }
for k in $WKEYS; do
  got=$(printf '%s' "$CFG" | python3 -I -c "import sys,json; e=json.load(sys.stdin)['services']['worker'].get('environment',{}); print(e.get('$k') or '')")
  [ "$got" = "${V[$k]}" ] || { log "compose would give the worker $k='$got', want '${V[$k]}'"; restore; exit 1; }
done
log "compose config OK: $(for k in $WKEYS; do printf '%s=%s ' $k "${V[$k]}"; done)"

quiet_window || { restore; exit 1; }
[ "$LOWER" = 1 ] && switch_gate
"${C[@]}" up -d --no-deps worker
undrain
sleep 25
W=$("${C[@]}" ps -q worker)
docker inspect "$W" --format '{{range .Config.Env}}{{println .}}{{end}}' | grep -E "^($(echo $WKEYS | tr ' ' '|'))="
GI1=$(gi_state)
[ "$GI0" = "$GI1" ] && log "gpu-inventory did not run again: OK" || log "WARNING: gpu-inventory ran again ($GI0 -> $GI1); check the GPU declaration"
log "watching the worker log for 3 min..."
sleep 180
docker logs --since 4m "$W" 2>&1 | grep -E 'capacity rate|declareGpuInventory|Error|fence' | cut -c1-220 | tail -8 || true
if [ "$LOWER" = 1 ]; then log "done: mode $MODE (worker${GSTATE:+ + gate})"
elif [ -n "$GSTATE" ]; then
  price_json > "$PRICE.next"; own_like_dir "$PRICE.next"
  if systemd-run --quiet --unit "flop-gate-price-$TS" --on-active=1500 /bin/mv -f "$PRICE.next" "$PRICE"; then
    log "done: worker in mode $MODE; the gate follows in 25 min (systemd timer flop-gate-price-$TS)"
  else log "done: worker in mode $MODE. After >= 25 min run: bash $0 $MODE --gate-only --gate-state $GSTATE"; fi
else log "done: worker in mode $MODE (no gate given)"; fi
log "rollback: sudo bash $0 <previous mode> ...   (files: *.bak-pre-mode-$TS in $DIR)"
