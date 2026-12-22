# FLOP miner status for Home Assistant (ha-kit)

Shows a FLOP Testnet miner in Home Assistant (HA): whether it is serving, signer and calibration state, sessions,
balance, node and GPU. **Read-only:** it never signs, restarts or reconfigures the miner, and it publishes no keys,
tokens, IPs or log text.

## Install

On the miner host, as a user that can use Docker (no sudo):

```sh
curl -fsSL https://hub.posthuman.digital/flop/ha-status.sh | bash -s -- --check   # shows what it found, changes nothing
curl -fsSL https://hub.posthuman.digital/flop/ha-status.sh | bash
```

The hub URL serves this directory's `install.sh`. To read it first: `curl -fsSL https://hub.posthuman.digital/flop/ha-status.sh -o ha-status.sh; less ha-status.sh; bash ha-status.sh --check`.

Defaults fit the POSTHUMAN [miner kit](../miner-kit/README.md) and [RPC node kit](../node-kit/README.md): Compose
project `flop-miner-01`, node RPC on `http://127.0.0.1:19944`, HA in Docker on the network `homeassistant_default`.
Common options (`--help` lists all):

| Option | When |
|---|---|
| `--project NAME` or `--worker` / `--backend` | your miner's Compose project or container names differ |
| `--rpc-url URL` | your node listens elsewhere; without a node use `--rpc-url https://testnet.flop.network` |
| `--ha-network NAME` | HA's Docker network has another name |
| `--publish 192.168.1.20:9100 --no-ha-network` | HA runs on another machine (HA OS, a VM); use a LAN address. Docker port publishing bypasses ufw |
| `--publish 127.0.0.1:9100 --no-ha-network` | HA in Docker with `network_mode: host` (the HA docs' default); then `resource: http://127.0.0.1:9100/status` |
| `--gate`, `--gate-state`, `--watchdog-state` | you run the POSTHUMAN [escrow gate](../escrow-gate/README.md) or a backend watchdog |

The watchdog state file is optional: `key=value` lines with `last_result` (first word `ok`, `maintenance`, `wedged`, `warming`, `worker_down` or `not_running`), `last_check` (Unix time) and `restarts`. Without it `backend.healthy` is `false` only when the backend container is stopped and otherwise `null`.

It installs:

| Part | What |
|---|---|
| Collector | `collect.py` (Python standard library) in `~/.local/share/flop-ha-status`, run every 60 s by the systemd user timer `flop-ha-status.timer`; writes `www/status.json` |
| Server | container `flop-status` (`python:3.12-slim-bookworm`, pinned by digest) serving `GET /status` and `/health` on port 9100; user `nobody`, read-only filesystem, no capabilities, 64 MB, only the status directory and `serve.py` mounted read-only, no Docker socket, label `posthuman.ha-kit=1` |

The collector runs on the host because it needs `docker inspect`/`logs`, `nvidia-smi` and the node RPC. For the
signer check it runs one read-only `GET /internal/signer-fence` inside the worker container; the session token
stays inside that container.

Timers of a user run only while that user is logged in, unless lingering is on:
`sudo loginctl enable-linger $USER` (the installer tells you).

## Home Assistant

Copy [`homeassistant/flop_miner.yaml`](homeassistant/flop_miner.yaml) (also at
`https://hub.posthuman.digital/flop/ha-flop-miner.yaml`) to `config/packages/`, enable packages in
`configuration.yaml` if needed, check the configuration and restart HA:

```yaml
homeassistant:
  packages: !include_dir_named packages
```

If HA runs on another machine, change `resource:` to `http://<publish address>/status`.

You get sensors (balance, free balance, 24 h balance change, sessions and acked turns per hour, settles per 24 h,
errors, problems, calibration, node height and peers, GPU temperature, power and load), binary sensors (miner active,
serving, worker problem, signer fenced, backend problem, node healthy, maintenance) and three automations that create a
persistent notification:
- no acked turn for about 45 min outside maintenance (30 min without a turn, then 15 min); on a quiet network a healthy
  idle miner triggers it too;
- no fresh status for 10 min;
- the signer has held the same fence for 10 min.

Replace `persistent_notification.create` with your own notifier (Telegram, mobile app) if you like. Entities become
unavailable, not zero, when the status is stale or a value is unknown.

The package was checked with `python -m homeassistant --script check_config` on HA 2026.12.

## POSTHUMAN validators and the FLOP validator (Hub summary)

A second, independent package: [`homeassistant/posthuman_hub.yaml`](homeassistant/posthuman_hub.yaml). It needs no
collector and nothing on the miner host. It reads the public POSTHUMAN Hub summary
`GET https://hub.posthuman.digital/api/ha/v1/summary` (no token, CORS `*`, operation `getHaSummary` in
[openapi.json](https://hub.posthuman.digital/openapi.json)) once every 300 s; one request feeds every entity.
**Read-only:** there are no rewards, income, miner data or controls in the summary, and the package adds none.

Install it like the miner package: copy it to `config/packages/`, check the configuration, restart HA.

You get:
- totals: networks ok, in attention, without data, tracked validators, jailed validators;
- `sensor.posthuman_problems`: a short state plus a `networks` attribute with `networkId: state` for every network that
  is not `ok` (not tracked networks are skipped);
- `sensor.posthuman_serious_issues` and `sensor.posthuman_warnings`: comma lists used by the automations;
- the FLOP validator: state, total stake (FLOP), blacklisted;
- for each tracked network: `sensor.posthuman_<network>_state` and `sensor.posthuman_<network>_stake` (whole tokens,
  the unit is the network denom);
- `binary_sensor.posthuman_hub_source_stale`.

The Hub state `unavailable` (the Hub could not read a network's source) is shown as `no_data`, so it is not confused
with an entity that HA cannot read. When the Hub cannot be reached, every entity becomes unavailable, never 0. The
full answer (about 30 KB) is kept only in `sensor.posthuman_hub_summary`, which the package excludes from the recorder.

Automations create persistent notifications:
- **serious**, at once: `jailed`, `tombstoned`, `inactive`, `not_in_validator_set`, a network in `attention` for
  another reason, the FLOP validator not `ok` or blacklisted. A new problem notifies once (remembered in
  `input_text.posthuman_alerted`, so a short Hub outage does not repeat it); the notification goes away when all are resolved;
- **warning**: `missing_blocks` or `uptime_unavailable` alone;
- a network without data for 2 h; Hub sources stale for 30 min; the Hub unreachable for 30 min.

Add your notifier (Telegram, mobile app) next to `persistent_notification.create` if you want messages on the phone.

The list of networks comes from the summary at build time. When the Hub starts tracking another network, regenerate:

```sh
curl -fsSL https://hub.posthuman.digital/api/ha/v1/summary -o summary.json
python3 posthuman_hub_gen.py summary.json homeassistant/posthuman_hub.yaml
```

Entity IDs follow the network names, so keep existing ones when you regenerate. Checked with `check_config` and run on
HA 2026.12.2 (Docker) for 27 networks.

## Fields and sources

`null` means "unknown". The collector never guesses.

| Field | Source |
|---|---|
| `updated`, `age_s`, `stale` | collector run time. `age_s`/`stale` are added by the server: `stale` is true when there has been no fresh run for more than 180 s |
| `worker.running`, `uptime_s`, `restarts` | `docker inspect` of the worker container; `running` is `null` if Docker did not answer (timeout, daemon or permission error), `false` only if the container is stopped or missing |
| `worker.api_ok`, `fenced` | the GET signer-fence call above. The HTTP status and response shape are checked; anything else gives `api_ok=false` and `fenced=null`. `fenced` is true only if the **same** fence sha is seen in two runs in a row (a short fence around every signature is normal). Fenced twice without a readable sha gives `null` |
| `worker.calibration` | worker log since the worker started: `capacity rate: waiting for an accepted cap` gives `renewal_pending`; `capacity rate: … fits …`, `lease renewed` or `cap accepted` gives `ok`; nothing seen gives `null` |
| `worker.offers_since_start` | last `standing offer diagnostics` line; counters since the worker started |
| `worker.healthy` | running, API answering, not fenced, calibration not pending |
| `backend.*` | `docker inspect` of the backend, plus the backend watchdog state file (`--watchdog-state`, optional). `healthy`: `ok`/`maintenance` gives true; `wedged…` or a stopped container gives false; `warming`, `worker_down`, `not_running`, `other` or a state older than 10 min (`watchdog: stale`) gives `null` |
| `gate.admissions_paused` | the drain file `sessions.json.drain` in `--gate-state` exists and is younger than 2 h (`FLOP_GATE_DRAIN_MAX_AGE_S`, like the gate); `false` without a gate |
| `rpc.*` | the node at `--rpc-url`: `system_health` and `chain_getHeader`. `healthy` means synced, has peers, and finality is less than 30 blocks behind |
| `mining.serving` | at least one acked turn (`[session] ack turn=`) in the last 30 min |
| `mining.active` | `serving`, and the worker is running, its API answers and calibration is not pending; `null` if any of these is unknown (for example a log read failed), so an alert on `false` never fires on missing data. A stuck signer fence is reported separately (`worker.fenced`, problem `signer fenced`, its own alert): it can hold one signer lane while the miner keeps serving and settling |
| `mining.sessions_1h`, `acks_1h`, `timeouts_1h` | worker log for the last 1 h: opens, acks, `inference deadline exceeded` |
| `mining.jobs_24h`, `settle_failed_24h`, `acks_24h` | completed and failed settles (`retirement.settle` phase) and acks over 24 h. They are `null` until the Docker log (3×50 MB) reaches back 24 h; `log_from` shows where the log starts |
| `mining.last_job_at` | time of the last **acked turn**, not of the last settle |
| `mining.balance`, `balance_free`, `balance_change_1h`, `balance_change_24h` | miner account (`--miner-address`, or the `Signer:` line of the worker log) read from chain storage at `--balance-rpc` (`balance` = free + reserved), sampled every 15 min. A change is net: income from settles minus transaction fees and subsidy |
| `mining.rewards_24h`, `rewards_total` | always `null`: rewards are not separated from fees yet |
| `gpu[]` | `nvidia-smi` |
| `problems[]` | fixed reasons: `worker stopped`, `worker API not answering`, `signer fenced`, `calibration renewal pending`, `backend stopped`, `backend wedged`, `rpc unhealthy`, `maintenance (admissions paused)`, `no served turns in 30 min` |
| `errors_1h`, `error_classes_1h`, `last_error` | worker log lines of the last 1 h mapped to **fixed class names**; no log text is copied. Classes: `inference 500 (usually an over-long agent prompt)`, `inference error`, `inference deadline exceeded`, `rpc disconnected`, `settlement repair error`, `settle failed`, `DA registration unresolved`, `calibration check failed`, `turn failed`, `session error (other)`, `other error` |

## Update, remove

Run the one-liner again **with the same options** to update; the 24 h history in `state.json` is kept. The installer
refuses a non-empty `--dir` and a `flop-status` container it did not create.

```sh
curl -fsSL https://hub.posthuman.digital/flop/ha-status.sh | bash -s -- --uninstall
```

(add `--dir` if you used one) removes the timer, the ha-kit container and the files it wrote (only if its marker
`.flop-ha-kit` is there). Nothing in the miner or in HA is changed by install or
removal; remove the HA package file yourself.

## Development

`install.sh` is generated: edit `install.in.sh`, `collect.py` or `serve.py`, then run `python3 build.py`
(`python3 build.py --check` fails if `install.sh` is out of date).
