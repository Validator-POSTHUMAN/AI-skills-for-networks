#!/usr/bin/env bash
# Integration test for apply.sh on a stub miner: a throw-away Compose project whose "worker" runs the pinned v0.1.865
# image with a small HTTP stub instead of the miner (no chain, no keys, no GPU, network only to pull the image).
# The stub evaluates the patch hooks from the mounted bundle, so the [tip]/[regbatch] lines come from the real code.
#   bash test/t-apply-mock.sh            (as a user in the docker group; removes its project and temp dir at the end)
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd); A="$HERE/apply.sh"
IMG='ghcr.io/flop-labs/flop-core/miner-worker:v0.1.865@sha256:6b0cacff793ea5d20e68031abad2313da648715be8e122477375004a5d81891c'
M=$(mktemp -d /tmp/wp-mock-XXXXXX); P=wpmock$$; pass=0
cleanup(){ [ -x "$M/compose.sh" ] && "$M/compose.sh" down -t 2 >/dev/null 2>&1; rm -rf "$M"; }
trap cleanup EXIT
fail(){ echo "FAIL: $*"; echo "--- last run:"; tail -15 "$M/run.log"; exit 1; }
ok(){ pass=$((pass+1)); echo "ok $*"; }
run(){ ( cd /tmp && BOOT_S=${BOOT_S:-60} bash "$A" "$@" ) > "$M/run.log" 2>&1; }
files(){ grep -o -- '-f [^ "]*' "$M/compose.sh" | awk '{print $2}' | tr '\n' ' '; }
wk(){ docker ps -q --filter "label=com.docker.compose.project=$P" --filter label=com.docker.compose.service=worker; }
env_of(){ docker inspect "$(wk)" --format '{{range .Config.Env}}{{println .}}{{end}}' | sed -n "s/^$1=//p"; }

HOOK_LINES=$(cat "$HERE"/hooks/hook-{fees,tip,turns,era,dead,regbatch}.js | wc -l)
mkdir -p "$M/stub"
printf 'COMPOSE_PROJECT_NAME=%s\n' "$P" > "$M/miner.env"
cat > "$M/docker-compose.miner.yml" <<EOF
services:
  worker:
    image: $IMG
    entrypoint: ["node", "/stub/server.mjs"]
    environment:
      SESSION_AUTH_TOKEN: stubtoken
      HOOK_LINES: "$HOOK_LINES"
    volumes:
      - $M/stub:/stub:ro
EOF
printf 'services:\n  backend:\n    image: %s\n    entrypoint: ["sleep", "infinity"]\n' "$IMG" > "$M/docker-compose.backend.yml"
printf 'services:\n  worker:\n    environment:\n      LOCAL_OVERRIDE: "1"\n' > "$M/docker-compose.local.yml"
cat > "$M/compose.sh" <<EOF
#!/usr/bin/env bash
cd "$M" && exec env -u FLOP_RPC docker compose --env-file miner.env -f docker-compose.miner.yml -f docker-compose.backend.yml -f docker-compose.local.yml "\$@"
EOF
chmod 700 "$M/compose.sh"
cat > "$M/stub/server.mjs" <<'EOF'
import fs from "node:fs"; import http from "node:http";
process.on("SIGTERM", () => process.exit(0));
const src = fs.readFileSync("/repo/sdk/miner-worker/miner-worker.mjs", "utf8").split("\n");
if (src[1]?.startsWith("globalThis.__flopFees")) { (0, eval)(src.slice(1, 1 + Number(process.env.HOOK_LINES)).join("\n")); console.log("stub: patched bundle"); }
else console.log("stub: stock bundle");
const E = process.env.FLOP_REG_BATCH_MAX;
if (E === "3") console.log("[regbatch] sending forceBatch of 2 registrations (1 channels), call 0x00");  // simulated batch, then broken
if (E === "3" || E === "5") { console.log("stub: simulated broken worker"); setInterval(() => {}, 1e6); }
else http.createServer((q, r) => { r.setHeader("content-type", "application/json");
  if (q.headers.authorization !== "Bearer stubtoken") { r.statusCode = 401; return r.end("{}"); }
  if (q.url === "/session/info") return r.end(JSON.stringify({ is_ready: true, image: { version: "0.1.865" } }));
  if (q.url === "/internal/signer-fence") return r.end(JSON.stringify({ fenced: false, fencePresent: false }));
  r.statusCode = 404; r.end("{}"); }).listen(8645);
EOF
docker image inspect "$IMG" >/dev/null 2>&1 || docker pull -q "$IMG" >/dev/null
"$M/compose.sh" up -d >/dev/null 2>&1; sleep 2
docker logs "$(wk)" 2>&1 | grep -q 'stub: stock bundle' || fail "stub did not start"

run install --dir "$M" --tip-hourly 41 --tip-max 0.4 --tip-cap 11 || fail "install"
[ "$(files)" = "docker-compose.miner.yml docker-compose.backend.yml docker-compose.worker-patch.yml docker-compose.local.yml " ] || fail "compose.sh list: $(files)"
docker logs "$(wk)" 2>&1 | grep -q '\[regbatch\] enabled' && [ "$(env_of FLOP_TX_TIP_HOURLY_MAX_FLOP) $(env_of FLOP_TX_TIP_UNIT_MAX_FLOP) $(env_of FLOP_TX_TIP_CAP_FLOP)" = "41 0.4 11" ] && [ "$(env_of LOCAL_OVERRIDE)" = 1 ] || fail "patched worker"
ok "install: patch mounted before the override, hooks loaded, override env kept"
run install --dir "$M" --tip-hourly 41 --tip-max 0.4 --tip-cap 11 && grep -q 'Nothing to do' "$M/run.log" || fail "idempotent"
ok "same settings again: nothing to do"
BOOT_S=15 run install --dir "$M" --tip-hourly 40 --batch-max 5 && fail "broken reconfigure passed"
grep -q 'worker recreated as before' "$M/run.log" && [ "$(env_of FLOP_REG_BATCH_MAX)" = 24 ] && grep -q '"24"' "$M/docker-compose.worker-patch.yml" || fail "reconfigure restore"
ok "failed reconfigure: files restored, worker back on the previous patch settings"
run install --dir "$M" --tip-hourly 40 --batch off && docker logs "$(wk)" 2>&1 | grep -q '\[regbatch\] disabled' || fail "batch off"
ok "batch off"
run remove --dir "$M" && fail "remove without 6 h passed"; grep -q 'remove needs 6 h' "$M/run.log" || fail "6 h message"
run remove --dir "$M" --force || fail "remove --force"
[ "$(files)" = "docker-compose.miner.yml docker-compose.backend.yml docker-compose.local.yml " ] && [ ! -e "$M/docker-compose.worker-patch.yml" ] \
  && docker logs "$(wk)" 2>&1 | grep -q 'stub: stock bundle' || fail "remove result"
ok "remove: refused before 6 h, --force back to stock"
BOOT_S=15 run install --dir "$M" --batch-max 5 && fail "broken first install passed"
grep -q 'worker recreated as before' "$M/run.log" && [ "$(files)" = "docker-compose.miner.yml docker-compose.backend.yml docker-compose.local.yml " ] \
  && docker logs "$(wk)" 2>&1 | grep -q 'stub: stock bundle' || fail "first-install restore"
ok "failed first install without batches: back to stock"
BOOT_S=15 run install --dir "$M" --batch-max 3 && fail "broken first install passed"
grep -q 'KEPT the patched worker' "$M/run.log" && grep -q -- '-f docker-compose.worker-patch.yml' "$M/compose.sh" && [ "$(env_of FLOP_REG_BATCH_MAX)" = 3 ] || fail "keep after batch"
ok "failed first install after a batch was sent: patched worker kept"
# heal the stub (the kept worker is the simulated broken one) before the next case
sed -i 's/FLOP_REG_BATCH_MAX: "3"/FLOP_REG_BATCH_MAX: "24"/' "$M/docker-compose.worker-patch.yml"
"$M/compose.sh" up -d --no-deps --force-recreate worker >/dev/null 2>&1; sleep 2
run install --dir "$M" --project "$P" --files "docker-compose.miner.yml docker-compose.backend.yml docker-compose.local.yml" --tip off || fail "--files install"
grep -q 'use this file list from now on' "$M/run.log" && [ "$(env_of FLOP_TX_TIP_MODE)" = off ] || fail "--files result"
ok "--files mode reconfigure"
run status --dir "$M" && grep -q 'FLOP_TX_TIP_MODE=off' "$M/run.log" || fail "status"
ok "status"
run install --dir "$M" --project "$P" --files "docker-compose.miner.yml docker-compose.backend.yml docker-compose.local.yml" --turns leaders && fail "leaders without offer env passed"
grep -q 'needs SESSION_OFFER_MIN_ESCROW_FLOP' "$M/run.log" && grep -q 'would be wrong; nothing changed' "$M/run.log" && ! grep -q 'waiting: signer' "$M/run.log" \
  && [ "$(env_of FLOP_TURNS_MODE)" = stock ] || fail "leaders precheck"
ok "--turns leaders without the offer env: refused before the wait, nothing changed"
echo "PASS $pass"
