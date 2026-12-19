#!/usr/bin/env bash
# Exercise the installer renderer only. No containers, network access or host changes.
set -euo pipefail
cd "$(dirname "$0")"
bash -n install.sh
bash -n ../escrow-gate/install-gate.sh
bash -n miner-mode.sh
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
bash install.sh --print-profile > "$tmp/profile.yml"
cat > "$tmp/base.yml" <<'BASE'
services:
  worker:
    image: example/worker:test
    environment:
      UNRELATED: keep
      SESSION_OFFER_MIN_ESCROW_FLOP: "5"
BASE
sed -n '/^mode_values() {/,/^}/p; /^profile_env() {/,/^}/p' install.sh > "$tmp/render.sh"
sed -n '/^  if \[ .*ipv4first.*PROFILE_ENABLED.*then$/,/^  fi$/p' install.sh >> "$tmp/render.sh"
DIR=$tmp
for RPC_NET in '' test-rpc; do
  for ipv4first in 0 1; do
    for PROFILE_ENABLED in 0 1; do
      rm -f "$tmp/docker-compose.local.yml"
      source "$tmp/render.sh"
      args=(-f "$tmp/base.yml")
      if [ -e "$tmp/docker-compose.local.yml" ]; then
        args+=(-f "$tmp/docker-compose.local.yml")
      fi
      docker compose -p profile-test "${args[@]}" config --format json |
        jq -e --arg enabled "$PROFILE_ENABLED" --arg dns "$ipv4first" --arg net "$RPC_NET" '
        .services.worker as $w | $w.environment as $env |
        ($env.UNRELATED == "keep") and
        (($w.networks | has("flop-rpc")) == ($net != "")) and
        (($env.NODE_OPTIONS == "--dns-result-order=ipv4first") == ($dns == "1")) and
        (if $enabled == "1" then
          $env.SESSION_OFFER_MIN_ESCROW_FLOP == "8.5" and $env.SESSION_OFFER_BASE_MINER_FEES_FLOP == "0" and
          $env.MINER_MAX_CONCURRENT_SESSIONS == "32" and
          $env.SESSION_OFFER_MAX_FEE_MULTIPLIER == "100" and $env.SESSION_DA_TIMEOUT_MS == "600000"
        else
          $env.SESSION_OFFER_MIN_ESCROW_FLOP == "5" and
          $env.SESSION_OFFER_MAX_FEE_MULTIPLIER == null and $env.SESSION_DA_TIMEOUT_MS == null
        end)' >/dev/null
      if [[ $PROFILE_ENABLED == 1 && $ipv4first == 0 && -z $RPC_NET ]]; then
        tail -n +2 "$tmp/docker-compose.local.yml" | cmp - "$tmp/profile.yml"
      fi
    done
  done
done
echo "PASS: 8 profile, DNS and network combinations"

# every price mode renders the values miner-mode.sh uses
for m in aggressive cautious profit greedy; do
  bash install.sh --print-profile --mode "$m" > "$tmp/m.yml"
  want=$(bash miner-mode.sh --print-mode "$m" | grep -E '^(SESSION_OFFER_MIN_ESCROW_FLOP|SESSION_OFFER_BASE_MINER_FEES_FLOP|MINER_MAX_CONCURRENT_SESSIONS)=' | sort)
  got=$(docker compose -p profile-test -f "$tmp/base.yml" -f "$tmp/m.yml" config --format json |
    jq -r '.services.worker.environment | to_entries[] | select(.key|test("^(SESSION_OFFER_MIN_ESCROW_FLOP|SESSION_OFFER_BASE_MINER_FEES_FLOP|MINER_MAX_CONCURRENT_SESSIONS)$")) | "\(.key)=\(.value)"' | sort)
  [ "$got" = "$want" ] || { echo "FAIL: mode $m renders"; echo "$got"; echo "want"; echo "$want"; exit 1; }
done
! bash install.sh --print-profile --mode nosuch >/dev/null 2>&1 || { echo "FAIL: unknown mode accepted"; exit 1; }
echo "PASS: 4 price modes match miner-mode.sh"

# the override editor in miner-mode.sh: only the last compose file changes, the pack files stay byte-identical
J='{"SESSION_OFFER_MIN_ESCROW_FLOP":"0.1","SESSION_OFFER_BASE_MINER_FEES_FLOP":"0","SESSION_OFFER_FEE_COVERAGE_MULTIPLE":"","MINER_MAX_CONCURRENT_SESSIONS":"32"}'
EDITOR=$(sed -n "/^OVERRIDE_EDITOR=\$(cat <<'PY'\$/,/^PY\$/p" miner-mode.sh | sed '1d;$d')
[ -n "$EDITOR" ] || { echo "FAIL: editor not found in miner-mode.sh"; exit 1; }
L="$tmp/layout"; mkdir -p "$L"
printf 'services:\n  worker:\n    image: example/worker:test\n    environment:\n      MINER_MAX_CONCURRENT_SESSIONS: ${MINER_MAX_CONCURRENT_SESSIONS:-}\n      SESSION_OFFER_MIN_ESCROW_FLOP: "10"\n  gpu-inventory:\n    image: example/inv:test\n    environment:\n      SESSION_OFFER_MIN_ESCROW_FLOP: "10"\n' > "$L/docker-compose.miner.yml"
printf 'services:\n  backend:\n    image: example/backend:test\n' > "$L/docker-compose.backend.yml"
printf 'MINER_MAX_CONCURRENT_SESSIONS=16\n' > "$L/miner.env"
sum0=$(cat "$L/docker-compose.miner.yml" "$L/docker-compose.backend.yml" "$L/miner.env" | sha256sum)
n=0
for local in \
  'services:\n  worker:\n    environment:\n      NODE_OPTIONS: "--dns-result-order=ipv4first"\n' \
  '# kit\nservices:\n  worker:\n    environment:\n      SESSION_OFFER_MIN_ESCROW_FLOP: "8.5"\n      SESSION_OFFER_BASE_MINER_FEES_FLOP: "0"\n    networks: [default]\n' \
  'services:\n  backend:\n    environment:\n      X: "1"\n  worker:\n    networks: [default]\n' \
  'services:\n  worker:\n    ports: !override\n      - "127.0.0.1:8647:8645"\n' \
  ''; do
  printf "$local" > "$L/docker-compose.local.yml"
  args=(-p profile-test --project-directory "$L" --env-file "$L/miner.env" -f "$L/docker-compose.miner.yml" -f "$L/docker-compose.backend.yml" -f "$L/docker-compose.local.yml")
  h0=$(docker compose "${args[@]}" config --hash '*' | grep -v '^worker ' | sort)
  python3 -I -c "$EDITOR" "$L/docker-compose.local.yml" "$J" >/dev/null
  docker compose "${args[@]}" config --format json |
    jq -e '.services.worker.environment | .SESSION_OFFER_MIN_ESCROW_FLOP == "0.1" and .SESSION_OFFER_BASE_MINER_FEES_FLOP == "0"
      and .SESSION_OFFER_FEE_COVERAGE_MULTIPLE == "" and .MINER_MAX_CONCURRENT_SESSIONS == "32"' >/dev/null \
    || { echo "FAIL: editor layout $n"; cat "$L/docker-compose.local.yml"; exit 1; }
  [ "$(docker compose "${args[@]}" config --hash '*' | grep -v '^worker ' | sort)" = "$h0" ] || { echo "FAIL: layout $n changed another service"; exit 1; }
  [ "$(cat "$L/docker-compose.miner.yml" "$L/docker-compose.backend.yml" "$L/miner.env" | sha256sum)" = "$sum0" ] || { echo "FAIL: pack files changed"; exit 1; }
  n=$((n + 1))
done
printf 'services:\n  worker:\n    environment:\n      - A=1\n' > "$L/docker-compose.local.yml"
! python3 -I -c "$EDITOR" "$L/docker-compose.local.yml" "$J" >/dev/null 2>&1 || { echo "FAIL: list-form env accepted"; exit 1; }
echo "PASS: override editor on $n layouts, other services and pack files untouched, list form refused"
