# Dynamic escrow gate for a FLOP miner

A small HTTP proxy in front of the miner worker's session port. It refuses sessions whose escrow cannot pay
for the evidence fees at the current network fee level, so the miner's fee balance is not drained.

## Why a fixed floor is not enough

**Costs since runtime 1014049 (7 December 2026, block 1,024,892).** The fee multiplier is now capped: it stayed between 2 and 100 in the first ~2,300 blocks, and the SDK and CLI refuse to open sessions above 50. Fees gained a part that does not depend on the multiplier, so the gate prices each call as `FIX + UNIT × multiplier`. Fitted on every miner call of those blocks (`tools/fee-ratios-1014049.mjs`, `tools/evidence-quote.mjs`) and rounded up:

| Call | Fitted fee, FLOP | Gate default (`FIX` + `UNIT` × mult) |
|---|---|---|
| `registerSessionEvidence` | 0.42 + 0.0157 × mult (all miners; tips included) | 0.45 + 0.016 × mult |
| `settle` | 0.18 + 0.0037 × mult (few samples) | 0.25 + 0.006 × mult |
| `submitToplocEvidence` | 0.06 + 0.0020 × mult | 0.08 + 0.003 × mult |
| `forceAck` | p50 0.04 FLOP | 0.05 + 0.005 × mult |

- The runtime caps the inclusion fee of a fresh, successful evidence registration at `computeChannel.sessionEvidenceInclusionFeeCap` = 0.012 FLOP × multiplier, plus any tip.
- The up-front evidence quote could not be read for 1014049 (`TransactionPaymentApi_query_info` traps on these calls), so the gate keeps the 1014047 bound of `1.3057 × multiplier`. With the multiplier capped at about 100 that is at most about 160 FLOP.
- A 1-turn session at multiplier 5 costs the miner about 1.6 FLOP, at multiplier 100 about 6 FLOP.

**Costs under runtime 1014047 (4–7 December 2026).** Every fee a session costs the miner is a weight fee, so it scales with `transactionPayment.nextFeeMultiplier`. Measured on Testnet blocks of 4–6 December 2026, at multipliers 109–1026 (`tools/fee-ratios.mjs`), in FLOP per multiplier unit:

| Call | p50 | p90 / p99 | Notes |
|---|---|---|---|
| `settle` | 0.0178 | 0.0183 (p90) | not refunded; once per session |
| `submitToplocEvidence` | 0.0022 | 0.0024 (p90) | once per session |
| `forceAck` | 0.0040 | 0.0040 (p90) | on a force open |
| `registerSessionEvidence`, charged | 0.0004 | 0.0019 (p99) | 1 + turns per session, after the refund |
| `registerSessionEvidence`, **quoted** | 1.3057 | | must be **free** at each submission |

- **The quote is the catch.** The runtime refunds evidence fees down to the weight used, but the free balance must still hold the full quote of `1.3057 × multiplier` when the call is submitted. If it cannot, the call fails with `1010 Inability to pay some fees` and the signer fences (flop-labs/network#2931). At multipliers of 300–700 that is 400–900 FLOP.
- **Pay.** Settlement pays the miner **85 % of the escrow**, whatever the number of tokens.
- **Before 1014047** every registration cost the full `1.3057 × multiplier`. That is what drained miners in early December, and what older versions of this gate priced.

| Multiplier | Miner cost per 1-turn session | Break-even escrow | Free balance needed for the quote |
|---|---|---|---|
| 10 | 0.3 FLOP | 0.4 | 13 |
| 100 | 2.9 | 3.4 | 131 |
| 300 | 8.6 | 10 | 392 |
| 700 | 20 | 24 | 914 |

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
| `POST /session/open` | Reads the channel on chain (`computeChannel.channels`: escrow, `sla.maxTurns`, `sla.maxDuration`). Turn budget = `floor((0.85 × escrow − fixed) / evidence) − 1`, where `fixed` = (settle + TOPLOC + forceAck units) × pricing multiplier + overhead and `evidence` = the charged evidence unit × pricing multiplier; capped at `maxTurns` and at what the balance can still carry. Answers **402** with `minEscrowFlop` when the escrow pays for less than one turn; **503** `fee_float` when the free balance, minus the fees still owed by admitted sessions and the reserve, cannot hold the up-front evidence quote; **503** `fee_reserve` when it cannot carry one more turn. |
| `POST /session/turn` | **402** once the channel has used its turn budget. |
| `POST /session/offer` | **503** while the dynamic floor is above the static offer floor, while the free balance cannot hold the up-front evidence quote (`fee_float`), or while the reserve is short. |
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
| `GATE_MARGIN` | `1.25` | multiplier safety factor (runtime 1014049 caps the multiplier at 100; was 1.5) |
| `GATE_PEAK_BLOCKS` | `1200` | peak window, about one `maxDuration` at ~1 s blocks |
| `GATE_RESERVE` | `40` | FLOP kept free so the signer never fences on fees |
| `GATE_STATIC_OFFER_FLOOR` | `16` | the lowest escrow the worker signs offers for (see [Price modes](#price-modes)); on-demand offers are withheld while the dynamic floor is above it |
| `GATE_SUBSIDY_FLOP` | `0` | FLOP per session you accept to lose to win volume; `0` = every admitted session pays its own fees |
| `GATE_SUBSIDY_MIN_FREE` | `30000` | the subsidy is off while the free balance is below this (or unknown) |
| `GATE_PRICE_FILE` | `<state dir>/price-mode.json` | if present, overrides the three settings above; checked every 5 s and re-read when it changes |
| `GATE_DRAIN_MAX_AGE_MS` | `7200000` | a drain file older than this is ignored (one left behind by a crash) |
| `GATE_QUOTE_EVIDENCE` | `1.3057` | up-front quote per evidence registration at multiplier 1 (the free balance must hold it); `GATE_FEE_UNIT` is read as a fallback |
| `GATE_FIX_EVIDENCE`, `GATE_UNIT_EVIDENCE` | `0.45`, `0.016` | evidence fee per registration: FLOP plus FLOP per multiplier unit |
| `GATE_FIX_SETTLE`, `GATE_UNIT_SETTLE` | `0.25`, `0.006` | `settle` fee |
| `GATE_FIX_TOPLOC`, `GATE_UNIT_TOPLOC` | `0.08`, `0.003` | `submitToplocEvidence` fee |
| `GATE_FIX_ACK`, `GATE_UNIT_ACK` | `0.05`, `0.005` | `forceAck` fee, counted for every session |
| | | defaults are for runtime 1014049; for 1014047 set every `FIX` to `0` and the units to 0.0019, 0.0183, 0.0024, 0.0040 |
| `GATE_PAYOUT` | `0.85` | miner share of the escrow at settlement |
| `GATE_OVERHEAD` | `0.05` | base and length fees per session, FLOP (not multiplier-scaled) |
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

## Price modes

By default the gate admits a session only when its escrow pays for its own fees. `GATE_SUBSIDY_FLOP` lets
you trade FLOP for volume: the gate prices every session as if it had that many FLOP more.

- Turn budget becomes `floor((0.85 × escrow + subsidy − fixed) / evidence) − 1`; the dynamic floor becomes
  `max(0, fixed + 2 × evidence − subsidy) / 0.85`. The balance checks (`fee_float`, `fee_reserve`) are unchanged.
- The subsidy applies to **every** admitted session, so a large escrow also gets a few more turns. Worst case,
  the gate's estimate of the loss is the subsidy per session.
- **Guard.** While the free balance is below `GATE_SUBSIDY_MIN_FREE` the subsidy is 0. With
  `GATE_STATIC_OFFER_FLOOR` set to the worker's low minimum, on-demand offers then answer 503
  `fees_above_offer_floor`, which is the signal to raise prices. Standing offers do not pass the gate, so
  watch for it.
- The worker has its own fee floor: it signs `max(SESSION_OFFER_MIN_ESCROW_FLOP,
  ceil(SESSION_OFFER_BASE_MINER_FEES_FLOP × multiplier) × SESSION_OFFER_FEE_COVERAGE_MULTIPLE)`, defaults 0.05
  and 2, which is 10 FLOP at multiplier 100. To go lower set `SESSION_OFFER_BASE_MINER_FEES_FLOP=0`.

| Mode | worker min escrow | `GATE_SUBSIDY_FLOP` | `GATE_STATIC_OFFER_FLOOR` |
|---|---|---|---|
| aggressive | 0.1, fee floor off | 7.5 | 0.1 |
| cautious | 5, fee floor off | 3 | 5 |
| profit | 8.5, fee floor off | 0 | 8.5 |
| greedy | 10, worker fee floor on | 0 | 10 |

At multiplier 100 with `GATE_MARGIN` 1.25 (pricing multiplier 125) the dynamic floor is about 0 / 4.8 / 8.3 / 8.3 FLOP, below each mode's minimum. With a margin of 1.5 it is about 0.9 / 6.2 / 9.7 / 9.7, so profit and cautious would refuse their own minimum.
`GATE_SUBSIDY_FLOP` and the file's `subsidy` are limited to 50; an invalid value stops the gate (env) or is ignored (file).
On Testnet (19 Dec 2026) the miners with the most settled sessions accepted escrows from 0.11 to 50 FLOP.
`flop/miner-kit/miner-mode.sh` switches worker and gate together.

**Switching without a restart.** The gate re-reads `state/price-mode.json` whenever it changes, so a mode
switch is one atomic file write; live turn streams are not cut. Write a temporary file and rename it:

```sh
printf '{"name":"profit","subsidy":0,"subsidyMinFree":30000,"staticFloor":8.5}\n' > state/price-mode.json.tmp
mv state/price-mode.json.tmp state/price-mode.json
```

The log shows `"ev":"price_mode"` with the values in use; an invalid file logs `price_mode_error` and the
previous values stay. Deleting the file returns to the environment values.

**Order of a switch.** Lowering prices: gate first, then worker. Raising prices: worker first; keep the gate's
old subsidy for at least `SESSION_OFFER_MAX_DURATION_SECONDS` plus a few minutes, so channels opened on
offers signed at the low price are not refused.

## Maintenance drain

While the file `<GATE_STATE>.drain` exists (default `state/sessions.json.drain`) and is younger than
`GATE_DRAIN_MAX_AGE_MS`, the gate answers 503
`miner draining for upgrade` to `/session/open`, `/session/offer` and `/api/session-offers`. Turns and closes
still flow. Use it to empty the miner before a worker restart, and remove it afterwards. The status line shows `drain`.

## Checks

- **Identical answers.** Through the gate and directly from the worker (`127.0.0.1:8647`), these must match:
  - `GET /session/info` (401);
  - `POST /session/info-proof` with the same challenge (identical apart from the signature);
  - `POST /session/offer`.
- **Status line.** Every 5 minutes the log has a `status` line with `priceMode`, `drain`, `subsidy`, `mult`, `pricing`, `floor`, `quote`, `free`, `active` and `owed`.
- **Logged decisions.** Every open decision is logged with `escrow`, `maxTurns`, `floor` and `allowedTurns`. A refused open looks like this:
  `{"ev":"/session/open","decision":"refused","why":"escrow_below_dynamic_floor","escrow":7.32,"maxTurns":1,"floor":72.86,...}`

## Rollback

`install-gate.sh --apply` prints the exact command. It does the following:
1. removes the gate container;
2. restores the env file and the override from the `*.bak-pre-gate-*` copies;
3. recreates the worker.

The tunnel needs no change; it targets the same port.

## Limits

- The fee constants are measurements, not protocol constants. Re-measure them after every runtime upgrade with `tools/fee-ratios.mjs`. It is read-only: it samples recent blocks and prints each miner call's paid fee divided by the multiplier at its parent block.

  ```sh
  docker run --rm --network <rpc network> -e RPC=ws://<rpc>:9944 -v "$PWD":/app -w /app node:24-alpine node tools/fee-ratios.mjs
  ```

  The up-front evidence quote is `payment.queryFeeDetails` on a `registerSessionEvidence` extrinsic, divided by the multiplier.
- The turn budget is tracked by the gate. Turns that reach the worker without the gate (for example, another proxy) are not counted.
- While there is no fresh chain view the gate fails open and passes everything (see Fail-open).
- The gate does not know the escrow before `/session/open`. A force-open that the gate refuses still cost the agent its open fee, and it raises your `failedAcks` counter.

## POSTHUMAN worker profile

For a **new gate**, set the site-specific fields first. Run `bash install-gate.sh --posthuman-profile` for preflight and repeat with `--apply` only during maintenance. This selects a floor of 10 test FLOP instead of the template's 16. The installer checks the effective worker floor before recreating it. Worker fee and DA options belong to the [miner kit](../miner-kit/). For an existing gate update its deployment configuration directly, retaining state and network settings. Check its fee model and balance before enabling enforcement.
