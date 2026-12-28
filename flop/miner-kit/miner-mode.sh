#!/usr/bin/env bash
# Switch a FLOP Testnet miner between price modes: aggressive | cautious | profit | greedy (miner-kit 1.2, POSTHUMAN).
#
#   bash miner-mode.sh --print-mode <mode>                     # show a profile; no root, no changes
#   sudo bash miner-mode.sh <mode> --gate-state <escrow-gate>/state [--gate flop-escrow-gate] [--dir /opt/flop-miner]
#   bash miner-mode.sh <mode> --gate-only --gate-state <escrow-gate>/state      # the gate only (no root needed)
#   Not a kit install? Name the Compose project and files instead of compose.sh:
#   sudo bash miner-mode.sh <mode> --dir D --project P --files "a.yml b.yml override.yml" [--env-file miner.env] ...
#
# Self-contained: profiles and the override editor are in this file (no secrets in it, none printed).
#   worker: SESSION_OFFER_MIN_ESCROW_FLOP, SESSION_OFFER_BASE_MINER_FEES_FLOP, SESSION_OFFER_FEE_COVERAGE_MULTIPLE,
#           MINER_MAX_CONCURRENT_SESSIONS, written ONLY to services.worker.environment of the LAST compose file
#           (your override; it wins over the pack files, which stay untouched);
#   gate:   <gate state>/price-mode.json, which the escrow gate re-reads without a restart (needs the gate with
#           price-file support; the script refuses an older gate).
# Safety:
#   - aborts if any service other than the worker would change (compose config --hash), so gpu-inventory is never
#     re-run and the GPU is never redeclared; recreates only the worker (--no-deps --pull never);
#   - never while the signer is fenced; waits for 90 s without session activity (up to 10 min), then turns on the
#     gate's drain switch and waits up to 45 min more; the drain file is removed once the signer is ready again;
#   - backs up the override; until the worker is recreated, any exit (error, Ctrl-C) restores it and the gate file;
#   - files in the gate's state directory are written as that directory's owner, never as root;
#   - aggressive and cautious need the gate (it caps turns per escrow); the script refuses them without it.
# Lowering prices: gate first, then worker. Raising prices: worker now, the gate after SESSION_OFFER_MAX_DURATION_SECONDS
# + 5 min (systemd timer), so channels opened on cheap offers already signed are not refused. A new run cancels a
# pending timer. A new slot count costs one capacity-rate transaction.
# The floors in the profiles assume the gate's GATE_MARGIN 1.25 (its default; runtime 1014049 caps the multiplier at 100).
set -euo pipefail

mode_profile() { # keep in sync with install.sh mode_values (test-profile.sh checks)
  case "$1" in
    aggressive) printf '%s\n' SESSION_OFFER_MIN_ESCROW_FLOP=0.1 SESSION_OFFER_BASE_MINER_FEES_FLOP=0 SESSION_OFFER_FEE_COVERAGE_MULTIPLE= \
      MINER_MAX_CONCURRENT_SESSIONS=32 GATE_SUBSIDY_FLOP=7.5 GATE_SUBSIDY_MIN_FREE=30000 GATE_STATIC_OFFER_FLOOR=0.1 ;;
    cautious) printf '%s\n' SESSION_OFFER_MIN_ESCROW_FLOP=5 SESSION_OFFER_BASE_MINER_FEES_FLOP=0 SESSION_OFFER_FEE_COVERAGE_MULTIPLE= \
      MINER_MAX_CONCURRENT_SESSIONS=32 GATE_SUBSIDY_FLOP=3 GATE_SUBSIDY_MIN_FREE=30000 GATE_STATIC_OFFER_FLOOR=5 ;;
    profit) printf '%s\n' SESSION_OFFER_MIN_ESCROW_FLOP=8.5 SESSION_OFFER_BASE_MINER_FEES_FLOP=0 SESSION_OFFER_FEE_COVERAGE_MULTIPLE= \
      MINER_MAX_CONCURRENT_SESSIONS=32 GATE_SUBSIDY_FLOP=0 GATE_SUBSIDY_MIN_FREE=30000 GATE_STATIC_OFFER_FLOOR=8.5 ;;
    greedy) printf '%s\n' SESSION_OFFER_MIN_ESCROW_FLOP=10 SESSION_OFFER_BASE_MINER_FEES_FLOP= SESSION_OFFER_FEE_COVERAGE_MULTIPLE= \
      MINER_MAX_CONCURRENT_SESSIONS=16 GATE_SUBSIDY_FLOP=0 GATE_SUBSIDY_MIN_FREE=30000 GATE_STATIC_OFFER_FLOOR=10 ;;
    *) return 1 ;;
  esac
}

# The override editor: sets KEY: "value" in services.worker.environment (map form) of one compose file.
OVERRIDE_EDITOR=$(cat <<'PY'
import json, re, sys
path, want = sys.argv[1], json.loads(sys.argv[2])
L = open(path).read().split('\n')
ind = lambda l: len(l) - len(l.lstrip(' '))
real = lambda l: l.strip() and not l.lstrip().startswith('#')
def block_end(i):
    return next((j for j in range(i + 1, len(L)) if real(L[j]) and ind(L[j]) <= ind(L[i])), len(L))
svc = next((i for i, l in enumerate(L) if l.rstrip() == 'services:'), None)
if svc is None:
    while L and not L[-1].strip(): L.pop()
    L += ['services:', '  worker:', '    environment:']; svc = len(L) - 3
end = block_end(svc)
kids = [j for j in range(svc + 1, end) if real(L[j])]
kid_ind = ind(L[kids[0]]) if kids else 2
w = next((j for j in kids if ind(L[j]) == kid_ind and L[j].strip() == 'worker:'), None)
if w is None:
    L[svc + 1:svc + 1] = [' ' * kid_ind + 'worker:', ' ' * (kid_ind + 2) + 'environment:']; w = svc + 1
wend = block_end(w)
wkids = [j for j in range(w + 1, wend) if real(L[j])]
f_ind = ind(L[wkids[0]]) if wkids else kid_ind + 2
e = next((j for j in wkids if ind(L[j]) == f_ind and re.match(r'^\s*environment\s*:', L[j])), None)
if e is not None and L[e].split(':', 1)[1].strip():
    sys.exit('services.worker.environment in the override is inline; write it as a block map')
if e is None:
    L.insert(w + 1, ' ' * f_ind + 'environment:'); e = w + 1
eend = block_end(e)
items = [j for j in range(e + 1, eend) if real(L[j])]
if items and L[items[0]].lstrip().startswith('-'):
    sys.exit('services.worker.environment in the override is a list; write it as a map')
i_ind = ind(L[items[0]]) if items else f_ind + 2
for k, v in want.items():
    pat = re.compile(r'^\s*"?' + re.escape(k) + r'"?\s*:')
    hit = [j for j in items if ind(L[j]) == i_ind and pat.match(L[j])]
    line = ' ' * i_ind + f'{k}: "{v}"'
    if hit:
        for j in hit: L[j] = line
        print(f'  {k}: set to "{v}"')
    else:
        L.insert(e + 1, line); items = [j + 1 if j > e else j for j in items] + [e + 1]
        print(f'  {k}: added "{v}"')
open(path, 'w').write('\n'.join(L))
PY
)

MODE=${1:-}; shift || true
if [ "$MODE" = --print-mode ]; then mode_profile "${1:-}" || { echo "unknown mode"; exit 2; }; exit 0; fi
DIR=/opt/flop-miner; GSTATE=""; G=flop-escrow-gate; GATE_ONLY=0; PROJECT=""; FILES=""; ENVF=miner.env
while [ $# -gt 0 ]; do
  case "$1" in
    --dir) DIR=${2:-}; shift 2 ;;
    --gate-state) GSTATE=${2:-}; shift 2 ;;
    --gate) G=${2:-}; shift 2 ;;
    --gate-only) GATE_ONLY=1; shift ;;
    --project) PROJECT=${2:-}; shift 2 ;;
    --files) FILES=${2:-}; shift 2 ;;
    --env-file) ENVF=${2:-}; shift 2 ;;
    *) echo "unknown option $1"; exit 2 ;;
  esac
done
WKEYS="SESSION_OFFER_MIN_ESCROW_FLOP SESSION_OFFER_BASE_MINER_FEES_FLOP SESSION_OFFER_FEE_COVERAGE_MULTIPLE MINER_MAX_CONCURRENT_SESSIONS"
TS=$(date -u +%Y%m%dT%H%M%SZ)
log(){ echo "[$(date -u +%T)] $*"; }
num(){ [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]]; }
ge(){ python3 -I -c 'import sys; sys.exit(0 if float(sys.argv[1]) >= float(sys.argv[2]) else 1)' "$1" "$2"; }

mode_profile "$MODE" >/dev/null 2>&1 || { echo "usage: $0 aggressive|cautious|profit|greedy --gate-state S [--gate NAME] [--dir D] [--project P --files F] [--gate-only]"; exit 2; }
declare -A V
while IFS= read -r line; do
  [[ "$line" =~ ^([A-Z_]+)=([0-9.]*)$ ]] || { echo "bad profile line: $line"; exit 2; }
  V[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}
done < <(mode_profile "$MODE")
if [ -z "$GSTATE" ]; then
  ge 0 "${V[GATE_SUBSIDY_FLOP]}" || { echo "mode $MODE loses fees on cheap sessions; it needs the escrow gate: add --gate-state"; exit 2; }
  [ "$GATE_ONLY" = 0 ] || { echo "--gate-only needs --gate-state"; exit 2; }
else
  [ -d "$GSTATE" ] && [ ! -L "$GSTATE" ] || { echo "--gate-state $GSTATE is not a directory"; exit 2; }
fi

# ---- gate state directory: every write runs as the directory's owner, never as root -----------------
OWN_U=""; OWN_G=""
[ -n "$GSTATE" ] && { OWN_U=$(stat -c %u "$GSTATE"); OWN_G=$(stat -c %g "$GSTATE"); }
as_owner(){ if [ "$(id -u)" = 0 ] && [ "$OWN_U" != 0 ]; then setpriv --reuid="$OWN_U" --regid="$OWN_G" --clear-groups -- "$@"; else "$@"; fi; }
PRICE=${GSTATE:+$GSTATE/price-mode.json}; DRAIN=${GSTATE:+$GSTATE/sessions.json.drain}
price_json(){ printf '{"name":"%s","subsidy":%s,"subsidyMinFree":%s,"staticFloor":%s}\n' "$1" "$2" "$3" "$4"; }
new_price(){ price_json "$MODE" "${V[GATE_SUBSIDY_FLOP]}" "${V[GATE_SUBSIDY_MIN_FREE]}" "${V[GATE_STATIC_OFFER_FLOOR]}"; }
put_file(){ # name < content : atomic write in the state dir as its owner
  as_owner sh -c 't=$(mktemp "$1/.tmp.XXXXXX") && cat > "$t" && chmod 644 "$t" && mv -f "$t" "$1/$2"' sh "$GSTATE" "$1"
}
read_subsidy(){ # current gate subsidy: price file, else the gate container's env, else 0
  local v=""
  [ -n "$PRICE" ] && v=$(as_owner python3 -I -c 'import json,sys
try: print(json.load(open(sys.argv[1]))["subsidy"])
except Exception: pass' "$PRICE" 2>/dev/null || true)
  [ -n "$v" ] || v=$(docker inspect "$G" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null | sed -n 's/^GATE_SUBSIDY_FLOP=//p' | head -1)
  if num "${v:-0}"; then echo "${v:-0}"; else echo 0; fi
}
gate_supports_price_file(){
  docker logs --since 6m "$G" 2>&1 | grep -q '"priceMode"' || docker logs "$G" 2>&1 | grep '"listening"' | tail -1 | grep -q '"priceFile"'
}
cancel_pending(){
  [ -n "$GSTATE" ] || return 0
  local u
  for u in $(systemctl list-units --type=timer --all --plain --no-legend 'flop-gate-price-*' 2>/dev/null | awk '{print $1}'); do
    if systemctl stop "$u" 2>/dev/null; then log "cancelled pending gate switch $u"; else log "WARNING: could not stop $u"; fi
  done
  as_owner rm -f "$GSTATE/price-mode.json.next"
}
switch_gate(){ # writes the new price file and waits until the gate logs it
  [ -n "$GSTATE" ] || return 0
  new_price | put_file price-mode.json || { log "could not write $PRICE"; return 1; }
  log "gate price file: $(new_price)"
  local i; for i in $(seq 1 12); do
    docker logs --since 3m "$G" 2>&1 | grep -q "\"ev\":\"price_mode\",\"name\":\"$MODE\"" && { log "gate applied mode $MODE"; return 0; }
    sleep 5
  done
  log "the gate has not logged mode $MODE within 60 s (it re-reads the file on its next decision or 5-minute status line); check: docker logs $G | grep price_mode"
}

if [ -n "$GSTATE" ]; then
  docker inspect "$G" >/dev/null 2>&1 || { echo "gate container $G not found (use --gate)"; exit 2; }
  gate_supports_price_file || { echo "gate $G has no price-file support; update its gate.mjs (flop/escrow-gate) and restart it once"; exit 2; }
fi
if [ "$GATE_ONLY" = 1 ]; then cancel_pending; switch_gate; exit $?; fi

# ---- worker --------------------------------------------------------------------------------------------
[ "$(id -u)" -eq 0 ] || { echo "run with sudo"; exit 1; }
cd "$DIR"
if [ -n "$FILES" ]; then
  [ -n "$PROJECT" ] || { echo "--files needs --project (the existing Compose project name)"; exit 2; }
  C=(docker compose -p "$PROJECT" --project-directory "$DIR" --env-file "$DIR/$ENVF"); for f in $FILES; do C+=(-f "$DIR/$f"); done
else
  [ -x "$DIR/compose.sh" ] || { echo "$DIR/compose.sh not found (made by install.sh); or pass --project and --files"; exit 2; }
  C=("$DIR/compose.sh"); FILES=$(grep -o -- '-f [^ "]*' "$DIR/compose.sh" | awk '{print $2}' | tr '\n' ' ')
fi
OVR=$(echo $FILES | awk '{print $NF}'); [ -f "$OVR" ] || { echo "override $DIR/$OVR not found"; exit 2; }
case "$(basename "$OVR")" in docker-compose.miner.yml|docker-compose.backend.yml|docker-compose.tls.yml)
  echo "the last compose file is $OVR, a FLOP pack file; list your own override (e.g. docker-compose.local.yml) last"; exit 2 ;; esac
[ "$(basename "$OVR")" != docker-compose.worker-patch.yml ] || { echo "the last compose file is the worker patch file; list your own override after it"; exit 2; }
exec 9>"$DIR/.miner-maintenance.lock"; flock -n 9 || { echo "another miner-mode.sh or worker-patch apply.sh run is active"; exit 2; }
W=$("${C[@]}" ps -q worker); [ -n "$W" ] || { echo "the worker is not running"; exit 2; }
GI=$("${C[@]}" ps -a -q gpu-inventory 2>/dev/null || true)
gi_state(){ if [ -n "$GI" ]; then docker inspect "$GI" --format '{{.State.FinishedAt}}'; else echo none; fi; }
hashes(){ "${C[@]}" config --hash '*' 2>/dev/null | grep -v -E '^worker ' | sort; }

DRAINED=0; EDITED=0; GATE_SWITCHED=0; OLD_PRICE=""; RECREATING=0
undrain(){ if [ "$DRAINED" = 1 ]; then as_owner rm -f "$DRAIN"; log "drain switch removed"; fi; DRAINED=0; return 0; }
on_exit(){
  local rc=$? msg=""
  trap '' PIPE; set +e   # a closed log pipe (Ctrl-C through tee) must not stop the restore
  if [ "$EDITED" = 1 ]; then
    cp -p "$OVR.bak-pre-mode-$TS" "$OVR"; msg="override restored ($OVR)"
    if [ "$GATE_SWITCHED" = 1 ]; then
      if [ -n "$OLD_PRICE" ]; then printf '%s\n' "$OLD_PRICE" | put_file price-mode.json; else as_owner rm -f "$PRICE"; fi
      msg="$msg; gate price file restored"
    fi
    if [ "$RECREATING" = 1 ]; then "${C[@]}" up -d --no-deps --pull never worker >/dev/null 2>&1; msg="$msg; worker recreated with the old settings"
    else msg="$msg; worker untouched"; fi
  fi
  [ "$DRAINED" = 1 ] && as_owner rm -f "$DRAIN" && msg="${msg:+$msg; }drain switch removed"; DRAINED=0
  [ -n "$msg" ] && log "$msg"
  exit $rc
}
trap on_exit EXIT; trap 'exit 130' INT TERM HUP

fence_clear(){
  docker exec "$W" node -e 'fetch("http://127.0.0.1:"+(process.env.SESSION_PORT||8645)+"/internal/signer-fence",{headers:{authorization:"Bearer "+process.env.SESSION_AUTH_TOKEN},signal:AbortSignal.timeout(15000)}).then(r=>r.json()).then(j=>console.log(j.fenced===false&&j.fencePresent===false?"clear":"FENCED")).catch(()=>console.log("unknown"))' 2>/dev/null || echo unknown
}
quiet_window(){
  log "waiting: signer not fenced and 90 s without session activity"
  local i f n
  for i in $(seq 1 220); do
    if [ "$i" -eq 41 ] && [ "$DRAINED" = 0 ]; then
      [ -n "$DRAIN" ] || { log "no quiet window in 10 min and no gate for the drain switch"; return 1; }
      [ -e "$DRAIN" ] && { log "a drain file already exists (someone else's maintenance?): stopping"; return 1; }
      : | put_file sessions.json.drain || { log "could not create the drain file"; return 1; }
      DRAINED=1; log "no quiet window in 10 min: gate drain switch on"
    fi
    f=$(fence_clear); n=$(docker logs --since 90s "$W" 2>&1 | grep -c -E 'session_phase|\[session\] (open|ack)' || true)
    [ "$f" = clear ] && [ "$n" -eq 0 ] && { log "safe window"; return 0; }
    sleep 15
  done
  log "no safe window (fence=$f, events=$n)"; return 1
}

log "== mode $MODE in $DIR (override $OVR)"
cancel_pending
OLD_SUB=$(read_subsidy); LOWER=0; ge "${V[GATE_SUBSIDY_FLOP]}" "$OLD_SUB" && LOWER=1
if [ -n "$PRICE" ] && [ -f "$PRICE" ]; then OLD_PRICE=$(as_owner cat "$PRICE" 2>/dev/null | head -c 400 || true); fi
log "gate subsidy now $OLD_SUB -> ${V[GATE_SUBSIDY_FLOP]} ($([ $LOWER = 1 ] && echo 'lowering prices: gate first' || echo 'raising prices: worker first'))"
log "worker now: $(docker inspect "$W" --format '{{range .Config.Env}}{{println .}}{{end}}' | grep -E "^($(echo $WKEYS | tr ' ' '|'))=" | tr '\n' ' ')"
GI0=$(gi_state); H0=$(hashes)

cp -p "$OVR" "$OVR.bak-pre-mode-$TS"; EDITED=1
J="{"; for k in $WKEYS; do J+="\"$k\":\"${V[$k]}\","; done; J="${J%,}}"
python3 -I -c "$OVERRIDE_EDITOR" "$OVR" "$J" || { log "could not edit $OVR"; exit 1; }
CFG=$("${C[@]}" config --format json 2>/dev/null) || { log "compose config failed"; exit 1; }
for k in $WKEYS; do
  got=$(printf '%s' "$CFG" | python3 -I -c 'import sys,json; e=json.load(sys.stdin)["services"]["worker"].get("environment",{}); print(e.get(sys.argv[1]) or "")' "$k")
  [ "$got" = "${V[$k]}" ] || { log "compose would give the worker $k='$got', want '${V[$k]}' (is $OVR the last file?)"; exit 1; }
done
[ "$(hashes)" = "$H0" ] || { log "a service other than the worker would change; stopping"; exit 1; }
# a worker patch (flop/worker-patch) mounts its bundle over the stock one: never drop it by a short file list
PM=$(docker inspect "$W" --format '{{range .Mounts}}{{if eq .Destination "/repo/sdk/miner-worker/miner-worker.mjs"}}{{.Source}}{{end}}{{end}}')
if [ -n "$PM" ]; then
  got=$(printf '%s' "$CFG" | python3 -I -c 'import sys,json; w=json.load(sys.stdin)["services"]["worker"]; print(" ".join(v.get("source","") for v in (w.get("volumes") or []) if v.get("target")=="/repo/sdk/miner-worker/miner-worker.mjs"))')
  [ "$got" = "$PM" ] || { log "the worker runs a patched bundle ($PM) that these compose files would drop; add docker-compose.worker-patch.yml to --files (before your override)"; exit 1; }
fi
log "compose config OK, only the worker changes"

quiet_window || exit 1
if [ "$LOWER" = 1 ] && [ -n "$GSTATE" ]; then GATE_SWITCHED=1; switch_gate || exit 1; fi
RECREATING=1
"${C[@]}" up -d --no-deps --pull never worker || { log "worker recreate failed"; exit 1; }
EDITED=0; RECREATING=0   # from here the new mode stands; no automatic restore
W=$("${C[@]}" ps -q worker)
for i in $(seq 1 12); do [ "$(fence_clear)" = clear ] && break; sleep 10; done
undrain
docker inspect "$W" --format '{{range .Config.Env}}{{println .}}{{end}}' | grep -E "^($(echo $WKEYS | tr ' ' '|'))="
GI1=$(gi_state)
if [ "$GI0" = "$GI1" ]; then log "gpu-inventory did not run again: OK"; else log "WARNING: gpu-inventory ran again ($GI0 -> $GI1); check the GPU declaration now"; fi
log "watching the worker log for 3 min..."
sleep 180
docker logs --since 4m "$W" 2>&1 | grep -E 'capacity rate|declareGpuInventory|Error|fence' | cut -c1-220 | tail -8 || true
if [ "$LOWER" = 1 ]; then log "done: mode $MODE (worker${GSTATE:+ + gate})"
elif [ -n "$GSTATE" ]; then
  d=$(docker inspect "$W" --format '{{range .Config.Env}}{{println .}}{{end}}' | sed -n 's/^SESSION_OFFER_MAX_DURATION_SECONDS=//p'); num "${d:-x}" || d=1200
  delay=$(( ${d%.*} + 300 ))
  new_price | put_file price-mode.json.next
  if systemd-run --quiet --unit "flop-gate-price-$TS" --uid="$OWN_U" --gid="$OWN_G" --on-active="$delay" /bin/mv -f "$PRICE.next" "$PRICE"; then
    log "done: worker in mode $MODE; the gate follows in $delay s (systemd timer flop-gate-price-$TS)"
  else log "done: worker in mode $MODE. After $delay s run: bash $0 $MODE --gate-only --gate-state $GSTATE"; fi
else log "done: worker in mode $MODE (no gate)"; fi
log "rollback: run this script with the previous mode (override backup: $DIR/$OVR.bak-pre-mode-$TS)"
