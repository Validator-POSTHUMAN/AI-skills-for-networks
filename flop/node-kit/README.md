# FLOP Testnet RPC node kit

Installs a **keyless archive RPC node** for FLOP Testnet with one command. A miner on the same host reads the chain through it instead of the public RPC. The public RPC has been slow and has fallen behind at times, and signer-fence reconciles need archive state.

```sh
curl -fsSL https://hub.posthuman.digital/flop/rpc-node.sh | bash -s -- --start
```

The hub URL serves this directory's `install.sh`. It is self-contained: every input it downloads is pinned by SHA-256 or image digest.

## What it does

1. **Checks the chain spec.** It downloads the Testnet chain spec from the [flop-labs/network release](https://github.com/flop-labs/network/releases/tag/testnet%2Fv0.1.0-early.1). It stops unless the file matches both a SHA-256 pinned in the script and the `.sha256` published with the release.
2. **Pulls the node image** `ghcr.io/flop-labs/flop-core/node-testnet` by digest (v0.1.577, the version FLOP requires of Testnet validators).
3. **Writes `<dir>/compose.yaml`.** The node runs:
   - as your uid, with all capabilities dropped;
   - with archive state and blocks, and `--rpc-methods safe`;
   - with no keys, no telemetry and no Prometheus;
   - with RPC published on **127.0.0.1 only** (default port 19944).

   It joins the Docker network `flop-testnet-rpc` as `flop-testnet-rpc`, so a miner worker reaches it at `ws://flop-testnet-rpc:9944`.
4. **Starts the node** (with `--start`) and checks its genesis hash against `0x918abd58…cfd800`.

It never creates keys, signs or registers anything. It refuses to take over a container, directory or port it did not create.

## Options

| Option | Default | Meaning |
|---|---|---|
| `--dir` | `~/flop-rpc` | install directory; chain data in `<dir>/data` |
| `--name` | `flop-testnet-rpc` | Compose project and container name |
| `--rpc-port` | `19944` | host port for the RPC, on 127.0.0.1 |
| `--network`, `--alias` | `flop-testnet-rpc` | Docker network and the node's name on it |
| `--p2p-public` | off | also publish P2P port 30333; a node syncs without inbound P2P |
| `--cpus`, `--memory` | `4`, `8g` | container limits |
| `--start` | off | start the node after installing |
| `--check` | | compare a running node with the public RPC |

## Disk and sync

- **Disk.** Plan for at least 200 GB of fast disk. An archive node held about 80 GB at block 900,000 (December 2026), and the data keeps growing.
- **Sync speed.** In our test the node synced about 1,000 blocks per second from genesis.
- **Check it:**

  ```sh
  curl -fsSL https://hub.posthuman.digital/flop/rpc-node.sh | bash -s -- --check
  ```

  The check confirms the genesis hash, shows the version and peers, and compares the finalized head with `wss://testnet.flop.network`. Once the gap is a few blocks, it also compares the block hash at that height.

## Using it from a miner

Point the worker at the node only after `--check` reports `in sync`.

- **Join the network.** The worker joins the `flop-testnet-rpc` network. The [miner kit](../miner-kit/README.md) does this with `--rpc-network flop-testnet-rpc`.
- **Set one URL:** `FLOP_RPC=ws://flop-testnet-rpc:9944`. The worker passes its whole `--rpc` value to `da-validator`, so a comma-separated list breaks evidence publication, and sessions never settle (flop-labs/network#2134).
- **Host-side tools need another URL.** FLOP's `decode-policy.sh` and `sponsor.sh` run with host networking and cannot resolve the Docker alias. Run them with `FLOP_RPC=wss://testnet.flop.network` in the environment. The CLI refuses `--network testnet` together with an RPC it sees as local.

## Operations

- **Logs:** `docker compose -f ~/flop-rpc/compose.yaml logs -f --tail 50`
- **Stop and start:** `stop` / `start` with the same compose file. `down` keeps the data. **Never run `down -v`, and never delete `<dir>/data`**, unless you mean to resync from zero.
- **Upgrades.** When FLOP announces a new node image, change the `image:` line to the new digest and run `up -d`. Re-running the installer also rewrites `compose.yaml` with the image pinned in the script.

## Pruned RPC from a snapshot

Use this optional **keyless observer** to test a smaller database alongside an archive. It leaves the running miner, validator, keys and existing RPC settings untouched. Keep an archive available for older state and signer recovery. A pruned node cannot restore history discarded before the snapshot.

On Linux x86-64, use a non-root Docker user with Python 3.10+, curl, zstd and sha256sum. Mount the data SSD first. Choose a **new** directory under the mount and a free loopback port. The installer checks for 200 GiB plus the snapshot download on the data disk, 20 GiB on the system disk and 52 GiB of available RAM for this example. Keep checking disk space after startup.

Review the [installer source](https://github.com/Validator-POSTHUMAN/AI-skills-for-networks/blob/main/flop/node-kit/flop-pruned.py). The command verifies the installer before running it. Append `--plan` to check the host and snapshot without installing.

```bash
( set -e; f=$(mktemp); trap 'rm -f "$f"' EXIT; curl -fsSL https://hub.posthuman.digital/flop/flop-pruned.py -o "$f"; echo "7c970704147c0fad92d6078ff3654ffa7cbbc4f06e56185b0e306d0a334fdd6c  $f" | sha256sum -c -; python3 -I "$f" --dir /mnt/disk2/flop-snapshot-new --pruning 5000 --ram 40 --port 19949 )
```

The installer checks the [latest pruned snapshot](https://snapshots.flop.network/testnet/pruned/latest.json) against the public Testnet RPC, verifies each part and the chain spec, then starts the pinned v0.1.713 image with RocksDB and full sync. Both pruning limits are 5,000 finalized blocks. The window grows as new blocks finalize. In one test the node exhausted a 24 GiB limit during catch-up and reached the network head after a restart with 40 GiB. Memory and disk usage vary. **10,000 blocks is experimental** and requires an explicit `--ram 64` or higher. That memory limit has not been validated.

The initial check allows up to four hours and requires 25 more finalized blocks near the network head. For a longer check, compare finalized hashes for another 1,800 blocks and verify recent state reads before switching any client. If the check times out, the container and downloaded parts remain on disk. Repeat the same command with `--check` to check the running RPC. HTTP clients on the host should use `127.0.0.1:19949` with the header `Host: localhost:9944`. The container has automatic restarts disabled.

```bash
docker logs --tail 30 flop-snapshot-19949
docker stop -t 100 flop-snapshot-19949
docker start flop-snapshot-19949
```
