#!/usr/bin/env bash
# POSTHUMAN worker patch for FLOP miner-worker v0.1.865: install, reconfigure, remove, status.
#
#   sudo bash apply.sh install [options]   build the patch, mount it into the worker, recreate only the worker
#   sudo bash apply.sh remove  [options]   back to the stock bundle (after the worker ran with --batch off, see README)
#        bash apply.sh status  [options]   what the worker runs now (read-only)
#
# Where the miner is (default: a miner-kit install in /opt/flop-miner with its compose.sh):
#   --dir D                  miner directory
#   --project P --files F    not a kit install: Compose project name and the file list, your override last
#   --env-file E             env file inside D (default miner.env; only with --files)
#   --gate-state S           escrow gate state directory: its drain switch is used if no quiet moment comes in 10 min
# Patch settings (install; rerun install to change them):
#   --batch on|off           session evidence registrations as utility.forceBatch (default on)
#   --batch-max N            items per batch, 2..64 (default 24)
#   --tip on|off             tip on every tx of the signer lane (default on)
#                            price = median tip on registrations in the last 8 blocks, scaled to the size of the tx
#   --tip-max F              highest price per registration in FLOP (default 0.5)
#   --tip-hourly F           tip budget per hour in FLOP (default 60); starts from zero when the worker restarts
#   --tip-cap F              tip cap per tx in FLOP, batches included (default 12 = 24 items at the highest price)
#   --turns stock|leaders    leaders = offers with SESSION_OFFER_MAX_TURNS at SESSION_OFFER_MIN_ESCROW_FLOP, the miner
#                            pays the fees above the escrow (default stock; read README "Leaders offer" first)
#   --turns-fee-max F        leaders only: stock offers while the miner paid more than F FLOP fees in the last hour (100)
#   --turns-min-free F       leaders only: stock offers while free balance is below F FLOP (default 30000)
#   --force                  remove: skip the 6-hour wait on --batch off
#
# Safety: the worker must run the digest-pinned v0.1.865 image; the built bundle must match PATCH_SHA below; only the
# worker is recreated (every other service's config hash must stay the same, gpu-inventory never runs again); it waits
# for an unfenced signer and 90 s without session activity; if anything fails it restores the files and the worker.
# It never signs, never touches keys, miner.env, volumes or the fence file, and prints no secret.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
IMG='ghcr.io/flop-labs/flop-core/miner-worker:v0.1.865@sha256:6b0cacff793ea5d20e68031abad2313da648715be8e122477375004a5d81891c'
VERSION=0.1.865
PATCH_SHA=add80f9345771b7bc70570ec7d51a2cb07e097c56e30adb4950f6b877caaf537
NAME=miner-worker-0865-posthuman-${PATCH_SHA:0:12}.mjs   # sha in the name: an older bundle stays for rollback
TARGET=/repo/sdk/miner-worker/miner-worker.mjs
PFILE=docker-compose.worker-patch.yml
BOOT_S=${BOOT_S:-600}

ACTION=${1:-}; [ $# -gt 0 ] && shift
DIR=/opt/flop-miner; PROJECT=""; FILES=""; ENVF=miner.env; GSTATE=""; FORCE=0
BATCH=on; BATCH_MAX=24; TIP=on; TIP_MAX=0.5; TIP_HOURLY=60; TIP_CAP=12; TURNS=stock; TURNS_FEE_MAX=100; TURNS_MIN_FREE=30000
while [ $# -gt 0 ]; do
  case "$1" in
    --dir) DIR=${2:-}; shift 2 ;;
    --project) PROJECT=${2:-}; shift 2 ;;
    --files) FILES=${2:-}; shift 2 ;;
    --env-file) ENVF=${2:-}; shift 2 ;;
    --gate-state) GSTATE=${2:-}; shift 2 ;;
    --batch) BATCH=${2:-}; shift 2 ;;
    --batch-max) BATCH_MAX=${2:-}; shift 2 ;;
    --tip) TIP=${2:-}; shift 2 ;;
    --tip-max) TIP_MAX=${2:-}; shift 2 ;;
    --tip-hourly) TIP_HOURLY=${2:-}; shift 2 ;;
    --tip-cap) TIP_CAP=${2:-}; shift 2 ;;
    --turns) TURNS=${2:-}; shift 2 ;;
    --turns-fee-max) TURNS_FEE_MAX=${2:-}; shift 2 ;;
    --turns-min-free) TURNS_MIN_FREE=${2:-}; shift 2 ;;
    --force) FORCE=1; shift ;;
    *) echo "unknown option $1"; exit 2 ;;
  esac
done
case "$ACTION" in install|remove|status) ;; *) sed -n '2,6p' "$0"; exit 2 ;; esac
num(){ [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]]; }
case "$BATCH" in on|off) ;; *) echo "--batch on|off"; exit 2 ;; esac
case "$TIP" in on|off) ;; *) echo "--tip on|off"; exit 2 ;; esac
case "$TURNS" in stock|leaders) ;; *) echo "--turns stock|leaders"; exit 2 ;; esac
[[ "$BATCH_MAX" =~ ^[0-9]+$ ]] && [ "$BATCH_MAX" -ge 2 ] && [ "$BATCH_MAX" -le 64 ] || { echo "--batch-max 2..64"; exit 2; }
for v in "$TIP_MAX" "$TIP_HOURLY" "$TIP_CAP" "$TURNS_FEE_MAX" "$TURNS_MIN_FREE"; do num "$v" || { echo "numbers only: $v"; exit 2; }; done
if [ "$ACTION $TIP" = "install on" ]; then awk -v c="$TIP_CAP" -v h="$TIP_HOURLY" -v m="$TIP_MAX" -v b="$BATCH_MAX" 'BEGIN{
  if(c>h) print "note: --tip-cap is above --tip-hourly: a transaction that needs more than the hourly budget is signed with tip 0"
  if(c<m*b) print "note: --tip-cap is below --tip-max x --batch-max: full batches bid under the market when the price is high"}'; fi
[[ "$BOOT_S" =~ ^[0-9]+$ ]] || { echo "BOOT_S: seconds"; exit 2; }
DIR=$(realpath -e "$DIR" 2>/dev/null) || { echo "--dir does not exist"; exit 2; }
if [ -n "$GSTATE" ]; then { [ -d "$GSTATE" ] && [ ! -L "$GSTATE" ]; } || { echo "--gate-state is not a directory"; exit 2; }; GSTATE=$(realpath -e "$GSTATE"); fi

TS=$(date -u +%Y%m%dT%H%M%SZ)
log(){ echo "[$(date -u +%T)] $*"; }
cd "$DIR"

# ---- Compose command and files ----------------------------------------------------------------------------------
KIT=0
if [ -n "$FILES" ]; then
  [ -n "$PROJECT" ] || { echo "--files needs --project (the existing Compose project name)"; exit 2; }
  FILES=$(echo $FILES | tr ' ' '\n' | grep -vx "$PFILE" | tr '\n' ' ' || true)
else
  [ -f "$DIR/compose.sh" ] || { echo "$DIR/compose.sh not found (made by the miner kit); or pass --project and --files"; exit 2; }
  [ -r "$DIR/compose.sh" ] || { echo "cannot read $DIR/compose.sh: run with sudo"; exit 2; }
  KIT=1; FILES=$(grep -o -- '-f [^ "]*' "$DIR/compose.sh" | awk '{print $2}' | grep -vx "$PFILE" | tr '\n' ' ' || true)
fi
FILES=$(echo $FILES)   # one space between names, none at the ends
OVR=$(echo $FILES | awk '{print $NF}')
case "$(basename "${OVR:-x}")" in docker-compose.miner.yml|docker-compose.backend.yml|docker-compose.tls.yml|x)
  echo "the last compose file is ${OVR:-none}, a FLOP pack file; list your own override (e.g. docker-compose.local.yml) last"; exit 2 ;; esac
with_patch(){ echo $FILES | awk -v p="$PFILE" '{for(i=1;i<NF;i++) printf "%s ", $i; printf "%s %s", p, $NF}'; }
compose_cmd(){ # $1 = file list, $2 = array name. Kit installs always go through compose.sh (it holds the list).
  local -n _c=$2
  if [ "$KIT" = 1 ]; then _c=("$DIR/compose.sh"); return; fi
  _c=(env -u FLOP_RPC docker compose -p "$PROJECT" --project-directory "$DIR" --env-file "$DIR/$ENVF")
  local f; for f in $1; do _c+=(-f "$DIR/$f"); done
}
compose_cmd "$FILES" C0
W=$("${C0[@]}" ps -q worker 2>/dev/null || true); [ -n "$W" ] || { echo "the worker of this project is not running"; exit 2; }
mount_src(){ docker inspect "$1" --format '{{range .Mounts}}{{if eq .Destination "'"$TARGET"'"}}{{.Source}} {{.RW}}{{end}}{{end}}'; }
if [ "$KIT" = 1 ]; then grep -q -- "-f $PFILE" "$DIR/compose.sh" && NOW_FILES=$(with_patch) || NOW_FILES=$FILES
elif [ -n "$(mount_src "$W")" ] && [ -e "$DIR/$PFILE" ]; then NOW_FILES=$(with_patch); compose_cmd "$NOW_FILES" C0
else NOW_FILES=$FILES; fi
wenv(){ docker inspect "$1" --format '{{range .Config.Env}}{{println .}}{{end}}' | sed -n "s/^$2=//p"; }
api(){ docker exec "$1" node --input-type=module -e '
const H={authorization:"Bearer "+process.env.SESSION_AUTH_TOKEN},b="http://127.0.0.1:"+(process.env.SESSION_PORT||8645);
try{if(process.argv[1]==="info"){const j=await (await fetch(b+"/session/info",{headers:H,signal:AbortSignal.timeout(20000)})).json();
console.log("ready="+(j.is_ready===true)+" version="+(j.image?.version??"?")+" calibration="+(j.calibration?.state??"?"))}
else{const j=await (await fetch(b+"/internal/signer-fence",{headers:H,signal:AbortSignal.timeout(15000)})).json();
console.log(j.fenced===false&&j.fencePresent===false?"clear":"FENCED")}}catch{console.log("unknown")}' "$2" 2>/dev/null || echo unknown; }

if [ "$ACTION" = status ]; then
  m=$(mount_src "$W"); log "worker $(api "$W" info); signer $(api "$W" fence)"
  if [ -n "$m" ]; then
    log "patched bundle: $m; sha256 $(docker exec "$W" sha256sum "$TARGET" 2>/dev/null | awk '{print $1}') (this kit: $PATCH_SHA)"
    for k in FLOP_REG_BATCH FLOP_REG_BATCH_MAX FLOP_TX_TIP_MODE FLOP_TX_TIP_UNIT_MAX_FLOP FLOP_TX_TIP_HOURLY_MAX_FLOP FLOP_TX_TIP_CAP_FLOP FLOP_TURNS_MODE; do
      echo "  $k=$(wenv "$W" $k)"; done
  else log "stock bundle (no patch mount)"; fi
  exit 0
fi

# ---- install / remove ----------------------------------------------------------------------------------------------
[ -w "$DIR" ] || { echo "cannot write $DIR: run with sudo"; exit 2; }
exec 9>"$DIR/.miner-maintenance.lock"; flock -n 9 || { echo "another apply.sh or miner-mode.sh run is active"; exit 2; }
mkdir -p "$DIR/worker-patch"; LOG="$DIR/worker-patch/apply-$ACTION-$TS.log"
exec > >(trap '' INT TERM HUP; exec tee -i -a "$LOG") 2>&1
log "== $ACTION in $DIR (files: $NOW_FILES)"
IMG_ID=$(docker image inspect "$IMG" --format '{{.Id}}' 2>/dev/null || true)
[ -n "$IMG_ID" ] && [ "$(docker inspect "$W" --format '{{.Image}}')" = "$IMG_ID" ] \
  || { log "the worker does not run $IMG; this patch is only for $VERSION. Nothing changed"; exit 2; }
[ "$("${C0[@]}" config --hash worker 2>/dev/null | awk '{print $2}')" = "$(docker inspect -f '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$W")" ] \
  || { log "the running worker does not match the current compose files ($NOW_FILES); fix that first. Nothing changed"; exit 2; }
GI=$("${C0[@]}" ps -a -q gpu-inventory 2>/dev/null || true)
gi_state(){ if [ -n "$GI" ]; then docker inspect "$GI" --format '{{.State.FinishedAt}}'; else echo none; fi; }
hashes(){ "${C0[@]}" config --hash '*' 2>/dev/null | grep -v -E '^worker ' | sort || true; }
H0=$(hashes); GI0=$(gi_state)
[ -n "$H0" ] || { log "compose lists no service besides the worker (or config --hash failed); stopping"; exit 2; }

OLDM=$(mount_src "$W")
if [ "$ACTION" = remove ]; then
  [ -n "$OLDM" ] || { log "the worker runs the stock bundle already. Nothing changed"; exit 0; }
  if [ "$(wenv "$W" FLOP_REG_BATCH)" != off ]; then
    log "batching is on. First: apply.sh install --batch off (same other options), let it run 6 h so no batch attempt is"
    log "pending (the stock worker cannot retry a turn whose last attempt was a batch), then remove. Nothing changed"; exit 2; fi
  up=$(( $(date +%s) - $(date -d "$(docker inspect -f '{{.State.StartedAt}}' "$W")" +%s) ))
  [ "$FORCE" = 1 ] || [ "$up" -ge 21600 ] || { log "the worker runs with --batch off for only $((up/60)) min; remove needs 6 h (or --force). Nothing changed"; exit 2; }
  NEW_FILES=$FILES
else
  log "building the patch (build.sh)"
  B=$(mktemp -d "$DIR/worker-patch/.build-XXXXXX"); trap 'rm -f "$B"/*.mjs "$B"/build.log; rmdir "$B" 2>/dev/null' EXIT
  bash "$HERE/build.sh" "$B" > "$B/build.log" 2>&1 || { tail -5 "$B/build.log"; log "build.sh failed. Nothing changed"; exit 1; }
  BUILT="$B/miner-worker-0865-posthuman.mjs"
  echo "$PATCH_SHA  $BUILT" | sha256sum -c --quiet - || { log "the build is not $PATCH_SHA (hooks or build.sh changed?). Nothing changed"; exit 1; }
  if ! echo "$PATCH_SHA  $DIR/worker-patch/$NAME" | sha256sum -c --quiet - 2>/dev/null; then
    install -m 0644 "$BUILT" "$DIR/worker-patch/.$NAME.new" && mv -f "$DIR/worker-patch/.$NAME.new" "$DIR/worker-patch/$NAME"
    log "installed $DIR/worker-patch/$NAME"; fi
  rm -f "$B"/*.mjs "$B"/build.log; rmdir "$B"; trap - EXIT
  # nothing to do if the running worker already has this bundle and these settings
  same=1
  [ "$(mount_src "$W")" = "$DIR/worker-patch/$NAME false" ] || same=0
  [ "$same" = 0 ] || [ "$(docker exec "$W" sha256sum "$TARGET" 2>/dev/null | awk '{print $1}')" = "$PATCH_SHA" ] || same=0
  for kv in FLOP_REG_BATCH=$BATCH FLOP_REG_BATCH_MAX=$BATCH_MAX FLOP_TX_TIP_MODE=$TIP FLOP_TX_TIP_UNIT_MAX_FLOP=$TIP_MAX FLOP_TX_TIP_HOURLY_MAX_FLOP=$TIP_HOURLY \
            FLOP_TX_TIP_CAP_FLOP=$TIP_CAP FLOP_TURNS_MODE=$TURNS FLOP_TURNS_HOURLY_FEE_MAX_FLOP=$TURNS_FEE_MAX FLOP_TURNS_MIN_FREE_FLOP=$TURNS_MIN_FREE; do
    [ "$same" = 0 ] || [ "$(wenv "$W" "${kv%%=*}")" = "${kv#*=}" ] || same=0; done
  [ "$same" = 0 ] || { log "the worker already runs this patch with these settings. Nothing to do"; exit 0; }
  NEW_FILES=$(with_patch)
fi

patch_yaml(){ cat <<EOF
# Written by flop/worker-patch apply.sh ($TS). Remove it with: sudo bash apply.sh remove
# Mounts the POSTHUMAN worker patch (sha256 $PATCH_SHA) over the stock bundle of miner-worker $VERSION.
services:
  worker:
    volumes:
      - type: bind
        source: $DIR/worker-patch/$NAME
        target: $TARGET
        read_only: true
    environment:
      FLOP_REG_BATCH: "$BATCH"
      FLOP_REG_BATCH_MAX: "$BATCH_MAX"
      FLOP_TX_TIP_MODE: "$TIP"
      FLOP_TX_TIP_UNIT_MAX_FLOP: "$TIP_MAX"
      FLOP_TX_TIP_HOURLY_MAX_FLOP: "$TIP_HOURLY"
      FLOP_TX_TIP_CAP_FLOP: "$TIP_CAP"
      FLOP_TURNS_MODE: "$TURNS"
      FLOP_TURNS_HOURLY_FEE_MAX_FLOP: "$TURNS_FEE_MAX"
      FLOP_TURNS_MIN_FREE_FLOP: "$TURNS_MIN_FREE"
EOF
}
check_cfg(){ python3 -I -c '
import json, sys
action, src, tgt, want = sys.argv[1], sys.argv[2], sys.argv[3], json.loads(sys.argv[4])
w = json.load(sys.stdin)["services"]["worker"]; env = w.get("environment") or {}
m = [v for v in (w.get("volumes") or []) if v.get("target") == tgt]
bad = []
if action == "install":
    if len(m) != 1 or m[0].get("source") != src or m[0].get("read_only") is not True: bad.append("patch mount missing or not read-only")
    for k, v in want.items():
        if str(env.get(k)) != v: bad.append("%s=%r (want %r; does your override set it?)" % (k, env.get(k), v))
    if want.get("FLOP_TURNS_MODE") == "leaders":
        for k in ("SESSION_OFFER_MIN_ESCROW_FLOP", "SESSION_OFFER_MAX_TURNS"):
            if not env.get(k): bad.append("--turns leaders needs %s in the worker environment" % k)
else:
    if m: bad.append("a bundle mount is still there")
print("; ".join(bad) if bad else "ok"); sys.exit(1 if bad else 0)' "$ACTION" "$DIR/worker-patch/$NAME" "$TARGET" \
  "{\"FLOP_REG_BATCH\":\"$BATCH\",\"FLOP_REG_BATCH_MAX\":\"$BATCH_MAX\",\"FLOP_TX_TIP_MODE\":\"$TIP\",\"FLOP_TX_TIP_UNIT_MAX_FLOP\":\"$TIP_MAX\",\"FLOP_TX_TIP_HOURLY_MAX_FLOP\":\"$TIP_HOURLY\",\"FLOP_TX_TIP_CAP_FLOP\":\"$TIP_CAP\",\"FLOP_TURNS_MODE\":\"$TURNS\",\"FLOP_TURNS_HOURLY_FEE_MAX_FLOP\":\"$TURNS_FEE_MAX\",\"FLOP_TURNS_MIN_FREE_FLOP\":\"$TURNS_MIN_FREE\"}" \ | sed 's/^/[render] /'; return "${PIPESTATUS[0]}"; }

# ---- stage the files; restore them on any failure ---------------------------------------------------------------
STAGED=0; RECREATING=0; DRAINED=0; DONE=0
DRAIN=${GSTATE:+$GSTATE/sessions.json.drain}
OWN_U=""; OWN_G=""; [ -n "$GSTATE" ] && { OWN_U=$(stat -c %u "$GSTATE"); OWN_G=$(stat -c %g "$GSTATE"); }
as_owner(){ if [ "$(id -u)" = 0 ] && [ "${OWN_U:-0}" != 0 ]; then setpriv --reuid="$OWN_U" --regid="$OWN_G" --clear-groups -- "$@"; else "$@"; fi; }
backup(){ if [ -e "$1" ]; then cp -p "$1" "$1.bak-$TS"; else : > "$1.absent-$TS"; fi; }
restore(){ if [ -e "$1.bak-$TS" ]; then cp -p "$1.bak-$TS" "$1"; elif [ -e "$1.absent-$TS" ]; then rm -f "$1" "$1.absent-$TS"; fi; }
on_exit(){ local rc=$? msg=""; trap '' PIPE INT TERM HUP; set +e
  if [ "$DONE" = 0 ] && [ "$STAGED" = 1 ] && [ "$RECREATING" = 1 ] && [ "$ACTION" = install ] && [ -z "$OLDM" ]; then
    # stock -> patch failed late: if the new worker already sent a batch, the stock worker could not retry those turns
    local nw; nw=$("${C1[@]}" ps -a -q worker 2>/dev/null)
    if [ -n "$nw" ] && docker logs --since "$START" "$nw" 2>&1 | grep -q '\[regbatch\] sending forceBatch'; then
      STAGED=0; msg="KEPT the patched worker and its files: it already sent batches, which the stock worker cannot retry."
      msg="$msg Check it (bash apply.sh status); to go back: install --batch off, wait 6 h, then remove"; fi
  fi
  if [ "$DONE" = 0 ] && [ "$STAGED" = 1 ]; then
    restore "$DIR/$PFILE"; [ "$KIT" = 1 ] && restore "$DIR/compose.sh"; msg="files restored"
    if [ "$RECREATING" = 1 ]; then compose_cmd "$NOW_FILES" CR; "${CR[@]}" up -d --no-deps --pull never --force-recreate worker >/dev/null 2>&1 \
      && msg="$msg; worker recreated as before" || msg="$msg; COULD NOT recreate the worker: ${CR[*]} up -d --no-deps worker"; fi
  fi
  if [ "$DRAINED" = 1 ]; then as_owner rm -f "$DRAIN"; msg="${msg:+$msg; }drain switch removed"; fi
  [ -n "$msg" ] && log "$msg"; [ "$DONE" = 1 ] || log "stopped with rc=$rc"; exit $rc; }
trap on_exit EXIT; trap 'exit 130' INT TERM HUP

# ---- check the rendered config on temporary copies before waiting (nothing is changed yet) -------------------
if [ "$ACTION" = install ]; then
  T="$DIR/.$PFILE.check-$TS"; patch_yaml > "$T"
  CT=(env -u FLOP_RPC docker compose --project-directory "$DIR"); [ "$KIT" = 1 ] && CT+=(--env-file "$DIR/miner.env") || CT+=(-p "$PROJECT" --env-file "$DIR/$ENVF")
  for f in $(with_patch); do [ "$f" = "$PFILE" ] && CT+=(-f "$T") || CT+=(-f "$DIR/$f"); done
  CFG=$("${CT[@]}" config --format json 2>/dev/null) || { rm -f "$T"; log "compose config failed with the patch file"; exit 1; }
  rm -f "$T"
  printf '%s' "$CFG" | check_cfg || { log "the rendered worker config would be wrong; nothing changed"; exit 1; }
fi

# ---- quiet window ----------------------------------------------------------------------------------------------
log "waiting: signer not fenced and 90 s without session activity"
ok=0
for i in $(seq 1 220); do
  if [ "$i" -eq 41 ] && [ "$DRAINED" = 0 ]; then
    [ -n "$DRAIN" ] || { log "no quiet window in 10 min (pass --gate-state to use the escrow gate's drain switch)"; exit 1; }
    [ -e "$DRAIN" ] && { log "a drain file already exists (someone else's maintenance?): stopping"; exit 1; }
    as_owner sh -c ': > "$1"' sh "$DRAIN" || { log "could not create the drain file"; exit 1; }
    DRAINED=1; log "no quiet window in 10 min: gate drain switch on"
  fi
  f=$(api "$W" fence)
  if L=$(docker logs --since 90s "$W" 2>&1); then n=$(printf '%s\n' "$L" | grep -c -E 'session_phase|\[session\] (open|ack)' || true); else n=unknown; fi
  [ "$f" = clear ] && [ "$n" = 0 ] && { ok=1; break; }
  sleep 15
done
[ "$ok" = 1 ] || { log "no safe window (signer $f, $n session events in 90 s)"; exit 1; }
log "safe window"

# ---- stage the files (restored on any failure) and check the rendered config ----------------------------
backup "$DIR/$PFILE"; [ "$KIT" = 1 ] && backup "$DIR/compose.sh"; STAGED=1
if [ "$ACTION" = install ]; then
  patch_yaml > "$DIR/$PFILE.new"
  mv -f "$DIR/$PFILE.new" "$DIR/$PFILE"
  [ "$KIT" = 1 ] && ! grep -q -- "-f $PFILE" "$DIR/compose.sh" && sed -i "s| -f $OVR\"| -f $PFILE -f $OVR\"|; s| -f $OVR\$| -f $PFILE -f $OVR|; s| -f $OVR | -f $PFILE -f $OVR |" "$DIR/compose.sh"
else
  rm -f "$DIR/$PFILE"
  [ "$KIT" = 1 ] && sed -i "s| -f $PFILE||" "$DIR/compose.sh"
fi
if [ "$KIT" = 1 ]; then
  got=$(grep -o -- '-f [^ "]*' "$DIR/compose.sh" | awk '{print $2}' | tr '\n' ' '); got=${got% }
  [ "$got" = "$NEW_FILES" ] || { log "compose.sh file list is '$got', expected '$NEW_FILES'"; exit 1; }
fi
compose_cmd "$NEW_FILES" C1
CFG=$("${C1[@]}" config --format json 2>/dev/null) || { log "compose config failed"; exit 1; }
if ! printf '%s' "$CFG" | check_cfg; then log "the rendered worker config is wrong; nothing recreated"; exit 1; fi
C0=("${C1[@]}"); [ "$(hashes)" = "$H0" ] || { log "a service other than the worker would change; stopping"; exit 1; }
if [ "$("${C1[@]}" config --hash worker | awk '{print $2}')" = "$(docker inspect -f '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$W")" ]; then
  DONE=1; rm -f "$DIR/$PFILE.bak-$TS" "$DIR/$PFILE.absent-$TS" "$DIR/compose.sh.bak-$TS" "$DIR/compose.sh.absent-$TS"
  log "the worker already runs exactly this configuration. Nothing to do"; exit 0; fi
log "compose config OK: only the worker changes"

# ---- recreate the worker and check it --------------------------------------------------------------------------
START=$(date -u +%FT%TZ); RECREATING=1
[ "$(api "$W" fence)" = clear ] || { log "the signer is fenced again; stopping before the recreate"; exit 1; }
"${C1[@]}" stop -t 120 worker
"${C1[@]}" up -d --no-deps --pull never --force-recreate worker
W=$("${C1[@]}" ps -q worker); v=""; end=$(( $(date +%s) + BOOT_S ))
while :; do v=$(api "$W" info); case "$v" in *"version=$VERSION"*) break;; esac
  [ "$(date +%s)" -lt "$end" ] || { log "the worker does not answer as $VERSION: $v"; exit 1; }; sleep 5; done
log "worker up: $v"
[ "$("${C1[@]}" config --hash worker | awk '{print $2}')" = "$(docker inspect -f '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$W")" ] \
  || { log "the running worker does not match the new config"; exit 1; }
seen(){ [ "$(docker logs --since "$START" "$W" 2>&1 | grep -c -- "$1" || true)" != 0 ]; }
if [ "$ACTION" = install ]; then
  [ "$(mount_src "$W")" = "$DIR/worker-patch/$NAME false" ] || { log "the worker does not mount the patch read-only"; exit 1; }
  [ "$(docker exec "$W" sha256sum "$TARGET" 2>/dev/null | awk '{print $1}')" = "$PATCH_SHA" ] || { log "the bundle inside the worker is not $PATCH_SHA"; exit 1; }
  if [ "$BATCH" = on ]; then seen '\[regbatch\] enabled' || { log "no '[regbatch] enabled' line"; exit 1; }
  else seen '\[regbatch\] disabled' || { log "no '[regbatch] disabled' line"; exit 1; }; fi
  [ "$TIP" = off ] || seen '\[tip\] enabled' || { log "no '[tip] enabled' line"; exit 1; }
  [ "$TURNS" = stock ] || seen '\[turns\] enabled' || { log "no '[turns] enabled' line"; exit 1; }
else
  [ -z "$(mount_src "$W")" ] || { log "a bundle mount is still there"; exit 1; }
  ! seen '\[regbatch\]' || { log "the worker still logs [regbatch]"; exit 1; }
fi
DONE=1; RECREATING=0; rm -f "$DIR/$PFILE.absent-$TS" "$DIR/compose.sh.absent-$TS"
for i in $(seq 1 12); do [ "$(api "$W" fence)" = clear ] && break; sleep 10; done
if [ "$DRAINED" = 1 ]; then as_owner rm -f "$DRAIN"; DRAINED=0; log "drain switch removed"; fi
GI1=$(gi_state); [ "$GI0" = "$GI1" ] && log "gpu-inventory did not run again: OK" || log "WARNING: gpu-inventory ran again ($GI0 -> $GI1); check the GPU declaration now"
log "done: $ACTION. Compose files now: $NEW_FILES"
[ "$KIT" = 1 ] || log "use this file list from now on (also for miner-mode.sh --files): \"$NEW_FILES\""
log "backups: $DIR/$PFILE.bak-$TS / compose.sh.bak-$TS (if they existed); log $LOG"
