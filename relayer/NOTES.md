# Relayer and test client: decisions, dead ends, handoff

Contract: `docs/g2-design.md`. This file holds the why and the state of the relayer gate.

## Host

- Node 26.15 from AL2023 `nodejs26` (dnf), run with native type stripping: no build step, no tsx. Mac runs Node 26.9.
- Layout: `~/ion-relayer` (700): `relayer.env` (600: SOLANA_RPC_URL, PYTH_API_KEY, copied from the Keychain over SSH stdin, never echoed), `keys/relayer.json` (600 in a 700 dir, generated on the host by `scripts/keygen.ts`, only the public key printed), `data/relayer.jsonl` (storage), `app/` (code, synced by `scripts/deploy.sh`).
- Relayer Solana key: `7RVSC9qtV6JY1WjcJMdcaHV7M2vyp8cg6xWt6ARYzMME`.

## Decisions

- Hyperliquid client in TS mirrors `ios/Ion/Hyperliquid`: own msgpack encoder (str8 rule, insertion-ordered keys), hand-built EIP-712 (type names contain a colon), prices and sizes as bigint in the program's 1e8 unit so wire strings never pass through floats. All 12 SDK vectors from `HLSignerTests.swift` pass (`npm test`).
- Live testnet check (`client/scripts/hl-live.ts`, 2026-12-13): approveAgent ok, IOC open and close filled, native trigger stop rested and cancelled, userFills returned both fills. Mac (SF) to /exchange: about 1.2 s per order.
- Hermes: one SSE stream per feed, so each payload proves one feed and posting it creates one PriceUpdateV2. Host probe: about 1 update per second per feed, 34 ms mean lag behind publish second.
- Backstop window restarts empty after every check and on every healthy heartbeat: every posted update is then strictly newer than the last one posted, which `post_window` requires, and the window always covers the time since the watcher last proved it was alive.
- Storage and logs: ids, signatures, counts and timings only. No prices either: a Pyth BTC price with expo -8 is the same integer as a 1e8 trigger, so a logged price could match a trigger in the grep proof.

- Reuse, not copy-edit: `src/ion.ts` and `src/idl/ion.json` are the program agent's files, copied byte-identical; on rebase take theirs. `src/chain.ts` wraps them (queue, callback, events to SSE, batched rent claims every 3 s).
- Backstop cost finding: the relayer cannot know a hidden stop's coin, so each check posts a high and a low Pyth update for every coin with a window (up to 8 posts, about 25k lamports each plus rent returned on close). That is more than G0's per-check estimate; it is the price of not leaking the coin.
- Validity rule for a latency run (summary.ts): the enclave cannot arm before the seal callback; a run counts only if the Mac saw a safe-side tick after the relayer saw the seal and before the enclave received its crossing mark (enclave clock moved to host time by the heartbeat offset). Testnet marks tick about once a second; HYPE's testnet mark did not move in 90 s, so runs use BTC (13.7 bps range in 90 s).
- Funding: ion-g2.json held only 1.067 SOL, so 0.3 SOL went to the host key (tx 4yLjA1TCGd3Tk9bA...) instead of 1 SOL; more after the program agent finishes spending. set_roles waits for the program agent's "roles free" (its smoke needs ion-g2.json as operator and admin).

## State

- Phase A done: HL client, relayer skeleton, host Node, key, env, Hermes probe.
- Phase B done on the fixture program 8qeUMZ (2026-12-13): set_roles to the host key (tx 5grS44jV...). Through the relayer API (`client/scripts/phase-b.ts`): add + seal 10.8 s, cancel with a wrong key rejected (5.3 s), right key closed (5.9 s), retire closed; SSE carried StopStored, StopSealed, CancelRejected, StopCancelled, StopRetired; every computation's rent claimed (1.7M to 2.4M lamports each).
- Dead end: the Anchor 1.0 coder names events in camelCase (stopStored); chain.ts normalizes to the design's PascalCase in one place.
- The fixture stop ba4752f4... and the fixture Secret stay untouched until the watcher's decrypt test is done (program agent's condition). The lead made 8qeUMZ the fixture and wants a fresh production program, blocked on devnet SOL; the relayer takes the program id from the IDL, so a new deploy needs only the new idl/ion.json and set_roles (or initialize with the host key as admin and operator).
- Production program BR8jULqULpPBtWS7gSqQRdBk87LcSYyVYg9QA3ZohauU (MXE d22d581b..., Secret empty, epoch 0): set_roles to the host key (tx 42xXU7hG...). The relayer runs against it only; the fixture 8qeUMZ is being closed and nothing here targets it.
- Enclave control facts (watcher agent): hb.stops is a count; `ids` (armed stop ids) and a store_secret nonce below 2^64 ship in the next watcher build (with the production program id and a reset_secret seed fix). Until then an enclave offers store_secret only if Secret was empty at its own boot. Item 3 (restart: every live stop id reported) needs that build.
- Phase C prep (2026-12-13): hard gate in `src/attest.ts`: an enclave is acted on (set_watcher, store_secret, seal_secret, reseal) only after its document verifies with the relayer's fresh nonce, public_key equal to the hello's x25519 (passed into the verifier and checked again), PCR0/1/2 equal to watcher/pcrs.json, pinned PCRs non-zero (debug mode zeroes them), age under 5 minutes. watcher/ resolves to the repo, else the watcher worktree, until PR 2 merges (`ION_WATCHER_DIR` overrides; deploy.sh syncs the same files). Backstop checks only stops created before the window's oldest update (program rule WindowBeforeStop).
- Phase C done (2026-12-13): production enclave ed15ae37... (CID 16, non-debug, PCR0 460d6ce5...) attested through the hard gate, set_watcher 2RH5GCzY... (epoch 1), store_secret callback 5Bk56Snf..., seal_secret callback 4rGL5xqr...; the enclave's secret_state went offered, awaiting_seal, ready (seed round trip) in 12 s. Wallet 1 approved the attested trade key 0x7bf3363d... as agent ion-watch; the fast key 0xCDf959E8... was already approved (HL answers "Extra agent already used" to a re-approval).
- D3 relaunch: `bash ~/ion/host/run.sh ~/ion/out/ion-watcher.eif` (watcher agent's script and image).
- Image swap (2026-12-13): the watcher's review fixes (PR #12) needed a second image (PCR0 a3c7ebc0...; trade_key user_data now keyed by the request's X25519 secret, so the client passes `shared`). D1 was halted after one run on image 1 (valid: 686 ms receive to ack, HL fill 455 ms after receive; kept as `client/results/runs-image1-trial.jsonl`, not counted); the done line is measured on the final image only. With the new pins the hard gate refused the old enclave ("PCR0 mismatch") as designed.
- Next: D1 to D4 on image 2 (ION_CONTROL=1 in relayer.flags binds 7000), wire watcher/verify into src/attest.ts and client/src/watcher-verify.ts.
