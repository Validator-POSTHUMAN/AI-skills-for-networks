# FLOP Testnet agent kit

Keeps a FLOP Testnet **agent wallet** busy with no manual work and no LLM tokens:

- **Faucet:** claims the Testnet agent faucet when the wallet runs low, with safe nonce handling.
- **Paid sessions:** once a day, runs one paid session with an **independent** miner, spending the free balance minus a 0.05 FLOP fee reserve. It picks the next listed miner whose own minimum escrow fits, so the faucet's first 1 FLOP grant is enough to start. The escrow is minted to the agent as Testnet Agent Vouchers.
- **Watcher:** posts to Telegram only when something changes, plus one daily summary.

Everything here is plain code: Node.js inside the official FLOP CLI image, and Python 3 with the standard library only. No AI model runs anywhere in the kit.

| File | What it is |
|---|---|
| `install.sh` | Installer, also used by the one-liner on hub.posthuman.digital |
| `agent-loop.mjs` | The loop: faucet plus one independent-miner session per day |
| `flop-watch.py` | The watcher: Telegram only on changes, daily summary, optional miner checks |

## Quick start

```sh
curl -fsSL https://hub.posthuman.digital/flop/agent-kit.sh | bash -s -- \
  --agent <agent SS58> --keystore ~/flop/keystore.json --password-file ~/flop/keystore.pass \
  --miner '<miner SS58>,https://<miner session endpoint>,qwen/qwen3-8b' \
  --tg-token-file ~/flop/bot.token --tg-chat -100… [--tg-thread <topic>] --start
```

The hub URL serves this directory's `install.sh` pinned to a reviewed commit. The same installer also runs straight from GitHub: `curl -fsSL https://raw.githubusercontent.com/Validator-POSTHUMAN/AI-skills-for-networks/main/flop/agent-kit/install.sh | bash -s -- --help`.

**What you need first:**
- The agent wallet as a polkadot JSON keystore (`flop keys import` can make one from a seed offline).
- Its password in a separate file.
- Both files mode `600` and owned by the user who runs the kit. The loop container runs as that user's uid, so its files stay readable by the watcher without sudo.
- Docker, and a systemd user session for the watcher timer. To keep the timer running while you are logged out, run `sudo loginctl enable-linger $USER`.

**What the installer does:**
1. Checks the tools and the file permissions.
2. Downloads `agent-loop.mjs` and `flop-watch.py` and verifies their pinned SHA-256.
3. Writes `~/flop-agent/config.json` and `~/flop-agent/run-loop.sh`.
4. Installs the watcher timer if you give Telegram details.
5. With `--start`, starts the loop.

It never reads, prints or copies the keystore or the password; it only mounts them read-only into the container. It never creates wallets and never signs anything itself.

## Picking independent miners

- **Only miners that are not yours.** A session with your own miner earns nothing, and the miner pays about 2.6 FLOP in evidence and settlement fees per session (flop-labs/network#2012).
- **Where to look:** public miner catalogues, and the gateway's quotes at `https://gateway.testnet.flop.network/v1/models` (field `x-flop.price_sources`).
- **Vet each miner:**
  - it is active and calibrated;
  - most of its recent channels are PAID (`https://testnet.flopscan.io/api/compute-channels/<id>`);
  - its minimum escrow is covered (often 0.9–3.5 FLOP).
- **Use the exact lowercase model slug** the miner advertises, for example `qwen/qwen3-8b`.
- **Give each miner's own minimum escrow** as a fourth field when it is above 0.9 FLOP: `--miner 'SS58,https://endpoint,qwen/qwen3-8b,3.5'`. Include at least one miner with a minimum of 0.9 FLOP or less, so the first 1 FLOP grant can be spent (repeat grants need the previous one spent).
- **List 2–3 miners.** On a failure, the loop tries the next one 30 minutes later.

## Operating

- **Events:** one JSON line each in `~/flop-agent/state/loop/sessions.jsonl` (`start`, `faucet`, `session`, `stop`).
- **Timers and the faucet nonce:** `state/loop/state.json`. They survive restarts.
- **Stop gracefully:** `touch ~/flop-agent/state/loop/STOP`. The loop stops at its next check, normally within a minute; a session in progress finishes first. Never kill the container in the middle of a session.
- **Start again:** `~/flop-agent/run-loop.sh` (it refuses while the loop is still running).
- **The loop stops by itself after:**
  - 3 failed sessions in a row;
  - 8 failed sessions in total;
  - 8 faucet failures that cannot be retried.
- **Faucet, as of 2026-12:**
  - Answers such as "Faucet busy" and "claim queue is full" are common (flop-labs/network#2209, #2294). The loop retries every 2 hours without stopping.
  - Every claim carries an explicit nonce that the loop stores before sending it (without `--nonce` the CLI would pick a new one each time).
  - A claim the CLI accepts is counted only when the grant shows on chain (event `faucet-credited`); until then only that nonce is reconciled.
  - State is written atomically; an unreadable `state.json` stops the loop instead of starting fresh.
  - It always uses the nonce the CLI names in its reply: the same one while the claim may still be in flight, the next one when the faucet says the attempt never reached it. So a claim is never paid twice.
- **Public RPC:** it can take 10–15 s per call. The loop passes `--rpc-timeout 60000` to the CLI, because the 10 s default fails.

## Watcher on a miner host (optional)

Add these to `~/.config/flop-watch.local.env` (the installer keeps this file on reinstall):

```
MINER=<miner SS58>
MODEL=qwen/qwen3-4b
ENDPOINT_URL=https://<your session endpoint>/ready
WORKER_CONTAINER=<miner-worker container>
AUTO_RECONCILE=1
```

The watcher then also alerts on these problems:
- the public endpoint stops answering (a hung tunnel);
- the gateway stops quoting your miner (it dropped out of discovery);
- the worker stopped;
- the endpoint ad is no longer `published to the mailbox`;
- the signer is fenced;
- the miner's balance falls below `MINER_FLOOR`.

With `AUTO_RECONCILE=1` it clears a signer fence by itself and reports every attempt and its outcome to Telegram; anything other than `finalized_success` with the fence gone stays an alert. It uses the worker's own recovery call (`POST /internal/signer-fence`: the in-process form when the worker reports the failure as recoverable in process, otherwise mode `reconcile`), once per fence. It only settles the outcome of the transaction that is already signed. It never restarts the worker and never deletes the fence file. Turn this on only if the operator agrees to it.

The mailbox has no public read path, so the watcher checks discovery through the gateway's quotes.

Part of the [FLOP skill](../SKILL.md). Licence: see the repository root.
