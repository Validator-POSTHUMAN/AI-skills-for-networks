#!/usr/bin/env bash
# FLOP Testnet RPC node installer (node-kit 1.0, POSTHUMAN): a keyless archive node with its RPC on loopback.
# Everything runs inside main(), called on the last line, so a truncated `curl | bash` download executes nothing.
set -euo pipefail

usage() {
  cat <<'USAGE'
FLOP Testnet RPC node installer (POSTHUMAN)

  curl -fsSL https://hub.posthuman.digital/flop/rpc-node.sh | bash -s -- [--dir ~/flop-rpc] [--start]
  curl -fsSL https://hub.posthuman.digital/flop/rpc-node.sh | bash -s -- --check [--rpc-port 19944]

  --dir         install directory (default ~/flop-rpc); the chain data lives in <dir>/data
  --name        container and Compose project name (default flop-testnet-rpc)
  --rpc-port    host port for the RPC, bound to 127.0.0.1 only (default 19944)
  --network     Docker network the node joins, so a miner worker can reach it by name (default flop-testnet-rpc)
  --alias       name of the node on that network (default flop-testnet-rpc)
  --p2p-public  also publish P2P port 30333 on all interfaces (optional; a node syncs without inbound P2P)
  --cpus, --memory  container limits (default 4 and 8g)
  --start       start the node after installing
  --check       compare a running node with the public RPC: genesis, finalized head, peers, version

The node uses FLOP's digest-pinned node-testnet image and the Testnet chain spec from the flop-labs/network
release, checked against a pinned SHA-256 and the published one (fails closed). It runs keyless, as your uid, with
--rpc-methods safe and archive state, so a miner worker can read old state (signer-fence reconciles need it).
Nothing here creates keys, signs or registers anything. Plan for at least 200 GB of fast disk: an archive node
held about 80 GB at block 900,000 (December 2026), and the data keeps growing.
USAGE
}

IMAGE="ghcr.io/flop-labs/flop-core/node-testnet:v0.1.577@sha256:b0cbb62887d9db5f2b0532ff1be593ed89c4b4acfa863a2d403ff7e013c8dd71"
SPEC_URL="https://github.com/flop-labs/network/releases/download/testnet%2Fv0.1.0-early.1/flop_testnet-918abd58fb16306b.raw.json"
SPEC_SHA="485ecb44635609ab261ea3002c3c9fdc7a5dab38caf28a86f654cadf443893be"
GENESIS="0x918abd58fb16306b30ef3886514cfaebffecb4de43e82b6f8ec4795c43cfd800"
PUBLIC_RPC="https://testnet.flop.network"

die() { echo "rpc-node: $*" >&2; exit 1; }

# one JSON-RPC call over HTTP; prints the "result" as JSON, or nothing (never fails, so callers check for empty)
rpc() {
  local url="$1" method="$2" params="${3:-[]}" body
  body="$(curl -fsS --max-time 20 -H 'content-type: application/json' \
    -d "{\"id\":1,\"jsonrpc\":\"2.0\",\"method\":\"$method\",\"params\":$params}" "$url" 2>/dev/null)" || return 0
  printf '%s' "$body" | python3 -I -c 'import json,sys
try: print(json.dumps(json.load(sys.stdin)["result"]))
except Exception: pass' || true
}
# finalized block number at an RPC, or nothing
finalized() {
  local h hdr
  h="$(rpc "$1" chain_getFinalizedHead)"; [ -n "$h" ] || return 0
  hdr="$(rpc "$1" chain_getHeader "[$h]")"; [ -n "$hdr" ] || return 0
  python3 -I -c 'import json,sys; print(int(json.loads(sys.argv[1])["number"], 16))' "$hdr" 2>/dev/null || true
}

check() {
  local local_url="$1" g lnum pnum at lh ph
  g="$(rpc "$local_url" chain_getBlockHash '[0]')"
  [ -n "$g" ] || die "no answer from $local_url (is the node running? docker ps; docker logs <name>-node-1)"
  [ "$g" = "\"$GENESIS\"" ] || die "genesis mismatch: $g (expected $GENESIS); this is not FLOP Testnet"
  echo "ok  genesis $GENESIS"
  echo "    version $(rpc "$local_url" system_version), health $(rpc "$local_url" system_health)"
  lnum="$(finalized "$local_url")"
  [ -n "$lnum" ] || die "the node did not report a finalized head"
  pnum="$(finalized "$PUBLIC_RPC")"
  if [ -z "$pnum" ]; then
    echo "    finalized: this node #$lnum (the public RPC did not answer; compare later)"
    return 0
  fi
  echo "    finalized: this node #$lnum, public RPC #$pnum"
  if [ $((pnum - lnum)) -gt 5 ]; then
    echo "    still syncing ($((pnum - lnum)) blocks behind); point a miner at it only once it is in sync"
    return 0
  fi
  # compare one block both sides have finalized (the public RPC may itself lag)
  at=$(( lnum < pnum ? lnum : pnum ))
  lh="$(rpc "$local_url" chain_getBlockHash "[$at]")"; ph="$(rpc "$PUBLIC_RPC" chain_getBlockHash "[$at]")"
  [ -n "$lh" ] && [ -n "$ph" ] || { echo "    could not read block #$at on both sides; compare later"; return 0; }
  [ "$lh" = "$ph" ] || die "block #$at differs from the public RPC ($lh vs $ph); do not use this node"
  echo "ok  in sync: finalized block #$at has the same hash on both"
}

main() {
  local DIR="$HOME/flop-rpc" NAME="flop-testnet-rpc" PORT=19944 NET="flop-testnet-rpc" ALIAS="flop-testnet-rpc"
  local P2P=0 START=0 CHECK=0 CPUS=4 MEM=8g
  while [ $# -gt 0 ]; do
    case "$1" in
      --dir) DIR="${2:-}"; shift 2 ;;
      --name) NAME="${2:-}"; shift 2 ;;
      --rpc-port) PORT="${2:-}"; shift 2 ;;
      --network) NET="${2:-}"; shift 2 ;;
      --alias) ALIAS="${2:-}"; shift 2 ;;
      --cpus) CPUS="${2:-}"; shift 2 ;;
      --memory) MEM="${2:-}"; shift 2 ;;
      --p2p-public) P2P=1; shift ;;
      --start) START=1; shift ;;
      --check) CHECK=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "unknown option $1 (see --help)" ;;
    esac
  done
  local c
  for c in docker curl python3 sha256sum realpath; do command -v "$c" >/dev/null || die "$c is required"; done
  local DOCKER="docker"
  if ! docker info >/dev/null 2>&1; then
    sudo -n docker info >/dev/null 2>&1 || die "docker is not usable by this user (join the docker group, or allow 'sudo -n docker')"
    DOCKER="sudo -n docker"
  fi
  [[ "$NAME" =~ ^[a-z0-9][a-z0-9_-]{0,40}$ ]] || die "--name: lowercase letters, digits, _ - only"
  [[ "$NET" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ ]] || die "--network: letters, digits, _ . - only"
  [[ "$ALIAS" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || die "--alias: lowercase letters, digits, - only"
  [[ "$PORT" =~ ^[0-9]{4,5}$ ]] && [ "$PORT" -le 65535 ] || die "--rpc-port must be a port number"
  [[ "$CPUS" =~ ^[0-9]{1,3}(\.[0-9])?$ ]] || die "--cpus must be a number"
  [[ "$MEM" =~ ^[0-9]{1,4}[mg]$ ]] || die "--memory: for example 8g"
  DIR="$(realpath -m "$DIR")"
  [[ "$DIR" =~ ^/[A-Za-z0-9_./-]+$ ]] || die "--dir: use a path with letters, digits, _ . / - only"

  if [ "$CHECK" = 1 ]; then check "http://127.0.0.1:$PORT"; return; fi

  # 1. never take over a container or directory the kit did not create
  local label
  if label="$($DOCKER inspect -f '{{index .Config.Labels "org.posthuman.flop-node-kit"}}' "$NAME-node-1" 2>/dev/null)"; then
    [ "$label" = "1" ] || die "a container named $NAME-node-1 exists and was not created by this kit; choose another --name"
  fi
  if [ -e "$DIR/compose.yaml" ] && ! grep -q '^# flop-node-kit' "$DIR/compose.yaml"; then
    die "$DIR/compose.yaml exists and was not written by this kit; choose another --dir"
  fi
  if [ -n "$(ls -A "$DIR" 2>/dev/null)" ] && [ ! -e "$DIR/.flop-node-kit" ]; then
    die "$DIR is not empty and was not set up by this kit; choose another --dir"
  fi
  local listening ours
  listening="$(ss -Hltn "sport = :$PORT" 2>/dev/null || true)"
  ours="$($DOCKER ps -q --filter "name=^$NAME-node-1\$" 2>/dev/null || true)"
  if [ -n "$listening" ] && [ -z "$ours" ]; then
    die "port $PORT is already in use on this host; choose another --rpc-port"
  fi

  # 2. chain spec: pinned SHA-256 and the one published with the release must both match
  [ -d "$DIR" ] || install -d -m 700 "$DIR"
  touch "$DIR/.flop-node-kit"
  mkdir -p "$DIR/data"
  local got pub
  if [ "$(sha256sum "$DIR/chain.raw.json" 2>/dev/null | cut -d' ' -f1)" != "$SPEC_SHA" ]; then
    curl -fsSL --retry 3 "$SPEC_URL" -o "$DIR/chain.raw.json.new" || die "chain spec download failed"
    got="$(sha256sum "$DIR/chain.raw.json.new" | cut -d' ' -f1)"
    [ "$got" = "$SPEC_SHA" ] || { rm -f "$DIR/chain.raw.json.new"; die "chain spec sha256 mismatch ($got)"; }
    mv "$DIR/chain.raw.json.new" "$DIR/chain.raw.json"
  fi
  pub="$(curl -fsSL --retry 3 "$SPEC_URL.sha256" | cut -d' ' -f1)" || die "cannot read the published chain spec checksum"
  [ "$pub" = "$SPEC_SHA" ] || die "the release now publishes another chain spec checksum ($pub); re-check before running"
  python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d.get("id")=="flop_testnet", d.get("id")' "$DIR/chain.raw.json" \
    || die "chain spec id is not flop_testnet"
  chmod 644 "$DIR/chain.raw.json"
  echo "ok  chain spec sha256 $SPEC_SHA (pinned and published)"

  # 3. image by digest
  $DOCKER pull -q "$IMAGE" >/dev/null || die "cannot pull $IMAGE"
  echo "ok  image $IMAGE"

  # 4. Docker network (external, so a miner Compose project can join it) and the Compose file
  $DOCKER network inspect "$NET" >/dev/null 2>&1 || $DOCKER network create "$NET" >/dev/null || die "cannot create network $NET"
  local ports="\"127.0.0.1:$PORT:9944/tcp\""
  [ "$P2P" = 1 ] && ports="$ports, \"30333:30333/tcp\""
  cat > "$DIR/compose.yaml.new" <<EOF
# flop-node-kit 1.0: FLOP Testnet keyless archive RPC node. Rewritten on reinstall.
name: $NAME
services:
  node:
    image: $IMAGE
    user: "$(id -u):$(id -g)"
    entrypoint: ["zkv-relay"]
    command: ["--chain", "/spec/chain.raw.json", "--base-path", "/data", "--name", "$NAME",
      "--state-pruning", "archive", "--blocks-pruning", "archive",
      "--listen-addr", "/ip4/0.0.0.0/tcp/30333",
      "--rpc-port", "9944", "--rpc-external", "--rpc-methods", "safe", "--rpc-cors", "all", "--rpc-max-connections", "100",
      "--no-prometheus", "--no-telemetry", "--no-mdns"]
    ports: [$ports]
    volumes:
      - ./chain.raw.json:/spec/chain.raw.json:ro
      - ./data:/data
    networks:
      rpc:
        aliases: ["$ALIAS"]
    labels:
      org.posthuman.flop-node-kit: "1"
    restart: unless-stopped
    cap_drop: [ALL]
    security_opt: ["no-new-privileges:true"]
    cpus: $CPUS
    mem_limit: $MEM
    logging:
      options: {max-size: "20m", max-file: "3"}
networks:
  rpc:
    name: $NET
    external: true
EOF
  mv "$DIR/compose.yaml.new" "$DIR/compose.yaml"
  $DOCKER compose -f "$DIR/compose.yaml" config --quiet || die "compose file invalid"
  echo "ok  $DIR/compose.yaml (RPC on 127.0.0.1:$PORT and ws://$ALIAS:9944 on network $NET)"

  # 5. start and first check
  if [ "$START" = 1 ]; then
    $DOCKER compose -f "$DIR/compose.yaml" up -d >/dev/null || die "the node did not start ($DOCKER compose -f $DIR/compose.yaml logs)"
    local i
    for i in $(seq 1 30); do [ -n "$(rpc "http://127.0.0.1:$PORT" chain_getBlockHash '[0]')" ] && break; sleep 2; done
    check "http://127.0.0.1:$PORT"
  else
    echo "next: $DOCKER compose -f $DIR/compose.yaml up -d"
  fi
  cat <<EOF

check sync:  curl -fsSL https://hub.posthuman.digital/flop/rpc-node.sh | bash -s -- --check --rpc-port $PORT
logs:        $DOCKER compose -f $DIR/compose.yaml logs -f --tail 50
stop:        $DOCKER compose -f $DIR/compose.yaml stop      (never 'down -v' unless you mean to resync from zero)

For a miner worker on this host, once the node is in sync: join the worker to network $NET and set exactly one
URL, FLOP_RPC=ws://$ALIAS:9944 (a comma-separated list breaks evidence publication, flop-labs/network#2134).
EOF
}

main "$@"
