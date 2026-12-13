# G2 notes: decisions, dead ends, handoff

Gate owner log. The contract is `docs/g2-design.md`; this file holds the why, the dead ends and the state.

## Plan (2026-12-13)

| Gate | Owner | Acceptance |
|---|---|---|
| Program: circuits + Anchor program on devnet | agent (opus-max), worktree `../ion-g2` branch `g2-hidden-stops` | `relayer/scripts/smoke.ts` runs every instruction on devnet: add, seal to a local test key and decrypt, reseal, cancel (good and bad key), store and seal secret, post_window + check with real Pyth updates; every computation's rent claimed |
| Watcher: Rust enclave, reproducible EIF, PCRs, TS attestation verifier | agent (opus-max), worktree `../ion-g2-watcher` branch `g2-watcher` | enclave runs non-debug on the host, attestation verifies with pinned PCRs, two clean builds give one PCR0, decrypts a devnet sealed stop, reaches HL over TLS through vsock |
| Relayer, test client, done-line runs | gate owner after both | the done line, measured |

## Decisions and why

- Hybrid kept: G0 measured Arcium check at 3.4 to 3.8 s, so the enclave fires and `check` is the backstop.
- Nonces come from the program counter, never from the caller: Rescue CTR is additive and `from_arcis` uses owner nonce + 1, so a caller-chosen nonce lets a malicious relayer force keystream reuse and recover a stop from its own known stop.
- Watcher reads sealed stops from Solana over TLS itself, not from the relayer: Rescue ciphertexts are malleable, and the relayer must not be able to shift a trigger or a size.
- `check` takes only Pyth-verified prices with publish_time newer than the last check, and only operator-signed: a free high/low argument would let the relayer binary-search every trigger.
- Trade keys derive from one seed kept in the MXE (`store_secret`, `seal_secret`): a restart then keeps every approved agent key, so stops keep firing without each user re-approving with Face ID. Cost: the admin-trust gap now covers trade keys too (documented).
- Backstop orders are signed by the phone's fast key: with the watcher down its trade keys are down too, and the relayer holds no trading key. Phone offline and watcher down: the public disaster stop. Follow-up: watcher pre-signs backstop orders into the MXE.
- One account per stop (PDA keyed by a random 16-byte id): no slot reuse races, and `packed_account(stop, 26, 272)` reads nonce plus ciphertexts without the program re-reading them.
- No MAC on phone inputs in G2: the relayer holds the admin key here, so a MAC would not change what it can do. Needed once admin and relayer split (malleated size or trigger).

## Facts

- Host i-047aff760308b6dbd (35.74.239.95), aarch64, Nitro CLI 1.5.4, allocator 1 vCPU / 2048 MiB, so the parent keeps 1 vCPU and about 1.3 GB free. No node, rustc, git or socat on the host; `vsock-proxy` present. Clock: Amazon Time Sync, 0.4 us offset.
- From the host: api.hyperliquid-testnet.xyz TCP 5 ms, TLS done at 14 ms. api.devnet.solana.com TLS done at 147 ms.
- Agave 4.4.2 binaries (SBPF v3 build and deploy): `/private/tmp/claude-501/-Users-karimbaba/45480430-2fb0-4b19-8783-a591c133df44/scratchpad/agave-4.4.2/solana-release/bin`. Solana 3.1.10 CLI: `~/.local/share/solana/install/active_release/bin`.

## State

- Worktree `../ion-g2` off origin/main c60d568; `program/` scaffold copied from the G0 spike (patch, toolchain, Arcium.toml, Cargo.lock).

## Program gate log (agent, 2026-12-12 local / 2026-12-13 UTC)

Facts gathered:
- Program id `8qeUMZUUuYKNR3jEZRBf8EzgjzMiCxkupx2Ps6UNAHTU` (keypair `program/target/deploy/ion-keypair.json`, gitignored; upgrade authority = ion-g2.json).
- Pyth feed ids (Hermes `/v2/price_feeds`, symbol `Crypto.<X>/USD`): BTC e62df6c8...5b43, ETH ff61491a...0ace, SOL ef0d8b6f...b56d, HYPE 4279e31c...d98b.
- Hyperliquid TESTNET asset indices (`meta`, 213 assets): SOL 0, BTC 3, ETH 4, HYPE 135.
- All 7 circuits compile with arcis 0.16.0 on the first try (`arcium build --skip-program`, 60 s). Weights: add_stop 404.7M, seal_to_watcher 373.8M, reseal_all 637.1M, check 537.6M, cancel_stop 355.5M, store_secret 353.2M, seal_secret 353.2M. Arcium fee = 10,000 + weight x 1 micro-lamport, so 10.35k to 10.64k lamports each. The "owner.public_key is unused" warning on Shared inputs also appeared in G0, whose seals decrypted fine.

Decisions (why):
- Callbacks never fail on business mismatches or on an aborted computation (`Failure`): they log, change nothing and return Ok, so the computation finalizes and its rent stays claimable. Only a bad BLS signature returns an error. A pending stop or secret left by an abort is cleaned by `retire_stop` / `reset_secret`.
- Output binding: add_stop and store_secret write the expected output nonce (program nonce + 1) at queue time and the callback requires the output nonce to equal it. Seal callbacks require the output key to equal the current `Config.watcher_x25519` and the output nonce to beat the stored `sealed_nonce` (the counter is monotonic, so a late callback for an older computation cannot overwrite a newer seal).
- Stops in reseal/check/cancel callbacks are read from remaining accounts by hand (owner + discriminator), so a stop closed while its computation was in flight is skipped instead of failing the callback. The `#[arcium_callback]` macro drops fn generics, so `Account::try_from` on remaining accounts is not usable there.
- `initialize` requires the program's upgrade authority (front-running guard); `init_*_comp_def` require `Config.admin` (a front-run comp def with a bad URL would be permanent). Both are hardening on top of the design.
- Devnet SOL is the binding constraint: ion-g0.json held 0.497 SOL (not the 5 SOL the brief assumed), ion-g2.json 3.0. Agave drains the buffer into the payer before it funds ProgramData (`programs/bpf_loader/src/lib.rs` v4.4.2 line 282), so a first deploy needs one program's rent, not two. An upgrade needs ProgramData plus a full buffer (about 3.7 SOL for this binary), which the wallets cannot cover: a fix after deploy means closing the program and deploying a new id (MXE init 0.049 SOL plus comp defs) unless more SOL arrives.
- Built at opt-level "z" for that reason: 722,600 bytes and 1.861 SOL of rent (opt-level 3 was 867,760 bytes, 2.235 SOL). The 12 "overflows the maximum allowed frame space" lines in the SBF build are all in anchor_syn/syn parser code that never links into the program; G0's deployed builds printed the same 12.

## Deploy (2026-12-13 UTC)

- Buffer `6e9UuN9H...` written in 18 s over Helius, dumped back and hash-checked (sha256 prefix e0454f0d) before `solana program deploy --buffer` (4.4.2 CLI, `--max-len 722600`): tx `2oydwn8E...`, slot 532,543,694, ProgramData `3MXKx6gU...`.
- MXE: `arcium deploy --skip-deploy --cluster-offset 456 --recovery-set-size 4` (txs `QXSKWGHj...`, `KKmiRiNM...`), 33 s. MXE x25519 `a58bb6de...631f`.
- Circuits: release `g2` of karimbabasf/ion-circuits; all 7 downloaded assets hash to the `circuit_hash!` values (build/*.hash).
- `relayer/scripts/setup.ts`: initialize plus 7 comp defs, 9,675,650 lamports in all (comp defs 0.92M to 1.09M each, mostly rent). Results in `program/results/setup.jsonl`.

## Smoke (2026-12-13T07:21Z run, all 17 checks ok)

- `relayer/scripts/smoke.ts`, results in `program/results/smoke.jsonl` (run `2026-12-13T07:21:01.082Z`; the 07:19 run failed only on my event-name check, its computations' rent was recovered by `scripts/claim.ts`, tx `4vGmc61S...`).
- Every step ok: add_stop x3, seal_stop + decrypt, reseal of 2 padded to 5 + decrypt at index 0 and 2, cancel wrong key (CancelRejected, stop stays) then right key (closed), store_secret + seal_secret + seed decrypts, post_window from two Full-verified BTC updates (round 1), check fires only S2, replayed window rejected (0x1781 = StalePrice), retire S2, 10 of 10 computations' rent claimed (txs `3xQLHxX2...`, `5prVJ4yQ...`).
- Net per computation 16,353 to 16,637 lamports (5,000 fee + 10,000 + weight/1e6 Arcium fee + 1,000 claim share), equal to the expected value within 1 lamport. Queue CU 150k to 177k (limit set to 400k). Queue to callback 3.9 to 4.8 s (7.0 s for the first of three queued back to back). Computation rent held until claim 1.73M to 2.73M lamports.
- Fixture in `program/deploy.json`: stop `FCjkpQDS...` (id ba4752f4...), Secret sealed to the TEST key, watcher_epoch 2.

## Wallet event (report to the lead)

- 2026-12-13T07:21:22Z: 0.3 SOL left ion-g2.json to `7RVSC9qtV6JY1WjcJMdcaHV7M2vyp8cg6xWt6ARYzMME`, tx `4yLjA1TCGd3Tk9bAG6B6UMhRukdJKAgXof4qixY7m187bC7NCFEP3oTgkCSbKfaUiqzptfsTVMgddrtv8YzT2n5Z`, a plain System transfer. Not sent by the program gate (it fell inside the smoke run, whose `run_spent_lamports` 297,571,325 includes it). Balance after: 0.7739 SOL. Resolved: the g2-relayer agent sent it to its host relayer key per its brief, and may take more later.

## Deviations from docs/g2-design.md (to write into the doc in the PR)

1. `set_roles(admin, operator)` and `reset_secret()` added (brief).
2. `initialize` requires the program's upgrade authority; `init_*_comp_def` require `Config.admin` (design said "payer").
3. `retire_stop` also closes pending stops (recovery from an aborted add_stop).
4. Callbacks: aborted computation or mismatch = log, no change, Ok; bad BLS signature = error. add_stop/store_secret store the expected output nonce (program nonce + 1) at queue time and accept only that output; seal callbacks need output key == current watcher key and output nonce > stored sealed_nonce.
5. `StopsFired.round` is the Window round when the callback lands; StopsFired is emitted even when no id fired (the relayer waits on it). reseal emits one StopSealed per stop.
6. post_window also requires high >= low after scaling and each coin at most once; prices scale to 1e8 from any Pyth exponent.
7. Seed packing: seed = e0.to_le_bytes(16) || e1.to_le_bytes(16). Client-chosen nonces stay below 2^64 (program nonces start at 2^64), which matters for any key that also receives program outputs.
8. `live_stops` is kept by the add_stop, check and cancel callbacks and by retire_stop.

## HANDOFF (2026-12-13T07:35Z, program gate agent retired at 400k context)

Done and committed: circuits, program, devnet deploy, MXE, comp defs, ion-circuits release g2 (hash-checked), relayer lib + setup/smoke/claim scripts, smoke all green, fixture in deploy.json.

Exact next steps:
1. Write the deviations above into docs/g2-design.md (a "Deviations in the deployed program" section or inline), flip G2 to "running" in status.json, commit.
2. Push, open the PR to main (description: what landed, program id, MXE key, smoke evidence, costs, deviations, open items).
3. Harsh self-review with `gh pr review --comment`, security pass: nonce supply (counter, +2, start 2^64; client nonce rule), account and owner checks (typed PDAs, remaining stops by owner + discriminator + size, duplicates rejected), Pyth (owner rec5EK..., discriminator, Full, feed, publish_time > last, high >= low; no max-age vs clock), admin/operator (has_one everywhere; initialize upgrade-authority gated; comp defs admin), callback output verification (BLS via verify_output, nonce/key binding, Failure path), rent claims (scripts/claim.ts recovers by scanning queue txs).
   Known items for the review (G2 admin-gap class, document, not fix): relayer can replay a phone ciphertext into a second stop id (duplicate stop); a stale reseal callback could seal an old stop into a closed-then-recreated PDA with the same id; no Pyth max-age.
4. Fix Critical/Important. Constraint: an in-place upgrade needs about 3.7 SOL (ProgramData + full buffer) and the wallets hold about 0.77 + 0.50; a program fix means `solana program close` and a new program id (MXE init 0.049 SOL + comp defs 0.01) unless Karim adds devnet SOL. Doc-only and relayer-only fixes need no redeploy.
5. `gh pr merge --squash --delete-branch`.

## Coordination after the handoff (2026-12-13)

- Told g2-relayer "roles free": it may run set_roles (admin and operator to host key 7RVSC9qt...). After that the program gate cannot sign admin/operator ixs with ion-g2.json. Conditions sent: keep the fixture until the watcher's decrypt test is done; production order = retire fixture stop, set_watcher(real key), reset_secret, enclave store_secret, seal_secret.
- Told g2-watcher: decrypt semantics confirmed (sealed_nonce as stored, sealed_index = output element position); no separate fixture deployment (no SOL for a second 1.86 SOL program); reset_secret clears the test seed. The watcher asked for a different fixture shape (nested stop/secret with data_b64); deploy.json keeps the lead's brief shape, with live accounts readable by address.

## Lead decision: 8qeUMZ = FIXTURE deployment, fresh program for production (2026-12-13 ~07:45Z)

Blocked on SOL when received: ion-g2.json 0.774, ion-g0.json 0.497 (not about 5). A fresh deploy needs about 1.93 SOL (program rent 1.861 for 722,600 bytes, MXE init about 0.05, comp defs about 0.01, Config/Secret/Window about 0.003, fees). Note for the record: the deployed Secret is not write-once; `reset_secret` (admin) zeroes it. That instruction has not been run on chain yet.

Steps for whoever deploys the production program (same code, new id):
1. `solana-keygen new -o program/target/deploy/ion-keypair.json` (move the fixture keypair aside first; never commit either), then put the new pubkey in `declare_id!` (programs/ion/src/lib.rs) and both `[programs.*]` entries in Anchor.toml.
2. Do NOT rebuild circuits (their hashes are compiled into the program and match the g2 release). Rebuild only the program: Agave 4.4.2 `cargo-build-sbf --manifest-path programs/ion/Cargo.toml --sbf-out-dir target/deploy`, then `anchor idl build -p ion -o target/idl/ion.json`.
3. Buffer deploy with the 4.4.2 CLI (`write-buffer`, hash-check the dump, `program deploy --buffer ... --max-len <size>`), then `arcium deploy --skip-deploy --cluster-offset 456 --recovery-set-size 4 --program-keypair ... --program-name ion -u <helius>`.
4. relayer: keep the fixture IDL as a separate file, point `src/idl/ion.json` at the new IDL, run `node scripts/setup.ts` (initialize + comp defs + MXE key). Never run smoke.ts steps 4 (secret) on production; Secret stays empty for the enclave's first boot.
5. deploy.json: top level = production; move the current values under `fixture` with its own program_id and mxe_x25519 (`8qeUMZUU...`, `a58bb6de...`). Send the new program id and MXE key to g2-watcher.

## Production deployment (2026-12-13 ~08:00Z, after the lead topped ion-g2 up to 2.565 SOL)

- Program `BR8jULqULpPBtWS7gSqQRdBk87LcSYyVYg9QA3ZohauU` (same code, new `declare_id!`; circuits not rebuilt, hashes unchanged), buffer `5HKumC3e...` hash-checked (3efb1595...), deploy tx `3yZPNiWa...`. MXE txs `4KsxrWep...`, `Rf949wuJ...`; MXE x25519 `d22d581b...587e`. setup.ts: initialize + 7 comp defs, 9,675,650 lamports.
- `scripts/sanity.ts` (no watcher key, no Secret): add_stop then check with the empty window (nothing fired), retire, 2 claims. Secret empty, watcher_epoch 0. Results in `program/results/sanity.jsonl`.
- deploy.json: top level = production; `fixture` carries the 8qeUMZ deployment (program_id, mxe_x25519, pdas, comp_defs, `relayer/src/idl/ion-fixture.json`). Relayer scripts target production by default; `ION_IDL=ion-fixture.json` targets the fixture.
- The fixture keypair moved to `program/target/deploy/ion-fixture-keypair.json` (gitignored).

## PR #11 review (fresh opus-max, 2026-12-13): 0 Critical, 2 Important, 5 Minor

- I2 fixed in code: `check` rejects windows older than any stop in the batch (`WindowBeforeStop`).
- Minors fixed in the same build: client nonces < 2^64 (`ClientNonce`, M4); `sealed_nonce` primed at add_stop (M1, seal part) and at store_secret (M2).
- Docs only: I1 (operator malleability plus check probing; the real fix is the MAC deferred to the admin/relayer split; the old "cannot learn stops through check" line was wrong), M3 (sentinel limit), M5 (upgrade authority row, reseal callback 560 B).
- Not fixed, documented: check/cancel callbacks are not bound to a stop instance (closed and re-created address within about 4 s; malicious operator only).
- New binary 725,712 bytes (sha cf7598c6...), declare_id BR8j. The fixture 8qeUMZ keeps the pre-review binary (decrypt paths unchanged). Upgrade of BR8j in place needs about 1.88 SOL in hand; asked the lead for 743,000,000 lamports. Fallback: close BR8j, deploy a new id.

## Self-funded upgrade (2026-12-13, instruction from coordinator a09a71846a41b68c8)

- Checked first: the watcher's `watcher/tests/fixtures/devnet-fixture.json` holds the fixture Stop (391 B), Secret (173 B) and Config (426 B) bytes with correct discriminators; no account layout changed between the deployed and reviewed binaries (only the `STOP_CREATED_AT` constant was added).
- Closed the fixture program 8qeUMZ: 1.861140475 SOL back to ion-g2. Its accounts stay readable on chain; no instruction can touch them any more.
- `solana program extend` refuses less than 10,240 bytes, so ProgramData grew by 10,240 (the binary needed 3,112).
- Upgrade: buffer `8u1FZpP1...` hash-checked, `solana program upgrade` tx `5i1DqdKcVXg2yF69TJhLjDAXaZEzTzzgMww9vSbmqcBVUFsrgMkF7zYiv6V58HKZVnVHfL45fGCqM8RmmAePTe9q`, slot 532,561,892; the deployed bytes hash to cf7598c6... (full sha in deploy.json).
- sanity.ts cannot run any more: the relayer's set_roles (07:40Z) made its host key admin and operator, and roles stay as they are. Instead `scripts/sim-upgrade.ts` simulates add_stop as that operator with signature checks off: a nonce below 2^64 reaches QueueComputation (152,400 CU), and 2^64 fails with ClientNonce (6023). Result in `program/results/sanity.jsonl`.
- smoke.ts now refuses to run unless `ION_ALLOW_SMOKE` names the program id (it registers a TEST key and stores a test seed). The fixture IDL and the ION_IDL switch are gone.
