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
