# FLOP Testnet miner kit

Prepares a GPU host for a FLOP Testnet miner with one command, from FLOP's official miner pack. It does everything that needs no signature, then **stops before anything that signs**. It prints those steps for you to run.

```sh
curl -fsSL https://hub.posthuman.digital/flop/miner.sh | sudo bash -s -- \
  --host miner.example.com --model qwen3-4b --tunnel --rpc-network flop-testnet-rpc --posthuman-profile
```

The hub URL serves this directory's `install.sh`. It runs as root and installs into `/opt/flop-miner`, the path FLOP's pack and its scripts expect. The pack and every model file are pinned by SHA-256 in the script. The images are pinned by version and digest as FLOP's `releases.json` lists them at install time.

### POSTHUMAN worker profile and price modes

The command above opts in to settings tested on a Qwen3-4B worker v0.1.712, in price mode **profit**. Pick another
mode with `--mode aggressive|cautious|profit|greedy` (it implies the profile). Omit both to keep the pack defaults.
Check support in your worker build, especially custom forks.

| Worker setting | profit (default) | Effect |
| --- | --- | --- |
| `SESSION_OFFER_MIN_ESCROW_FLOP` | `8.5` | Minimum escrow in test FLOP signed into offers |
| `SESSION_OFFER_BASE_MINER_FEES_FLOP` | `0` | Turns off the worker's own fee floor (see below) |
| `MINER_MAX_CONCURRENT_SESSIONS` | `32` | Session slots; the worker sets its capacity rate to `cap / slots` |
| `SESSION_OFFER_MAX_FEE_MULTIPLIER` | `100` | Maximum fee multiplier for publishing offers, in multiples of the base fee |
| `SESSION_DA_TIMEOUT_MS` | `600000` | 600 seconds, the worker's maximum, for DA operations (flop-labs/network#3949) |

| Mode | Min escrow | Worker fee floor | Slots | Gate subsidy per session | For |
| --- | --- | --- | --- | --- | --- |
| aggressive | 0.1 | off | 32 | 7.5 FLOP | volume; cheap sessions lose fees, large ones pay for them |
| cautious | 5 | off | 32 | 3 FLOP | about break-even at real fees |
| profit | 8.5 | off | 32 | 0 | every session pays its own fees by the gate's estimate |
| greedy | 10 | on | 16 | 0 | fewer, dearer sessions |

- **The worker's own fee floor.** Worker 0.1.712 signs `max(SESSION_OFFER_MIN_ESCROW_FLOP, ceil(SESSION_OFFER_BASE_MINER_FEES_FLOP × multiplier) × SESSION_OFFER_FEE_COVERAGE_MULTIPLE)`. The defaults are 0.05 and 2, which is 10 FLOP at multiplier 100, whatever minimum you set. `SESSION_OFFER_BASE_MINER_FEES_FLOP=0` turns it off.
- **Slots.** When every slot holds an offer or a session, the worker skips new offers; `standing offer diagnostics` counts them as `capacityBlocked`. On 19 Dec 2026 the Testnet miners with the most settled sessions ran 32 slots (one ran 48).
- **What the leaders accept.** In the same sample they accepted escrows from 0.11 to 50 FLOP (median 0.8–5 FLOP, a third at 20 FLOP or more).
- **Run the escrow gate in the same mode.** The kit does not install a gate. The [escrow gate](../escrow-gate/README.md) caps turns per escrow and keeps a fee reserve. Without it, a cheap channel with `sla.maxTurns` 1024 can cost the miner a registration fee per turn. Do not run aggressive or cautious without the gate.
- **Switching later.** `miner-mode.sh` (one self-contained file) switches the worker and the gate together:
  ```sh
  curl -fsSL https://hub.posthuman.digital/flop/miner-mode.sh -o miner-mode.sh
  bash miner-mode.sh --print-mode aggressive        # read the profile first
  sudo bash miner-mode.sh aggressive --gate-state /path/to/escrow-gate/state
  ```
  It writes the four worker keys only into `services.worker.environment` of your override (the last compose file; the FLOP pack files stay untouched) and stops if any other service would change, so gpu-inventory never runs again. It needs the escrow gate with price-file support for every mode, and refuses aggressive and cautious without a gate. It waits for a quiet moment (90 s without session activity and an unfenced signer; after 10 min it turns on the gate's drain switch), recreates only the worker, and restores the override and the gate file if anything fails before that. Raising prices moves the gate `SESSION_OFFER_MAX_DURATION_SECONDS` + 5 min after the worker (systemd timer), so channels opened on cheap offers already signed are not refused; a later run cancels a pending timer. A new slot count costs one capacity-rate transaction. The mode floors assume the gate's `GATE_MARGIN` 1.25, its default.
- A longer DA timeout can hold a slot longer. It does not extend the channel deadline or resolve HTTP 429.

- **Worker patch.** On a congested Testnet, see the [worker patch](../worker-patch/README.md) (worker 0.1.865 only). It adds `docker-compose.worker-patch.yml` to `compose.sh` before your override; `miner-mode.sh` keeps it and refuses a `--files` list that would drop it.

**Existing miners.** Image upgrades preserve custom settings. Do not rerun the new-host installer on a working miner. Preview the exact override without root access or host changes:

```sh
curl -fsSL https://hub.posthuman.digital/flop/miner.sh | bash -s -- --print-profile [--mode aggressive]
```

1. Compare the five keys with your current worker, or use `miner-mode.sh`, which does steps 1–3. Back up the active override and any gate configuration. Pause new admissions and check outstanding offers, channels, reservations, pending settlements and signer readiness. Wait for a quiet maintenance window.
2. Merge the keys into the existing worker environment, keeping network, ports and DNS settings. Align any separate gate floor using its own deployment tooling. Never replace the whole override with the preview.
3. For kit installations with the local override already included in `compose.sh`, run the following from the miner directory in a root shell. Check that all values appear before recreating the worker. For other installations use the original Compose project and file list with the override included last.

```sh
./compose.sh config --format json | jq '.services.worker.environment | {SESSION_OFFER_MIN_ESCROW_FLOP, SESSION_OFFER_BASE_MINER_FEES_FLOP, MINER_MAX_CONCURRENT_SESSIONS, SESSION_OFFER_MAX_FEE_MULTIPLIER, SESSION_DA_TIMEOUT_MS}'
```

```sh
./compose.sh up -d --no-deps --pull never worker
```

4. Check signer readiness, RPC freshness, the gate floor and signed endpoint readiness before resuming. Verify offer visibility in Mailbox. Track changes in `feeBlocked`, `capacityBlocked`, DA timeouts, fees and finalized `Settled.aggregate_gn` per hour. Capacity refusals call for a review of slot usage.
5. To roll back, pause admissions, drain again, restore both configurations and recreate only the affected services with their previous images. Verify readiness before resuming. Keep data volumes and keys intact.

## Before you start

- **GPU.** An NVIDIA GPU, the NVIDIA container toolkit (`docker info | grep -i nvidia` prints something), Docker with Compose, and `jq`, `curl`, `openssl` and `python3`.
  - `--model qwen3-4b` is verified on a 24 GB card; the kit asks for at least 23,000 MiB.
  - `qwen3-8b` needs more than 24 GB with the pinned 40,960-token profile (flop-labs/network#1492).
- **A public DNS name** for the session endpoint, served one of two ways:
  - the pack's Caddy sidecar, which takes inbound TCP 80 and 443;
  - your own tunnel or TLS proxy to `http://127.0.0.1:8645`, with `--tunnel`.
- **Recommended: your own RPC node.** Install it first with the [RPC node kit](../node-kit/README.md) and wait until it is in sync, then pass `--rpc-network flop-testnet-rpc`.
- **An allowlisted operator or open automatic sponsorship.** See <https://faucet.flop.network/limits> and FLOP's [access requests](https://github.com/flop-labs/network/issues/new?template=access.yml).

## What it does

1. **Checks the host:**
   - GPU memory for the model, the NVIDIA runtime and Compose;
   - that `/opt/flop-miner` is empty, or holds only this kit's own unfinished run with no account yet;
   - that the Compose project has no containers or `worker-data` volume from another miner.
2. **Downloads the miner pack** `flop-miner-pack-testnet-20261128` from `flop.network/releases`. It stops unless the tarball matches both the SHA-256 pinned in the script and the published `SHA256SUMS`.
3. **Pins the images.** It pins the CLI, worker and backend by version and digest from <https://flop.network/releases.json>, never `:stable`. Then it reads the Testnet genesis through the pinned CLI.
4. **Downloads the model** at a pinned Hugging Face revision with the pack's own fetcher (a digest-pinned Python image and hash-pinned requirements). The directory must then hold exactly the expected files, each with its SHA-256 pinned in the script. With `--model-dir`, it checks an existing copy the same way instead.
5. **Writes `miner.env`** (mode 600):
   - the pinned images;
   - **one** RPC URL (#2134);
   - the endpoint name;
   - the model name, slug, hash and directory.

   It also generates the host secrets once: the session seed, the evidence key, the backend key and the session token. **None of them is printed or passed in a command line.**
6. **Fills the decode policy** with the pack's `decode-policy.mjs`, only if the finalized chain allowlists it.
7. **Writes helpers.**
   - `docker-compose.local.yml` joins the worker to the RPC node's network and adds IPv4-first DNS on hosts without IPv6.
   - `compose.sh` runs Docker Compose with exactly this miner's files. It drops `FLOP_RPC` from the calling shell, so `miner.env` alone decides the worker's RPC.
8. **Optionally starts the backend** (`--start-backend`). The backend alone signs nothing. The kit waits until its authenticated `/health` answers, and reports `model_identity` (expect `measured`) and the cold-start time before the worker exists. The key is read inside the container and never reaches a command line.

## What it never does

It never does any of the following:
- creates the miner account;
- requests sponsorship;
- runs `miner register`;
- starts the worker;
- signs anything.

It refuses a non-empty `/opt/flop-miner` it did not prepare, and any directory where an account file (`signer`, `miner-key.json`, `miner.json`) exists. So it cannot overwrite a miner's keys or secrets. For upgrades, follow the guide.

## After the kit: the steps that sign

Run these in a root shell (`sudo -i`), from the install directory, as the kit prints them:

```sh
cd /opt/flop-miner && export FLOP_CLI="$(sed -n 's/^FLOP_CLI=//p' miner.env)" && export CLI="$FLOP_CLI"
```

1. **Account.** Create the miner account offline with the commands in the pack's `README.md`, section 1. `CLI` is already set to the pinned image; do not run the `CLI=` line from the pack README's install block, which picks `:stable`. Back up `miner-key.json` offline. Never share it, the `signer` file or the phrase.
2. **Sponsorship.**
   1. Read <https://faucet.flop.network/limits>.
   2. Run `FLOP_RPC=wss://testnet.flop.network DRY_RUN=1 ./sponsor.sh` and check the address on the `DRY_RUN:` line.
   3. Run `FLOP_RPC=wss://testnet.flop.network ./sponsor.sh` once. Never retry in a loop.

   `FLOP_RPC` goes only on these host-side commands. Never export it: the host cannot resolve the RPC node's Docker name.
3. **Start** right after sponsorship: `FLOP_RPC=wss://testnet.flop.network ./decode-policy.sh miner.env && ./compose.sh up -d`. An automatically sponsored miner that does not calibrate within the sponsor's grace period loses its stake.
4. **Check.**
   - The worker log shows `[gpu] declared` and `Endpoint ad … published`.
   - `https://<host>/session/info` answers 401 from outside.
   - `./self-check.sh` passes (add `--no-tls` with `--tunnel`).
   - With `--rpc-network`, `self-check.sh` cannot resolve the node's Docker name, so its genesis and chain items fail. For those, use the skill's `flop-miner-healthcheck.sh --rpc wss://testnet.flop.network`.

Then read the [installation guide](https://hub.posthuman.digital/node-ops/flop-testnet/installation) for calibration, the signer fence, fees and the escrow gate, and the downtime budget.
