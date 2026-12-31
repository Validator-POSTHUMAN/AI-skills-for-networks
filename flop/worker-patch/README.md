# FLOP worker patch for a congested Testnet

FLOP miner-worker **v0.1.865** loses most sessions when Testnet blocks are full: its transactions expire in the pool, an expired nonce blocks the ones after it, and a session with a blocked signer slot cannot settle, so it earns no Gn. This kit patches the worker's own bundle to get its transactions included. It is **unofficial**: FLOP has not reviewed it. Use it at your own risk and remove it once a FLOP release covers your case (see [When to remove it](#when-to-remove-it)).

The patch never signs anything outside the worker's own signer lane. It changes no keys, volumes or `miner.env`; it writes only its own compose file, one `-f` entry in `compose.sh` and its bundle. It refuses every worker image except the digest-pinned v0.1.865.

## What it changes

| Hook | Problem in v0.1.865 | Change | Default |
| --- | --- | --- | --- |
| nonce (`hook-dead.js`) | A fenced attempt whose transaction already expired keeps its nonce reserved. Every later transaction gets a higher nonce, cannot be included and expires too. | The allocator reuses the nonce of a fenced attempt whose mortal era ended at or before the finalized block. Ported from the v0.1.898 allocator. The fence itself stays until it is reconciled. | always on |
| era (`hook-era.js`) | Transactions are signed with a fixed mortal period of 64 blocks. The pool prefers transactions that expire soonest, so they wait until the end of the period. Long finality lag kills them outright, and the node answers `1010: bad signature`. | Period = smallest power of two ≥ (best − era birth + 12), from 16 to 256. It falls back to 64 on error. The calibration cap keeps its 64. | always on |
| batches (`hook-regbatch.js`) | Every session turn is one `registerSessionEvidence` transaction, so busy miners have dozens queued. | Registrations wait up to 1.5 s and go out as one `utility.forceBatch` of up to 24, with one batch in flight. Activations of a channel register concurrently and the transcript waits for them. Each item is checked against finalized storage, and missing items are retried. After 3 unconfirmed batches in a row it sends singly for 30 min. | `--batch on` |
| tip (`hook-tip.js`) | The worker signs with tip 0. | Each lane transaction bids the current market price: the median tip on `registerSessionEvidence` transactions in the last 8 blocks, scaled to the size of the transaction, with a maximum price, a per-transaction cap and an hourly budget. See [Tips](#tips-since-runtime-1014062). | `--tip on`, up to 0.5 FLOP per registration, 12 FLOP/tx, 60 FLOP/h |
| leaders offer (`hook-turns.js` + `hook-fees.js`) | v0.1.865 caps `maxTurns` so that 85% of the escrow covers every fee. | Optionally signs offers with `SESSION_OFFER_MAX_TURNS` at `SESSION_OFFER_MIN_ESCROW_FLOP` and pays the fees above the escrow from the miner balance. Falls back to stock offers when the fees actually paid in the last hour exceed a budget, or the balance is low. | `--turns stock` (off) |

The leaders offer spends real balance: on our miner, about 50–300 FLOP of fees per hour at 1024 turns for 1 FLOP. Turn it on only with the [escrow gate](../escrow-gate/README.md) and a fee budget you accept. It also needs `SESSION_OFFER_MIN_ESCROW_FLOP` and `SESSION_OFFER_MAX_TURNS` in your worker environment.

## Tips since runtime 1014062

Until 31 Dec 2026 the pool priority of a tip reached its ceiling at about 0.055 FLOP per registration, so a higher tip bought nothing. The first version of this patch paid exactly that. Runtime `1014062` changed the scale: priority is now proportional to the tip, and block space is an auction. The old formula drops to about 0.038 FLOP, and almost nothing gets included. **If you installed an earlier version, reinstall.**

What we measured on 31 Dec 2026:
- **Old formula:** our miner got no transaction into a block for 33 minutes. With about 0.15 FLOP per registration, the next 20 batches all landed.
- **A fixed tip goes stale.** The lowest included tip rose from 0.054 to about 0.18 FLOP within 35 minutes, and batches at 0.15 started to fail again.
- **Median of the last 8 blocks:** replayed over 2,100 blocks (about 75 minutes), this price would have reached the included range every time, at 0.18 FLOP on average. A fixed 0.15 dropped to 90% in the last third. This is a replay, not a live result, and it covers one short period.

Limits and fallbacks:
- **Lookups get 4 seconds in total.** After that the patch uses the last price it read (up to 60 s old), then 0.2 FLOP per registration (`FLOP_TX_TIP_FALLBACK_FLOP`). `FLOP_TX_TIP_PERCENTILE` (default 50) sets the percentile. Both are environment variables for your own override file, not `apply.sh` options.
- **`--tip-max`** limits the price of one ordinary registration. A larger transaction pays in proportion to its size, up to `--tip-cap`.
- **`--tip-cap`** should be at least `--tip-max` × `--batch-max`, otherwise full batches bid under the market when the price is high.
- **`--tip-hourly`** counts every signed attempt, although only included transactions pay. Once it is spent, every transaction, settlements included, is signed with tip 0, which currently means no inclusion. Raise it if you see `hourly limit reached`.
- **The hourly count is kept in memory.** A worker restart, including a rerun of `install`, starts it from zero, so up to twice the budget can be spent in an hour with one restart.

## Result on one Testnet miner

These figures predate runtime 1014062 and the market price.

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
node test/t-patch.mjs && node test/t-tip.mjs   # offline tests, no chain, no keys
```

Run it in a root shell that survives a dropped SSH connection (`tmux`, or `sudo systemd-run --unit=flop-worker-patch --collect bash /path/to/flop/worker-patch/apply.sh install …` with the absolute path and read the log under `<dir>/worker-patch/`):

```sh
sudo bash apply.sh install                      # miner kit in /opt/flop-miner
sudo bash apply.sh install --dir /opt/my-miner --project my-miner \
  --files "docker-compose.miner.yml docker-compose.backend.yml docker-compose.local.yml"   # other installs
sudo bash apply.sh install --gate-state /path/to/escrow-gate/state --tip-hourly 100         # with the escrow gate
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
- `[tip] … (market, … per registration; last hour …)`, and `hourly limit reached`;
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
- `test/t-tip.mjs`: 20 offline tests of the tip price, scaling, limits and fallbacks.
