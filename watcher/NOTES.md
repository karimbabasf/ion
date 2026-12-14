# Watcher notes: decisions, dead ends, evidence

Gate: Ion G2 watcher (branch `g2-watcher`, worktree `../ion-g2-watcher`). Contract: `docs/g2-design.md` (Watcher section; not edited here). Deviations from it are listed at the end.

## Decisions and why

- Rescue is ported (`src/rescue.rs`, about 250 lines), not taken from `arcis-compiler`. arcis-compiler 0.16.0 pulls Arcium's MPC `primitives` and `core-utils` with dev features, rayon, zk-elgamal-proof and rc-pinned crypto crates (der, pkcs8, sec1, block-buffer). All of that would sit inside the enclave that holds every stop, for a 250-line cipher. The port is pinned instead by vectors from Arcium's own TS client in both directions (`vectors/`), and by the devnet fixture once the program exists.
- Field arithmetic: crypto-bigint 0.5.5 constant-modulus Montgomery residues (constant time, no alloc).
- Crypto crates stay on the mature RustCrypto line (k256 0.13, x25519-dalek 2, chacha20poly1305 0.10, hkdf 0.12): one rand_core (0.6) and one generic-array across them.
- TLS: rustls 0.23 with the ring provider and webpki-roots compiled in. The image has no CA files, no DNS: the enclave dials vsock ports and uses the host name only for SNI and certificate checks.
- `panic = "abort"`: a bug anywhere stops the process, so heartbeats stop and the backstop takes over, instead of a half-alive watcher reporting healthy.
- Feature `local` (TCP instead of vsock, no NSM) exists for Mac dev runs and the Mac-side order example. The enclave image is built without it.
- Chain reads find Config, Secret and Stops by Anchor discriminator through getProgramAccounts, so the watcher needs no PDA math.

## Plan

1. Rescue port plus TS vectors (both directions). 2. HL signer plus SDK vectors, wire rules. 3. Account parsing, seed state machine, trade keys, trade_key box. 4. Net: vsock, TLS, HTTP keep-alive, WS. 5. Control channel. 6. NSM. 7. Reproducible EIF (Mac Docker for the binary and image, host nitro-cli for the EIF). 8. Host scripts and stub. 9. TS verifier. 10. Runs, PR, review, merge.

## Open

- deploy.json from the program agent does not exist yet (checked at start). Placeholders until then.

## Evidence

### Acceptance 2: a Rust-signed IOC lands on Hyperliquid testnet (2026-12-13)

`security find-generic-password -s ion-hl-testnet-wallet-2 -a ion -w | cargo run --example hl_order --features local` (from the Mac). The example runs the production path: a stop sealed with a test MXE key, decrypted and armed by `state::Core`, fired by a live activeAssetCtx mark, signed with a trade key from the production HKDF derivation that wallet 2 approved as agent `ionwatch`.

```
approveAgent signer matches the SDK vector
wallet 2: 0x125abbe9b626c1515c7392f1b2b27f9f40192c6d
trade key for a random key_id: 0x29fbd58b58166c0b61402c47989dd63d94be4811
approveAgent: http 200 {"status":"ok","response":{"type":"default"}}
BTC mark 49069 ; size 0.00025
order 1 (open): 1141 ms http 200 {..."filled":{"totalSz":"0.00025","avgPx":"49077.0","oid":67061553445}}
order 2 (reduce-only close): 1242 ms http 200 {..."filled":{"totalSz":"0.00025","avgPx":"49074.0","oid":67061555924}}
```
Both filled: the wire format, signature, HKDF trade key, sealed-stop decrypt and the 5% IOC limit (51521 buy, 46613 sell, 5 significant figures) are right. Times are from SF, not Tokyo.

### Reproducibility so far (2026-12-13)

- Two clean image builds (second after `docker builder prune -af`) of the placeholder config: identical image tar `64e1803d...f172` and binary `3e733bd8...818c` (2,429,272 bytes). Build: `scripts/build-image.sh` (rust@sha256:a41f7740..., `--locked`, `rewrite-timestamp=true`, SOURCE_DATE_EPOCH=0).
- Two `nitro-cli build-enclave` runs (Nitro CLI 1.5.4, host) from one tar give identical PCR0/1/2, while the EIF files differ (`6994...` vs `ac72...`): the EIF metadata section carries the build time, which no PCR covers. Compare PCRs, never EIF hashes.
- Real-config image (program 8qeUMZ..., commit 0bddd21): tar `fb9c2e86ccbbd1d25c6a2f64d85c8462a3a4641df62092aceb910a13071bfc0d`, binary `1ea1812ca9200d0bca3d6bd6ea81c970c5193274e65e22a06e829bf610ee83d3`, PCR0 `e86c4554f332dbc8b49cb7dad2e4dac4b1c82ba487567b0764c2b90630a5b29cd1879474f20ecfc1e2899be2bc4e9594`, PCR1 `3b4a7e1b5f13c5a1000b3ed32ef8995ee13e9876329f9bc72650b918329ef9cf4e2e4d1e1e37375dab0ba56ba0974d03`, PCR2 `18acbe3bf65cc3d5a21d5bd0c875f019227103c85767cc0975097af91d598880bdedb4e7daac3d9100e09fb5ea15c17c`. Not yet recorded in pcrs.json (needs the final two-build pass, below).

### Acceptance 5: from inside the enclave (debug run, real config, host console)

```
[1797146924519] clock: within -324 ms of the NSM timestamp
[1797146924547] boot: hyperliquid meta, 213 perps
[1797146925219] boot: getProgramAccounts config=true secret=true stops=1 armed=0 in 670 ms; secret_state=awaiting_seal
[1797146925224] control: connected, hello sent
[1797146925241] marks: subscribed ["BTC", "ETH", "SOL", "HYPE"]
[1797146925271] marks: first activeAssetCtx mark for BTC
[1797146925613] chain: programSubscribe ok (199712)
```
Stub on the host saw `hb` every 5000 +/- 1 ms with `mark_age_ms` 135 to 1056 for all four coins. The one stop is the fixture stop, sealed to the TEST key's epoch 2, so it is correctly not armed.

### Acceptance 6: devnet fixture (`cargo test --test devnet_fixture`)

Both tests pass: the real MXE's sealed Stop and Secret (program 8qeUMZ..., captured into `tests/fixtures/devnet-fixture.json`) decrypt with the TEST key to the expected stop and seed, and the same accounts drive `state::Core` to secret `ready` and one armed stop.

## Handoff (2026-12-13, context retired at about 400k)

State:
- Branch `g2-watcher`, worktree `../ion-g2-watcher`. All code committed except what the last commit of this session adds (verify/).
- On the host now: a DEBUG enclave of the real-config image (PCRs read as zero), `ion-vsock-{hl,solana,control}` units active, and `node ~/ion/host/stub-relayer.mjs --attest out/attest-debug.json` running (log `~/ion/out/stub-debug.log`). Host dir `~/ion/{host,out}`.
- `verify/attestation.ts` passes on the debug document (chain to the pinned AWS root, COSE signature, nonce, public_key = hello x25519). `verify/trade-key.ts` box matches the Rust vector by construction of the test; its self-test also needs `verify/fixtures/attestation.json` and `pcrs.json` (step 3).
- Open decision with the lead: the fixture Secret landed on the production deployment (8qeUMZ...), so production trade keys derive from the published test seed. If the lead picks a fresh deployment: `scripts/bake-config.sh <new deploy.json>`, rebuild, rerun steps 2 to 4.

Next steps, in order:
1. `cargo test --features local` and `cargo test` (vectors need `npm ci` in `vectors/`).
2. Final reproducible pair: `scripts/build-image.sh` twice with `docker builder prune -af` between; copy each tar to the host and run `host/build-eif.sh`; write `watcher/pcrs.json` as {nitro_cli: "1.5.4", build: [the two commands], image_tar_sha256, binary_sha256, measurements: {PCR0, PCR1, PCR2}}.
3. Production run: `host/stop.sh`; restart the stub as `node host/stub-relayer.mjs --attest out/attest-prod.json`; `host/run.sh out/ion-watcher.eif` (non-debug). Copy `attest-prod.json` to `verify/fixtures/attestation.json` and add `debug_doc_b64` from `attest-debug.json` (negative case). Run `node verify/attestation.ts --self-test`, `node verify/trade-key.ts --self-test`, and `node verify/attestation.ts --doc verify/fixtures/attestation.json` (acceptance 4 line). Record the hb gaps from the stub log.
4. `watcher/README.md`: what it is, how to build, run, test; the control channel reference (below).
5. Push, PR to main, harsh self-review with `gh pr review --comment` (security pass list in the brief), fix Critical and Important, `gh pr merge --squash --delete-branch`. Leave the production enclave running; report its x25519 (from the hello in the stub log) and PCRs.

Control channel as built (for README and the relayer):
- enclave to relayer: `hello{x25519, secret_state, store_secret?{pubkey, nonce, cts[2]}}` (sent on connect and again whenever secret_state changes; nonce = hex of the 16 little-endian bytes of the u128), `hb{seq, ts, x25519, stops, secret_state, mark_age_ms{coin: ms|null}}` every 5 s, `fired{id, recv_ms, sent_ms, ack_ms, recv_to_ack_us, ok, oid, err_kind}`, `resp{rid, ...}`.
- secret_state: unknown, offered, awaiting_seal, ready, mismatch. err_kind: no_meta, size_rounds_to_zero, connect_failed, ambiguous, timeout, http_<code>, bad_json, venue_rejected, order_rejected, unknown_status.
- relayer to enclave: `attest{rid, nonce(hex, 1..64 bytes)}` -> `{doc}`; `trade_key{rid, client_pub, box_nonce, box}` -> `{address, doc}` or `{err: seed_not_ready|bad_box|bad_request}`; `refresh{rid}` -> `{ok: true}`; anything else -> `{err: unknown_type}`. rid: string up to 64 chars or a number. Lines over 16 KiB drop the connection.

Deviations from docs/g2-design.md (for the PR and the doc owner):
- hello is re-sent when secret_state changes, so the relayer always holds the current store_secret offer.
- programSubscribe runs without filters and classifies accounts by discriminator (gets Config and Secret changes at once).
- Closed (cancelled or retired) stops leave the armed set at the next 30 s sweep: programSubscribe does not notify a close (the account leaves the program). A cancelled stop can still fire inside that window. Fix later: accountSubscribe per armed stop, or logsSubscribe for StopCancelled.
- Added: the clock is checked against the NSM-signed timestamp at boot and every 10 minutes and set when off by more than 1 s (HL nonces and certificate validity must not depend on the host's clock).
- Rescue is a port, not an arcis-compiler dependency (see Decisions).

## Handoff addendum (after the RETIRE-ME report)

- Lead decision (b): a fresh production deployment with an empty Secret. 8qeUMZ... is the FIXTURE deployment only. `tests/fixtures/devnet-fixture.json` holds 8qeUMZ data on purpose. When the fresh deploy.json exists: `scripts/bake-config.sh <path>`, then steps 1 to 5 above. The done-line runs use the fresh program id.
- The Secret is NOT write-once: `reset_secret()` (admin) zeroes it (g2-program, 2026-12-13). Bug to fix first: `state::Core::advance_seed` only offers a seed from `Unknown`. A watcher that booted with Secret stored (`awaiting_seal`) or `mismatch` stays there when Secret goes back to empty. Fix: on `status == EMPTY` from Awaiting or Mismatch, go to Offered (reuse our own seed if we hold one, else make a fresh one). From Ready, offer the same seed again, so store_secret restores it and every approved agent key survives; keep firing meanwhile. Add a test: boot with stored, then reset to empty, expect "offered" plus a hello with store_secret (control.rs already re-sends hello on a state change). Until then the relayer was told to restart the enclave after reset_secret.
- g2-relayer was given the control format above. Differences from its guesses: `hb.stops` is a count; hello repeats on a state change.
- g2-relayer request (for done-line item 3, "the new enclave reports every live stop id, no plaintext"): add `"ids": [hex16, ...]` to `hb`, the armed stop ids sorted, next to `stops` (keep the count). Ids are public on chain. Touch `control::heartbeat` (add a `Core::armed_ids()` in state.rs) and the hb key-count test (7 keys become 8), and record it as a deviation from g2-design.md. Tell g2-relayer when an EIF with `ids` is built. Its store_secret nonce handling (deserializeLE of the 16 hex bytes) is correct: the enclave encrypts with `u128::from_le_bytes(nonce)`.
- g2-relayer request (contract hygiene, ships in the same rebuild): the store_secret nonce must stay below 2^64, matching the client-nonce rule (program nonces start at 2^64, client nonces stay below; relayer/src/ion.ts clientNonce). In `keys::StoreSecretOffer::new`, fill only `nonce[..8]` and leave bytes 8..15 zero. Add an assertion to `store_secret_offer_decrypts_with_the_mxe_side_key`. The one-time ephemeral key already rules out reuse; this is about the contract.
- Production deployment (g2-program, deploy.json top level on g2-hidden-stops commit 3601690): program `BR8jULqULpPBtWS7gSqQRdBk87LcSYyVYg9QA3ZohauU`, MXE x25519 `d22d581b2b17fa2108f0a24b158610e79b0e29e2a13db9bda3c4e060d9d3587e`, cluster offset 456. Secret is empty, watcher_epoch 0, and no test key was ever registered. The fixture (8qeUMZ...) moved under deploy.json `fixture`. `scripts/bake-config.sh` reads the top level, so it bakes production as is.
- Safety for the next agent: the first enclave whose hello the relayer acts on supplies the only seed production will ever hold. Run the production image non-debug only, and boot it only once the build you will publish in pcrs.json is final. Never point a debug or test enclave at BR8j... while a relayer listens on 127.0.0.1:7000.
- Host cleaned (2026-12-13): the debug enclave is terminated and the stub is stopped, so port 7000 is free for the real relayer. The three vsock-proxy units stay active. No enclave is running now.
- docs/g2-design.md changed on g2-hidden-stops after this agent last read it: reread the Watcher section before building.
- HOLD (g2-program, 2026-12-13): do not bake BR8jULq... into the image. Production gets a new program id once more, with an empty Secret, after a check-path fix: the check could fire a stop on prices from before the stop existed. g2-program sends the final program_id and MXE key when the program is up. Until then, test against the fixture deployment (8qeUMZ..., unchanged). Code fixes (seed reset, hb ids, nonce below 2^64) can land meanwhile; only the final build and pcrs.json wait.
- HOLD LIFTED (g2-program, later on 2026-12-13): production stays `BR8jULqULpPBtWS7gSqQRdBk87LcSYyVYg9QA3ZohauU`, upgraded in place with the review fixes (tx 5i1DqdKc..., binary sha cf7598c6...). MXE key is still `d22d581b...587e`; Secret is still empty. Bake it now.
- The fixture program 8qeUMZ is closed. `tests/fixtures/devnet-fixture.json` (offline snapshot) is now the fixture; the test reads only that file, so nothing changes. deploy.json has no `fixture` block any more.
- Main moved: the program PR #11 merged as 2ab34610 (includes docs/g2-design.md). Merge origin/main into g2-watcher before the PR; watcher changes stay inside `watcher/`, so expect no conflicts. Reread the design's Watcher section after the merge.

## Final gate agent (2026-12-13, from the handoff)

Decisions and why:
- Seed handshake (state.rs `advance_seed`): an empty Secret from any state offers the seed the watcher holds, else a fresh one. A confirmed seed must come back unchanged (approved agent keys survive a reset_secret); an unconfirmed one is reused too, so an earlier offer of it that lands late still round-trips instead of causing a mismatch. Every read of a copy sealed to my epoch decides Ready or Mismatch from that read (not from the path taken), so a reset plus re-store between two reads is caught and a sweep older than a notification cannot leave the state stuck. A dead end: caching the last checked (epoch, nonce) made a stale empty read followed by the same sealed copy stick in awaiting_seal; removed.
- A confirmed seed keeps signing for the life of the process (through offered, awaiting and mismatch); trade_key answers only in ready, since an agent approved for a seed the MXE does not hold dies with the process.
- hello is re-sent when any part of it changes (`hello_update`), not only secret_state: a reset can leave and re-enter offered inside one 5 s tick with a new offer.
- Seed equality without an early exit (admin can have chosen seeds sealed to the watcher, each compared against ours).
- store_secret offer nonce: low 8 bytes random, high 8 zero (program `ClientNonce` rejects >= 2^64, so the old random 16 bytes would have failed store_secret on the upgraded BR8j).
- Red to green: on the old code the reset-from-awaiting, reset-from-ready and nonce tests fail (left "awaiting_seal"/"ready" vs "offered"; nonce >= 2^64); 46 unit + 2 fixture tests pass on the new code.
- Kept, documented (Minor): a sweep's getProgramAccounts snapshot can be older than a programSubscribe update already applied, so a stop sealed during a sweep can be dropped until the next sweep (<= 30 s, about 1% of seals). Fix later: order by context.slot (gPA withContext, notification context.slot).
- Asked of g2-relayer (not a watcher change): send `refresh` after a StopCancelled or StopRetired callback (closes are not notified, so a cancelled stop otherwise stays armed up to 30 s), and run store_secret + seal_secret when an attested enclave re-offers after a reset_secret (its #maybeOnboard skips attested keys).

### Final build and production run (2026-12-13, commit 8ec41f0 source)

- Build: `scripts/build-image.sh` twice, `docker builder prune -af` between (125 crates compiled each time): both image tars `42b483c36fe43fe2dfad5bf076b7c745c03e9cf518eff537e7f5fc40b79f1f8f`, binary `66da51c101e7f95f12ddee51f4c0ae54dfd3095acb3c75e0b8e0f14909f70f23`. `host/build-eif.sh` on each tar (Nitro CLI 1.5.4): identical PCR0 `460d6ce5...54f4c3`, PCR1 `3b4a7e1b...974d03`, PCR2 `d9336755...5d57a48` (full values in `pcrs.json`); EIF files differ (d2170e14..., acd596fd...), as expected.
- Production run: `host/run.sh ~/ion/out/ion-watcher.eif` (copy of the build-1 EIF), enclave `i-047aff760308b6dbd-enc1a26e9023f6459d`, CID 16, Flags NONE, 1 vCPU, 2048 MiB. Stub `node host/stub-relayer.mjs --attest out/attest-prod.json` (attest only, never the chain).
- Stub log: hello x25519 `ed15ae37ef193fdd4e5dd395995825f64012472aca2573044681f87d592acb10`, secret_state offered (the empty BR8j Secret was read), offer nonce `eccd79eb6cd89bd40000000000000000` (below 2^64); 28 hb gaps 4998 to 5001 ms; every hb `ids=[]` (no stop sealed to this key yet) and `mark_age_ms` for BTC, ETH, HYPE, SOL (the coin list comes from BR8j's Config), ages 40 to 946 ms.
- `node verify/attestation.ts --doc out/attest-prod.json --pcrs pcrs.json`: ok, PCR0 460d6ce5..., public_key = hello x25519, nonce = the stub's. Self-tests: attestation 8 of 8 (debug document rejected on PCR0), trade-key 5 of 5.
- Left running: the production enclave (reconnects to 127.0.0.1:7000 every 1 s). Stub stopped, port 7000 free (`ss -ltn` shows no listener). Relayer control was off (`ION_CONTROL` unset) throughout. Dead end: `pkill -f "node host/stub-relayer.mjs"` over SSH kills the SSH shell itself (its command line matches); use `pgrep -f "[s]tub-relayer.mjs"`.

### Review of PR #12 and the second image (2026-12-13)

- Fresh opus-max review (write-up was in the session scratchpad): 0 Critical, 3 Important, 6 Minor. Fixed in 063f788: (1) no age limit on chain data: a host blocking only the Solana proxy kept cancelled stops firing; now no fire and no hb when the last full sweep started over 65 s ago (`state::CHAIN_MAX_AGE`), and both WebSockets redial after 60 s silent (`net::WS_READ_DEADLINE`; chain.rs `last_event` was written, never read). (2) trade_key user_data was sha256(label, key_id, address) next to the plaintext address: an offline 2^64 key_id search for the relayer, then orders on that user's account via add_stop; now HKDF over X25519(client, watcher) with info "user_data" || key_id || address (vector, TS verifier, README, design doc). (3) fired reports were lost on a failed write; now queued and resent on reconnect.
- Open (needs the relayer, not fixed here): double fire across an enclave restart before retire (deterministic cloid or a `firing` pre-report the relayer records before resealing), and a control-only partition turning on the backstop while the watcher fires (a lease: relayer acks hb, watcher fires only within 8 s of an ack). Minors open: slot ordering of sweep vs notification, connect_failed loses the stop, no expiresAfter on orders, hl_asset not checked against meta, clock check fails open, verifier nonce/publicKey optional.
- Second image: two clean builds, tar `8c9e6a8d...6241`, binary `61596457...af0b`, EIFs identical PCRs: PCR0 `a3c7ebc0...b3d5c6`, PCR2 `9b13bbf1...f258b5` (pcrs.json, commit 3c0ec2a). EIFs on the host: `~/ion/out/ion-watcher-v2-1.eif` and `-2.eif`.
- State at 09:0x UTC: the relayer switched its control channel on after the port was freed and onboarded the FIRST image's enclave (`ed15ae37...cb10`, PCR0 460d6ce5): Config epoch 1, Secret stored and sealed to epoch 1, 1 live stop. The production seed is fixed now and survives an enclave swap via seal_secret. The relayer pins PCRs from `~/ion-relayer/app/watcher/pcrs.json` (old values) and has an old `verify/`.
- Next: on g2-relayer's "go" (asked to sync app/watcher from the branch first): `host/stop.sh`, `sudo cp ~/ion/out/ion-watcher-v2-1.eif ~/ion/out/ion-watcher.eif`, `host/run.sh ~/ion/out/ion-watcher.eif`; the relayer re-onboards (set_watcher epoch 2, seal_secret, reseal). Then fetch a doc through the relayer API attest route with my own nonce, verify with `node verify/attestation.ts`, write it to `verify/fixtures/attestation.json` (keep debug_doc_b64), rerun both self-tests, commit, merge PR #12.

### Swap to the second image (2026-12-13 09:16 UTC)

- 09:15 the relayer synced app/watcher (new pcrs.json and verify/) and restarted; it then rejected the first enclave ("PCR0 mismatch: got 460d6ce5...") and turned the backstop on. That was the go.
- 09:16:11 `host/stop.sh`, then `host/run.sh` on the build-1 EIF of the second image: enclave `i-047aff760308b6dbd-enc1a26eb0332c5565`, CID 16, Flags NONE, PCR0 a3c7ebc0.
- Relayer log: watcher_hello `c0d5baa2...` awaiting_seal (Secret already stored by the first enclave), watcher_onboarded epoch 2 with pcr0 a3c7ebc0, backstop_off, hello ready (the seed came back through seal_secret, so agent keys approved for the first enclave's trade keys still work).
- Attestation through the relayer API (`POST 127.0.0.1:8787/attest`, my nonce `b2e1340b...`): `node verify/attestation.ts --doc out/attest-prod-v2.json --pcrs pcrs.json --max-age-ms 300000` ok, public_key `c0d5baa2976c48d163dbf934f96fa64b5456d05a7062de4c3415d0cc0381ff0b` = Config.watcher_x25519 (epoch 2). Now the verifier fixture; self-tests 8 of 8 and 5 of 5.
- Heartbeats (relayer `/watcher`): seq 15 to 19, gaps 5000, 4999, 5001, 4999 ms; `ids: []`, `stops: 0`, `ready`, mark ages about 1 s for BTC, ETH, HYPE, SOL; clock offset -89 ms.

### Gate owner design call on the two open items (2026-12-13)

- No lease. A lease (relayer acks hb, watcher fires only within 8 s of an ack) turns "relayer down" into "nothing fires", and stop availability beats double-fire risk. Consequence kept: a control-only outage of 12 s or more can turn the backstop on while the watcher still fires.
- Double fire across an enclave restart before `retire_stop` lands: accepted for G2, because every hidden order the client creates is reduce-only, so a repeat on a flat position is rejected. Caveat: a repeat fire of a stop smaller than the position reduces it once more (reduce-only never flips or grows it).
- Entry orders (`reduce_only` false) stay off until fire dedup exists: a write-ahead `firing{id}` the relayer records and excludes from reseal, or a deterministic cloid proven to dedupe on Hyperliquid.
- No image change for either: the running image stays PCR0 a3c7ebc0 (pcrs.json). The swap to it happened at 09:16:11 UTC, before the gate owner's "ask before touching the enclave" and the relayer's go reached this agent; the relayer had already re-pinned and was rejecting the old enclave, and 0 stops were live.

## Fix round B: security review I2, I4, I5 (2026-12-13, branch `fix-b`, worktree `../ion-fix-b`)

Commits (pushed): 28b2abe I2, 2a161ce I4, 6cbe1f3 I5, ef05150 I5 follow-up, 28b0f2c image pins, plus a docs commit. No PR yet.

Decisions and why:
- I2: `state.rs` `on_stop` refuses a stop that decodes to `reduce_only` false ("not reduce-only": not armed, not in hb ids, no order); the one order builder hardcodes `reduce_only: true`. The `hl_order` example now opens with a plain IOC from the trade key.
- I4: `activeAssetCtx` has no time, and the `l2Book` subscription pushes only every ~5 s on testnet (probe from the host, 90 s). So the mark stream sends an `l2Book` info request over the same WebSocket every 500 ms (`marks::StreamClock`); TLS keeps frame order, so a mark is dated by the newest answer before it. Probe: answer rtt 4 ms, time lag p50 591 / p99 870 ms; marks dated this way lag p99 1.75 s. `Core::on_mark(coin, mark, mark_ms, now_ms)` refuses marks dated over `MARK_MAX_AGE_MS` (3 s) ago, older than the last applied mark of that coin, and (per stop) dated before the end of the `Stop.created_at` second (offset 383, i64). hb held while the stream clock is over 3 s old; `mark_age_ms` is now server-time age. NSM clock correction tightened from 1 s to 250 ms (the 3 s rule is measured against it). Devnet clock runs 1 to 2 s behind wall time.
- I5: `StoreSecretOffer::binding()` = SHA-256("ion-store-secret-v1" || pubkey || nonce16 || ct0 || ct1), Rust vector in `verify/fixtures/store-secret-vector.json` (Python cross-check matched). `attest` puts it in user_data while an offer stands and returns the offer. Relayer: onboarding verifies the binding on the registration attest before `set_watcher`; reseed attests again; only the attested bytes are stored; evidence row `secret_offer_attested`. `POST /attest` passes the offer through; `client/src/watcher-verify.ts` checks it.
- Not done on purpose: no `reset_secret` on production (it would kill every approved agent, the iPhone app's included), so the live store path was not exercised; the current devnet seed predates the binding.

Red to green: I2 test failed on old code (`None` vs `Some("not reduce-only")`); 4 I4 state tests failed with dates ignored; relayer I5 test failed on old relayer ("the attested offer, not the hello's"). Now 56 watcher unit + 2 fixture, 23 relayer tests, tsc clean, both verify self-tests pass.

Build and deploy: two clean builds, tar 4d0fb05e..., binary bf6d6aae...; EIFs fixb-1/2 on the host, identical PCRs: PCR0 6336f9d568b2fdcb95a1bbb6b840f131c862e4a5dcce3b69c4571735660b7ccf74434507f12168c399fa90220da48434, PCR1 unchanged, PCR2 6429c3999f25b6d2729a70ead82364f23ee01a22aa70920423b1ba63b559670d04c73d1bbd81f595ee27cec771e30355. Relayer deployed from fix-b (scripts/deploy.sh) and restarted; it refused the old enclave; new enclave (copy of fixb-1 at ~/ion/out/ion-watcher.eif) Flags NONE, x25519 1a5e26fe..., epoch 7, onboarded in 6.6 s, seed ready, hb mark ages ~0.9 s. Live testnet `hl_order` example passed with dated marks. Setup: trade key unchanged (0x7bf3...2b25, already approved).

D1 (partial, `node client/scripts/summary.ts client/results/fix-b`): 12 attempts, 3 valid (runs 1, 2, 4): enclave receive to ack 692, 752, 795 ms (all under 1 s), HL fill minus enclave receive p50 478 ms. Run 3 fired ok in 767 ms but crossed when armed (not counted). Run 5 timed out with no fire, correctly: 798 Mac ticks over 903 s after the seal, lowest 48,229 against a sell trigger of 48,219.53, so the market never crossed (not an I4 regression). Runs 6 to 12 failed with `fetch failed`: the Mac's public IP moved outside the host's SSH allowlist, so the tunnel and every SSH call died. Raw rows `client/results/fix-b/`.

BLOCKER: SSH to 35.74.239.95 needs the Mac back inside the SSH allowlist or the allowlist updated (an AWS security group change: Karim's or the lead's call). Until then nothing below that needs the host can run.

Leftovers: wallet 1 is flat with 0 open orders (checked on testnet after the D1 process was stopped; one leftover 0.00024 BTC long from the killed run 13 was closed). Run 5's hidden stop a533e977... is still live on chain (reduce-only, wallet flat): retire it with `ION_RESULTS=client/results/fix-b node client/scripts/done-line.ts cleanup` once the tunnel works. The production enclave (epoch 7, PCR0 6336f9d5) and the fix-b relayer are running on the host.

Next steps for whoever picks this up:
1. Tunnel `ssh -i ~/.ssh/ion-g2-watcher -N -L 8787:127.0.0.1:8787 ec2-user@35.74.239.95`, then retire run 5's stop (cleanup, above), then finish D1 with `ION_RESULTS=client/results/fix-b node client/scripts/done-line.ts runs 7 3` (the summary counts the first 10 valid rows), then restart reseal with live stops: `ION_RESULTS=client/results/fix-b ION_RELAUNCH="bash ~/ion/host/run.sh ~/ion/out/ion-watcher.eif" node client/scripts/done-line.ts restart 8`. Then `node client/scripts/summary.ts client/results/fix-b`; commit the results.
2. `git merge origin/main`; in docs/security-review.md mark I2 fixed in 28b2abe, I4 in 2a161ce, I5 in 6cbe1f3 and ef05150 (PR number), with the I4 residual (a delay under ~3 s minus the normal lag goes unnoticed) and the I5 residual (a later enclave adopts the stored seed; the current devnet seed predates the binding).
3. PR mapping commits to finding ids. Put the new PCR values in the PR body for ios/Ion/Crypto/NitroAttestation.swift and ios/IonTests/Vectors/pcrs.json (+ the attestation.json fixture): do not edit ios/. Harsh self-review with `gh pr review --comment`, `gh pr merge --squash --delete-branch`, then `git worktree remove ../ion-fix-b`.

### Fix round B finish (gate R, 2026-12-13)

- SSH back after Karim added the Mac's current IP to the SSH security group. Run 5's stop a533e977 retired (cleanup: retired 1, BTC position 0).
- D1 done (`node client/scripts/summary.ts client/results/fix-b`): 25 attempts, 10 valid, all 10 under 1 s. Enclave receive to ack p50 742 ms, max 831 ms (min 692). HL fill minus enclave receive p50 469, max 513 ms. Not counted: 7 `fetch failed` (the SSH outage), 6 crossed when armed, 2 timeouts that were correct no-fires (second batch run 4: 868 Mac ticks over 903 s after seal, high 48,236 against an above-trigger of 48,237.47).
- Restart reseal, first try at 8 bps: 3 stops resealed to epoch 8 and reported live, none fired in 30 min because the market never crossed (testnet BTC 1 m low 48,057 against a below-trigger of 48,010.56). Second try at 4 bps: epoch 8 to 9, attestation verified (PCR0 6336f9d5), onboarded 16.8 s after the terminate, 3 of 3 resealed and in the heartbeat, old enclave fired none, all 3 fired ok after the restart (recv to ack 751 ms for the first; the other two queue behind it on the same crossing, up to 2.4 s).
- Summary `all_pass` is false only because items 2 (backstop) and 4 (grep) were not rerun in this round; they have no rows in `client/results/fix-b`.
- iOS pins: `ios/IonTests/Vectors/pcrs.json` on main equals `watcher/pcrs.json` measurements and source; `NitroAttestation.swift` pins the same PCR0/1/2; the running enclave reports the same PCRs, Flags NONE. No image change after 56330a5.
- State left: production enclave epoch 9 (PCR0 6336f9d5, non-debug) and the fix-b relayer running; wallet 1 flat, no live test stops.

## G7: mainnet mode (2026-12-13, branch `g7-mainnet-app`, worktree `../ion-g7`)

Brief: watcher and iPhone app mainnet-ready, tested against live Hyperliquid mainnet with no funds. G6 owns `config/networks.json` (profiles devnet, mainnet, staging), the programs and the relayer; G5 owns README and LICENSE.

Findings that shape the design:
- Hyperliquid L1 signing (orders, cancels, leverage) uses the same EIP-712 domain on both networks ("Exchange", "1", chain 1337, zero contract); only the phantom agent `source` differs: "a" mainnet, "b" testnet. User-signed actions (approveAgent, usdSend) carry `hyperliquidChain` "Mainnet" or "Testnet" in the signed struct; `signatureChainId` 0x66eee is the same on both. To verify against the Python SDK source.
- Asset ids differ by network: testnet BTC 3, ETH 4, SOL 0, HYPE 135; mainnet BTC 0, ETH 1, SOL 5, HYPE 159. The enclave signs `Config.coins[i].hl_asset` from chain and never checks it against the venue's meta (security review blocker 8): a devnet Config on mainnet would close BTC stops on another market. Fix: check every coin by name against the venue meta; refuse a coin that disagrees.
- Program Config has ONE watcher key: a second (mainnet or staging) enclave can only arm stops on a program instance of its own. Told G6 (staging on BR8j would displace the live testnet enclave).
- Everything network-specific is compile-time (config.rs, net.rs, hl.rs consts); PCR0 must commit to the network, so the network is baked per image (cargo feature), never a runtime argument.

Plan: (1) `Network` profile baked per image (feature `mainnet`), source/host/RPC/ports/genesis/asset map from one place; (2) hl_asset and genesis checks at boot; (3) mainnet SDK vectors; (4) mainnet trade-key HKDF label (defense in depth); (5) reproducible mainnet image, second enclave if the allocator has room; (6) no-funds mainnet order round trip from the enclave code path.

- Base for the history-rewrite rebase (lead, 2026-12-13): old base sha bc5241c26a1cf2d4f9e6d9d30800b988777a38ab. After the lead says done: git fetch, then git rebase --onto origin/main bc5241c26a1cf2d4f9e6d9d30800b988777a38ab. No push, PR or merge until then.

### G7 decisions (2026-12-13)

- Profile per image, not a runtime switch: cargo feature `staging` or `mainnet` (none: devnet) selects one `Profile` in `src/config.rs`, generated from G6's `config/networks.json` by `scripts/bake-config.sh`. Venue and cluster facts (hosts, L1 `source`, genesis hashes, vsock ports) live in `src/network.rs`; the bake script stops if the file disagrees with them. A null MXE key bakes a placeholder image that refuses to run (no key, no hello).
- Coin check (security review blocker 8): a stop's coin trades only when Config (name, `hl_asset`), the image's pins and the venue meta agree; otherwise `coin refused`, listed in hb `refused`. This is also what refuses a devnet Config inside a mainnet image (fixture test runs it on the real devnet accounts under each profile).
- Genesis hash checked at boot: one program id can exist on both clusters.
- Trade-key HKDF left unchanged across networks: seeds are per program (each enclave offers a fresh random seed), and a domain label would not stop an admin who already holds a seed. Fewer changes in the key path, no verifier changes.
- Kept the devnet image as is: `pcrs.json` still records the running testnet enclave (PCR0 6336f9d5), now pointing at main commit 6a8ce07 (rewritten sha of fix round B; same tree hashes). New code reaches devnet at its next rebuild.
- Host allocator: cpu_count 1, memory_mib 2048 on a 2 vCPU instance, fully used by the testnet enclave. No second enclave; the lead approved a swap window for the attested staging run (README Run section has the steps).
- `hl_signature_chain_id` from networks.json is 0xa4b1 on mainnet (0x66eee on devnet); the enclave signs only L1 actions, so it does not use it. Both values verified live on mainnet: approveAgent from a fresh key answers `Must deposit before performing actions. User: 0x<that key>`.

### G7 evidence

Mainnet order round trip through the enclave's fire path, Mac, `cargo run --example hl_mainnet_probe --features local,staging -- --watch 60` (2026-12-13):
```
coin BTC -> pinned asset 0, venue Ok(0)   (ETH 1, SOL 5, HYPE 159 likewise)
trade key (fresh seed, random key_id; no account, no funds): 0xb1fcc3eeb892db5934faca324f6877b3d64403f1
posted action: reduce-only IOC sell, asset 0, px 45204 (BTC mark 47583 minus 5%), sz 0.01
mainnet answer (253 ms, http 200): User or API Wallet 0xb1fcc3eeb892db5934faca324f6877b3d64403f1 does not exist.
control, source b on mainnet: User or API Wallet 0xb97158671a66918349896e43a1b089ecee62ab03 does not exist.
watch 60 s: 12 heartbeats sent, 0 held, worst mark age 1875 ms, fires 0
```
The venue recovered exactly our trade key from the source "a" signature; the same action under testnet's "b" recovers an unrelated address. Unit tests: 61 + 2 fixture pass under each of `local`, `local,staging`, `local,mainnet`; `staging,mainnet` together fail to compile.

## G7 finish (2026-12-13)

- Mainnet image: two clean builds gave the same tar (68fe0d66...) and binary (8ec61ded..., 2,494,808 bytes); an EIF from each on the Nitro host gave the same PCRs, PCR0 `7e0daf43...87fd`. Recorded in `pcrs-mainnet.json` (placeholder config: mainnet MXE null, the image refuses to run; PCR0 changes when the key is baked). Sent to g7-ios.
- Devnet stays `pcrs.json` (PCR0 `6336f9d5...`, running image from 6a8ce07). This branch's code (coin check, genesis check) reaches devnet only at its next rebuild, which changes PCR0 and needs a re-onboard.
- Staging: skipped this round on the lead's call (speed). G6's staging deployment did land (`origin/g6-mainnet-chain` 006eab2, `program/deploy.staging.json`: program BQFxp88SSkbkTQUAL1yvRrga7Eg9FhcCsjjibiWUC27N, MXE `aa6df89093540fc8e0702839c7a77e0eecbd4e02b79bb070ff9418b066b0a838`, coins BTC 0, ETH 1, SOL 5, HYPE 159, epoch 0, Secret empty). No staging image was built and no swap window was used; the testnet enclave never stopped.
- Tests: 61 unit + 2 fixture pass under `local`, `local,staging`, `local,mainnet`, and 61 + 2 with no features; `staging,mainnet` fails to compile by design.

Follow-ups:
1. Staging attested run: when G6 bakes the staging MXE, `scripts/bake-config.sh <networks.json>`, two clean `scripts/build-image.sh staging`, EIFs as `ion-watcher:staging`, write `pcrs-staging.json`; swap window per README Run (check `GET 127.0.0.1:8787/stops` empty, `host/proxies.sh start staging`, run, G6 onboards, one far-from-market stop on mainnet marks, `/attest` verified against `pcrs-staging.json`, watch for zero fires, swap back, testnet relayer reseals with an epoch bump). Re-baking changes `src/config.rs`, so rebuild mainnet once and confirm its binary sha is unchanged (expected: unused profile consts should not reach the binary, but check).
2. Mainnet PCRs again after the mainnet MXE is initialized (needs funds).
3. Devnet rebuild from this code, with a re-onboard of the testnet relayer.
4. Relayer (G6): surface a non-empty hb `refused` (log and alert); today it is ignored, so a refused coin's stops silently never arm (PR #24 self-review, finding 1).
