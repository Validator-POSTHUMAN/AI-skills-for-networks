#!/usr/bin/env bash
# Put the dynamic escrow gate in front of a Docker Compose FLOP miner worker.
#
# Review every variable below first; nothing here is guessed for you. Run as root on the miner host:
#   sudo bash install-gate.sh            # dry run: preflight and the planned changes only
#   sudo bash install-gate.sh --apply    # make the changes
#
# What --apply does:
#   1. aborts before any change if the signer is fenced, the gate already exists, or the files are not
#      what you described;
#   2. backs up the env file and the compose override;
#   3. sets SESSION_OFFER_MIN_ESCROW_FLOP to OFFER_FLOOR (only that line, diff-checked);
#   4. moves the worker's published port from 127.0.0.1:$PUBLIC_PORT to 127.0.0.1:$WORKER_NEW_PORT
#      (writes `ports: !override` into the override file; needs Docker Compose >= 2.24);
#   5. recreates ONLY the worker, then starts the gate on 127.0.0.1:$PUBLIC_PORT, the port your
#      tunnel or reverse proxy already targets;
#   6. checks the public endpoint and prints the rollback command.
# Never run it while the signer is fenced; reconcile first (see SKILL.md, "Readiness and signer fence").
# It prints no secret and never reads keys.
set -Eeuo pipefail

# ---- describe your setup -------------------------------------------------------------------------
MINER_ADDRESS=""                                 # your miner SS58 address
PUBLIC_URL=""                                    # https://<your session host>, as agents see it
COMPOSE_DIR=""                                   # directory holding the env file and compose files
ENV_FILE="miner.env"                             # inside COMPOSE_DIR
COMPOSE_FILES="docker-compose.miner.yml docker-compose.backend.yml docker-compose.local.yml"
OVERRIDE_FILE="docker-compose.local.yml"         # your own override file (must exist); must be last above
WORKER_SERVICE="worker"
WORKER_CONTAINER=""                              # e.g. <project>-worker-1
WORKER_PORT=8645                                 # SESSION_PORT inside the worker container
PUBLIC_PORT=8645                                 # host port your tunnel/proxy targets today
WORKER_NEW_PORT=8647                             # host port the worker moves to
WORKER_NETWORK=""                                # a Docker network the worker is on (gate joins it)
RPC_NETWORK=""                                   # Docker network of your RPC node, or "" to use WORKER_NETWORK
GATE_RPC=""                                      # ws://<rpc node>:<port> reachable from the gate
GATE_DIR="$(cd "$(dirname "$0")" && pwd)"        # this directory (gate.mjs, package.json, node_modules)
GATE_CONTAINER="flop-escrow-gate"
GATE_IMAGE="node:24-alpine"
GATE_MODE="observe"                              # start with observe; switch to enforce after reading logs
OFFER_FLOOR="16"                                 # static floor the worker signs into offers
# --------------------------------------------------------------------------------------------------

APPLY=0
for option in "$@"; do
  case "$option" in
    --posthuman-profile) OFFER_FLOOR=10 ;;
    --apply) APPLY=1 ;;
    *) echo "Unknown option: $option" >&2; exit 2 ;;
  esac
done
log(){ echo "[$(date +%T)] $*"; }
for v in MINER_ADDRESS PUBLIC_URL COMPOSE_DIR WORKER_CONTAINER WORKER_NETWORK GATE_RPC; do
  [ -n "${!v}" ] || { echo "set $v at the top of this script"; exit 2; }
done
[ "$(id -u)" = 0 ] || { echo "run as root"; exit 2; }
for t in docker jq curl python3 od; do command -v $t >/dev/null || { echo "missing $t"; exit 2; }; done
[ -d "$GATE_DIR/node_modules/@polkadot/api" ] || { echo "run 'npm ci' in $GATE_DIR first (see README.md)"; exit 2; }
cd "$COMPOSE_DIR"
C="docker compose --env-file $ENV_FILE"; for f in $COMPOSE_FILES; do C="$C -f $f"; done
TS=$(date -u +%Y%m%dT%H%M%SZ); BE="$ENV_FILE.bak-pre-gate-$TS"; BO="$OVERRIDE_FILE.bak-pre-gate-$TS"
GATE_CREATED=""; WORKER_MOVED=""
restore(){
  trap - ERR
  [ -n "$GATE_CREATED" ] && docker rm -f "$GATE_CONTAINER" >/dev/null 2>&1 || true
  [ -f "$BE" ] && cp -p "$BE" "$ENV_FILE" || true
  [ -f "$BO" ] && cp -p "$BO" "$OVERRIDE_FILE" || true
  if [ -n "$WORKER_MOVED" ]; then log "recreating the worker on its old port"; $C up -d --no-deps "$WORKER_SERVICE" 2>&1 | tail -2 || true; fi
}
die(){ log "ABORT: $*"; restore; exit 3; }
fence(){ docker exec "$WORKER_CONTAINER" node -e "fetch('http://127.0.0.1:$WORKER_PORT/internal/signer-fence',{headers:{Authorization:'Bearer '+process.env.SESSION_AUTH_TOKEN}}).then(r=>r.json()).then(j=>console.log(j.fenced===false&&j.fencePresent===false?'clear':'FENCED')).catch(()=>console.log('ERR'))"; }

log "1 preflight"
docker compose version --short | awk -F. '{exit !($1>2 || ($1==2 && $2>=24))}' || die "Docker Compose >= 2.24 needed for ports: !override"
[ "$(fence)" = clear ] || die "signer fence present or unreadable: reconcile first"
cur=$($C config --format json | jq -c "[.services.$WORKER_SERVICE.ports[]?|\"\(.host_ip):\(.published)->\(.target)\"]")
[ "$cur" = "[\"127.0.0.1:$PUBLIC_PORT->$WORKER_PORT\"]" ] || die "worker ports are $cur, expected 127.0.0.1:$PUBLIC_PORT->$WORKER_PORT"
grep -q '^SESSION_OFFER_MIN_ESCROW_FLOP=' "$ENV_FILE" || log "  note: SESSION_OFFER_MIN_ESCROW_FLOP not set yet; it will be added"
[ -f "$OVERRIDE_FILE" ] || die "$OVERRIDE_FILE does not exist; create it (it may hold just 'services:') and list it last in COMPOSE_FILES"
grep -q 'ports: !override' "$OVERRIDE_FILE" && die "$OVERRIDE_FILE already overrides ports; edit it by hand"
docker inspect "$GATE_CONTAINER" >/dev/null 2>&1 && die "container $GATE_CONTAINER already exists; to change its mode see README.md (Switch to enforce)"
log "  fence clear, worker publishes $cur"
log "  plan: offer floor -> $OFFER_FLOOR, worker -> 127.0.0.1:$WORKER_NEW_PORT, gate ($GATE_MODE) -> 127.0.0.1:$PUBLIC_PORT"
[ $APPLY = 1 ] || { log "dry run only; re-run with --apply"; exit 0; }
trap 'die "failed at line $LINENO"' ERR

log "2 gate container"
mkdir -p "$GATE_DIR/state"; chown "$(stat -c %u:%g "$GATE_DIR")" "$GATE_DIR/state"
docker create --name "$GATE_CONTAINER" --restart unless-stopped -u "$(stat -c %u:%g "$GATE_DIR")" \
  --network "${RPC_NETWORK:-$WORKER_NETWORK}" -p "127.0.0.1:$PUBLIC_PORT:8645" \
  -e GATE_MODE="$GATE_MODE" -e GATE_MINER="$MINER_ADDRESS" -e GATE_RPC="$GATE_RPC" \
  -e GATE_UPSTREAM="http://$WORKER_CONTAINER:$WORKER_PORT" -e GATE_STATIC_OFFER_FLOOR="$OFFER_FLOOR" \
  -v "$GATE_DIR:/app:ro" -v "$GATE_DIR/state:/state" -w /app --read-only --tmpfs /tmp \
  --log-opt max-size=20m --log-opt max-file=3 "$GATE_IMAGE" node gate.mjs >/dev/null
GATE_CREATED=1
[ -n "$RPC_NETWORK" ] && [ "$RPC_NETWORK" != "$WORKER_NETWORK" ] && docker network connect "$WORKER_NETWORK" "$GATE_CONTAINER"

log "3 backup + edit"
cp -p "$ENV_FILE" "$BE"; cp -p "$OVERRIDE_FILE" "$BO"
if grep -q '^SESSION_OFFER_MIN_ESCROW_FLOP=' "$ENV_FILE"; then
  sed -i "s/^SESSION_OFFER_MIN_ESCROW_FLOP=.*/SESSION_OFFER_MIN_ESCROW_FLOP=$OFFER_FLOOR/" "$ENV_FILE"
else echo "SESSION_OFFER_MIN_ESCROW_FLOP=$OFFER_FLOOR" >> "$ENV_FILE"; fi
diff <(grep -v '^SESSION_OFFER_MIN_ESCROW_FLOP=' "$BE") <(grep -v '^SESSION_OFFER_MIN_ESCROW_FLOP=' "$ENV_FILE") >/dev/null || die "env file changed beyond the floor"
python3 -I - "$OVERRIDE_FILE" "$WORKER_SERVICE" "$WORKER_NEW_PORT" "$WORKER_PORT" <<'PY'
import sys, os
path, svc, newp, port = sys.argv[1:]
block = f'    ports: !override\n      - "127.0.0.1:{newp}:{port}"\n'
text = open(path).read()
lines = text.splitlines(keepends=True)
try:
    i = next(n for n, l in enumerate(lines) if l.rstrip() == f"  {svc}:")
    lines.insert(i + 1, block)
except StopIteration:
    j = next(n for n, l in enumerate(lines) if l.rstrip() == "services:")
    lines.insert(j + 1, f"  {svc}:\n" + block)
open(path, "w").write("".join(lines))
PY
$C config --quiet || die "compose config invalid"
got=$($C config --format json | jq -c "[.services.$WORKER_SERVICE.ports[]|\"\(.host_ip):\(.published)->\(.target)\"]")
[ "$got" = "[\"127.0.0.1:$WORKER_NEW_PORT->$WORKER_PORT\"]" ] || die "worker ports would be $got"

$C config --format json | jq -e --arg svc "$WORKER_SERVICE" --arg floor "$OFFER_FLOOR" \
  '.services[$svc].environment.SESSION_OFFER_MIN_ESCROW_FLOP == $floor' >/dev/null ||
  die "worker floor differs from gate floor. Review Compose overrides before proceeding"

log "4 recreate worker, start gate"
WORKER_MOVED=1
$C up -d --no-deps "$WORKER_SERVICE" >/tmp/flop-gate-up.log 2>&1 || die "worker recreate failed: $(tail -2 /tmp/flop-gate-up.log)"
docker start "$GATE_CONTAINER" >/dev/null || die "gate did not start (is 127.0.0.1:$PUBLIC_PORT still busy?)"
v=""
for i in $(seq 1 24); do
  sleep 10
  v=$(curl -s --max-time 15 -X POST -H 'content-type: application/json' \
      -d "{\"challenge\":\"$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')\"}" "$PUBLIC_URL/session/info-proof" \
      | python3 -I -c 'import json,sys;print(json.load(sys.stdin)["ready"])' 2>/dev/null || true)
  [ "$v" = True ] && break
done
log "  public info-proof ready through the gate: ${v:-no answer}"
log "  public /session/info: $(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$PUBLIC_URL/session/info") (expect 401)"
log "  fence: $(fence)"
docker logs --since 5m "$GATE_CONTAINER" 2>&1 | grep -E '"listening"|chain_connected|error' | cut -c1-200 | head -4 || true
trap - ERR
[ "$v" = True ] || log "WARNING: not ready through the gate yet; check the logs or roll back."
RO="cp -p $COMPOSE_DIR/$BO $COMPOSE_DIR/$OVERRIDE_FILE"
log "ROLLBACK: docker rm -f $GATE_CONTAINER && cp -p $COMPOSE_DIR/$BE $COMPOSE_DIR/$ENV_FILE && $RO && (cd $COMPOSE_DIR && $C up -d --no-deps $WORKER_SERVICE)"
log DONE
