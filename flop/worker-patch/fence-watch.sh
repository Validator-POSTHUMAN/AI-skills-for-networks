#!/usr/bin/env bash
# Signer-fence watcher for a FLOP miner worker (stock or patched).
#   bash fence-watch.sh [--container NAME] [--log FILE]
# If the worker reports fenced=true, it resolves every pending signer slot with the worker's own reconcile call:
# POST /internal/signer-fence {expectedFenceSha256, mode:"reconcile"}, one slot at a time. That only looks up the
# outcome of a transaction that was already signed; it never signs, restarts the worker or deletes the fence file.
# The session token stays inside the container. Logs only events (fenced, errors), not quiet checks.
# Exit: 0 clear or all reconciled; 1 error; 2 fenced without a fence hash; 3 every reconcile refused; 4 some refused.
# Run it every 3 minutes, e.g. with a systemd user timer (README "Fence watcher").
set -euo pipefail
C=""; LOG="$HOME/.local/state/flop-fence-watch.log"
while [ $# -gt 0 ]; do
  case "$1" in --container) C=${2:-}; shift 2 ;; --log) LOG=${2:-}; shift 2 ;; *) echo "unknown option $1"; exit 2 ;; esac
done
if [ -z "$C" ]; then
  C=$(docker ps --filter label=com.docker.compose.service=worker --format '{{.Names}}')
  [ "$(printf '%s\n' "$C" | grep -c .)" = 1 ] || { echo "found $(printf '%s\n' "$C" | grep -c .) worker containers; pass --container NAME"; exit 2; }
fi
mkdir -p "$(dirname "$LOG")"
out=$(docker exec "$C" node -e '
const u = "http://127.0.0.1:" + (process.env.SESSION_PORT || 8645) + "/internal/signer-fence";
const H = { authorization: "Bearer " + process.env.SESSION_AUTH_TOKEN, "content-type": "application/json" };
(async () => {
  const g = await (await fetch(u, { headers: H, signal: AbortSignal.timeout(15000) })).json();
  if (!g.fenced) { console.log(JSON.stringify({ fenced: false })); return; }
  const list = [...new Set([...(Array.isArray(g.pending) ? g.pending : []), g.fenceSha256].filter((x) => /^[0-9a-f]{64}$/.test(x ?? "")))];
  if (!list.length) { console.log(JSON.stringify({ fenced: true, action: "none", why: "no fence sha" })); process.exitCode = 2; return; }
  let bad = 0;
  for (const sha of list) {
    const r = await fetch(u, { method: "POST", headers: H, signal: AbortSignal.timeout(120000),
      body: JSON.stringify({ expectedFenceSha256: sha, mode: "reconcile" }) });
    const body = (await r.text()).slice(0, 400);
    console.log(JSON.stringify({ fenced: true, fenceSha256: sha, of: list.length, reconcileStatus: r.status, body }));
    if (r.status !== 200) bad++;
  }
  if (bad) process.exitCode = bad === list.length ? 3 : 4;
})().catch((e) => { console.log(JSON.stringify({ error: e.message })); process.exitCode = 1; });
' 2>&1) && rc=0 || rc=$?
if [ "$out" != '{"fenced":false}' ]; then printf '%s %s rc=%s\n' "$(date -u +%FT%TZ)" "$out" "$rc" >> "$LOG"; fi
exit "$rc"
