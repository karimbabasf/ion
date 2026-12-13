# G2 design: hidden stops end to end

Status: decided 2026-12-13 (gate owner). This file is the contract between `program/`, `watcher/`, `relayer/` and the test client. Change it in the same PR as any code that departs from it.

Deployments (Solana devnet, Arcium cluster 456, addresses in `program/deploy.json`):
- Production: program `BR8jULqULpPBtWS7gSqQRdBk87LcSYyVYg9QA3ZohauU`, MXE x25519 `d22d581b2b17fa2108f0a24b158610e79b0e29e2a13db9bda3c4e060d9d3587e`. Secret empty until the production enclave's first boot. Upgraded in place with the PR #11 review fixes (binary sha256 in `program/deploy.json`).
- The smoke fixture deployment (`8qeUMZUUuYKNR3jEZRBf8EzgjzMiCxkupx2Ps6UNAHTU`, MXE `a58bb6de...631f`) is closed; its Stop, Secret and Config bytes and the TEST key live in the watcher's tests (`watcher/tests/fixtures/devnet-fixture.json`). `relayer/scripts/smoke.ts` refuses to run unless `ION_ALLOW_SMOKE` names the program id, because it registers a TEST key and stores a test seed.

## Trust model (G2)

| Party | Trusted for | Not trusted for |
|---|---|---|
| Phone (test client in G2) | its own stops, its vault and fast keys | n/a |
| Watcher (attested Nitro enclave) | stop secrecy while running, firing | n/a |
| MXE (Arcium cluster 456) | secrecy (at least one honest Arx node) | n/a |
| Admin key | registering only attested watcher keys; the one-time seed store | n/a |
| Relayer (operator key, fee payer, network proxy) | liveness only | reading stops, changing stops, choosing nonces (G2: it also holds admin, see below) |
| Program upgrade authority (ion-g2.json in G2) | shipping only reviewed code | n/a: it can ship a comp def or program that seals every stop to any key, so it sits inside the admin-trust gap |
| Solana RPC seen by the watcher (TLS end to end through the proxy) | integrity of account data | n/a |

G2 gap, stated in architecture.md: the relayer process holds the admin key so that a watcher restart re-seals without a human. A malicious admin can register a key it controls and call `reseal_all` and `seal_secret`. Fix before mainnet: zk-verified Nitro attestation on chain, or an admin multisig of independent verifiers.

## Program `ion` (Anchor 1.0.2, Arcium 0.16, SBPF v3 build with the G0 patch)

Units: every price is `price * 1e8` as u64, every size is `coin units * 1e8` as u64.

### Encrypted stop (Arcis struct, field order is the encryption order)

```
StopData { key_id: u64, coin: u8, is_buy: bool, above: bool, reduce_only: bool, trigger: u64, size: u64, cancel_key: u128 }
```
- `coin` indexes `Config.coins` (0..3). `above = true` fires when mark >= trigger, else when mark <= trigger.
- `key_id`: a 64-bit secret the phone picks; the watcher derives the trade key from it. It never travels in plaintext (see trade-key request).
- `cancel_key`: 128-bit secret the phone picks; `cancel_stop` checks it in MPC.
- The phone encrypts the 8 values with `RescueCipher(x25519(clientEphemeralPriv, mxePub)).encrypt(values, nonce16)`.

### Nonces (security rule)

Rescue runs in CTR mode with additive masking (`arcis-compiler/src/utils/crypto/rescue_cipher.rs`): counter block `[nonce, block_index, 0, 0, 0]`, `c = m + keystream`. `from_arcis` encrypts with `owner_nonce + 1` (`arcis/src/enc.rs`). A repeated (key, nonce) pair leaks `m1 - m2`, and ciphertexts are public. So the program, never the caller, supplies every nonce for an output owned by `Mxe` or by the watcher key: `Config.nonce_counter`, starting at 2^64, +2 per computation.

### Accounts (Borsh, Anchor discriminators)

```
Config  PDA ["config"]: admin Pubkey, operator Pubkey, bump u8,
        watcher_x25519 [u8;32], watcher_epoch u32, watcher_attestation_sha256 [u8;32], watcher_pcr0 [u8;48], watcher_set_at i64,
        nonce_counter u128, coins [Coin;4], n_coins u8, live_stops u32
Coin    { name [u8;8], hl_asset u32, pyth_feed [u8;32], last_publish_time i64 }
Stop    PDA ["stop", id[16]]: id [u8;16], status u8 (0 pending, 1 live, 2 fired), bump u8,
        master_nonce u128, master [[u8;32];8],          // Enc<Mxe, StopData>, read back with packed_account(stop, 26, 272)
        sealed_epoch u32, sealed_nonce u128, sealed_index u8, sealed [[u8;32];2], created_at i64
Secret  PDA ["secret"]: status u8 (0 empty, 1 pending, 2 stored), master_nonce u128, master [[u8;32];2],
        sealed_epoch u32, sealed_nonce u128, sealed [[u8;32];2]
Window  PDA ["window"]: round u64, coins [WindowCoin;4]  WindowCoin { high u64, low u64, high_time i64, low_time i64 }
```
Offsets inside `Stop` (with the 8-byte discriminator): id 8, status 24, bump 25, master_nonce 26, master 42..298, sealed_epoch 298, sealed_nonce 302, sealed_index 318, sealed 319..383, created_at 383. Size 391.

Cancelled and retired stops are closed (rent to the operator). A closed account means "drop it".

### Circuits (one comp def each, `.arcis` hosted at github.com/karimbabasf/ion-circuits release `g2`)

| Circuit | Signature | Callback |
|---|---|---|
| `add_stop` | `(input: Enc<Shared, StopData>, mxe: Mxe) -> Enc<Mxe, StopData>` | writes master, status live |
| `seal_to_watcher` | `(stop: Enc<Mxe, StopData>, watcher: Shared) -> Enc<Shared, [u128; 2]>` | writes sealed (index 0) if the output key equals `Config.watcher_x25519` |
| `reseal_all` | `(s0..s4: Enc<Mxe, StopData>, watcher: Shared) -> Enc<Shared, [u128; 10]>` | stop k gets `sealed_index = 2k`; short batches repeat the last stop |
| `check` | `(s0..s7: Enc<Mxe, StopData>, high: [u64;4], low: [u64;4]) -> u8` bitmask | marks set bits fired (only if still live), emits `StopsFired` |
| `cancel_stop` | `(stop: Enc<Mxe, StopData>, key: Enc<Shared, u128>) -> bool` | true: close the stop, emit `StopCancelled`; false: emit `CancelRejected` |
| `store_secret` | `(seed: Enc<Shared, [u128; 2]>, mxe: Mxe) -> Enc<Mxe, [u128; 2]>` | writes Secret.master, status stored (write once) |
| `seal_secret` | `(seed: Enc<Mxe, [u128; 2]>, watcher: Shared) -> Enc<Shared, [u128; 2]>` | writes Secret.sealed if the key matches |

Sealed stop packing (two u128 elements; the watcher unpacks):
- `e0 = trigger + size * 2^64`
- `e1 = key_id + coin * 2^64 + is_buy * 2^72 + above * 2^73 + reduce_only * 2^74`

`check` per stop: pick `(h, l)` for `stop.coin` (no match gives h = 0, l = u64::MAX), fired = `above ? h >= trigger : l <= trigger`. Coins with no window update this round get the same sentinel, so nothing fires for them.

Batch sizes come from the callback limit (G0: about 659 bytes for output plus extra accounts): reseal 5 stops = 48 + 10*32 output + 6*32 accounts (Config plus 5 stops) = 560 bytes; check 8 stops = 1 byte + 8*32 accounts.

### Instructions

| Instruction | Signer | Effect |
|---|---|---|
| `initialize(admin, operator, coins)` | program upgrade authority | Config, Secret, Window |
| `init_<circuit>_comp_def(url)` x7 | admin | off-chain circuit source, `circuit_hash!` |
| `set_watcher(x25519, attestation_sha256, pcr0)` | admin | epoch += 1 |
| `add_stop(offset, id, pubkey, nonce, cts[8])` | operator | creates Stop (pending), queues `add_stop` |
| `seal_stop(offset)` + Stop | operator | stop live, watcher set; queues `seal_to_watcher` |
| `reseal(offset)` + 1..5 Stops (remaining) | operator | queues `reseal_all` |
| `post_window()` + per coin (high, low) PriceUpdateV2 pairs | operator | verifies owner `rec5EKMGg6MxZYaMdyBfgwp4d5rB9T1VQH5pJv5LtFJ`, discriminator, verification Full, feed id, publish_time > coin.last_publish_time; writes Window, round += 1 |
| `check(offset)` + 1..8 live Stops | operator | queues `check` with the Window |
| `cancel_stop(offset, pubkey, nonce, ct)` + Stop | operator | queues `cancel_stop` |
| `retire_stop()` + Stop | operator | closes a stop: fired (watcher or backstop), live (dropped), or pending (its add_stop aborted) |
| `store_secret(offset, pubkey, nonce, cts[2])` | admin | Secret empty only |
| `seal_secret(offset)` | operator | queues `seal_secret` |
| `set_roles(admin, operator)` | admin | hands both roles to new keys |
| `reset_secret()` | admin | Secret back to empty (rotation, recovery from an aborted store_secret) |

What `check` does and does not protect (corrected after the PR #11 review): a check only takes prices the program verified from Pyth (real, Wormhole-signed, newer than the coin's last window, and no older than any stop in the batch), only reads accounts the program created, and only the operator may queue it. That stops a relayer from choosing prices. It does not stop an operator from learning a stop: Rescue CTR is additive, so the operator can replay a phone's input into new stop ids with `cts[5]` (the trigger) shifted by chosen offsets and binary-search the trigger with checks (about 14 rounds), learn `above` and the coin the same way, or shift a real stop's size or key before it is stored. In G2 that adds nothing, because the same key is the admin and can register its own watcher. The fix for the admin/relayer split is a MAC inside the encrypted stop: a one-time key and a tag over the 8 fields and the stop id, checked in `add_stop`, with the stop going live only when it verifies. An id commitment alone is not enough, since the operator can retire and re-add the same id.

Events: `StopStored{id}`, `StopSealed{id, epoch}`, `StopsFired{ids, round}`, `StopCancelled{id}`, `CancelRejected{id}`, `StopRetired{id}`, `WatcherSet{epoch, x25519}`, `SecretStored`, `SecretSealed{epoch}`.

### Settled in the build (2026-12-13)

- Callback outcomes: a computation the cluster reports as aborted, or an output that does not belong to the target, changes nothing and the callback still succeeds, so the computation finalizes and its rent stays claimable. Only a bad BLS signature fails the callback (`verify_output`).
- Output binding: `add_stop` and `store_secret` write the expected output nonce (program nonce + 1) into `master_nonce` at queue time; the callback accepts only that output. Seal callbacks (`seal_to_watcher`, `reseal_all`, `seal_secret`) require the output key to equal the current `Config.watcher_x25519` and the output nonce to be above the stored `sealed_nonce`, so a late callback for an older computation never overwrites a newer seal.
- Client nonces: anything a client encrypts itself (phone inputs, the watcher's `store_secret` input, cancel keys) uses a nonce below 2^64; program nonces start at 2^64. This matters for any key that also receives program outputs, such as the watcher's.
- Seed packing: seed = e0.to_le_bytes() (16) || e1.to_le_bytes() (16). The sealed copy decrypts at output position 0 with `Secret.sealed_nonce`.
- Decrypting a sealed stop: `sealed_nonce` is the output nonce (already + 1); the two ciphertexts sit at positions `sealed_index` and `sealed_index + 1` of that computation's output (CTR, so earlier positions can be filled with zero ciphertexts and dropped).
- `StopsFired` is emitted after every check, with an empty `ids` when nothing fired; `round` is the Window round when the callback lands. `reseal_all` emits one `StopSealed` per stop it wrote.
- `post_window` also requires high >= low after scaling, each coin at most once per window, and a positive price; prices scale to 1e8 units from any Pyth exponent.
- `live_stops` is kept by the add_stop, check and cancel callbacks and by `retire_stop`.
- Stops in batches (reseal, check) and in the cancel callback are remaining accounts checked by owner, size and discriminator; duplicates in a batch are rejected; a stop closed while its computation was in flight is skipped.
- Review fixes (PR #11): `check` rejects a batch (`WindowBeforeStop`) unless every updated coin's `high_time` and `low_time` are at or after each stop's `created_at`, so a stop never fires on prices from before it existed. `add_stop`, `cancel_stop` and `store_secret` reject client nonces at or above 2^64 (`ClientNonce`), so program outputs cannot be fed back in as client input. `add_stop` sets `sealed_nonce` and `store_secret` sets `Secret.sealed_nonce` to the new output nonce, so a seal computation queued for an earlier stop at the same address, or for a seed before a reset, cannot land on the new one.
- Sentinel limit: an above-stop with trigger 0, or a below-stop with trigger u64::MAX, fires on every check (h >= 0, l <= MAX). Clients must reject those triggers.
- Known G2 gaps, all inside the admin-trust gap above: operator malleability and check probing (see above); a check or cancel callback still in flight could act on a stop that was closed and re-created at the same address within its 4 s window (seals are bound by nonce, checks and cancels are not); `post_window` has no maximum age against the chain clock (only newer than the last window and than the stops it judges).

## Watcher (Rust, AWS Nitro Enclave on c7g.large, 1 vCPU, 2 GiB)

Baked into the image (so PCR0 commits to them): program id, MXE x25519 public key, cluster offset 456, hosts, vsock ports, `source = "b"` (testnet agent signing).

- Boot: X25519 keypair in memory. If `Secret.status == empty`: a fresh 32-byte seed, encrypted to the baked MXE key (client nonce below 2^64), handed to the relayer for `store_secret`; after the relayer runs `seal_secret`, decrypt it and require it to equal the in-memory seed. If stored: wait for `Secret.sealed_epoch == my epoch`, decrypt the seed.
- Secret changes while running (`reset_secret` makes it empty again): an empty Secret from any state offers the seed the watcher holds (the confirmed seed, so every approved agent key survives the reset), else a fresh one. Every read of a copy sealed to my epoch is checked against my seed (`mismatch` if it differs). A confirmed seed keeps signing fires for the life of the process; `trade_key` answers only in `ready`.
- Freshness: a stop fires and a heartbeat goes out only while the last full sweep started less than 65 s ago, so a watcher cut off from Solana (and blind to cancels and backstop fires) looks down and the backstop takes over. Both WebSockets are redialed after 60 s with nothing received. `fired` reports queue while the control channel is down.
- Clock: checked against the NSM-signed attestation timestamp at boot and every 10 minutes, and set when off by more than 1 s (HL nonces and certificate checks must not depend on the host's clock).
- Trade key for `key_id`: HKDF-SHA256(ikm = seed, salt = "ion-watcher-v1", info = "hl-trade-key" || key_id_le8), reject 0 or >= n by appending a counter byte.
- Reads chain state itself over TLS (vsock proxy to `api.devnet.solana.com:443`): `programSubscribe` on the program (Config, Secret and Stop told apart by discriminator) plus `getProgramAccounts` every 30 s and on `refresh`. A stop is armed when `status == live` and `sealed_epoch == my epoch`. My epoch: `Config.watcher_x25519 == my key`. A closed account is not notified (it leaves the program), so a cancelled or retired stop leaves the armed set at the next sweep: the relayer sends `refresh` right after those callbacks.
- Watches `activeAssetCtx` (markPx) for every configured coin over `wss://api.hyperliquid-testnet.xyz/ws`; orders go to `POST /exchange` on a kept-alive TLS connection.
- Fire: on the first mark that meets the condition, an IOC limit at mark -/+ 5% (HL tick and size rules), reduce-only flag from the stop, signed with the trade key (L1 agent signing). Never twice for one stop id.
- Control channel: the enclave connects to vsock CID 3 port 7000 (the parent's `vsock-proxy` forwards to the relayer at 127.0.0.1:7000). JSON lines.
  - enclave to relayer: `hello{x25519, secret_state, store_secret?{pubkey, nonce, cts[2]}}` on connect and whenever it changes, `hb{seq, ts, x25519, stops, ids, secret_state, mark_age_ms{}}` every 5 s (`stops` the armed count, `ids` the armed stop ids sorted, hex; ids are public on chain), `fired{id, recv_ms, sent_ms, ack_ms, recv_to_ack_us, ok, oid, err_kind}`, `resp{rid, ...}`.
  - relayer to enclave: `attest{rid, nonce}` returns the attestation document (public_key = x25519, nonce = client nonce); `trade_key{rid, client_pub, box_nonce, box}` where box = ChaCha20-Poly1305(HKDF-SHA256(X25519(client, watcher), salt "ion-trade-key-v1"), key_id_le8 || challenge16) returns `{address, doc}` with doc.nonce = challenge and doc.user_data = HKDF-SHA256(ikm = X25519(client, watcher), salt "ion-trade-key-v1", info = "user_data" || key_id_le8 || address20) (keyed: a plain hash next to the plaintext address would let the relayer search key_id offline); `refresh{rid}`.
  - Nothing on this channel may carry a trigger, size, coin or side of a live stop.
- Reproducible EIF: two clean builds give the same PCR0; PCR0/1/2 recorded in `watcher/pcrs.json`. Production runs are non-debug (debug mode zeroes PCRs).
- Rescue is a port (`watcher/src/rescue.rs`) pinned by Arcium's TS client vectors in both directions and by the devnet fixture, not an `arcis-compiler` dependency, which would bring Arcium's MPC crates into the enclave.

## Relayer (TypeScript on the parent host) and test client (Mac)

- Relayer: operator, admin and fee payer key on the host (file mode 600, never printed); Helius and Pyth keys in a 600 env file on the host, copied from the Keychain over SSH without echo.
- Runs `vsock-proxy` for 8443 to HL, 8899 to Solana RPC, 7000 to itself.
- API on 127.0.0.1 only, reached from the Mac with `ssh -L`. Never receives plaintext; logs and storage hold ids, signatures, timings.
- After every callback: `claim_computation_rent`.
- Backstop: heartbeat missing for 12 s switches it on. Hermes stream for configured coins; a check runs on a 0.1% move per coin from the last check price, or 60 s. Posts the high and low updates, `post_window`, `check` over all live stops in batches of 8, closes the Pyth accounts. Fired ids go to clients over SSE; the phone fires with its fast key (the watcher's keys are down with it).
- New watcher key in a heartbeat: verify its attestation (same verifier as the client), `set_watcher`, `seal_secret`, `reseal` over every live stop.
- Test client: verifies attestation and PCRs before sealing, gets an attested trade-key address and approves it as an agent with the vault key, places a public disaster stop further out until the seal confirms, encrypts and submits the stop, measures.
