#!/usr/bin/env bash
# Read-only check that a FLOP Testnet miner endpoint is ready to be listed in
# community miner directories, plus a draft listing request to post yourself.
#
# It runs from any machine, needs no key, token or root, and never posts,
# signs or changes anything. It only calls the public session endpoint:
#   GET  /session/info        expect 401 (the endpoint and tunnel answer);
#   POST /session/info-proof  a fresh 32-byte challenge; expect ready=true,
#                             the Testnet genesis and your miner account;
#   POST /session/offer       optional (SESSION_OFFER_ON_DEMAND=1); reports
#                             the signed offer's minEscrow and maxDuration.
# The draft is printed to stdout. Read it, then post it yourself (see the
# "Getting listed" part of SKILL.md for where).
#
# Usage:
#   flop-miner-listing.sh --miner <miner ss58> --endpoint https://<host> [--model <slug>]
#                         [--gpu "1x RTX 4090"] [--genesis <hex>] [--json]
# Exit: 0 ready to list, 1 a check failed, 2 usage or missing tool.
set -euo pipefail

MINER="" ENDPOINT="" MODEL="" GPU="" JSON=0
GENESIS=918abd58fb16306b30ef3886514cfaebffecb4de43e82b6f8ec4795c43cfd800  # FLOP Testnet, observed Nov–Dec 2026

usage() { sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --miner) MINER="${2:-}"; shift 2 || usage ;;
    --endpoint) ENDPOINT="${2:-}"; shift 2 || usage ;;
    --model) MODEL="${2:-}"; shift 2 || usage ;;
    --gpu) GPU="${2:-}"; shift 2 || usage ;;
    --genesis) GENESIS="${2:-}"; shift 2 || usage ;;
    --json) JSON=1; shift ;;
    -h|--help) usage ;;
    *) echo "unknown argument: $1" >&2; usage ;;
  esac
done
[ -n "$MINER" ] && [ -n "$ENDPOINT" ] || usage
case "$ENDPOINT" in https://*) ;; *) echo "the endpoint must be public https" >&2; exit 2 ;; esac
ENDPOINT="${ENDPOINT%/}"
GENESIS="${GENESIS#0x}"
for t in curl python3 od; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }; done

CHALLENGE=$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')
INFO_CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$ENDPOINT/session/info" || true)
PROOF=$(curl -s --max-time 30 -X POST -H 'content-type: application/json' \
  -d "{\"challenge\":\"$CHALLENGE\"}" "$ENDPOINT/session/info-proof" || true)
OFFER=$(curl -s --max-time 30 -X POST -H 'content-type: application/json' -d '{}' "$ENDPOINT/session/offer" || true)

# Values reach Python through the environment only, never through the program text.
MINER="$MINER" ENDPOINT="$ENDPOINT" MODEL="$MODEL" GPU="$GPU" GENESIS="$GENESIS" JSON="$JSON" \
INFO_CODE="$INFO_CODE" PROOF="$PROOF" OFFER="$OFFER" python3 -I - <<'PY'
import json, os, sys
E = os.environ
B58 = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"

def ss58_account_hex(addr):
    n = 0
    for c in addr:
        if c not in B58:
            return None
        n = n * 58 + B58.index(c)
    raw = n.to_bytes((n.bit_length() + 7) // 8, "big")
    raw = b"\0" * (len(addr) - len(addr.lstrip("1"))) + raw
    if len(raw) == 35:   # 1-byte prefix + 32-byte key + 2-byte checksum
        return raw[1:33].hex()
    if len(raw) == 36:   # 2-byte prefix
        return raw[2:34].hex()
    return None

def load(s):
    try:
        return json.loads(s)
    except Exception:
        return None

checks, fails = [], 0
def check(ok, label, detail=""):
    global fails
    checks.append({"ok": bool(ok), "check": label, "detail": detail})
    if not ok:
        fails += 1

code = E["INFO_CODE"]
check(code == "401", "GET /session/info answers 401 without a token", f"HTTP {code}")

proof = load(E["PROOF"]) or {}
acct = ss58_account_hex(E["MINER"])
check(acct is not None, "miner address decodes as SS58", E["MINER"])
check(bool(proof), "POST /session/info-proof returns JSON", "" if proof else (E["PROOF"][:120] or "no answer"))
check(proof.get("genesis_hash", "").removeprefix("0x") == E["GENESIS"], "proof names the Testnet genesis", proof.get("genesis_hash", "-"))
check(acct is not None and proof.get("account_id", "").removeprefix("0x") == acct, "proof names this miner account", proof.get("account_id", "-"))
check(proof.get("ready") is True, "proof says ready", f"ready={proof.get('ready')}")
check(bool(proof.get("signature")), "proof is signed")

mi = proof.get("model_identity") or {}
model = E["MODEL"] or mi.get("requested_slug") or ""
if E["MODEL"] and mi.get("requested_slug") and E["MODEL"] != mi.get("requested_slug"):
    check(False, "model matches the proof", f"--model {E['MODEL']} vs proof {mi.get('requested_slug')}")
version = (proof.get("image") or {}).get("version", "")

offer = (load(E["OFFER"]) or {}).get("offer") or {}
min_escrow = None
if offer:
    check(offer.get("miner") == E["MINER"], "signed offer names this miner", offer.get("miner", "-"))
    try:
        min_escrow = int(offer.get("minEscrow", "0")) / 10**18
    except ValueError:
        pass

res = {"ready_to_list": fails == 0, "miner": E["MINER"], "endpoint": E["ENDPOINT"], "model": model,
       "worker": version, "precision": mi.get("precision"), "on_demand_offer": bool(offer),
       "min_escrow_flop": min_escrow, "max_duration": offer.get("maxDuration"), "checks": checks}
if E["JSON"] == "1":
    print(json.dumps(res, indent=2))
    sys.exit(0 if fails == 0 else 1)

for c in checks:
    print(("ok   " if c["ok"] else "FAIL ") + c["check"] + (f"  ({c['detail']})" if c["detail"] else ""))
print("on-demand offer: " + (f"yes, minEscrow {min_escrow:g} FLOP, maxDuration {offer.get('maxDuration')}" if offer and min_escrow is not None
                             else "no (POST /session/offer not enabled or not answering)"))
if fails:
    print(f"\nNOT ready to list: {fails} check(s) failed. Fix them first; directories run the same checks.")
    sys.exit(1)

terms = (f"minimum escrow **{min_escrow:g} FLOP**; please route only opens of at least {min_escrow:g} FLOP, preferably through the signed offer"
         if min_escrow else "[TBD: your minimum escrow and any routing terms]")
gpu = f", {E['GPU']}" if E["GPU"] else ""
offer_line = (f"- `POST /session/offer` returns a miner-signed offer with `minEscrow` {min_escrow:g} FLOP and `maxDuration` {offer.get('maxDuration')}.\n"
              if offer and min_escrow is not None else "")
print(f"""
---- draft listing request (review, then post it yourself) ----
Could you list this miner? You have my permission to list it, route independent buyers to it, and run readiness checks (at most one per minute, please).

| | |
|---|---|
| Miner account | `{E['MINER']}` |
| Endpoint | {E['ENDPOINT']} |
| Model | `{model}`{gpu} |
| Worker | `{version}` |

Checks today:
- `GET /session/info` answers 401 without a token.
- `POST /session/info-proof` with a fresh 32-byte challenge returns a signed proof with `ready: true`, the Testnet genesis and this account.
{offer_line}
**Terms:** {terms}.

Not affiliated with FLOP Labs. Test FLOP has no value.
---- end of draft ----""")
PY
