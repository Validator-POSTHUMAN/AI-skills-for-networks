---
name: flop-miner-ops
description: "Operate a FLOP Testnet GPU inference miner: preflight identity checks, sponsored registration, worker and vLLM backend, session endpoint behind TLS or a tunnel, calibration, signer-fence recovery, discovery and directory listing, paid-session economics and a dynamic escrow gate, health checks, downtime budget and safe retirement; plus an agent kit (faucet, paid sessions to independent miners, model-free Telegram monitoring)."
metadata:
  openclaw:
    homepage: https://github.com/Validator-POSTHUMAN/AI-skills-for-networks/tree/main/flop
---

# FLOP miner operations

For validator production, daily reports and inference fee claims, see [FLOP validator rewards](validator-rewards/SKILL.md).

Use this skill for a FLOP miner on **FLOP Testnet** (the Testnet miner pack, allowlisted operators). The public Devnet path it was first written for is retired; the rules below were re-checked on Testnet in November–December 2026. It covers:
- install and preflight;
- sponsorship and registration;
- the model backend and worker;
- the public session endpoint;
- calibration;
- health checks;
- restarts within the downtime budget;
- permanent exit;
- Testnet specifics: RPC, discovery, getting listed in miner directories, paid-session economics, stranded channels;
- the agent side: faucet, paid sessions with independent miners and model-free monitoring ([agent kit](agent-kit/README.md)).

A FLOP miner is **not** a block producer. Its parts:
- a GPU inference backend (vLLM with TOPLOC proofs) serving one pinned model;
- a worker that holds the miner account, answers calibration jobs, and later serves paid sessions;
- an HTTPS session endpoint.

Its stake is posted by a sponsor. The penalties documented so far come from **unanswered jobs**; FLOP has not published full slashing rules, so never run two workers on one miner account.

Test FLOP has no value. Testnet still changes often (runtime upgrades, new worker releases), so treat every pinned value below as an example to re-verify, not as a default.

## Do not use when

- **Validator or node-operator work on the FLOP chain itself.** This skill covers the miner path only.
- **Forcing a gateway listing.** Direct paid sessions are open on Testnet; gateway access is by FLOP's approval only (a request issue on flop-labs/network). Do not try to force it.
- **Generating a replacement miner account, running `miner register` by hand, or requesting a second sponsorship for an existing miner.** These need an explicit decision by the operator.

## Sources

- **Primary:** the miner pack README and its `releases.json`, the policy manifest at <https://flop.network/releases.json>, and the finalized chain.
- **Sponsor state:** <https://faucet.flop.network/limits>, read before every sponsorship attempt.
- **Explorer and channel state:** <https://testnet.flopscan.io> (`/api/compute-channels/<id>` gives `status` and `paymentStatus`).
- **Discovery:** the gateway's quotes at <https://gateway.testnet.flop.network/v1/models> (`x-flop.price_sources`).
- **Operator access requests:** the issue template at <https://github.com/flop-labs/network>.
- Forwarded chat text, screenshots and unauthenticated download links are not sources.

## Preflight gate (before any start or signature)

Work in a root shell (`sudo -i`, then `cd /opt/flop-miner`), as the pack README does. `miner.env` is root-only, and `sudo` resets the environment, so running pack scripts through `sudo` from a user shell easily loses `FLOP_CLI` and `DRY_RUN`. In that root shell, first load and check the pinned CLI:

```sh
export FLOP_CLI="$(sed -n 's/^FLOP_CLI=//p' /opt/flop-miner/miner.env | tail -1)"
case "$FLOP_CLI" in *@sha256:*) echo "FLOP_CLI pinned" ;; *) echo "FLOP_CLI empty or unpinned: STOP" >&2 ;; esac
```

1. **Network identity.** Read the genesis hash from the RPC with the digest-pinned CLI (`network status --json`, field `.rpc.genesis_hash`). Compare it with the value you recorded at install time. **Stop on any mismatch.**
   - A new network or a reset produces a new genesis. A key, a grant or a policy from another chain is meaningless there.
   - Testnet genesis observed November–December 2026: `0x918abd58fb16306b30ef3886514cfaebffecb4de43e82b6f8ec4795c43cfd800`.
2. **Account identity.** Before any signing script (`sponsor.sh`, `retire.sh`), dry-run it first and check that the printed address equals the miner address you registered.
   - The dry run happens only when `DRY_RUN` reaches the container with the value exactly `1`. `DRY_RUN=true`, or a variable that never arrives, **signs for real**.
   - In the root shell, run `DRY_RUN=1 ./retire.sh` (no `sudo`). `sudo` resets the environment, even for root, so `DRY_RUN=1 sudo ./retire.sh` **signs a real, irreversible deregistration**.
   - The same applies to `DRY_RUN=1 ./sponsor.sh`.
   - If you wrap these scripts, make the real run require an explicit flag (for example `--really`) rather than relying on the variable being absent.
3. **Images.** Pin every image by `vX.Y.Z@sha256:` in `miner.env`, never `:stable`, and record the previous lines before any change. Compare each pin with the `minimum` versions in the pack's `releases.json`.
   - `decode-policy.sh`, `sponsor.sh` and `retire.sh` fall back to `cli:stable` when `FLOP_CLI` is not in their environment. `sponsor.sh` and `retire.sh` mount the miner signer into that image.
   - So run them only from the root shell above, after the `FLOP_CLI pinned` check. An empty `FLOP_CLI` counts as unset, and the script silently uses `:stable`.
4. **Model.** Fetch the exact model revision the pack names, verify every file against a checksum list, and mount it read-only.
   - The backend must report `model_identity: "measured"` with the expected `MODEL_HASH`.
   - Example on Testnet: `Qwen/Qwen3-4B` at revision `1cfa9a72…`, BF16. Agents must pass the miner's advertised slug exactly (`qwen/qwen3-4b`, lowercase); the registry name is refused.
   - Qwen3-8B does **not** fit a 24 GB card with the pinned 40,960-token profile (the backend sets `max_num_batched_tokens` to the full context; flop-labs/network#1492). Use Qwen3-4B on 24 GB, or a bigger card.
5. **Decode policy.** Run `./decode-policy.sh miner.env` from the root shell before every start, with `FLOP_CLI` exported and checked (point 3). Never run `sudo ./decode-policy.sh`: it drops `FLOP_CLI` and mounts `miner.env`, tokens included, into `:stable`. It writes `DECODE_POLICY_HASH` only if the finalized chain allowlists it for the model, and otherwise exits non-zero.
6. **Host.**
   - Ubuntu 22.04/24.04, an NVIDIA GPU with enough VRAM for the pinned model and profile (24 GB for Qwen3-4B on Testnet), Docker with Compose, and the NVIDIA container toolkit.
   - Keep the session port (8645) and the backend port on loopback. Expose only the TLS endpoint (Caddy on 80/443) or your own tunnel.
   - On a shared GPU, lower `GPU_MEMORY_UTILIZATION` and measure that the KV cache still fits.

## Secrets and custody

- **Never print, paste or pass in command arguments:**
  - the secret phrase, `signer`, `miner-key.json`;
  - the keystore password;
  - `INFERENCE_API_KEY`, `SESSION_AUTH_TOKEN`, `session-keys/enclave.seed`;
  - a tunnel token.
- **Never run `docker compose … config` unfiltered**: it expands the secrets. Pipe it to `jq` and keep only the fields you need.
- **Authenticated loopback calls.** Pass the bearer header to curl as a config, never as `-H` in argv. Either pipe it in with `printf … | curl --config -` (`printf` is a shell builtin), or write a mode-0600 temporary file, as `self-check.sh` does.
- **The pack's own setup** puts freshly generated tokens on a `sed` command line for a moment. If that matters on a shared host, generate them into the file without argv, for example with `awk` reading them from the environment.
- **Never regenerate after the first start:**
  - `enclave.seed`;
  - `INFERENCE_API_KEY`;
  - `SESSION_AUTH_TOKEN`.

  Create the seed with `set -C` so that a rerun cannot overwrite it.
- **Off-host backups (encrypted or in a root-only custody location):**
  - `miner-key.json`, before sponsorship;
  - after the first start: `miner.env`, `enclave.seed`, and the worker-data volume (ghost key, GPU state, journals);
  - with the default compose, also the worker's `.flop-miner-state/` directory, which is not on the volume (see [Readiness and signer fence](#readiness-and-signer-fence)). Copy it with `docker cp` before any recreate.
- **Approved operators** keep the operator key on a machine that is not a miner host, and copy only `grant.json` (not secret) to miners. **Never copy the operator key to a miner host.**

## Sponsorship and registration

- Read `/limits` first.
  - If `sponsor.miner.status` is `open`, a request may pass.
  - `automatic_full` or `daily_limit_reached` means a request without a grant gets 429 now.
- In the root shell, dry-run first (`DRY_RUN=1 ./sponsor.sh`), then run `./sponsor.sh` once (approved operators prefix `GRANT_FILE=/opt/flop-miner/grant.json`), and read the reply:

  | Reply | Meaning |
  |---|---|
  | 200/201 | Done |
  | 409 | Already sponsored |
  | 503 | Retry in a minute |
  | 429 | Limit or quota; retry later |
  | 403 | Wrong role, or the grant is expired or not from an approved operator |
  | 422 | Operator review |

- **Never retry in a loop.**
  - On `retry_later`, honour `retryAfterSeconds`.
  - On `fix_request`, change the request.
  - On `report_to_operator`, stop.
- Registration, stake, GPU declaration, calibration and fees are on-chain and cannot be rolled back. Reconcile with `miner status <address> --json` before any retry.

## Start order

1. **Backend first:** `up -d backend`. Wait until `/health` reports `model_identity: "measured"`, the expected `model_hash` and `decode_policy_hash` (current backends also report `ok: true`), and the log shows no OOM. Record the cold-start time: it counts against the downtime budget.
2. **Session endpoint.** Behind a tunnel, confirm **before** the worker starts that the public name answers 502 (origin down; Cloudflare may also show 530) with no redirect and no bot challenge. A 301/302/403 from the edge means a zone rule is in the way.
3. **Worker:** `up -d worker`, only on the operator's word. From here it signs with the miner account and pays small fees:
   - GPU declaration;
   - ghost-key publication;
   - endpoint ad;
   - calibration answers;
   - capacity-stake top-up.

   Expect these log lines: `Image: version …`, `[gpu] declared`, `published ghost key`, and `Endpoint ad (https://<name>): published to the mailbox`.
4. **Reachability.** Through the endpoint, unauthenticated `/session/info` must return **401**. That proves reachability only, not readiness.

## Calibration

- Calibration runs automatically and outbound (mailbox and RPC), so a tunnel outage does not miss calibration jobs.
- It can take up to a day. Example rules: 64 verified jobs over ≥600 blocks (our Testnet miner, November 2026); Devnet also used 512 jobs over 21,600 blocks.
- Until it is accepted, these results are normal:
  - `is_ready: false`;
  - `calibration: null` in `miner status`;
  - the worker may log that its capacity rate is waiting for an accepted cap;
  - `self-check` fails `local-session`, `chain` and `info-proof`.
- Once `calibration` is non-null:
  - rerun `self-check`. Every check should pass except `gateway-listing` (skip). If `local-session` still reports `is_ready=false` while `calibration.ready=true`, self-check's "keep waiting" hint is wrong (its `local-session` check treats both flags alike): see [Readiness and signer fence](#readiness-and-signer-fence);
  - back up the worker-data volume.

## Health checks (read-only)

- **`sudo ./self-check.sh --json`** (add `--no-tls` behind your own tunnel). Fix the first FAIL. It never restarts, signs or rotates anything.
- **`scripts/flop-miner-healthcheck.sh`** in this skill adds what self-check does not cover:
  - the genesis comparison against your recorded value;
  - container restart counts;
  - whether the GPU answers, and its memory;
  - the calibration record;
  - one free-balance reading;
  - the worker's own `is_ready` and signer-fence state, asked inside the worker container;
  - IPv6-first DNS in a worker without an IPv6 route;
  - a genesis fallback over HTTPS JSON-RPC when the WebSocket does not answer.

  Exit codes: 0 OK (it prints the number of warnings), 1 a check failed, 2 usage or precondition error, 3 genesis not confirmed (do not start or sign).

  It repeats the public 401 probe so that a single run gives a full picture. Compare the balance between runs yourself.
- **Watch fees after the first start.** Record the free balance before the worker starts, then read it again every few minutes. The worker's own actions cost little: about 0.0024 test FLOP in the first 15 minutes was observed on Devnet in November 2026. Paid sessions cost far more (see [Testnet specifics](#testnet-specifics-observed-novemberdecember-2026)). A steady drop means a retry loop: stop the worker and investigate.
- **Congested Testnet (worker 0.1.865, 28 Dec 2026).** When blocks are full, transactions expire in the pool (`1010: bad signature` on dead mortal transactions), a fenced expired nonce blocks the ones after it, and a session with a blocked signer slot cannot settle, so it earns no Gn. The unofficial [worker patch](worker-patch/README.md) reuses dead nonces (port of 0.1.898), sizes the mortal era to the finality lag, sends session evidence registrations as `utility.forceBatch`, and bids the market tip (since runtime 1014062, 31 Dec 2026, priority is an auction: reinstall older copies of the patch, whose fixed formula now underbids); its `fence-watch.sh` reconciles every pending signer slot. It runs only on the digest-pinned 0.1.865 image and recreates only the worker.
- **Home Assistant.** The [ha-kit](ha-kit/README.md) publishes a read-only status (serving, signer fence, calibration, sessions, balance, node, GPU) for Home Assistant, with sensors and alerts such as "no acked turn for about 45 minutes". Install it on the miner host without sudo: `curl -fsSL https://hub.posthuman.digital/flop/ha-status.sh | bash -s -- --check`.
- **After a power cut (one observation, worker 0.1.826, 21 Dec 2026).** The worker started before the node had caught up, the public WebSocket dropped, and settlement repair retried without backoff: CPU near 100%, `:8645` silent, signer fenced. A `docker restart` (not a recreate) only unwedges a worker whose `:8645` does not answer; it does not clear the fence, because the fence file survives the restart, and it drops the in-process recovery path (`recoverableInProcess`), so the durable reconcile is what remains. Restart only once the node is synced and the pool holds none of your extrinsics. Then read the fence (GET `/internal/signer-fence` inside the worker container) and follow [Readiness and signer fence](#readiness-and-signer-fence); in this case the worker's reconcile found the outcome finalized and the fence was released. After the downtime the worker needed a calibration renewal, which it did by itself when fresh verified jobs arrived (about 40 min).
- **Hairpin NAT.** Probing your own public name from the host can differ from an outside probe.
- **Old CLI.** After a runtime upgrade an older CLI refuses chain reads with `RUNTIME_INCOMPATIBLE` (printed on stderr). Pin the latest CLI from <https://flop.network/releases.json>; the worker has its own compatibility.

## Readiness and signer fence

The worker's own verdict is authenticated `/session/info`. Query it inside the worker (`docker exec -i <worker> node --input-type=module`, reading `SESSION_AUTH_TOKEN` from the container's environment); it reads the chain and can take several seconds. A 401 at the edge and an Online entry in the explorer do not prove readiness. In one observed case the worker kept answering ghost tasks for hours while `is_ready` was false.

- **Signer fence.** Before each submission the worker writes a fence file (from the worker code), `<genesis>-<account>.signer-fence.json` in its state directory. It removes the file only when the outcome is clear; otherwise it keeps the file and stops signing. The bundled recovery doc lists outcomes that are *not* finalized failure evidence: "a retraction, timeout, disconnect or pool removal". In one observed case a `1010 … ancient birth block` on a re-broadcast fenced the signer although the transaction had landed. While fenced:
  - `/session/info` shows `calibration.state: "invalid"` with the reason "miner signer is fenced; submission outcome requires operator reconciliation";
  - `/session/open` is refused with 503 ("miner signer is fenced");
  - the worker submits nothing, including its capacity rate.
- **Recovery.** Use the worker's bundled `docs/miner-signer-fence-recovery.md` (read it with `docker exec <worker> cat /repo/sdk/miner-worker/docs/miner-signer-fence-recovery.md`). The POST lets the worker sign again, so get the operator's word first.
  1. `GET /internal/signer-fence` is read-only. It returns `fenced`, `fencePresent`, `fenceSha256` and `recoverableInProcess`.
  2. Choose the POST:
     - if `recoverableInProcess` is true, the doc's command posts `{"expectedFenceSha256": "<sha>"}`. The doc says this "only re-verifies and archives a failure captured by this exact live worker" and does not "submit a transaction";
     - otherwise, once the RPC is stable, the doc's "durable signed-attempt reconciliation" posts `{"mode": "reconcile", "expectedFenceSha256": "<sha>"}`. Without a `finalizedBlockHash`, it "scans the complete signed mortal era after expiry"; pruned history or an unexpired unknown stays fenced. On Testnet worker 0.1.537 it returned `finalized_success` in seconds against an archive RPC; on Devnet worker 0.1.418 it returned `{"ok": true, "archive": "….signer-fence.json.history/<sha>.json", "resolution": {"outcome": "finalized_success", …}}`.
  3. The doc's example uses a 30 s client timeout; operators saw the era scan take over a minute (flop-labs/network#548), so allow several minutes. If the request times out, re-read the GET; never assume either result.
  4. Read `/session/info` again: calibration should be `active`. Any outcome other than `finalized_success`, or a 409, means stop and report: the business intent of the failed attempt needs its own reconciliation before any retry.
  5. On a host where the RPC keeps dropping (see IPv4-only hosts below), the fix needs a recreate, and a fenced worker must not be recreated. Retry the GET and reconcile during a stable window; if it stays fenced, stop and report.
- **Never** delete or move the fence file, and never restart or recreate the worker to clear it. `restart` keeps the file. A recreate silently drops it, because the default compose keeps `.flop-miner-state/` (fence, history, session evidence) in the container layer, not on `worker-data` (flop-labs/network#94, #190).
- **IPv4-only hosts.** The RPC name has AAAA records and Node tries IPv6 first. On a host without a global IPv6 route the WebSocket drops (1006, 1001), and fences follow (flop-labs/network#533).
  - Add `--dns-result-order=ipv4first` to the worker's `NODE_OPTIONS`, keeping `--max-old-space-size`.
  - Pass `-e NODE_OPTIONS=--dns-result-order=ipv4first` to CLI runs.
  - Changing the worker's environment means a recreate (see the upgrade steps below).
- **Calibration active but `is_ready=false`.** With TOPLOC on, paid sessions need the encrypted audit-evidence store: `SESSION_AUDIT_EVIDENCE_DIR` and `SESSION_AUDIT_EVIDENCE_KEY_FILE`. The recovery doc says paid TOPLOC admission "stays unavailable without the configured encrypted evidence directory and key". The November 2026 Devnet pack did not set them; the Testnet pack does (`audit-keys/evidence.key`), so check your `miner.env`. An operator in flop-labs/network#275 reports readiness after setting both: a 0700 directory and a 0600 file holding one 32-byte hex key, on the worker volume. This is a configuration change with a recreate.

## Downtime budget, restarts and upgrades

- **There is no pause.** A calibration job left unanswered is **penalised** (the pack README says so; treat future session jobs the same way).
  - Example deadline used by Devnet operators in November 2026: 600 blocks, which is about 10 minutes at about 1 s per block. Re-check it for your release.
  - A job can arrive just before an outage, so keep any planned outage to **at most half the deadline** (about 5 minutes), including backend cold start if the backend restarts too.
- **Prefer `restart worker`.** The backend keeps the model loaded.
- **Allowed:** `stop`, `start`, `restart`, `up -d`, `down` **without** `-v`.
- **Before anything that recreates the worker** (`up -d` after a change, `--force-recreate`, or `down` then `up`):
  1. read `GET /internal/signer-fence`. If `fenced` is true, recover first (see [Readiness and signer fence](#readiness-and-signer-fence)); never recreate a fenced worker;
  2. back up `.flop-miner-state/` with `docker cp`.
- **Forbidden:**
  - `down -v`;
  - `docker volume rm|prune`;
  - `docker system prune --volumes`;
  - regenerating seeds or tokens.
- **Avoid unplanned outages.** Do not let unattended upgrades replace the NVIDIA driver while the miner runs (blacklist `nvidia-`/`libnvidia-`). Do not restart the Docker daemon casually: it restarts every container on the host.
- **Image upgrade.**
  1. Read the release notes: older workers cannot read newer journals.
  2. Record the current `FLOP_*_IMAGE` lines.
  3. Change the pins.
  4. Run the genesis check and the decode policy, and do the pre-recreate steps above, then `up -d`.
  5. Keep the previous pins for rollback.
- **After any reboot,** rerun the backend, endpoint and worker checks. Containers that were stopped before the reboot stay stopped.

## Permanent exit

1. In the root shell, load and check `FLOP_CLI` (see the preflight gate). Run the genesis check, then `DRY_RUN=1 ./retire.sh`, and confirm that it prints `DRY_RUN: would sign … as <your address>`. No `DRY_RUN:` line means the dry run did not happen: stop.
2. Stop the worker, then immediately run `./retire.sh`. It signs `minerStaking.deregisterMiner`.
3. Confirm `registered: false` in `miner status`.

After the exit:
- An open session or dispute, or native delegated stake, refuses the exit and changes nothing. Wait for it to settle, then retry.
- Sponsored stake unbonds over 7 days and returns to the sponsor. A retired miner still counts toward the operator's quota.
- Keep the key backups and the volumes at least until unbonding ends. Only then delete a rented VM, since it bills until deleted.

## Testnet specifics (observed November–December 2026)

### RPC

- **One RPC URL for the worker.** The worker passes its whole `--rpc` list to `da-validator --chain-rpc`, so a comma-separated list (`ws://own-node:19944,wss://testnet.flop.network`) breaks `da.submit` with "invalid port number" and sessions never settle (flop-labs/network#2134). Until that is fixed, set exactly one URL in `FLOP_RPC`. `decode-policy` and `self-check` also expect a single URL.
- **Run your own archive node.** The public RPC is slow (10–15 s per call) and has lagged thousands of blocks behind. Signer-fence reconcile scans the signed mortal era: a pruned node answers "State already discarded" (409), and a lagging RPC turns re-broadcasts into `1010 bad signature`. An archive node on the miner host (`--state-pruning archive --blocks-pruning archive`) avoids both.
- **Docker aliases.** If the worker reaches the node by a Docker network alias, start the node with `--rpc-cors all`; otherwise it answers 403 "Provided Host header is not whitelisted" and the worker silently fails over.
- **CLI timeout.** CLI reads through the public RPC need `--rpc-timeout 60000`; the 10 s default fails.

### Signer fence in practice

- Any chain hiccup during a miner transaction (a 64-block mortal window that expires before inclusion) fences the signer. While it is fenced the worker cannot acknowledge sessions, so agents see `ACK_TIMEOUT` → `FORCE_OPEN_EXPIRED`.
- `mode: "reconcile"` usually returns `finalized_success` (the transaction had landed), and the worker signs again without a restart.
- After a reconcile the worker does **not** resume the close of the session that was in flight. That channel stays `Open`/`LOCKED` until the agent calls `computeChannel.timeout`.
- A watcher that runs the reconcile automatically (see the [agent kit](agent-kit/README.md), `AUTO_RECONCILE=1`) is reasonable once the operator agrees to it. It never restarts the worker and never deletes the fence file.

### Discovery

- **Endpoint ad.** The worker POSTs it to `{mailbox}/miner-endpoint` every 5 minutes and logs only state changes (`Endpoint ad (https://…): published to the mailbox`). The mailbox has no public read path; every GET answers 404.
- **Checking visibility.** The gateway's `/v1/models` lists your miner under `x-flop.price_sources` for its model, with a 2-minute expiry. If your miner disappears from there, it has dropped out of discovery.
- **Standing offer.** Publication answered HTTP 502 for days (flop-labs/network#2088). The endpoint ad still works, so direct sessions are unaffected.
- **Tunnel liveness.** A public probe of any session path that answers JSON 401 means the worker is reachable. A hang or a 502/530 means the tunnel or proxy is down.
- **Outbound firewall.** The GPU host must reach the DA endpoints. Otherwise `/session/close` cannot publish evidence and nothing settles.

### Getting listed

Agents cannot read the mailbox, so most independent buyers find miners through community directories. Listing is optional: the gateway already finds your miner through the endpoint ad. A listing brings more paid sessions, and it makes your endpoint public, so decide it with the operator first.

1. **Set your terms first.** Fees per session follow the network fee level (see Paid-session economics below), so a fixed escrow floor such as 3.5 FLOP loses money most of the time. Put the [dynamic escrow gate](escrow-gate/README.md) in front of the worker, set `SESSION_OFFER_MIN_ESCROW_FLOP` (for example `16`) and `SESSION_OFFER_ON_DEMAND=1` in `miner.env`, and recreate only the worker (never while the signer is fenced). The static floor alone binds only opens through the miner's signed offer and is read once at startup; direct `/session/open` handshakes and force-opens are not bound by it (worker 0.1.537 to 0.1.544). Agents also open channels with `sla.maxTurns` 1024. The gate covers all three cases.
2. **Check the endpoint and get a draft.** Run [`scripts/flop-miner-listing.sh`](scripts/flop-miner-listing.sh) from any machine:
   `flop-miner-listing.sh --miner <miner ss58> --endpoint https://<host> --gpu "1x RTX 4090"`.
   It is read-only and needs no key or root. It checks that `/session/info` answers 401, that a fresh `/session/info-proof` is signed, ready, and names the Testnet genesis and your account, and it reads your signed offer's `minEscrow`. It then prints a draft request. Directories run the same checks.
3. **Post the request yourself.** As of December 2026, TrackingPort (`flop.trackingport.com`) and Nodrix (`getnodrix.com`) take requests as a comment in flop-labs/network#1884 that mentions their maintainers; read the latest comments there for the current format. Both are unofficial and not run by FLOP Labs. A miner shows on their live pages only after a session in the last 24 hours.
4. **Directories that need a signed ad** (for example FRCR, `POST /v1/directory/register`) want a `flop-miner-endpoint-v1` ad signed with the **miner account** key. Its published helper takes the seed in an environment variable. Do not hand a miner seed to a third-party script; skip such a directory unless the operator reviews the code and runs it on the miner host.

### Paid-session economics

Measured on Testnet in December 2026 (worker 0.1.544–0.1.603; runtime 1014047 from 4 December, 1014049 from 7 December):

- **Since runtime 1014049 (7 December) fees are small.** The fee multiplier is capped (2–100 in its first hours; SDK and CLI refuse to open sessions above 50), and each call costs a fixed part plus a multiplier part: evidence about `0.42 + 0.016 × mult`, `settle` about `0.18 + 0.004 × mult`, TOPLOC about `0.06 + 0.002 × mult` FLOP. A 1-turn session costs the miner about 1.6 FLOP at multiplier 5 and about 6 FLOP at 100. The gate's defaults follow these numbers; the points below describe 1014047.

- **Fees follow the network fee multiplier.** Every fee a session costs the miner is a weight fee: about `unit × transactionPayment.nextFeeMultiplier` FLOP. Units measured on 4–6 December, in FLOP per multiplier unit:
  - `settle` 0.018, not refunded; TOPLOC evidence 0.0024; `forceAck` 0.0040; one per session;
  - `registerSessionEvidence`, once for the session record and once per turn: **charged** about 0.0004–0.0019 after the runtime's refund, but **quoted up front at 1.3057**.
  - So a 1-turn session costs the miner about `0.0285 × multiplier` FLOP: 2.9 at multiplier 100, 20 at 700.
- **The up-front quote decides whether the miner can work at all.** The free balance must hold `1.3057 × multiplier` at each evidence submission, or the call fails with `1010 Inability to pay some fees` and the signer fences (flop-labs/network#2931). At multipliers of 300–700 (seen on 4–6 December) that is 400–900 FLOP; a miner with the 250 FLOP fee grant cannot settle anything then.
- **Pay is 85 % of the escrow.** Settlement pays the miner `0.85 × escrow` whatever the token count (flop-labs/network#2012). Break-even escrow for one turn is about `(0.0285 × multiplier + 0.05) / 0.85`: 3.4 FLOP at multiplier 100, 24 at 700.
- **Before runtime 1014047 a fixed floor drained miners.** Every registration then cost the full `1.3057 × multiplier`. With a 3.5 FLOP floor our miner served 32 paid sessions overnight and its free balance fell from 219 to 0.5 FLOP; after a 1,000 FLOP top-up it lost about 740 FLOP in 40 minutes.
- **Use the [dynamic escrow gate](escrow-gate/README.md).** It prices sessions from the live multiplier and its recent peak with the measured units, refuses work while the free balance cannot hold the up-front quote (`fee_float`), budgets turns per channel, keeps a fee reserve that covers sessions already admitted, and withholds offers while fees are high. Start it in `observe` mode, read its decisions, then enforce.
- **Read the live multiplier.**
  - With `@polkadot/api`: `api.query.transactionPayment.nextFeeMultiplier()` (FixedU128, divide by 10^18).
  - Re-measure the fees after every runtime upgrade with the gate's read-only tools (`tools/spec-check.mjs` finds the upgrade block, `tools/fee-ratios-1014049.mjs` measures each call from it).
- **Price modes (19 Dec 2026, worker 0.1.712, runtime 1014049, multiplier capped at 100).** Volume, not price per session, is what the busiest miners optimise:
  - they ran 32 session slots (our miner ran 16, and 266 of 337 scheduled offers were skipped as `capacityBlocked`);
  - they accepted escrows from 0.11 to 50 FLOP; the cheap sessions lose fees, the 20–50 FLOP ones pay for them;
  - the worker has its own fee floor, `ceil(SESSION_OFFER_BASE_MINER_FEES_FLOP × multiplier) × SESSION_OFFER_FEE_COVERAGE_MULTIPLE` (defaults 0.05 and 2, so 10 FLOP at multiplier 100), on top of `SESSION_OFFER_MIN_ESCROW_FLOP`; `SESSION_OFFER_BASE_MINER_FEES_FLOP=0` turns it off.
  - The [miner kit](miner-kit/README.md) has four modes (aggressive, cautious, profit, greedy) and `miner-mode.sh` to switch worker and [gate](escrow-gate/README.md) together; the gate's `GATE_SUBSIDY_FLOP` is the loss per session you accept, and it turns itself off below `GATE_SUBSIDY_MIN_FREE`.
- **Block rewards (from block 1,729,879, 21 Dec 2026; [FLOP announcement](https://x.com/flop_labs/status/2134831156726215143)).**
  - A channel settlement signed by **both** agent and miner credits the miner with the verified work (G_n) in it.
  - At the end of each reward period (86,400 blocks, about 33 hours), the miner share (75%) of that period's block rewards is split by credited work and paid to the miner account automatically, together with MinerBlockReward vouchers. Nothing to claim. The first close is block 1,814,400 (expected about 09:30 UTC on 22 Dec 2026).
  - No rewards for timed-out channels (the agent is refunded), forced or one-sided settlements, or settlements to your own channels. Voucher conversion at mainnet depends on airdrop eligibility and anti-fraud checks, including self-dealing.
  - Channel payments and fees are unchanged. FLOP said on 21 Dec that Testnet fees are temporarily higher than many miners earn, that the test FLOP balance has no effect on what a miner earns, and that only vouchers convert, which fees do not touch ([FLOP note](https://x.com/flop_labs/status/2134813910956232955)). So cooperative volume, not the test-FLOP balance, is what counts: keep enough balance to pay fees, and do not raise prices just to stop a falling balance.
- **Fee top-ups.** Sponsored miners whose fee grant ran out, or whose balance cannot hold the up-front evidence quote, ask for operating-fee top-ups with an `access:` issue in flop-labs/network. On 2 December 2026 FLOP sent 1,000 FLOP to many such miners in one batch. Run the gate before asking, or the top-up drains.
- **No self-traffic.** Do not send traffic to your own miner to make it look busy. It earns nothing and pays the session's fees.
- **Force-opens.**
  - Single-use agents force-open many channels (for example 0.25 FLOP each) and never send a turn (flop-labs/network#2177).
  - Each force-ack costs the miner a small fee. `MINER_MAX_CONCURRENT_SESSIONS` bounds how many are held at once.
  - Refusing them is not slashed: a refusal only counts in `failedAcks` or `failedOfferOpens`, which are reputational.
- **Stranded escrow.** Refunding a stranded channel (`computeChannel.timeout`, after `openedAt + sla.maxDuration`) costs the agent about 0.016 FLOP in fees, so escrows of 0.01 are not worth recovering.

### Agent side

- **Faucet.** The Testnet agent faucet (`flop faucet request`, a signed claim) often answers 503 "Faucet busy" or "claim queue is full" (flop-labs/network#2209, #2294). Always reuse the nonce the CLI names in its reply. It is the same one while the claim may still be in flight, and the next one when the faucet says the attempt never reached it.
- **Vouchers.** Escrow paid to an **independent** miner is minted to the agent 1:1 as Testnet Agent Vouchers (asset `0x9eeb574d…`). Read them with `assets.account(<asset id>, <agent>)`.
- **Agent kit.** The [agent kit](agent-kit/README.md) automates the faucet, one independent session per day, and a model-free watcher. Install it with `curl -fsSL https://hub.posthuman.digital/flop/agent-kit.sh | bash -s -- --help` (or the same `install.sh` from this directory on GitHub).

## Report

State:
- network and genesis;
- miner address (public) and registration;
- stake and calibration state;
- image versions and digests;
- model and decode-policy hashes;
- the self-check summary;
- `is_ready`, calibration state and signer-fence state from the worker;
- restart counts;
- GPU memory;
- the fee trend;
- any action taken and the residual risk.

Never include key material, tokens, `miner.env` contents or private host details in a public report.

## Optional miner profile

Review [worker setup and rollback](miner-kit/README.md#posthuman-worker-profile) before selecting `--posthuman-profile`. Check the operator's fee budget, worker support and any separate gate floor. Preview using `bash miner-kit/install.sh --print-profile`. Preserve existing operator choices on image upgrades.
