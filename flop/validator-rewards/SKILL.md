---
name: flop-validator-rewards
description: Check a FLOP Testnet validator's finalized stake, block production, inference fees and balance. Use for validator profiles, daily rewards reports, or verifying an operator-authorized fee claim.
---

# FLOP Testnet validator rewards

## Inspect

Use a public SS58 validator address. Run the bundled script with Node.js 22+ and npm as a regular user.

```sh
bash scripts/validator-rewards.sh "$VALIDATOR"
```

Pass a second argument containing the previously reported finalized block to count blocks over (baseline, current] and calculate the change in free balance. Use an archive endpoint when the baseline or previous session precedes pruning. The default endpoint is wss://testnet.flop.network. Override FLOP_RPC only with a trusted endpoint. The helper pins the Testnet genesis, installs @polkadot/api 17.0.2 in a temporary directory and never loads a wallet. It limits lookback to 120,000 blocks and 96 sessions.

- Report current membership, next-session membership and production eligibility separately. An Aleph committee rotates independently.
- Read producerCommittee.authoredBlocks at each session end. Use the on-chain sessionBlocks length because the producer session is not a fixed-length Aleph session.
- Separate automatic block income from pending inference fees. The free balance change includes transfers, claims and fees. Never add a claim to the balance change a second time.
- A null pending value means unsupported accounting or insufficient evidence. Runtime 1014057 uses a Q64 global index and Q128 credit accounting. The helper estimates only eligible active seats with zero sponsor fee share and settled backing indexes. Check rewardPolicy and active sponsorship before interpreting an operator claim.
- For daily monitoring store the last finalized height after successful delivery. Record the timezone, persist the message date, and skip duplicate runs. On errors retain the previous baseline. Confirm the destination before enabling external notifications.

## Operator claim

Only on explicit authorization to claim for a specific account. Do not automatically claim, transfer, stake or change the sponsor. Keep keys on the operator host and outside the Hub, chat, scripts and logs.

1. Confirm genesis, current runtime metadata, signer address, fee-accounting status and position beneficiary. Recheck staking and fee policy when the runtime changes.
2. For an operator position on runtime 1014057 use validators.claimInferenceFees(validator, None). The legacy claimRewards call is disabled. An inference position belonging to a sponsor requires its own review.
3. Check paymentInfo, spendable balance and account nonce. Avoid a claim when the fee consumes the estimated payout. Use a short mortal era and the existing signer.
4. Submit once. Require a finalized successful extrinsic, validators.InferenceFeesClaimed for the expected beneficiary and transactionPayment.TransactionFeePaid at the same extrinsic index. Record gross, fee, net, height and transaction hash. If status is uncertain reconcile before any retry.

The Hub profile is available at https://hub.posthuman.digital/explorer/flop-testnet/address/ADDRESS. Replace ADDRESS with the public account. For operations see https://docs.flop.network/docs/run-validator.
