# Ion watcher (G2)

A Rust program that runs in an AWS Nitro Enclave on the G2 host. It holds the stops sealed to its key in memory, watches Hyperliquid testnet marks, and fires each stop once as a reduce-only IOC order signed with a per-user trade key (a stop that is not reduce-only is never armed). Its X25519 key never leaves the enclave; clients check its attestation document (PCRs in `pcrs.json`) before sealing anything to it. Contract: `docs/g2-design.md`, Watcher section. Decisions and evidence: `NOTES.md`.

Production deployment: program `BR8jULqULpPBtWS7gSqQRdBk87LcSYyVYg9QA3ZohauU` on Solana devnet, baked into the image together with the MXE key (`src/config.rs`, written by `scripts/bake-config.sh`).

## Build

Reproducible in two steps; compare PCRs, never EIF hashes (the EIF metadata carries the build time).

```sh
scripts/bake-config.sh "$PWD/../program/deploy.json"   # only when the deployment changes
scripts/build-image.sh                                   # Mac (linux/arm64 Docker): out/ion-watcher-image.tar, prints tar and binary sha256
scp out/ion-watcher-image.tar <host>:~/ion/out/
host/build-eif.sh ~/ion/out/ion-watcher-image.tar ~/ion/out/ion-watcher.eif   # Nitro host: EIF plus PCR0/1/2
```

`pcrs.json` records the build that is running in production: two clean builds gave the same image tar, and an EIF from each gave the same PCRs.

## Run (on the host)

```sh
host/proxies.sh start            # vsock-proxy units: 8443 Hyperliquid, 8899 Solana RPC, 7000 control
host/run.sh ~/ion/out/ion-watcher.eif           # production: non-debug
host/run.sh ~/ion/out/ion-watcher.eif --debug   # dev only: console readable, PCRs read as zero
host/stop.sh
```

The enclave dials the relayer at 127.0.0.1:7000 through the parent and retries every second until something listens. The first relayer that acts on its hello stores the only seed production keeps, so test listeners (`host/stub-relayer.mjs`) never touch the chain, and a debug or test enclave is never pointed at the production program while a relayer listens.

## Test

```sh
cargo test --features local        # unit tests, the devnet fixture, Rescue vectors (needs npm ci in vectors/)
node verify/attestation.ts --self-test   # the production attestation document against pcrs.json, plus negative cases
node verify/trade-key.ts --self-test     # the trade_key box and user_data against the Rust vector
node verify/attestation.ts --doc out.json [--pcrs pcrs.json] [--max-age-ms 300000]
security find-generic-password -s ion-hl-testnet-wallet-2 -a ion -w | cargo run --example hl_order --features local   # live testnet order through the fire path
```

Feature `local` (TCP instead of vsock, no NSM) exists only for Mac runs; the image is built without it.

## Marks and time

`activeAssetCtx` frames carry no time, so the mark stream sends an `l2Book` info request over the same WebSocket every 500 ms and reads Hyperliquid's `time` from each answer. TLS keeps frame order, so a mark is dated by the newest answer before it (a lower bound on when Hyperliquid sent it). A mark fires nothing when its date is more than 3 s behind the enclave clock (corrected against the NSM timestamp when off by more than 250 ms), when it is older than a mark already applied for that coin, or, per stop, when it is dated inside or before the Solana second the stop was created in (`Stop.created_at`). Residual: a host can still delay the stream by up to about 3 s minus the normal lag (p99 1.75 s on the Tokyo host) without being noticed.

## Control channel

JSON lines over vsock (enclave is the client). Lines over 16 KiB drop the connection. Nothing on this channel carries a key, a seed, or the trigger, size, coin or side of a live stop.

Enclave to relayer:

| Message | Fields |
|---|---|
| `hello` | `x25519`, `secret_state`, `store_secret?{pubkey, nonce, cts[2]}`. Sent on connect and again whenever any field changes. `nonce` is the hex of the 16 little-endian bytes of a u128 below 2^64. The offer here only announces; the copy to store comes from `attest`, bound to the document. |
| `hb` | every 5 s while the chain view and the marks are fresh (last full sweep started under 65 s ago, and Hyperliquid's clock on the mark stream under 3 s old; otherwise no hb and no fires, so the backstop takes over): `seq`, `ts`, `x25519`, `stops` (armed count), `ids` (armed stop ids, sorted, hex), `secret_state`, `mark_age_ms{coin: ms or null}` (age of the last applied mark by Hyperliquid's clock, so a delayed stream shows here) |
| `fired` | `id`, `recv_ms`, `sent_ms`, `ack_ms`, `recv_to_ack_us`, `ok`, `oid`, `err_kind`. Queued while the channel is down and resent on reconnect, so the same id can arrive twice: dedupe by id. |
| `resp` | `rid` plus the answer to a request |

`secret_state`: `unknown`, `offered` (Secret empty: store `store_secret`, then `seal_secret`), `awaiting_seal`, `ready`, `mismatch` (the copy sealed to this watcher is not its seed). After a `reset_secret` the watcher offers its seed again; once confirmed, the same seed, so every approved agent key survives, and armed stops keep firing meanwhile.

`err_kind`: `no_meta`, `size_rounds_to_zero`, `connect_failed`, `ambiguous`, `timeout`, `http_<code>`, `bad_json`, `venue_rejected`, `order_rejected`, `unknown_status`.

Relayer to enclave (`rid`: a string up to 64 characters, or a number):

| Request | Answer |
|---|---|
| `attest{rid, nonce}` (hex, 1 to 64 bytes) | `{doc, store_secret?}`: base64 attestation document, public_key = x25519, nonce = yours. While the seed is offered, `store_secret` is the offer and doc.user_data = SHA-256("ion-store-secret-v1" \|\| pubkey \|\| nonce16 \|\| ct0 \|\| ct1) over its bytes (`storeSecretBinding` in `verify/attestation.ts`); store only an offer whose binding verifies, never the hello's copy, which passed through the host. No offer, no user_data. |
| `trade_key{rid, client_pub, box_nonce, box}` | `{address, doc}` with doc.nonce = the challenge in the box and doc.user_data = HKDF-SHA256(ikm X25519(client, watcher), salt "ion-trade-key-v1", info "user_data" then key_id_le8 then address20), so only the phone can check it and the relayer cannot search key_id; or `{err: seed_not_ready, bad_box, bad_request}`. Answered only in `ready`. |
| `refresh{rid}` | `{ok: true}` and an immediate chain sweep. Send it after a cancel or retire: closed accounts are not notified, so a closed stop otherwise stays armed until the next 30 s sweep. |
| anything else | `{err: unknown_type}` |
