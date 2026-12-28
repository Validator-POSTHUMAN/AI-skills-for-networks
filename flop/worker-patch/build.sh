#!/usr/bin/env bash
# Build the POSTHUMAN worker patch for FLOP miner-worker v0.1.865 (and only that image).
#   bash build.sh [OUT_DIR]      -> OUT_DIR/miner-worker-0865-posthuman.mjs (default OUT_DIR: ./build)
# It copies the stock bundle out of the digest-pinned image (no network, no secrets), checks its SHA-256,
# prepends the hooks in hooks/ and makes nine text edits, each of which must match exactly once.
# Then it runs `node --check` on the result inside the same image and prints its SHA-256.
# What each hook does: README.md. Signing stays in the worker's own signer lane; nothing here signs.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${1:-$HERE/build}
IMG='ghcr.io/flop-labs/flop-core/miner-worker:v0.1.865@sha256:6b0cacff793ea5d20e68031abad2313da648715be8e122477375004a5d81891c'
ORIG_SHA=7ae148fa4bb16d931d8c849e013da6c95e23a92523f8a2024b458ecca5227474
BUNDLE=/repo/sdk/miner-worker/miner-worker.mjs
NAME=miner-worker-0865-posthuman.mjs
command -v docker >/dev/null && command -v python3 >/dev/null || { echo "needs docker and python3"; exit 2; }
mkdir -p "$OUT"
docker image inspect "$IMG" >/dev/null 2>&1 || docker pull -q "$IMG" >/dev/null
docker run --rm --network none --entrypoint cat "$IMG" "$BUNDLE" > "$OUT/orig-0865.mjs"
echo "$ORIG_SHA  $OUT/orig-0865.mjs" | sha256sum -c --quiet - || { echo "stock bundle is not $ORIG_SHA"; exit 1; }
python3 -I - "$HERE/hooks" "$OUT/orig-0865.mjs" "$OUT/$NAME" <<'PY'
import os, sys
hooks, src, dst = sys.argv[1:]
s = open(src).read()
hook = "\n".join(open(os.path.join(hooks, x)).read().strip() for x in
                 ("hook-fees.js", "hook-tip.js", "hook-turns.js", "hook-era.js", "hook-dead.js", "hook-regbatch.js"))
R = [
 # tip: every tx signed by the tracked signer lane
 ("d=await t.signAsync(this.signer,{nonce:l.toString(),era:c,blockHash:i,genesisHash:this.api.genesisHash})",
  "d=await t.signAsync(this.signer,{nonce:l.toString(),era:c,blockHash:i,genesisHash:this.api.genesisHash,tip:await globalThis.__flopTip(this.api,t,this.signer.address,l,c,i)})"),
 # turns: optional leaders offer (FLOP_TURNS_MODE=leaders), stock otherwise
 ("O=await mY(e.api,e.signer.address,n,i,o,{minEscrow:E,maxTurns:u.maxTurns??IP(s)},t)",
  "O=await globalThis.__flopTurns(()=>mY(e.api,e.signer.address,n,i,o,{minEscrow:E,maxTurns:u.maxTurns??IP(s)},t),{api:e.api,addr:e.signer.address,floor:m,maxTurns:u.maxTurns??IP(s),sticky:t})"),
 # era: mortal period from the finality lag instead of a fixed 64 (CH=64 stays for the calibration cap)
 ('c=this.api.registry.createType("ExtrinsicEra",{current:o.number,period:CH})',
  'c=this.api.registry.createType("ExtrinsicEra",{current:o.number,period:await globalThis.__flopEra(this.api,o.number)})'),
 # nonce: skip the reservation of a fenced attempt whose mortal death <= finalized (port of the 0.1.898 allocator)
 ("let o=s=>{let a=new Set(this.attempts.flatMap(u=>u.reserved?[BigInt(u.reserved.nonce)]:[])),c=this.floor>s?this.floor:s;for(;a.has(c);)c++;return c};",
  "let o=(s,b)=>{let a=new Set(this.attempts.flatMap(u=>u.reserved?b!==void 0&&!u.ready()&&!this.active.has(u)&&BigInt(u.reserved.death)<=b?(globalThis.__flopDead(u.reserved,b),[]):[BigInt(u.reserved.nonce)]:[])),c=this.floor>s?this.floor:s;for(;a.has(c);)c++;return c};"),
 ("l=this.allocate?this.allocate(u):u",
  "l=this.allocate?this.allocate(u,BigInt(o.number.toString())):u"),
 # registrations: per-channel ordering (activations concurrent, transcript after them) and forceBatch queue
 ("registerChannel(t,r){let n=L(t),",
  "registerChannel(t,r,q){if(globalThis.__flopRegBatch.on)return globalThis.__flopRegBatch.chan(L(t),r,q);let n=L(t),"),
 ('required")})),r("retention_before")',
  'required")},s)),r("retention_before")'),
 ("retryableRegistration:n instanceof xa?async(l,d)=>{let f=",
  "retryableRegistration:n instanceof xa?async(l,d)=>{if(globalThis.__flopRegBatch.isBatchId(l))return globalThis.__flopRegBatch.retryable(n,l);let f="),
 ("if(n instanceof xa){await f(new ns({submit:(p,m,b)=>n.submitTracked(p,m,b,d)}));return}",
  "if(n instanceof xa){if(globalThis.__flopRegBatch.on)return globalThis.__flopRegBatch.add(e,n,l,d,x=>Ent(e,x),()=>f(new ns({submit:(p,m,b)=>n.submitTracked(p,m,b,d)})));await f(new ns({submit:(p,m,b)=>n.submitTracked(p,m,b,d)}));return}"),
]
for t, _ in R: assert s.count(t) == 1, "edit target not found exactly once: " + t[:60]
assert s.count("period:CH") == 1 and s.count("CH=64,Bnt=6e4") == 1
# context: in publish, s is the turn index (null = transcript); Ent is the finalized registration check
assert s.count("{commitment:i,channelId:o,turnIndex:s}=n") == 1 and s.count("registrationPresent:l=>Ent(e,l)") == 1
nl = s.index("\n"); body = s[nl + 1:]
for t, r in R: body = body.replace(t, r)
out = s[:nl + 1] + hook + "\n" + body
for _, r in R: assert out.count(r) == 1, r[:60]
assert out.count("period:CH") == 0 and out.count("CH=64,Bnt=6e4") == 1
for g in ("__flopEra", "__flopDead", "__flopRegBatch", "__flopTip", "__flopTurns", "__flopFees"):
    assert out.count(f"globalThis.{g}=") == 1, g
assert out.count('"__FLOP_REG_BATCH_DEFAULT__"') == 1
open(dst, "w").write(out.replace('"__FLOP_REG_BATCH_DEFAULT__"', '"on"'))
PY
docker run --rm --network none -v "$OUT/$NAME:$BUNDLE:ro" --entrypoint node "$IMG" --check "$BUNDLE"
sha256sum "$OUT/$NAME"
