#!/usr/bin/env bash
# FLOP Testnet miner preparation (miner-kit 1.2, POSTHUMAN). Prepares a host from FLOP's official miner pack and stops
# before anything that signs. Everything runs inside main(), called on the last line, so a truncated
# `curl | bash` download executes nothing.
set -euo pipefail

usage() {
  cat <<'USAGE'
FLOP Testnet miner preparation (POSTHUMAN)

  curl -fsSL https://hub.posthuman.digital/flop/miner.sh | sudo bash -s -- \
    --host miner.example.com --model qwen3-4b [--tunnel] [--rpc-network flop-testnet-rpc] [--start-backend] [--posthuman-profile]

  --posthuman-profile  opt in to the POSTHUMAN worker profile in price mode "profit" (see --mode): 100x fee
                       multiplier ceiling, 600 s DA timeout, 32 session slots, minimum escrow 8.5 test FLOP.
                       Run the escrow gate with the same mode before serving traffic (flop/escrow-gate).
  --mode M         opt in to the profile in price mode M (implies --posthuman-profile):
                     aggressive  min escrow 0.1, worker fee floor off, 32 slots  (volume; cheap sessions lose fees)
                     cautious    min escrow 5,   worker fee floor off, 32 slots  (about break-even)
                     profit      min escrow 8.5, worker fee floor off, 32 slots  (default; each session pays its fees)
                     greedy      min escrow 10,  worker fee floor on,  16 slots
                   Switch later with miner-mode.sh from the same kit.
  --print-profile [--mode M]  print worker Compose YAML only, without installation or root access.
  --host           public DNS name of the session endpoint (required)
  --model          qwen3-4b (verified on a 24 GB card) or qwen3-8b (needs more than 24 GB, flop-labs/network#1492)
  --project        Docker Compose project name (default flop-miner-01)
  --tunnel         you serve the endpoint through your own tunnel or TLS proxy to http://127.0.0.1:8645;
                   without it the pack's Caddy sidecar takes inbound TCP 80 and 443
  --rpc-network    join the worker to this Docker network (the RPC node kit's, default name flop-testnet-rpc)
  --rpc-alias      the node's name on that network (default flop-testnet-rpc); FLOP_RPC becomes ws://<alias>:9944
  --model-dir      use a model copy you already downloaded (it is checked file by file, not copied)
  --start-backend  start only the model backend (signs nothing) and wait until it serves

It runs as root and installs into /opt/flop-miner, the path FLOP's pack and its scripts expect.

What it does:
  1. checks the host: NVIDIA GPU memory for the model, Docker with the NVIDIA runtime, disk;
  2. downloads FLOP's miner pack and checks it against a pinned SHA-256 and the published SHA256SUMS;
  3. pins the CLI, worker and backend images by version and digest, as https://flop.network/releases.json lists them;
  4. downloads the model at a pinned revision and checks that the directory holds exactly the expected files,
     each with its pinned SHA-256;
  5. writes miner.env (mode 600) with one RPC URL, and generates the host secrets once (session seed, evidence
     key, backend key, session token); nothing secret is printed or passed in a command line;
  6. fills the decode policy only if the finalized chain allowlists it.

It never creates the miner account, never requests sponsorship, never starts the worker and never signs.
It prints those steps for you to run from a root shell. It refuses a non-empty /opt/flop-miner, except to resume
its own unfinished run before any account exists there.
USAGE
}

PACK_NAME="flop-miner-pack-testnet-20261128"
PACK_BASE="https://flop.network/releases/cli/miner-pack-testnet-20261128"
PACK_SHA="c9e65333869be734290b843a5acf59392472e367da64516fbec5db9ae4120a68"
RELEASES_URL="https://flop.network/releases.json"
PUBLIC_RPC="wss://testnet.flop.network"
GENESIS="0x918abd58fb16306b30ef3886514cfaebffecb4de43e82b6f8ec4795c43cfd800"

die() { echo "miner-kit: $*" >&2; exit 1; }

# model table: name, gateway slug, on-chain model hash, Hugging Face revision, minimum GPU MiB, files and SHA-256
model_info() {
  case "$1" in
    qwen3-4b)
      M_NAME="Qwen/Qwen3-4B"; M_SLUG="qwen/qwen3-4b"; M_MIN_MIB=23000
      M_HASH="0xf2a08aee12ffc0695999ece482a09fc85dd3d6abed479ea7445533f42cc4da21"
      M_REV="1cfa9a7208912126459214e8b04321603b3df60c"
      M_SUMS="34448b82c17d60fec9b65b1f093c115ddbaadc04beb1b0140b6bfed2e012a930  ./.gitattributes
832dd9e00a68dd83b3c3fb9f5588dad7dcf337a0db50f7d9483f310cd292e92e  ./LICENSE
71add1cd091c309b1cb1a6b943f2476eb2b004124b3bd1d32dcd0b24cc1abc47  ./README.md
8ba006f74fecfaaeb392872a60f4a480e7ec9860153d2e1b769ec81f9a147f8a  ./config.json
2325da0f15bb848e018c5ae071b7943332e9f871d6b60e2ed22ca97d4cb993d2  ./generation_config.json
8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5  ./merges.txt
328a91d3122359d5547f9d79521205bc0a46e1f79a792dfe650e99fc2d651223  ./model-00001-of-00003.safetensors
6cd087b316306a68c562436b5492edbcf6e16c6dba3a1308279caa5a58e21ca5  ./model-00002-of-00003.safetensors
e4bf436957184f4eeb86a80e9db394503f1f56446b2e6b7edeac5b81470f4ca1  ./model-00003-of-00003.safetensors
6dc0981b8829fead746441f68f38f24c5ca4a3a66351f652c26c6df0efc43ab2  ./model.safetensors.index.json
d5d09f07b48c3086c508b30d1c9114bd1189145b74e982a265350c923acd8101  ./tokenizer_config.json
aeb13307a71acd8fe81861d94ad54ab689df773318809eed3cbe794b4492dae4  ./tokenizer.json
ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910  ./vocab.json" ;;
    qwen3-8b)
      M_NAME="Qwen/Qwen3-8B"; M_SLUG="qwen/qwen3-8b"; M_MIN_MIB=24577
      M_HASH="0x2dc476dabd39fb86d216e04f3c50313a22fa9e5bfa65f8e236557c30ddfaba55"
      M_REV="b968826d9c46dd6066d109eabc6255188de91218"
      M_SUMS="34448b82c17d60fec9b65b1f093c115ddbaadc04beb1b0140b6bfed2e012a930  ./.gitattributes
832dd9e00a68dd83b3c3fb9f5588dad7dcf337a0db50f7d9483f310cd292e92e  ./LICENSE
0f36caaff9c2516411a7738db384606263ba653c1e63e61d72f511606164d5a6  ./README.md
f7c4eadfbbf522470667b797a3c89be2524832d2d599797248dc304fff447c30  ./config.json
2325da0f15bb848e018c5ae071b7943332e9f871d6b60e2ed22ca97d4cb993d2  ./generation_config.json
8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5  ./merges.txt
31d6a825ae35f11fb85b195b4c42c146c051e446433125a215336abdf95cbf5f  ./model-00001-of-00005.safetensors
5991236cea6fe21f3d43cab0f0e84448734fbbe0789816202989f2ddc9d18282  ./model-00002-of-00005.safetensors
c5185c4794be2d8a9784d5753c9922db38df478ce11f9ed0b415b7304d896836  ./model-00003-of-00005.safetensors
b5ee7de71fbf17db3d5704e0c8f2bc7d005ca9e1d7ca2aeb19827b0cfcaa917a  ./model-00004-of-00005.safetensors
20c2d6366ab85c90786ccdd829cd2b9e7d30ef3b2ebbb998280e7e4014b542ff  ./model-00005-of-00005.safetensors
f9fdbcb91c23971c13ec5d5f2573d2349e8f61f2f049371ec699281748fdb1bc  ./model.safetensors.index.json
d5d09f07b48c3086c508b30d1c9114bd1189145b74e982a265350c923acd8101  ./tokenizer_config.json
aeb13307a71acd8fe81861d94ad54ab689df773318809eed3cbe794b4492dae4  ./tokenizer.json
ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910  ./vocab.json" ;;
    *) die "--model must be qwen3-4b or qwen3-8b" ;;
  esac
}

# price modes: min escrow, worker base miner fees (0 = the worker's own fee floor off, "" = its default 0.05 FLOP
# x multiplier x 2, which is 10 FLOP at multiplier 100), session slots. Keep in sync with miner-mode.sh.
mode_values() {
  case "$1" in
    aggressive) echo "0.1 0 32" ;;
    cautious) echo "5 0 32" ;;
    profit) echo "8.5 0 32" ;;
    greedy) echo "10 - 16" ;;
    *) return 1 ;;
  esac
}

profile_env() { # [mode], default profit
  local v; v="$(mode_values "${1:-profit}")" || die "--mode must be aggressive, cautious, profit or greedy"
  set -- $v; [ "$2" = - ] && set -- "$1" "" "$3"
  cat <<PROFILE
      SESSION_OFFER_MIN_ESCROW_FLOP: "$1"
      SESSION_OFFER_BASE_MINER_FEES_FLOP: "$2"
      MINER_MAX_CONCURRENT_SESSIONS: "$3"
      SESSION_OFFER_MAX_FEE_MULTIPLIER: "100"
      SESSION_DA_TIMEOUT_MS: "600000"
PROFILE
}

main() {
  if [ "${1:-}" = --print-profile ]; then
    local pm=profit
    if [ "$#" = 3 ] && [ "$2" = --mode ]; then pm="$3"; elif [ "$#" != 1 ]; then die "usage: --print-profile [--mode M]"; fi
    mode_values "$pm" >/dev/null || die "--mode must be aggressive, cautious, profit or greedy"
    printf 'services:\n  worker:\n    environment:\n'
    profile_env "$pm"
    return
  fi
  local PROFILE_ENABLED=0 PRICE_MODE=profit
  local DIR="/opt/flop-miner"
  local HOST="" MODEL="" PROJECT="flop-miner-01" TUNNEL=0 RPC_NET="" RPC_ALIAS="flop-testnet-rpc"
  local MODEL_DIR="" START_BACKEND=0
  [ $# -gt 0 ] || { usage; exit 2; }
  while [ $# -gt 0 ]; do
    case "$1" in
      --host) HOST="${2:-}"; shift 2 ;;
      --model) MODEL="${2:-}"; shift 2 ;;
      --project) PROJECT="${2:-}"; shift 2 ;;
      --tunnel) TUNNEL=1; shift ;;
      --rpc-network) RPC_NET="${2:-}"; shift 2 ;;
      --rpc-alias) RPC_ALIAS="${2:-}"; shift 2 ;;
      --model-dir) MODEL_DIR="${2:-}"; shift 2 ;;
      --posthuman-profile) PROFILE_ENABLED=1; shift ;;
      --mode) PRICE_MODE="${2:-}"; PROFILE_ENABLED=1; shift 2 ;;
      --start-backend) START_BACKEND=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "unknown option $1 (see --help)" ;;
    esac
  done

  # 1. host checks
  local c
  for c in docker curl jq openssl python3 sha256sum realpath tar nvidia-smi; do command -v "$c" >/dev/null || die "$c is required"; done
  docker info >/dev/null 2>&1 || die "docker is not usable"
  docker compose version >/dev/null 2>&1 || die "the Docker Compose plugin is required"
  docker info --format '{{json .Runtimes}}' 2>/dev/null | grep -i nvidia >/dev/null \
    || die "Docker has no NVIDIA runtime: install the NVIDIA container toolkit"
  [ "$(id -u)" = 0 ] || die "run it as root (curl … | sudo bash -s -- …): the worker refuses key files that root does not own"
  [[ "$HOST" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]] || die "--host must be a lowercase DNS name, for example miner.example.com"
  [[ "$PROJECT" =~ ^[a-z0-9][a-z0-9_-]{0,40}$ ]] || die "--project: lowercase letters, digits, _ - only"
  [ -z "$RPC_NET" ] || [[ "$RPC_NET" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ ]] || die "--rpc-network: letters, digits, _ . - only"
  [[ "$RPC_ALIAS" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || die "--rpc-alias: lowercase letters, digits, - only"
  model_info "$MODEL"
  mode_values "$PRICE_MODE" >/dev/null || die "--mode must be aggressive, cautious, profit or greedy"
  # a new miner only: an empty directory, or this kit's own unfinished run from before any account existed
  local RESUME=0 f
  if [ -n "$(ls -A "$DIR" 2>/dev/null)" ]; then
    [ -e "$DIR/.flop-miner-kit" ] || die "$DIR is not empty and was not prepared by this kit; it may hold a miner. Not touching it."
    for f in signer miner-key.json miner.json; do
      [ ! -e "$DIR/$f" ] || die "$DIR/$f exists: an account was created here already. This kit prepares a new miner only."
    done
    RESUME=1; echo "note: resuming this kit's unfinished run in $DIR"
  fi
  local ids wd pr
  ids="$(docker ps -a -q --filter "label=com.docker.compose.project=$PROJECT")" || die "cannot list Docker containers"
  for c in $ids; do
    wd="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$c")" || die "cannot inspect container $c"
    [ "$RESUME" = 1 ] && [ "$wd" = "$DIR" ] || die "Compose project $PROJECT already has containers on this host; choose another --project"
  done
  # containers from an earlier run in this directory under another project name (they may hold the GPU)
  ids="$(docker ps -a -q --filter "label=com.docker.compose.project.working_dir=$DIR")" || die "cannot list Docker containers"
  for c in $ids; do
    pr="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$c")" || die "cannot inspect container $c"
    [ "$pr" = "$PROJECT" ] || die "containers of Compose project $pr already run from $DIR; use --project $pr, or remove them"
  done
  ! docker volume inspect "${PROJECT}_worker-data" >/dev/null 2>&1 \
    || die "volume ${PROJECT}_worker-data exists (another miner's state); choose another --project"
  local smi gpu_mib
  smi="$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits)" || die "nvidia-smi failed"
  gpu_mib="$(printf '%s\n' "$smi" | tr -d ' ' | sort -n | tail -1)"
  [[ "$gpu_mib" =~ ^[0-9]+$ ]] || die "nvidia-smi did not report GPU memory"
  [ "$gpu_mib" -ge "$M_MIN_MIB" ] || die "$M_NAME needs a GPU with at least $M_MIN_MIB MiB here; the largest has $gpu_mib MiB"
  echo "ok  GPU $gpu_mib MiB for $M_NAME"
  if [ -n "$RPC_NET" ]; then
    docker network inspect "$RPC_NET" >/dev/null 2>&1 || die "Docker network $RPC_NET does not exist (install the RPC node kit first)"
  fi

  # 2. pack: pinned SHA-256 and the published SHA256SUMS must both match
  local work got pub
  work="$(mktemp -d)"
  # shellcheck disable=SC2064  # expand now: $work is local to main()
  trap "rm -rf -- '$work'" EXIT
  curl -fsSL --retry 3 "$PACK_BASE/$PACK_NAME.tar.gz" -o "$work/pack.tgz" || die "pack download failed"
  got="$(sha256sum "$work/pack.tgz" | cut -d' ' -f1)"
  [ "$got" = "$PACK_SHA" ] || die "pack sha256 mismatch ($got); not installing"
  pub="$(curl -fsSL --retry 3 "$PACK_BASE/SHA256SUMS" | awk -v f="$PACK_NAME.tar.gz" '$2 == f {print $1}')" \
    || die "cannot read the published SHA256SUMS"
  [ "$pub" = "$PACK_SHA" ] || die "the published SHA256SUMS does not match the pinned pack ($pub)"
  install -d -m 700 "$DIR"; touch "$DIR/.flop-miner-kit"
  tar xzf "$work/pack.tgz" -C "$DIR" --strip-components=1 --no-same-owner
  echo "ok  pack $PACK_NAME sha256 $PACK_SHA (pinned and published)"

  # 3. images by digest from releases.json
  curl -fsSL --retry 3 "$RELEASES_URL" -o "$work/releases.json" || die "cannot read $RELEASES_URL"
  local CLI WORKER BACKEND img
  CLI="$(jq -r '.cli.image' "$work/releases.json")" || die "releases.json is not readable JSON"
  WORKER="$(jq -r '."miner-worker".image' "$work/releases.json")" || die "releases.json is not readable JSON"
  BACKEND="$(jq -r '."miner-vllm-toploc".image' "$work/releases.json")" || die "releases.json is not readable JSON"
  for img in "$CLI" "$WORKER" "$BACKEND"; do
    [[ "$img" =~ ^ghcr\.io/flop-labs/flop-core/[a-z0-9-]+:v[0-9]+\.[0-9]+\.[0-9]+@sha256:[0-9a-f]{64}$ ]] \
      || die "releases.json gives an image that is not version- and digest-pinned: $img"
    docker pull -q "$img" >/dev/null || die "cannot pull $img"
    echo "ok  image $img"
  done
  jq -e --arg h "$M_HASH" --arg n "$M_NAME" '.models[$h].name == $n and (.models[$h].decode_policies | length > 0)' \
    "$work/releases.json" >/dev/null || die "releases.json no longer lists $M_NAME as $M_HASH with a decode policy"
  local g
  g="$(docker run --rm --network host "$CLI" --network testnet --rpc "$PUBLIC_RPC" --rpc-timeout 60000 network status --json \
    | jq -r .rpc.genesis_hash)" || die "cannot read the Testnet genesis through the CLI"
  [ "$g" = "$GENESIS" ] || die "genesis mismatch: $g"
  echo "ok  Testnet genesis $GENESIS"

  # 4. model at a pinned revision: exactly the expected files, each with its pinned SHA-256
  local sums="$work/model.sha256"
  printf '%s\n' "$M_SUMS" > "$sums"
  if [ -n "$MODEL_DIR" ]; then
    MODEL_DIR="$(realpath -e "$MODEL_DIR")" || die "--model-dir does not exist"
    [[ "$MODEL_DIR" =~ ^/[A-Za-z0-9_./-]+$ ]] || die "--model-dir: an absolute path with letters, digits, _ . / - only"
  else
    MODEL_DIR="$DIR/models/$MODEL"
    mkdir -p "$MODEL_DIR"
    local pyimg
    pyimg="$(sed -n 's/^IMAGE=//p' "$DIR/fetch-model.sh")"
    [[ "$pyimg" =~ @sha256:[0-9a-f]{64}$ ]] || die "the pack's model fetcher image is not digest-pinned"
    echo "... downloading $M_NAME@$M_REV (several GB)"
    docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -e REPO="$M_NAME" -e REVISION="$M_REV" -v "$MODEL_DIR:/model" \
      -v "$DIR/fetch-model.requirements.txt:/requirements.txt:ro" "$pyimg" sh -c '
      pip install -q --user --no-warn-script-location --disable-pip-version-check --require-hashes -r /requirements.txt >/dev/null 2>&1 &&
      python -c "import os; from huggingface_hub import snapshot_download; snapshot_download(os.environ[\"REPO\"], revision=os.environ[\"REVISION\"], local_dir=\"/model\")" &&
      rm -rf /model/.cache' || die "model download failed"
  fi
  ( cd "$MODEL_DIR" && find . -type f | LC_ALL=C sort ) > "$work/have" || die "cannot list $MODEL_DIR"
  awk '{print $2}' "$sums" | LC_ALL=C sort > "$work/want"
  cmp -s "$work/have" "$work/want" || die "$MODEL_DIR must hold exactly the model's files; differences:
$(diff "$work/want" "$work/have" | grep '^[<>]' || true)"
  ( cd "$MODEL_DIR" && sha256sum --quiet -c "$sums" ) || die "model files in $MODEL_DIR do not match the pinned SHA-256 values"
  echo "ok  model $M_NAME@$M_REV in $MODEL_DIR (exactly the expected files, all match)"

  # 5. secrets (once, never printed) and miner.env
  ( umask 077
    mkdir -p "$DIR/session-keys" "$DIR/audit-keys"
    [ -e "$DIR/session-keys/enclave.seed" ] || ( set -C; openssl rand -hex 32 > "$DIR/session-keys/enclave.seed" )
    [ -e "$DIR/audit-keys/evidence.key" ] || ( set -C; openssl rand -hex 32 > "$DIR/audit-keys/evidence.key" ) )
  local RPC="$PUBLIC_RPC"
  [ -n "$RPC_NET" ] && RPC="ws://$RPC_ALIAS:9944"
  ( umask 077; cp "$DIR/miner.env.example" "$DIR/miner.env.new" )
  python3 -I - "$DIR/miner.env.new" "$DIR" "$PROJECT" "$HOST" "$RPC" "$CLI" "$WORKER" "$BACKEND" \
    "$M_NAME" "$M_SLUG" "$M_HASH" "$MODEL_DIR" <<'PY' || die "could not write miner.env"
import re, secrets, sys
path, d, project, host, rpc, cli, worker, backend, name, slug, mhash, mdir = sys.argv[1:]
want = {
    "COMPOSE_PROJECT_NAME": project, "FLOP_CLI": cli, "FLOP_WORKER_IMAGE": worker, "FLOP_BACKEND_IMAGE": backend,
    "FLOP_RPC": rpc, "SESSION_PUBLIC_HOST": host,
    "MINER_SIGNER_FILE": f"{d}/signer", "MINER_ENCLAVE_KEY_FILE": f"{d}/session-keys/enclave.seed",
    "SESSION_AUDIT_EVIDENCE_KEY_FILE": f"{d}/audit-keys/evidence.key",
    "MODEL_NAME": name, "OPENROUTER_MODEL_SLUG": slug, "MODEL_HASH": mhash, "MODEL_CHECKPOINT_DIR": mdir,
    "DECODE_POLICY": "", "DECODE_POLICY_HASH": "",
    "INFERENCE_API_KEY": secrets.token_hex(32), "SESSION_AUTH_TOKEN": secrets.token_hex(32),
}
lines, seen = [], set()
for line in open(path).read().splitlines():
    m = re.match(r"([A-Z0-9_]+)=", line)
    if m and m.group(1) in want:
        if m.group(1) in seen:
            sys.exit(f"duplicate {m.group(1)} line in the pack's miner.env.example")
        seen.add(m.group(1)); line = f"{m.group(1)}={want[m.group(1)]}"
    lines.append(line)
missing = set(want) - seen
if missing:
    sys.exit(f"the pack's miner.env.example lacks {sorted(missing)}")
open(path, "w").write("\n".join(lines) + "\n")
PY
  mv "$DIR/miner.env.new" "$DIR/miner.env"; chmod 600 "$DIR/miner.env"
  echo "ok  miner.env written (mode 600; secrets generated, not shown)"

  # local Compose override: the RPC node's network, and IPv4-first DNS on hosts without IPv6
  local ipv4first=0
  rm -f "$DIR/docker-compose.local.yml"   # written fresh below, so a resume never keeps an old network
  [ -n "$(ip -6 route show default 2>/dev/null || true)" ] || ipv4first=1
  if [ -n "$RPC_NET" ] || [ "$ipv4first" = 1 ] || [ "$PROFILE_ENABLED" = 1 ]; then
    ( umask 022
      echo "# Written by the POSTHUMAN miner kit."
      echo "services:"
      echo "  worker:"
      if [ "$ipv4first" = 1 ] || [ "$PROFILE_ENABLED" = 1 ]; then
        echo "    environment:"
        if [ "$ipv4first" = 1 ]; then echo '      NODE_OPTIONS: "--dns-result-order=ipv4first"'; fi
        if [ "$PROFILE_ENABLED" = 1 ]; then profile_env "${PRICE_MODE:-profit}"; fi
      fi
      if [ -n "$RPC_NET" ]; then
        printf '    networks: [default, flop-rpc]\nnetworks:\n  flop-rpc:\n    name: %s\n    external: true\n' "$RPC_NET"
      fi
    ) > "$DIR/docker-compose.local.yml"
  fi
  local files="-f docker-compose.miner.yml -f docker-compose.backend.yml"
  [ "$TUNNEL" = 1 ] || files="$files -f docker-compose.tls.yml"
  [ -e "$DIR/docker-compose.local.yml" ] && files="$files -f docker-compose.local.yml"
  cat > "$DIR/compose.sh" <<EOF
#!/usr/bin/env bash
# Docker Compose with this miner's files. Example: ./compose.sh ps   (never 'down -v'; never 'config' unfiltered)
# FLOP_RPC is dropped from the environment so that miner.env, not the calling shell, decides the worker's RPC.
cd "$DIR" && exec env -u FLOP_RPC docker compose --env-file miner.env $files "\$@"
EOF
  chmod 700 "$DIR/compose.sh"

  # 6. decode policy: written only if the finalized chain allowlists it (reads the chain, signs nothing)
  local out
  out="$(docker run --rm --network host -e FLOP_RPC="$PUBLIC_RPC" -v "$DIR/miner.env:/work/miner.env:ro" \
    -v "$DIR/decode-policy.mjs:/app/decode-policy.mjs:ro" --entrypoint node "$CLI" /app/decode-policy.mjs /work/miner.env)" \
    || die "could not confirm the decode policy (chain not reachable, or the policy is not allowlisted). Run this kit
again later: it resumes, and miner.env stays without a policy until then"
  [ -n "$out" ] || die "decode-policy.mjs returned nothing"
  OUT="$out" python3 -I - "$DIR/miner.env" <<'PY' || die "could not write the decode policy"
import os, re, sys
path = sys.argv[1]
new = {l.split("=", 1)[0]: l for l in os.environ["OUT"].splitlines() if re.match(r"[A-Z0-9_]+=", l)}
lines, done = [], set()
for line in open(path).read().splitlines():
    k = line.split("=", 1)[0]
    if re.match(r"[A-Z0-9_]+=", line) and k in new:
        line = new[k]; done.add(k)
    lines.append(line)
lines += [v for k, v in new.items() if k not in done]
open(path, "w").write("\n".join(lines) + "\n")
PY
  echo "ok  decode policy $(sed -n 's/^DECODE_POLICY_HASH=//p' "$DIR/miner.env") (allowlisted on chain)"
  "$DIR/compose.sh" config --quiet || die "the Compose configuration is invalid"
  if [ "$PROFILE_ENABLED" = 1 ]; then
    local mv; mv="$(mode_values "$PRICE_MODE")"; set -- $mv; [ "$2" = - ] && set -- "$1" "" "$3"
    "$DIR/compose.sh" config --format json | jq -e --arg e "$1" --arg b "$2" --arg s "$3" '.services.worker.environment |
      .SESSION_OFFER_MIN_ESCROW_FLOP == $e and (.SESSION_OFFER_BASE_MINER_FEES_FLOP // "") == $b and
      .MINER_MAX_CONCURRENT_SESSIONS == $s and .SESSION_OFFER_MAX_FEE_MULTIPLIER == "100" and
      .SESSION_DA_TIMEOUT_MS == "600000"' >/dev/null || die "worker profile mismatch"
    echo "POSTHUMAN profile, price mode $PRICE_MODE: min escrow $1 test FLOP, $3 slots, 100x fee ceiling, 600 s DA."
    echo "  Run the escrow gate in the same mode (flop/escrow-gate README, Price modes); switch with miner-mode.sh."
  fi
  echo "ok  $DIR/compose.sh ($files)"

  # optional: the backend alone, which signs nothing
  if [ "$START_BACKEND" = 1 ]; then
    "$DIR/compose.sh" up -d backend >/dev/null || die "the backend did not start (./compose.sh logs backend)"
    local i res="" code=0
    echo "... waiting for the backend to load the model (up to 15 min)"
    for i in $(seq 1 90); do
      # the backend's own key, read inside the container: it never reaches a command line
      res="$("$DIR/compose.sh" exec -T backend python3 -c 'import json, os, urllib.request as u, urllib.error as e
r = u.Request("http://127.0.0.1:8000/health", headers={"Authorization": "Bearer " + os.environ.get("INFERENCE_API_KEY", "")})
try:
    b = json.loads(u.urlopen(r, timeout=5).read() or b"{}"); print(200, b.get("model_identity"))
except e.HTTPError as x: print(x.code, None)
except Exception: print(0, None)' 2>/dev/null || echo "0 None")"
      code="${res%% *}"
      [ "$code" = 200 ] && break
      sleep 10
    done
    [ "$code" = 200 ] || die "the backend is not serving after 15 min (last /health answer: $code; ./compose.sh logs backend)"
    echo "ok  backend serves the model; model_identity ${res#* } (expect measured); cold start about $((i * 10)) s"
    [ "${res#* }" = measured ] || echo "WARNING: model_identity is not 'measured'; check ./compose.sh logs backend before you go on"
  fi

  local R="FLOP_RPC=$PUBLIC_RPC"
  cat <<EOF

Prepared $DIR. Nothing was signed, and the worker is not running.

Next, in a root shell (sudo -i). Read FLOP's README.md in $DIR first.
  cd $DIR && export FLOP_CLI="\$(sed -n 's/^FLOP_CLI=//p' miner.env)" && export CLI="\$FLOP_CLI"
  1. Create the miner account offline with the commands in README.md, section 1 (CLI is set above to the
     pinned image; do not run the README's earlier CLI= line, which picks :stable). Back up miner-key.json offline; never share it, the signer file or the phrase.
  2. Sponsorship: read https://faucet.flop.network/limits, then  $R DRY_RUN=1 ./sponsor.sh  (check the
     address on the DRY_RUN: line), then  $R ./sponsor.sh  once. Never retry in a loop; never run 'miner register'.
  3. Start right after sponsorship:  $R ./decode-policy.sh miner.env && ./compose.sh up -d
  4. Check: the worker log shows '[gpu] declared' and 'Endpoint ad ... published'; https://$HOST/session/info
     answers 401 from outside; then  ./self-check.sh$( [ "$TUNNEL" = 1 ] && echo " --no-tls" )
EOF
  [ "$TUNNEL" = 1 ] && echo "  Your tunnel must send https://$HOST to http://127.0.0.1:8645."
  if [ -n "$RPC_NET" ]; then
    echo "  The worker reads the chain through ws://$RPC_ALIAS:9944. Start it only once the node is in sync."
    echo "  self-check.sh cannot resolve that Docker name, so its genesis and chain items fail; for those, use the skill's"
    echo "  flop-miner-healthcheck.sh with --rpc wss://testnet.flop.network."
  fi
  echo "  Guide: https://hub.posthuman.digital/node-ops/flop-testnet/installation"
}

main "$@"
