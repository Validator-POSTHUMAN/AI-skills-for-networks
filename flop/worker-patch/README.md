# FLOP worker patch for a congested Testnet

FLOP miner-worker **v0.1.865** loses most sessions when Testnet blocks are full: its transactions expire in the pool, an expired nonce blocks the ones after it, and a session with a blocked signer slot cannot settle, so it earns no Gn. This kit patches the worker's own bundle to get its transactions included. It is **unofficial**: FLOP has not reviewed it. Use it at your own risk and remove it once a FLOP release covers your case (see [When to remove it](#when-to-remove-it)).

The patch never signs anything outside the worker's own signer lane. It changes no keys, volumes or `miner.env`; it writes only its own compose file, one `-f` entry in `compose.sh` and its bundle. It refuses every worker image except the digest-pinned v0.1.865.

## What it changes

| Hook | Problem in v0.1.865 | Change | Default |
| --- | --- | --- | --- |
| nonce (`hook-dead.js`) | A fenced attempt whose transaction already expired keeps its nonce reserved. Every later transaction gets a higher nonce, cannot be included and expires too. | The allocator reuses the nonce of a fenced attempt whose mortal era ended at or before the finalized block. Ported from the v0.1.898 allocator. The fence itself stays until it is reconciled. | always on |
| era (`hook-era.js`) | Transactions are signed with a fixed mortal period of 64 blocks. The pool prefers transactions that expire soonest, so they wait until the end of the period. Long finality lag kills them outright, and the node answers `1010: bad signature`. | Period = smallest power of two ≥ (best − era birth + 12), from 16 to 256. It falls back to 64 on error. The calibration cap keeps its 64. | always on |
| batches (`hook-regbatch.js`) | Every session turn is one `registerSessionEvidence` transaction, so busy miners have dozens queued. | Registrations wait up to 1.5 s and go out as one `utility.forceBatch` of up to 24, with one batch in flight. Activations of a channel register concurrently and the transcript waits for them. Each item is checked against finalized storage, and missing items are retried. After 3 unconfirmed batches in a row it sends singly for 30 min. | `--batch on` |
| tip (`hook-tip.js`) | The worker signs with tip 0. | Each lane transaction gets the useful maximum tip (tips above it buy no priority) +2%, with a per-transaction cap and an hourly budget. | `--tip on`, 10 FLOP/h, 0.5 FLOP/tx |
| leaders offer (`hook-turns.js` + `hook-fees.js`) | v0.1.865 caps `maxTurns` so that 85% of the escrow covers every fee. | Optionally signs offers with `SESSION_OFFER_MAX_TURNS` at `SESSION_OFFER_MIN_ESCROW_FLOP` and pays the fees above the escrow from the miner balance. Falls back to stock offers when the fees actually paid in the last hour exceed a budget, or the balance is low. | `--turns stock` (off) |

The leaders offer spends real balance: on our miner, about 50–300 FLOP of fees per hour at 1024 turns for 1 FLOP. Turn it on only with the [escrow gate](../escrow-gate/README.md) and a fee budget you accept. It also needs `SESSION_OFFER_MIN_ESCROW_FLOP` and `SESSION_OFFER_MAX_TURNS` in your worker environment.

## Result on one Testnet miner

RTX 4090, Qwen3-4B, 28 Dec 2026, with the leaders offer on. These figures are from this one miner, not a guarantee.

| Channels opened in 2.5 h | Opened | Settled (paid) | Gn of settled channels |
| --- | --- | --- | --- |
| Tip + era 16 only | 11 | 1 | 9.9 M |
| This patch | 44 | 24 | 9.8 M |

- **Batches.** 7 were confirmed with every item registered, 5 were not confirmed and their items were retried. The 30-min single mode started once.
- **Nonces.** The dead-nonce reuse fired 14 times.
- **Remaining failures.** The network is still congested and about half of the batches fail; the patch only gets more transactions in.

## Install

You need:
- a miner installed with the [miner kit](../miner-kit/README.md) (`/opt/flop-miner/compose.sh`), or your own Compose project and file list;
- your own override file listed last. A kit install without `docker-compose.local.yml` is refused: create one with `services: {worker: {}}` and add it to `compose.sh` first;
- Docker, `python3`, `flock` and `setpriv` (util-linux) on the host. The tests also need `node`.

Get the kit at a pinned commit and read the scripts:

```sh
git clone https://github.com/Validator-POSTHUMAN/AI-skills-for-networks.git && cd AI-skills-for-networks
git checkout <commit>          # the commit you reviewed
cd flop/worker-patch
node test/t-patch.mjs          # offline tests, no chain, no keys
```

Run it in a root shell that survives a dropped SSH connection (`tmux`, or `sudo systemd-run --unit=flop-worker-patch --collect bash /path/to/flop/worker-patch/apply.sh install …` with the absolute path and read the log under `<dir>/worker-patch/`):

```sh
sudo bash apply.sh install                      # miner kit in /opt/flop-miner
sudo bash apply.sh install --dir /opt/my-miner --project my-miner \
  --files "docker-compose.miner.yml docker-compose.backend.yml docker-compose.local.yml"   # other installs
sudo bash apply.sh install --gate-state /path/to/escrow-gate/state --tip-hourly 40          # with the escrow gate
bash apply.sh status                            # what runs now (root for kit installs: compose.sh is root-only)
```

What `install` does:
1. **Checks the worker.** It must run the pinned v0.1.865 image and match the current compose files.
2. **Builds the bundle** with `build.sh`. The stock bundle is copied from the pinned image and checked by SHA-256. Each of the nine edits must match exactly once. The result must equal `PATCH_SHA` in `apply.sh`; it is installed to `<dir>/worker-patch/` with the first 12 hex digits of the hash in its name, so an older bundle stays for rollback. If the worker already runs this bundle with the same settings, it stops here.
3. **Checks the rendered config on a temporary copy** (as in step 6), so a wrong override value fails before any wait.
4. **Waits for a quiet moment.** It waits for an unfenced signer and 90 s without session activity. With `--gate-state`, it turns the gate's drain switch on after 10 min. No compose file is changed before this point.
5. **Writes `docker-compose.worker-patch.yml`.** The file holds a read-only bind mount over `/repo/sdk/miner-worker/miner-worker.mjs` and the settings. It is inserted into `compose.sh` just before your override. With `--files`, use the printed list from then on.
6. **Checks the rendered config again.** The worker must get the mount and every setting (with `--turns leaders`, also `SESSION_OFFER_MIN_ESCROW_FLOP` and `SESSION_OFFER_MAX_TURNS`). Every other service's config hash must stay the same, so gpu-inventory never runs again.
7. **Recreates only the worker** (`--no-deps --pull never`) and checks it:
   - the version, the config hash and the bundle SHA-256 inside the container;
   - the log lines `[regbatch] enabled` (or `disabled`), `[tip] enabled` and, for leaders, `[turns] enabled`.

   If any step fails, it restores both files and recreates the worker as it was. One exception: if a first install (stock to patch) fails after the new worker already sent a batch, it keeps the patched worker and says so, because the stock worker could not retry those turns.

`apply.sh` and `miner-mode.sh` share a lock (`<dir>/.miner-maintenance.lock`), so they never run at the same time.

To change a setting, rerun `install` with the new options. A run with unchanged settings does nothing.

**What to watch** (`docker logs <worker>`):
- `[regbatch] batch … finalized in … s: n/n registered`;
- `[regbatch] … not confirmed after`;
- `[nonce] … reusing its dead nonce`;
- `[era] mortal era N`;
- `[tip] … last hour`;
- signer fences.

## Fence watcher

`fence-watch.sh` resolves every pending signer slot with the worker's own reconcile call (`POST /internal/signer-fence` with `mode: "reconcile"`). It only looks up the outcome of an already signed transaction. It never signs, restarts the worker or deletes the fence file. Run it every 3 minutes as a user in the `docker` group:

```ini
# ~/.config/systemd/user/flop-fence-watch.service
[Service]
Type=oneshot
ExecStart=/bin/bash %h/AI-skills-for-networks/flop/worker-patch/fence-watch.sh

# ~/.config/systemd/user/flop-fence-watch.timer
[Timer]
OnBootSec=2min
OnUnitActiveSec=3min
[Install]
WantedBy=timers.target
```

```sh
systemctl --user daemon-reload && systemctl --user enable --now flop-fence-watch.timer
sudo loginctl enable-linger "$USER"     # keep it running without a login session
```

With more than one worker on the host, pass `--container NAME`. The log goes to `~/.local/state/flop-fence-watch.log`.

## Turning batches off, removing the patch

- **Batches off:** `sudo bash apply.sh install --batch off`, with your other options unchanged. The batching code stays loaded, so the worker can still recover registrations whose last attempt was a batch.
- **Remove:** first run 6 h with `--batch off`, then `sudo bash apply.sh remove`. The stock worker cannot retry a turn whose last attempt was a batch. `remove` always refuses while batches are on; `--force` skips only the 6-hour wait.

  `remove` deletes `docker-compose.worker-patch.yml`, takes it out of `compose.sh` and recreates the worker on the stock bundle. Backups of both files stay next to them as `*.bak-<timestamp>`.
- **miner-mode.sh** keeps the patch: kit installs read the file list from `compose.sh`. With `--files`, list `docker-compose.worker-patch.yml` before your override. `miner-mode.sh` refuses a file list that would drop the patch mount, and one that ends with the patch file.

## When to remove it

- **v0.1.898** (in `releases.json` as `latest` since 27 Dec 2026, image still marked unavailable) reuses dead nonces and adds an 8% tip of its own. It still has a fixed era of 64 and no batches.
- **A newer worker.** This kit refuses it. Remove the patch before you upgrade the worker: `--batch off` for 6 h, then `remove`, then upgrade.

## Files

- `hooks/*.js`: the six hooks, prepended to the stock bundle.
- `build.sh`: copies the stock bundle from the pinned image, applies the edits and runs `node --check`.
- `apply.sh`: `install`, `remove` and `status`.
- `fence-watch.sh`: signer-fence reconcile watcher. Exit codes: 0 clear or all reconciled, 1 error, 2 fenced without a hash, 3 all refused, 4 some refused.
- `test/t-apply-mock.sh`: runs `apply.sh` against a stub worker on the same image (no chain, no keys).
- `test/t-patch.mjs`: 27 offline tests covering batching, ordering, retry and recovery decisions, the era table and the nonce allocator, using the exact edit text from `build.sh`.
