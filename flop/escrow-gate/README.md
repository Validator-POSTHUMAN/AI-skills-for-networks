# Dynamic escrow gate for a FLOP miner

A small HTTP proxy in front of the miner worker's session port. It refuses sessions whose escrow cannot pay
for the evidence fees at the current network fee level, so the miner's fee balance is not drained.

## Why a fixed floor is not enough

Measured on Testnet, December 2026 (worker 0.1.544):

- **Cost.** Each `computeChannel.registerSessionEvidence` costs `1.3057 × NextFeeMultiplier` FLOP.
  - The fee is almost all weight fee; the length fee is negligible.
  - A session registers once for the session record and once per turn: two registrations for one turn.
- **Pay.** Settlement pays the miner **85 % of the escrow**, whatever the number of tokens.
- **Multiplier.** `transactionPayment.nextFeeMultiplier` moved between about 3 and 23 within one day. It went from 4 to 23.5 in about 1,000 blocks.

| Multiplier | Miner cost per 1-turn session | Break-even escrow | With ×1.5 margin |
|---|---|---|---|
| 1 | 2.9 FLOP | 3.4 | 4.9 |
| 3.5 | 9.4 | 11 | 16 |
| 10 | 26 | 31 | 46 |
| 23 | 60 | 71 | 106 |

**What went wrong with a fixed 3.5 FLOP floor.**
- On the night of 1–2 December, a 4090 miner's free balance fell from 219 to 0.5 FLOP while it served 32 paid sessions. On 2 December it lost about 740 FLOP in 40 minutes.
- When the balance cannot pay the next registration (`1010 Inability to pay some fees`), the signer fences and the miner stops serving.

**What a static floor does not cover.**
- `SESSION_OFFER_MIN_ESCROW_FLOP` only binds opens through the miner's signed offer, and it is read once at startup.
- Direct and forced opens are not bound by it.
- Agents also open channels with `sla.maxTurns` of 1024, which can register far more evidence than one turn.

## What the gate does

Everything is passed through unchanged: streaming, headers, status codes. Request and response bodies are
never logged. The gate acts only on these endpoints:

| Request | Gate decision |
|---|---|
| `POST /session/open` | Reads the channel on chain (`computeChannel.channels`: escrow, `sla.maxTurns`, `sla.maxDuration`). Turn budget = `floor((0.85 × escrow − overhead) / (1.3057 × pricing multiplier)) − 1`, capped at `maxTurns` and at what the fee reserve can still carry. Answers **402** with `minEscrowFlop` when the escrow pays for less than one turn, and **503** (retry later) when the reserve cannot carry one more turn after the fees still owed by admitted sessions. |
| `POST /session/turn` | **402** once the channel has used its turn budget. |
| `POST /session/offer` | **503** while the dynamic floor is above the static offer floor, or the reserve is short. |
| `POST /session/close` | Passed; the session stops counting against the reserve. |

- **Pricing multiplier** = `max(current × GATE_MARGIN, highest multiplier of the last GATE_PEAK_BLOCKS blocks)`.
  - It is read at the best head on every block.
  - Fees are charged when the registration is included, up to `sla.maxDuration` after the open, so the gate prices with the recent peak rather than the current value.
- **Bookkeeping.** A session or turn is counted the moment it is admitted, and uncounted if the worker does not accept it. Concurrent opens therefore see each other's owed fees. A repeated open of an admitted channel keeps its budget.
- **State.** Admitted sessions are kept in `state/sessions.json` until they close, or until `sla.maxDuration` plus 5 minutes has passed, so a restart keeps the owed-fee reserve. On start the gate also backfills the peak window from the chain, sampling every 50 blocks.
- **Fail-open.** The gate listens before it connects to the RPC. While it has no fresh chain view (no RPC, no new head for `GATE_STALE_MS`, or a channel read slower than `GATE_CHAIN_TIMEOUT_MS`), it passes requests, so an RPC outage never takes the miner offline. The worker cannot settle without an RPC anyway.

**Consequences of refusing.**
- A refused open is not slashed. It raises the reputational counter `failedOfferOpens` (signed offers that time out) or `failedAcks` (force-opens left unacknowledged).
- The agent gets its escrow back at timeout.
- At high fees the miner simply serves nothing, which is cheaper than serving at a loss.

## Settings (environment)

| Variable | Default | Meaning |
|---|---|---|
| `GATE_MINER` | required | miner SS58 address (balance is read for it) |
| `GATE_UPSTREAM` | required | worker URL from the gate, e.g. `http://<worker container>:8645` |
| `GATE_RPC` | required | WebSocket RPC; your own archive node is best (the public one answers in 10–15 s) |
| `GATE_MODE` | `observe` | `observe` logs `would_refuse` and passes everything; `enforce` refuses |
| `GATE_MARGIN` | `1.5` | multiplier safety factor |
| `GATE_PEAK_BLOCKS` | `1200` | peak window, about one `maxDuration` at ~1 s blocks |
| `GATE_RESERVE` | `40` | FLOP kept free so the signer never fences on fees |
| `GATE_STATIC_OFFER_FLOOR` | `16` | must equal `SESSION_OFFER_MIN_ESCROW_FLOP` in the worker env |
| `GATE_FEE_UNIT` | `1.3057` | FLOP per registration at multiplier 1; re-measure after runtime upgrades |
| `GATE_PAYOUT` | `0.85` | miner share of the escrow at settlement |
| `GATE_OVERHEAD` | `0.25` | other per-session fees (open, TOPLOC, settle) |
| `GATE_STALE_MS` | `60000` | no new head for this long → treated as no chain view |
| `GATE_CHAIN_TIMEOUT_MS` | `3000` | channel read timeout on `/session/open` |
| `GATE_TTL_GRACE_MS` | `300000` | an admitted session is kept this long after its `sla.maxDuration` |
| `GATE_MAX_BODY` | `8388608` | larger request bodies are passed through unparsed |
| `GATE_PORT` / `GATE_STATE` | `8645` / `/state/sessions.json` | listen port and state file |

## Install (Docker Compose miner)

1. **Get the code and its dependencies.** Copy this directory to the miner host, then run `npm ci` in it. This installs `@polkadot/api` 17.0.2 from the lock file. For example:
   `docker run --rm -u $(id -u):$(id -g) -e npm_config_cache=/tmp/c -v $PWD:/w -w /w node:24-alpine npm ci`
2. **Check the gate can reach your RPC node from Docker.** For example, a node reachable as a Docker network alias.
   - Note: from a network where the node is not reachable, `@polkadot/api` just reconnects forever (`1006 Abnormal Closure`).
   - The node must allow the gate's Host header (`--rpc-cors all` when reached by alias).
3. **Describe your setup.** Fill in the variables at the top of [`install-gate.sh`](install-gate.sh), then run it as root without arguments. The override file must exist and be the last file in `COMPOSE_FILES`; it may hold just `services:`.
   - This is a dry run: it checks the signer fence and the worker's current port binding and prints the plan.
4. **Apply.** `sudo bash install-gate.sh --apply`. It then:
   - backs up your env file and compose override;
   - sets the static offer floor;
   - moves the worker to `127.0.0.1:8647` with `ports: !override`;
   - recreates only the worker;
   - starts the gate on the port your tunnel targets;
   - checks the public endpoint and prints a rollback command.
   Sessions in flight during the worker recreate are dropped.
5. **Watch it in `observe` mode for a while.** Run:
   `docker logs -f flop-escrow-gate | grep -E 'would_refuse|"pass"|status'`
6. **Switch to enforce.** Do not re-run the installer: it refuses when the gate already exists. Instead, recreate only the gate container with the same settings and `GATE_MODE=enforce`:
   - `docker inspect flop-escrow-gate --format '{{json .Config.Env}}'` shows the settings to keep;
   - `docker rm -f flop-escrow-gate`;
   - then run the `docker create …` line from `install-gate.sh` step 2 with `-e GATE_MODE=enforce`, `docker network connect` if you use two networks, and `docker start flop-escrow-gate`.
   The endpoint is down for the few seconds between `rm` and `start`.

Your local tools that reach the worker with `docker exec … 127.0.0.1:8645` are unaffected, because that is the container's own port.

## Checks

- **Identical answers.** Through the gate and directly from the worker (`127.0.0.1:8647`), these must match:
  - `GET /session/info` (401);
  - `POST /session/info-proof` with the same challenge (identical apart from the signature);
  - `POST /session/offer`.
- **Status line.** Every 5 minutes the log has a `status` line with `mult`, `pricing`, `floor`, `free`, `active` and `owed`.
- **Logged decisions.** Every open decision is logged with `escrow`, `maxTurns`, `floor` and `allowedTurns`. A refused open looks like this:
  `{"ev":"/session/open","decision":"refused","why":"escrow_below_dynamic_floor","escrow":7.32,"maxTurns":1,"floor":72.86,...}`

## Rollback

`install-gate.sh --apply` prints the exact command. It does the following:
1. removes the gate container;
2. restores the env file and the override from the `*.bak-pre-gate-*` copies;
3. recreates the worker.

The tunnel needs no change; it targets the same port.

## Limits

- The fee constants are measurements, not protocol constants. Re-measure `GATE_FEE_UNIT` after a runtime upgrade:
  `payment.queryFeeDetails` on one of your `registerSessionEvidence` extrinsics, divided by the multiplier at its parent block.
- The turn budget is tracked by the gate. Turns that reach the worker without the gate (for example, another proxy) are not counted.
- While there is no fresh chain view the gate fails open and passes everything (see Fail-open).
- The gate does not know the escrow before `/session/open`. A force-open that the gate refuses still cost the agent its open fee, and it raises your `failedAcks` counter.

## POSTHUMAN worker profile

For a **new gate**, set the site-specific fields first. Run `bash install-gate.sh --posthuman-profile` for preflight and repeat with `--apply` only during maintenance. This selects a floor of 10 test FLOP instead of the template's 16. The installer checks the effective worker floor before recreating it. Worker fee and DA options belong to the [miner kit](../miner-kit/). For an existing gate update its deployment configuration directly, retaining state and network settings. Check its fee model and balance before enabling enforcement.
