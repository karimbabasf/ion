# G3 Shield notes: decisions and dead ends

Newest entries at the bottom of each section.

## Setup (2026-12-13 UTC)

- Worktree `../ion-g3`, branch `g3-shield` off origin/main c60d568.
- Keypairs outside the repo: `~/.config/solana/ion-shield.json` (pool authority, relayer payer, upgrade authority, `DEbofWbEGWPSQHri5vjHKNQYUZk9qYtYhLfCRjiFRGcr`, funded 4.3 SOL from ion-g0), `~/.config/solana/ion-shield-program.json` (program id `CGARbtNupMSdeCGT1qvULvRcaxmRqZPikhY9H6y6MHDY`), `~/.config/solana/ion-shield-cctp.json` (CCTP probe, 0.3 SOL, `8Cmnirzt69kgkDrcjBVocbuWvHyQLtHGGckuPVRbY2Uu`).
- Toolchain as G0: Arcium 0.16.0, Anchor 1.0.2, circuits with `arcium build --skip-program`, program with Agave 4.4.2 `cargo-build-sbf` (SBPF v3) and the `patches/solana-nostd-sha256` patch copied from G0.

## Decision: the naive slot design leaks the link Shield exists to hide

The brief's shape (one encrypted slot per user, `deposit_credit` credits it, `fund_request` debits it) puts the same slot account in the deposit transaction and in the funding request. Depositor -> slot -> destination is then public, and the encryption only hides amounts. The done line ("the only on-chain link to the depositor is deposited into the pool") fails.

Fix, keeping one encrypted slot per user keyed by a random id: credits never name a slot in plaintext.
- `deposit` and `close_credit` append an inbox entry: public amount plus the slot id encrypted to the MXE (`deposit_credit` / `close_credit` circuits re-encrypt the phone's one-time `Enc<Shared>` to `Enc<Mxe>`).
- A slot reads the inbox in windows of 8 entries (`absorb`, and folded into `fund_request` and `withdraw`): the MPC adds every entry whose encrypted id equals the slot id. Every slot reads every entry after its start position, so reads reveal nothing about which entries matched.
- Alternatives weighed: decoy groups (rewrite k slots per credit) cap the anonymity set at about 8 because of the 1,232-byte callback limit; a receipt-plus-encrypted-bitmap mixer needs per-page locks and a sealing computation. The inbox needs neither and its anonymity set is every credit since the slot's start.
- Cost of the choice: each slot pays one computation per 8 inbox entries it has not read. Production pages the inbox (see docs/shield.md).

## Decision: funding routes

- Production: program instruction `release_cctp` CPIs `depositForBurnWithHook` from the vault, destination taken from the on-chain batch, so the relayer cannot redirect funds.
- Stand-in (testnet only, custody shortcut, must not ship): `release_standin` moves the size from the vault to a pool-owned mirror account; the relayer pays the destination with `usdSend` from a pool HL treasury key it holds. Returns move mirror -> vault in `close_credit`, signed by the pool authority.
- A background agent (`cctp-route`) is testing whether HyperCore testnet -> Solana devnet (`sendToEvmWithData`) mints real Circle devnet USDC. If yes, the real CCTP route can be exercised; results go to `shield/CCTP.md`.

## Circuits (compiled 2026-12-13)

| Circuit | Weight (ACU) | Size |
|---|---|---|
| deposit_credit, close_credit | 343,818,162 | 166 KB |
| absorb | 579,879,882 | 553 KB |
| fund_request, withdraw | 600,622,978 | 568 KB |

## Next

Program (`programs/ion_shield`), build, deploy to devnet, MXE init, circuits to a new `ion-circuits` release, comp defs, relayer, e2e.
## PR 1 merged: https://github.com/karimbabasf/ion/pull/9 squash 1f81ed1 (design doc, G3 running).

## Build and deploy (2026-12-13)

- Program size: 872 KB at opt-level 3, 728 KB at "s", 688 KB at "z" (695,096 bytes with the CCTP CPI). Kept "z": devnet rent is about 2,575 lamports per byte, so 1.79 SOL instead of 2.25. The stack-frame "Error:" lines from cargo-build-sbf are in anchor-syn and syn (host-only proc-macro code built for the target), exit 0, same as G0.
- `arcium build --skip-program` generated a new program keypair and rewrote Anchor.toml to `3M55tAVQ...`; the MXE init then looked for that program. Fix: put the real id back in Anchor.toml and keep `target/deploy/ion_shield-keypair.json` = `~/.config/solana/ion-shield-program.json`.
- Deploy: buffer write 15 s over Helius, deploy tx `3EZMVzoc2Aq2Xr9emWkp7RfatG1c7xoCBX7BkSxkiaAgCS2r1NvXxovFE6Nyp95qUMhxuFPa5pqVPUJ9EPyPdZGc`. MXE init `4MK4nEk5...`, key recovery `3TVseCkr...`, 0.049 SOL.
- Circuits: `karimbabasf/ion-circuits` release `shield-v1` (README lists bytes, weight, SHA-256; matched the `.hash` files the program embeds). deposit_credit == close_credit and fund_request == withdraw byte for byte; each still has its own comp def.
- Setup (`npm run setup -- --interval 30 --treasury-usdc 110`): 5 comp defs, test USDC mint `6xrXy8HFMpp4ELfUidCjEASNcbGxLDBu5EBeBAUedLSR`, stand-in pool `BABEvc6k9nAGmKdfbSLk4kbajaCTnZKDd4n9GetcwLvf` (30 s batches), HL testnet treasury `0x4D5F8dbf6FbE16B701F4580350a40d36ffF8A5cc` funded 110 from wallet 1 (109 arrived), mirror minted 109. 0.083 SOL.

## First e2e (2026-12-13 07:15Z)

- Deposits A 1,000, B 250, C 400: callbacks 3.97, 4.09, 3.68 s after send.
- Slots X, Y, Z each read the same 3-entry window; decrypted with their own view keys: 1,000, 250, 400. The inbox match works.
- fund_request 100 from X: queue confirmed 1,544 ms, callback seen 4,668 ms (250 ms polling). Payer delta 5,744,825 lamports = 10,000 tx fee (2 signatures) + Arcium fee + 3,156,950 computation rent (reclaimable) + 906,400 op rent (reclaimable) + about 1.66M batch account rent (first request of the window; not reclaimable in this version: no `close_batch`). X decrypted to 900 after.
- Gap found: batch accounts are never closed. Each 5-minute window with requests leaves about 1.66M lamports of rent behind. Needs a `close_batch` once every entry is released.
- Rest of the run: release (stand-in) `5NC2ahp3...` (Solana) then `usdSend` 100 from the treasury; D received 99 (activation fee). D bought 0.0168 ETH at 1,488.2 and sold at 1,487.29, sent 98.962307 back. `close_credit` callback 4.4 s; X decrypted to 998.962307. Withdraw 50 from Y to a fresh Solana address: received 50, Y decrypted to 200. Rent reclaim: 10 computations, 0.027 SOL back.
- Link check: deposit A's accounts contain no slot X key; the fund_request's accounts contain no depositor A key; depositor A has 2 signatures (ATA setup by the authority, the deposit). D's Hyperliquid ledger has exactly 2 entries: 100 in from the treasury (`0x50973ef52984...`), 98.962307 out to it (`0xa1e80c5ada5d...`). Full trail: `evidence/e2e-2026-12-13.json`, log `evidence/e2e-2026-12-13.log`.
- Unit tests: 6/6 (`npm test`), Hyperliquid L1 signing matches the SDK vectors that ios/IonTests uses.

## HANDOFF (2026-12-13 ~07:20Z, retired at 401k context)

State: branch `g3-shield-pool` (off origin/main 1f81ed1), pushed. PR 1 merged (#9, squash 1f81ed1). Program deployed and the done line met on devnet (above). Authority wallet 2.366 SOL; ion-g0 0.497 SOL. Program upgrade needs a 1.79 SOL buffer temporarily (refunded).

Still running when I retired: background agent `cctp-route` (CCTP spec and probes). Its files: `shield/CCTP.md`, `shield/relayer/src/cctp.ts`, `shield/relayer/scripts/cctp-probe.ts`. Read CCTP.md section 6 for whether HyperCore testnet -> Solana devnet minted Circle devnet USDC into `8Cmnirzt69kgkDrcjBVocbuWvHyQLtHGGckuPVRbY2Uu`'s ATA. If it did (and 115 more were bridged), the real route can be shown: `initPool(Circle devnet USDC 4zMMC9srt5Ri5X14GAgXhaHii3GnPAEERYPJgZJDncDU, sizes, 30, ROUTE_CCTP)`, deposit 101+ from that keypair, absorb, fund_request 100, then `CctpRoute.fund` (`release_cctp`, deployed but never run). If not, the PR says the CCTP path is built and spec-checked but unexercised.

Exact next steps:
1. `cd shield/relayer && npm test && npm run typecheck` (both passed at handoff, before the cctp agent's last edits).
2. Open PR 2 from `g3-shield-pool`: title "G3: Ion Shield on devnet: encrypted-inbox pool, relayer, e2e". Body: done-line trail from `evidence/e2e-2026-12-13.json` (depositor A -> vault `2wWE3L9c...`; inbox entry with encrypted slot id; slot X fund_request `ywqfGN6j...`; release `5NC2ahp3...`; treasury -> D usdSend, HL hash `0x50973ef52984...`; D's fills; D -> treasury `0xa1e80c5ada5d...`; close_credit `5qDk5BJZ...`), the two empty link sets, decrypted balances, fund_request latency (queue confirmed 1,544 ms, callback seen 4,668 ms) and cost (10,000 tx fee + about 10,600 Arcium fee net, plus 3.16M computation rent and 0.91M op rent reclaimed, plus 1.66M batch rent per window not reclaimed), stand-in label (custody shortcut, must not ship), known gaps.
3. Harsh self-review with `gh pr review --comment` incl. security (custody, accounting, replay). Known findings to list: no `close_batch` (rent leak per window); `close_credit` attribution trusted; stand-in treasury custody; inbox capped at 512; `release_cctp` unexercised; slot owner key is a co-signer so the relayer learns which slot asks (fine, it already sees timing).
4. Update `docs/shield.md` "Scaling limits" with Shield's measured numbers (fund_request about 21k lamports net, not G0's 16k) and the batch rent gap.
5. Merge origin/main into the branch (G2 edits status.json), set G3 "done" in `status.json`, `gh pr merge --squash --delete-branch`.
6. Vault note for Ion G3 (project note, index line, session line).

## Session 2 (finisher, 2026-12-13)

- origin/main has not moved past 1f81ed1: the merge is a no-op for now; recheck before the PR merge.
- CCTP.md section 6: HyperCore -> Solana devnet works (2.5 of 3 USDC landed in 11.1 s), but Solana -> HyperCore fails on testnet for a fresh address (`Can only transfer up to 1000 USDC to HyperCore per mainnet user`). So `release_cctp` stays unexercised; the PR says so.
- Plan for the two program gaps, one upgrade:
  1. `close_batch`: Batch gains `payer`; anyone may close a batch once its window ended, nothing is pending and every entry is released; rent goes to the payer of the first request. Old-layout batches from run 1 (one account, 1.66M lamports) stay stuck; `runBatches` filters by the new size.
  2. `close_credit` attribution: the funded destination D must sign (secp256k1 precompile, checked through the instructions sysvar) the exact credit: pool, amount, the one-time pubkey, nonce and encrypted owner. The authority still attests the amount (it must co-sign), but can no longer choose who gets a return. Replay: a receipt PDA `["ret", pool, nonce]` per credit (350,200 lamports, kept). D is already public from fund_request, and its Hyperliquid transfer back already shows the amount, so naming it in close_credit adds no link.
- Built (711,008 bytes, no new stack-frame errors in ion_shield), extended program data by 20,000 bytes, upgraded: `4ZLRwUKbu6QHmQH1LJiCEXD1RR4AtRgwpfEpiQjPSSN41cfYiP2eH27t3CpcMbKKvdHYGD5emH1F4BNdD92gUABw`. Authority 2.366 -> 2.321 SOL.
- Run 2a died at fund_request: the callback landed 124 s after queue (run 1: 4.7 s), past the 120 s wait. Chain state was right (op done, batch payer set). Wait raised to 300 s. Its orphaned funding was released, its batch closed (1,743,275 lamports back, `36C8tdGd...`), D's 99 USDC returned and credited with a D-signed close_credit (`4gD1e8rN...`).
- Dead end: the signed close_credit is 1,240 bytes as a legacy transaction (limit 1,232). Fix: every Shield op now goes out as v0 with the MXE lookup table (`AQExpQKk...`, 10 Arcium accounts plus the instructions sysvar). The e2e link check now includes lookup-loaded keys.
- Run 2 (07:31Z), all green: decrypted balances 1,000 / 250 / 400, fund_request confirmed 1,669 ms, callback 4,496 ms; close_batch refused before release (BatchUnreleased), closed after (1,743,275 back); close_credit signed by another key refused (BadReturnSignature), signed by D credited 98.967385; withdraw 50; links empty (deposit A -> slot X, fund_request -> depositor A, close_credit -> slot X). Evidence files replaced; run 1 is in git at 6a8abe8.
- Tests: 7/7 (new: close_credit signature layout and recovery), typecheck clean (fixed a `.ts` import in cctp-probe).
- PR 2: https://github.com/karimbabasf/ion/pull/10, self-review posted (no Critical; the three Important items are the Not shippable list). G3 set to done in status.json.

## Fix round A (gate R, 2026-12-13): C1, I1 in the program; C2, I3, I6, I7 in the app

Worktree `../ion-fix-a`, branch `fix-a` off origin/main 3496f62. Watcher and relayer/ belong to the other fixer.

### C1 decision: one return account per funded address, no authority in close_credit
- The lead's sketch ("credit only to the funding slot, at most what D was funded with") fails two ways: a winning position returns more than its funding, so the cap blocks real profits; and it still lets the authority double dip (fund its own D' with 100, keep the 100 on Hyperliquid, credit 100 of someone else's unattributed return to itself, repeat). The report says the same of a funded-only check.
- Fix: `release_*` creates `Funded` PDA `["funded", pool, D]` (marker: the pool paid D). Returns land in a token account owned by that PDA (CCTP: `sendToEvmWithData` with destinationRecipient = ATA(owner Funded PDA) and the createATA hook, the probed path). `close_credit` is permissionless: D signs the encrypted owner and amount (unchanged message), the program moves exactly `amount` from D's return account into the vault, so a credit can never exceed what reached D's account and never touches anyone else's return. A failed or cancelled credit refunds to D's return account (retry needs no new attest).
- Stand-in (custodial, A5): new authority-only `attest_return(D, amount)` moves mirror -> D's return account after the relayer sees D's usdSend. The authority still vouches stand-in amounts (testnet only, documented); it can no longer touch CCTP returns at all.
- USDC sent straight to the vault is never creditable (no authority path left). Documented.
### I1 decision
- `release_cctp` open to any payer (report fix; destination, CPI target, forwarder, hook pinned).
- New `reclaim_funding`: RECLAIM_WINDOWS (10) windows after a batch window ends, an approved, unreleased funding can be paid back to a Solana token account named in a secp256k1 signature by its destination D (the phone holds D). Entry state RECLAIMED; `close_batch` treats it as spent. Covers a relayer that never releases and a CCTP release Circle refuses.
### Done (fix round A, 2026-12-13)
- Program: close_credit permissionless from D's return account (ATA of PDA `["funded", pool, D]`), `attest_return` (stand-in, authority), release_* take `destination` and create the Funded marker, release_cctp open to any payer, `reclaim_funding` after RECLAIM_WINDOWS = 10. 5 Rust unit tests (`cargo test -p ion_shield --lib`, needs `arcium build --skip-program` first for build/; that command rewrites Anchor.toml and declare_id!, restore both with git checkout).
- Devnet upgrade in place: extend +40,000 bytes, buffer `FpbCNY3a...`, deploy `FPMixioaMB6N9guqKnVs3ZzqHWWNitTsFNpcYgLwJNGYNAXpFnjxymfMdEs5JTvQ8xsAoCibh18kVhd7RQjTTdZ`; on-chain bytes sha256 68697fc7db231769... = local build (744,432 bytes). Authority 2.18 SOL after.
- Red/green on devnet: `npx tsx scripts/fix-a-check.ts` before the upgrade 0/4 (C1 theft accepted, op done; release_cctp NotOwner), after 10/10 (evidence/fix-a-before.json, fix-a-after.json). The red runs moved 3 test USDC mirror -> vault (test mint only).
- Relayer: shield.ts (closeCredit, attestReturn, reclaimFunding, releaseStandin with destination), routes.ts (release_cctp destination), e2e.ts (attest before credit), IDL regenerated. 9/9 node tests, typecheck clean.
- iOS: C2 pins (owner 1, pool 2, slot 4; deposit 1 and 3), slot verified on chain at setup and on every read, deposits wait for it; I7 slot and wallet read from public RPC in separate flows, bridge GET /slot and /wallet removed; I3 master_nonce recorded at seal, chainFire fired/notFired/replaced; I6 activeAssetCtx for screen, positions, private positions and stop coins, 10 s freshness on marks and mids. IonTests 99/99 (11 new in FixRoundATests.swift).

### HANDOFF (retired at 402k context)
Next steps, in order:
1. Start the Shield bridge from this worktree: `ios/bridge/run.sh` (8788). Check the relayer tunnel on 8787 (`ssh -L 8787:127.0.0.1:8787` to the Tokyo host; SSH allows only an allowlisted range; if this Mac's IP moved outside it, report that, do not edit AWS).
2. `ios/scripts/e2e.sh FBCE29A1-1E21-4BFB-A5E4-2C24D2C14A92 <scratch dir>` (devnet plus Hyperliquid testnet). It exercises the new bridge close_credit (attest_return, then the D-signed credit) and the app's RPC reads and pins. The stand-in treasury holds about 102 testnet USDC.
3. Open PR(s) from branch `fix-a`: commit 1 = C1, I1 (shield/, ios/bridge/shield-bridge.ts, docs/shield.md); commit 2 = C2, I3, I6, I7 (ios/). Self-review with `gh pr review --comment`, then `gh pr merge --squash --delete-branch`. No AI attribution lines (a hook blocks them).
4. Merge origin/main (the I2/I4/I5 fixer edits docs/security-review.md too), mark C1, C2, I1, I3, I6, I7 "fixed in <squash sha>", PR and merge that.
5. Remove the worktree: `git worktree remove ../ion-fix-a` (from the main checkout).
Limits to state in the PR: the CCTP return leg into a PDA-owned ATA is not run live (Circle forwarder, createATA hook with an off-curve owner); stand-in amounts stay authority-vouched (A5); the iOS red for I3, I6, I7 is a compile failure of the new guards on old code, while C2's test shows the old check accepting the bridge-owned open_slot.

### Gate R finisher (2026-12-13)
- Live enclave runs fix round B's image (PCR0 6336f9d5). fix-b had no PR; app pins, the attestation fixture and pcrs.json vectors taken from origin/fix-b 28b0f2c (56330a5). IonTests 99/99.
- iOS e2e (devnet plus HL testnet, bridge from this branch): passed in 276 s, near stop fired, return 98.97 through attest_return and the D-signed close_credit.
- Self-review found one Important: open `release_cctp` let any payer pick max_fee in (0, 1%]. Circle charges the whole max_fee and a fee under the forwarder's risks funds stuck on HyperEVM, with the entry already RELEASED (no reclaim). Fix: the authority alone for RELEASE_GRACE_WINDOWS (1) after the window, then anyone at exactly the 1% cap. Upgrade `4ByBfjy6...` (extend +10,240), on-chain bytes = local build (745,032, sha256 66be15ba...). Rust 6/6, relayer 9/9; fix-a-check --quick 7/8 (reclaim skipped by --quick) in evidence/fix-a-after-grace.json. The grace gate is not exercised live (no CCTP pool on devnet).
- Dead end, do not repeat: running fix-a-check while the Shield bridge is up lets the bridge release the check's fundings and pay them on Hyperliquid. It paid 100 testnet USDC from the stand-in treasury to a throwaway D (0x97fadf24...) whose key is gone. Stop the bridge before fix-a-check. The treasury holds 3.73 testnet USDC (perp withdrawable): refill before the next e2e. The quick run left one approved funding (batch 59906831 #1) for reclaim or release.

## G6b: Shield mainnet on the CCTP route (2026-12-14)

Worktree `../ion-g6-shield`, branch `g6-shield` off origin/g6-mainnet-chain 4184cc7. Fork ports 18899/18900/18001/18002-18030.

### Facts gathered
- Iris mainnet fee quote, `GET https://iris-api.circle.com/v2/burn/USDC/fees/5/19?forward=true&hyperCoreDeposit=true` at 2026-12-14T01:25Z: Fast (1000) minimumFee 1 bps, forwardFee low 225,608, med 236,808, high 248,007 (USDC base units); Standard (2000) 0 bps, same forward fees.
- Circle forwarding-service doc (fetched 2026-12-14): HyperCore deposit service fee 0.20 USDC plus dynamic gas; excess maxFee goes to priority fee, never refunded (matches CCTP.md: feeExecuted == maxFee); a maxFee below fast fee + forward fee runs as a Standard transfer with forwarding.
- circlefin/hyperevm-circle-contracts `src/CctpForwarder.sol` `mintAndForward(message, attestation)` is `external` with no role check: a burn Circle does not forward can be finished by anyone holding the attestation and HyperEVM gas. So a too-low fee is "stuck until someone relays on HyperEVM", not lost.
- Arcium macros read `build/<circuit>.arcis` (existence and byte length, compiled into init_comp_def), `.idarc`, `.weight`, `.hash`. All four must be in git for `cargo test` and the deploy build to work from a clean checkout.

### Plan
1. `mainnet` cargo feature (push first for g6-deploy). 2. Operator role, fee floor, L1, L3. 3. build/ in git, unit tests. 4. Relayer on config/networks.ts, mainnet CCTP only, return leg. 5. Mainnet fork harness `shield/fork/`. 6. PR after the lead's merge.
