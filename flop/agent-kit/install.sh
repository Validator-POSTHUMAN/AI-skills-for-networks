#!/usr/bin/env bash
# FLOP Testnet agent kit installer (agent-kit 1.0, POSTHUMAN).
# Everything runs inside main(), called on the last line, so a truncated `curl | bash` download executes nothing.
set -euo pipefail

usage() {
  cat <<'USAGE'
FLOP Testnet agent kit installer (POSTHUMAN)

  curl -fsSL https://hub.posthuman.digital/flop/agent-kit.sh | bash -s -- \
    --agent <agent SS58> --keystore /path/keystore.json --password-file /path/keystore.pass \
    --miner '<miner SS58>,https://<session endpoint>,<model slug>' [--miner …] \
    [--tg-token-file /path/bot.token --tg-chat -100… [--tg-thread <topic id>]] [--dir ~/flop-agent] [--start]

  --agent          the agent wallet's SS58 address (the keystore's account)
  --keystore       polkadot JSON keystore of the agent; mode 600, owned by you
  --password-file  its password; mode 600, owned by you
  --miner          an INDEPENDENT, vetted miner (not your own): SS58,https://endpoint,lowercase-model-slug[,minEscrow FLOP];
                   repeatable. minEscrow is that miner's own minimum (default 0.9); with the faucet's first 1 FLOP grant
                   the loop picks a miner whose minimum fits
  --tg-*           Telegram bot token file, chat id and optional topic id for the model-free watcher
  --dir            install directory (default ~/flop-agent)
  --container      loop container name (default flop-agent-loop)
  --start          start the loop after installing

It downloads agent-loop.mjs and flop-watch.py from KIT_REF and verifies their pinned SHA-256 (fails closed),
writes <dir>/config.json and <dir>/run-loop.sh, installs the watcher timer when Telegram is given, and with --start
starts the loop. It never reads, prints or copies the keystore or the password (it only checks that they exist and
are private, and mounts them read-only), never creates wallets and never signs anything itself.
USAGE
}

# The hub's copy pins KIT_REF to the reviewed commit; this repository copy defaults to main. Either way the files
# must match the SHA-256 values below, so a changed file fails closed instead of running.
KIT_REF="${KIT_REF:-main}"
KIT_BASE="${KIT_BASE:-https://raw.githubusercontent.com/Validator-POSTHUMAN/AI-skills-for-networks/${KIT_REF}/flop/agent-kit}"
SHA_LOOP="de5540a4de1a9cc29054a708526b2e3813b52d84989f788e29daeb493a97729e"
SHA_WATCH="9af6581dd4300bcb6c13984ab37cb5a53196076ad58a0aa8f4a49c42a3acc025"
CLI_IMAGE="${CLI_IMAGE:-ghcr.io/flop-labs/flop-core/cli:v0.1.544@sha256:7a805c151317602977852eab4b602d993dfceeadb88dd2aac5c9376b704476d0}"

die() { echo "agent-kit: $*" >&2; exit 1; }

main() {
  local DIR="$HOME/flop-agent" AGENT="" KEYSTORE="" PASSFILE="" START=0 TG_TOKEN_FILE="" TG_CHAT="" TG_THREAD=""
  local CONTAINER="flop-agent-loop" MINERS=() ME
  ME="${USER:-$(id -un)}"
  [ $# -gt 0 ] || { usage; exit 2; }
  while [ $# -gt 0 ]; do
    case "$1" in
      --agent) AGENT="${2:-}"; shift 2 ;;
      --keystore) KEYSTORE="${2:-}"; shift 2 ;;
      --password-file) PASSFILE="${2:-}"; shift 2 ;;
      --miner) MINERS+=("${2:-}"); shift 2 ;;
      --dir) DIR="${2:-}"; shift 2 ;;
      --tg-token-file) TG_TOKEN_FILE="${2:-}"; shift 2 ;;
      --tg-chat) TG_CHAT="${2:-}"; shift 2 ;;
      --tg-thread) TG_THREAD="${2:-}"; shift 2 ;;
      --container) CONTAINER="${2:-}"; shift 2 ;;
      --start) START=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "unknown option $1 (see --help)" ;;
    esac
  done

  # 1. checks
  local c PY DOCKER
  for c in docker python3 curl sha256sum realpath stat; do command -v "$c" >/dev/null || die "$c is required"; done
  PY="$(command -v python3)"
  DOCKER="docker"
  if ! docker info >/dev/null 2>&1; then
    sudo -n docker info >/dev/null 2>&1 || die "docker is not usable by this user (join the docker group, or allow 'sudo -n docker')"
    DOCKER="sudo -n docker"
  fi
  [[ "$AGENT" =~ ^[1-9A-HJ-NP-Za-km-z]{47,48}$ ]] || die "--agent must be the agent's SS58 address"
  [[ "$CONTAINER" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ ]] || die "--container: letters, digits, _ . - only"
  [[ "$TG_CHAT" =~ ^-?[0-9]*$ ]] || die "--tg-chat must be a numeric chat id"
  [[ "$TG_THREAD" =~ ^[0-9]*$ ]] || die "--tg-thread must be a numeric topic id"
  DIR="$(realpath -m "$DIR")"
  [[ "$DIR" =~ ^/[A-Za-z0-9_./-]+$ ]] || die "--dir: use a path with letters, digits, _ . / - only"
  local f
  for f in "$KEYSTORE" "$PASSFILE"; do
    [ -n "$f" ] && [ -s "$f" ] || die "--keystore and --password-file must be existing, non-empty files"
    [[ "$(realpath "$f")" =~ ^/[A-Za-z0-9_./@+-]+$ ]] || die "$f: use a path with letters, digits, _ . / @ + - only"
    [ "$(stat -L -c %u "$f")" = "$(id -u)" ] || die "$f must be owned by $ME (the loop container runs as your uid)"
    case "$(stat -L -c %a "$f")" in 600|400) ;; *) die "$f is readable by group/others: chmod 600 it first" ;; esac
  done
  KEYSTORE="$(realpath "$KEYSTORE")"; PASSFILE="$(realpath "$PASSFILE")"
  [ "${#MINERS[@]}" -gt 0 ] || die "give at least one --miner 'SS58,https://endpoint,model' (an independent, vetted miner; not your own)"
  local MJSON
  MJSON=$("$PY" -I - "${MINERS[@]}" <<'PY'
import json, re, sys
out = []
for spec in sys.argv[1:]:
    p = [x.strip() for x in spec.split(",")]
    if len(p) == 4 and re.fullmatch(r"\d{1,6}(\.\d{1,2})?", p[3]):
        min_escrow = p.pop()
    else:
        min_escrow = None
    if len(p) != 3 or not re.fullmatch(r"[1-9A-HJ-NP-Za-km-z]{47,48}", p[0]) \
            or not re.fullmatch(r"https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?", p[1]) or not re.fullmatch(r"[a-z0-9._/-]+", p[2]):
        sys.exit(f"bad --miner '{spec}': want SS58,https://endpoint,model[,minEscrow] (model slug in lowercase, e.g. qwen/qwen3-8b)")
    m = {"miner": p[0], "endpoint": p[1].rstrip("/"), "model": p[2]}
    if min_escrow is not None:
        m["minEscrow"] = min_escrow
    out.append(m)
print(json.dumps(out))
PY
  ) || die "invalid --miner"

  # light check of each miner: its session endpoint answers, and the gateway quotes it for the model (warnings only)
  "$PY" -I - "$MJSON" <<'PY' || true
import json, sys, urllib.request
UA = {"user-agent": "flop-agent-kit"}
ms = json.loads(sys.argv[1])
try:
    models = json.load(urllib.request.urlopen(urllib.request.Request("https://gateway.testnet.flop.network/v1/models", headers=UA), timeout=45))["data"]
except Exception as e:
    models = None
    print(f"note: gateway not reachable ({e}); skipping the quote check")
for m in ms:
    try:
        try:
            urllib.request.urlopen(urllib.request.Request(m["endpoint"] + "/session/info", headers=UA), timeout=20); st = 200
        except urllib.error.HTTPError as e:
            st = e.code
    except Exception as e:
        st = f"unreachable ({e})"
    quoted = None if models is None else any(
        s.get("miner_address") == m["miner"] for x in models if x.get("id") == m["model"]
        for s in ((x.get("x-flop") or {}).get("price_sources") or []))
    print(f"miner {m['miner'][:8]}…: endpoint {st}; gateway quotes it for {m['model']}: {quoted}")
    if st not in (200, 401) or quoted is False:
        print("  WARNING: check this miner before relying on it (explorer: active, calibrated, mostly PAID channels)")
PY

  # refuse to manage a container the kit did not create (run-loop.sh removes stopped containers of this name)
  local label
  if label="$($DOCKER inspect -f '{{index .Config.Labels "org.posthuman.flop-agent-kit"}}' "$CONTAINER" 2>/dev/null)"; then
    [ "$label" = "1" ] || die "a container named $CONTAINER exists and was not created by this kit; choose another --container"
  fi

  # 2. download and verify
  mkdir -p "$DIR/state"; chmod 700 "$DIR" "$DIR/state"
  fetch() {
    local name="$1" want="$2" got
    curl -fsSL --retry 3 "$KIT_BASE/$name" -o "$DIR/$name.new" || die "download of $name failed"
    got="$(sha256sum "$DIR/$name.new" | cut -d' ' -f1)"
    [ "$got" = "$want" ] || { rm -f "$DIR/$name.new"; die "$name sha256 mismatch ($got); not installing"; }
    mv "$DIR/$name.new" "$DIR/$name"; chmod 644 "$DIR/$name"; echo "ok  $name sha256 $got"
  }
  fetch agent-loop.mjs "$SHA_LOOP"
  fetch flop-watch.py "$SHA_WATCH"

  # 3. config + run helper (all values validated above, so the generated script contains no shell metacharacters)
  "$PY" -I - "$AGENT" "$MJSON" > "$DIR/config.json" <<'PY'
import json, sys
print(json.dumps({"agent": sys.argv[1], "independentMiners": json.loads(sys.argv[2])}, indent=2))
PY
  chmod 644 "$DIR/config.json"
  cat > "$DIR/run-loop.sh" <<EOF
#!/usr/bin/env bash
# Start the FLOP agent loop. Stop it gracefully with: touch $DIR/state/loop/STOP (it stops at its next check, normally
# within a minute; a session in progress finishes first).
set -euo pipefail
if [ "\$($DOCKER inspect -f '{{.State.Running}}' $CONTAINER 2>/dev/null || true)" = true ]; then
  echo "$CONTAINER is running; to restart: touch $DIR/state/loop/STOP, wait until it exits, then run this again" >&2; exit 1
fi
$DOCKER rm $CONTAINER >/dev/null 2>&1 || true
rm -f $DIR/state/loop/STOP
exec $DOCKER run -d --name $CONTAINER --label org.posthuman.flop-agent-kit=1 --restart no --read-only --tmpfs /tmp \\
  --cap-drop ALL --security-opt no-new-privileges --user $(id -u):$(id -g) \\
  -v $KEYSTORE:/ks/keystore.json:ro -v $PASSFILE:/in/pass:ro -v $DIR/config.json:/in/config.json:ro \\
  -v $DIR/agent-loop.mjs:/app/agent-loop.mjs:ro -v $DIR/state:/state \\
  --entrypoint node -w /app $CLI_IMAGE agent-loop.mjs
EOF
  chmod 700 "$DIR/run-loop.sh"
  $DOCKER pull -q "$CLI_IMAGE" >/dev/null || die "cannot pull $CLI_IMAGE"
  echo "ok  CLI image $CLI_IMAGE"

  # 4. watcher (no AI model) as a systemd user timer; your own extra settings live in flop-watch.local.env (kept)
  if [ -n "$TG_TOKEN_FILE" ] && [ -n "$TG_CHAT" ]; then
    [ -s "$TG_TOKEN_FILE" ] || die "--tg-token-file not found or empty"
    TG_TOKEN_FILE="$(realpath "$TG_TOKEN_FILE")"
    [[ "$TG_TOKEN_FILE" =~ ^/[A-Za-z0-9_./@+-]+$ ]] || die "--tg-token-file: use a path with letters, digits, _ . / @ + - only"
    systemctl --user show-environment >/dev/null 2>&1 || die "no systemd user session (log in normally, or run 'sudo loginctl enable-linger $ME')"
    mkdir -p "$HOME/.config/systemd/user"
    ( umask 077
      cat > "$HOME/.config/flop-watch.env" <<EOF
# Written by the FLOP agent kit installer; rewritten on reinstall. Put your own settings in flop-watch.local.env.
AGENT=$AGENT
LOOP_DIR=$DIR/state/loop
LOOP_CONTAINER=$CONTAINER
TG_BOT_TOKEN_FILE=$TG_TOKEN_FILE
TG_CHAT_ID=$TG_CHAT
TG_THREAD_ID=$TG_THREAD
DOCKER=$DOCKER
WATCH_STATE=$DIR/watch-state.json
EOF
      [ -e "$HOME/.config/flop-watch.local.env" ] || cat > "$HOME/.config/flop-watch.local.env" <<'EOF'
# Your own watcher settings (kept on reinstall). On a miner host, for example:
# MINER=<miner SS58>
# MODEL=qwen/qwen3-4b
# ENDPOINT_URL=https://<your session endpoint>/ready
# WORKER_CONTAINER=<miner-worker container>
# AUTO_RECONCILE=1
EOF
    )
    cat > "$HOME/.config/systemd/user/flop-watch.service" <<EOF
[Unit]
Description=FLOP Testnet watcher (no AI model; Telegram only on changes)
[Service]
Type=oneshot
EnvironmentFile=%h/.config/flop-watch.env
EnvironmentFile=-%h/.config/flop-watch.local.env
ExecStart=$PY -I $DIR/flop-watch.py
TimeoutStartSec=900
EOF
    cat > "$HOME/.config/systemd/user/flop-watch.timer" <<'EOF'
[Unit]
Description=Run the FLOP Testnet watcher every 15 minutes
[Timer]
OnBootSec=5min
OnUnitActiveSec=15min
[Install]
WantedBy=timers.target
EOF
    systemctl --user daemon-reload || die "systemctl --user daemon-reload failed"
    systemctl --user enable --now flop-watch.timer || die "could not enable flop-watch.timer"
    echo "ok  watcher timer enabled (flop-watch.timer)"
    loginctl show-user "$ME" -p Linger 2>/dev/null | grep -q yes || echo "note: run 'sudo loginctl enable-linger $ME' so the timer runs while you are logged out"
  else
    echo "note: no --tg-token-file/--tg-chat: watcher not installed. Try it: AGENT=$AGENT LOOP_DIR=$DIR/state/loop $PY -I $DIR/flop-watch.py --dry-run --daily"
  fi

  # 5. start
  if [ "$START" = 1 ]; then
    "$DIR/run-loop.sh" >/dev/null || die "the loop did not start (see $DIR/run-loop.sh)"
    echo "ok  loop started: $DOCKER logs -f $CONTAINER"
  else
    echo "next: review $DIR/config.json, then start the loop with $DIR/run-loop.sh"
  fi
  echo "events: $DIR/state/loop/sessions.jsonl   stop: touch $DIR/state/loop/STOP"
}

main "$@"
