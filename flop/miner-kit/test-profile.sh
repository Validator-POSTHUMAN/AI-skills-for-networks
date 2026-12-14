#!/usr/bin/env bash
# Exercise the installer renderer only. No containers, network access or host changes.
set -euo pipefail
cd "$(dirname "$0")"
bash -n install.sh
bash -n ../escrow-gate/install-gate.sh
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
sed -n '/^profile_env() {/,/^}/p' install.sh > "$tmp/render.sh"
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
          $env.SESSION_OFFER_MIN_ESCROW_FLOP == "10" and
          $env.SESSION_OFFER_MAX_FEE_MULTIPLIER == "100" and $env.SESSION_DA_TIMEOUT_MS == "300000"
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
