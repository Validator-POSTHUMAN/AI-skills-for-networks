# FLOP Testnet miner kit

Prepares a GPU host for a FLOP Testnet miner with one command, from FLOP's official miner pack. It does everything that needs no signature, then **stops before anything that signs**. It prints those steps for you to run.

```sh
curl -fsSL https://hub.posthuman.digital/flop/miner.sh | sudo bash -s -- \
  --host miner.example.com --model qwen3-4b --tunnel --rpc-network flop-testnet-rpc
```

The hub URL serves this directory's `install.sh`. It runs as root and installs into `/opt/flop-miner`, the path FLOP's pack and its scripts expect. The pack and every model file are pinned by SHA-256 in the script. The images are pinned by version and digest as FLOP's `releases.json` lists them at install time.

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
