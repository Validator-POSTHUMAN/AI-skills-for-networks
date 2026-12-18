#!/usr/bin/env bash
# Read-only FLOP Testnet validator report. Requires Node 22+ and npm.
set -euo pipefail
[[ $# -ge 1 && $# -le 2 && $1 =~ ^5[1-9A-HJ-NP-Za-km-z]{46,47}$ && ${2:-0} =~ ^[0-9]+$ ]] || { echo 'Usage: validator-rewards.sh ADDRESS [BASELINE_BLOCK]' >&2; exit 2; }
node -e 'if (parseInt(process.versions.node)<22) process.exit(1)' || { echo 'Node 22+ required' >&2;exit 2; }
umask 077
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cd "$work"
npm install --registry=https://registry.npmjs.org --ignore-scripts --no-fund --no-audit --loglevel=error --save-exact @polkadot/api@17.0.2 >&2
cat > validator-profile.mjs <<'PROFILE'
// FLOP Testnet 1014057 uses a Q64 per-seat index and Q128 backing credits.
// Only estimate an active operator with no sponsor share or unsettled backing changes.
export function pendingFees(spec, global, seat, credits) {
  if (spec !== 1014057 || !seat?.active || !seat.qualified || BigInt(seat.sponsorTotal) !== 0n ||
      BigInt(seat.backingIndex) !== BigInt(seat.operatorIndex) || !BigInt(seat.total)) return null
  const delta = BigInt(global.index) - BigInt(seat.globalIndex)
  if (delta < 0n) return null
  const principal = BigInt(seat.total)
  const scaled = ((delta << 64n) + BigInt(seat.remainder)) / principal
  return units((scaled * principal + BigInt(credits ?? 0)) >> 128n)
}
function units(x) { return Number(BigInt(x) / 1000000000000n) / 1e6 }

export async function profile(api, hash, address) {
  const at = await api.at(hash)
  const { validators: v, producerCommittee: p, session } = at.query
  const [header, index, auth, committee, keys, record, stake, global, seat, credits, status, account, len, current] = await Promise.all([
    api.rpc.chain.getHeader(hash), session.currentIndex(), p.authoredBlocks(address), p.producerCommittee(),
    session.queuedKeys(), v.validators(address), v.sponsoredStakeByValidator(address), v.inferenceFeeGlobal(),
    v.inferenceFeeSeats(address), v.inferenceFeeCredits(address), v.inferenceFeeStatus(), at.query.system.account(address),
    p.sessionBlocks(), session.validators(),
  ])
  if (record.isNone) return null
  const info = record.unwrap()
  const height = header.number.toNumber()
  const start = height - len.toNumber() + 1
  const result = {
    height, start, session: index.toNumber(), authored: auth.toNumber(),
    active: current.some(a => a.toString() === address),
    producer: committee.toJSON().current.some(([a]) => a === address),
    queued: keys.some(([a]) => a.toString() === address),
    stake: units(info.totalStake.toString()), sponsored: units(stake.toString()),
    free: units(account.data.free.toString()), reserved: units(account.data.reserved.toString()),
    pending: String(status) === 'Ready' ? pendingFees(at.runtimeVersion.specVersion.toNumber(), global.toJSON(), seat.toJSON(), credits.toJSON()) : null,
    sessionDelta: null, priorAuthored: null, sessionFees: null,
  }
  if (start > 1 && start <= height) {
    try {
      const prev = (await api.at(await api.rpc.chain.getBlockHash(start - 1))).query
      const [old, count, last] = await Promise.all([prev.system.account(address), prev.producerCommittee.authoredBlocks(address), prev.session.currentIndex()])
      if (last.toNumber() === result.session - 1) {
        result.sessionDelta = units(account.data.free.toBigInt() - old.data.free.toBigInt())
        result.priorAuthored = count.toNumber()
        if (result.pending !== null && result.active) {
          const first = (await api.at(await api.rpc.chain.getBlockHash(start))).query.validators
          const [initial, baseline] = await Promise.all([first.inferenceFeeSeats(address), first.inferenceFeeGlobal()])
          const before = initial.toJSON()
          if (before?.qualified && before.active && !BigInt(before.sponsorTotal)) {
            const delta = BigInt(global.toJSON().index) - BigInt(baseline.toJSON().index)
            if (delta >= 0n) result.sessionFees = units(delta >> 64n)
          }
        }
      }
    } catch { /* Archive history may be unavailable on pruned endpoints. */ }
  }
  return result
}

PROFILE
cat > rewards.mjs <<'CLI'
import {ApiPromise, WsProvider} from '@polkadot/api'
import {profile} from './validator-profile.mjs'
const address=process.argv[2]
if(!/^5[1-9A-HJ-NP-Za-km-z]{46,47}$/.test(address))throw Error('Expected a Testnet validator SS58 address')
const timer=setTimeout(()=>{console.error('RPC timeout');process.exit(1)},90000)
const api=await ApiPromise.create({provider:new WsProvider(process.env.FLOP_RPC || 'wss://testnet.flop.network'),noInitWarn:true})
try{
  if(api.genesisHash.toHex()!=='0x918abd58fb16306b30ef3886514cfaebffecb4de43e82b6f8ec4795c43cfd800')throw Error('Wrong Testnet genesis')
  const hash=await api.rpc.chain.getFinalizedHead()
  const row=await profile(api,hash,address)
  if(!row)throw Error('Validator not registered')
  const from=Number(process.argv[3] || 0)
  if(from){
    if(!Number.isSafeInteger(from)||from<1||from>=row.height||row.height-from>120000)throw Error('Invalid baseline')
    let end=row.height,blocks=0,steps=0
    while(end>from){
      if(++steps>96)throw Error('Session limit')
      const q=(await api.at(await api.rpc.chain.getBlockHash(end))).query
      const [len,count]=await Promise.all([q.producerCommittee.sessionBlocks(),q.producerCommittee.authoredBlocks(address)])
      if(!len.toNumber())throw Error('Missing session length')
      blocks+=count.toNumber()
      const before=end-len.toNumber()
      if(before<from){
        const prev=(await api.at(await api.rpc.chain.getBlockHash(from))).query
        blocks-=(await prev.producerCommittee.authoredBlocks(address)).toNumber()
      }
      end=before
    }
    const prev=await api.at(await api.rpc.chain.getBlockHash(from))
    row.from=from
    row.blocks=blocks
    row.balanceDelta=Number((row.free-Number((await prev.query.system.account(address)).data.free.toBigInt()/1000000000000n)/1e6).toFixed(6))
  }
  console.log(JSON.stringify({address,...row},null,2))
}finally{clearTimeout(timer);await api.disconnect()}

CLI
node rewards.mjs "$@"
