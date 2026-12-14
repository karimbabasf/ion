# Relayer HTTP API (G2, devnet)

What the phone calls. The relayer is untrusted: it sees ciphertexts, ids, signatures and timings, never a trigger, size, coin, side or key id. Every check that matters (attestation, PCRs, the trade-key binding) runs on the phone.

Contract source: `relayer/src/main.ts` (routes), `relayer/src/server.ts` (transport), `relayer/src/events.ts` (SSE). Reference client: `client/src/` and `client/scripts/done-line.ts`. Design: `docs/g2-design.md`.

## Transport

- Base URL in G2: `http://127.0.0.1:8787`. The relayer binds 127.0.0.1 on the Tokyo host; the Mac test client reaches it with `ssh -L 8787:127.0.0.1:8787`. There is no public endpoint, TLS or auth in G2: the phone build needs a front (TLS plus a client token) before it can talk to the host. Treat the scheme and host as configuration.
- Requests and responses are JSON (`content-type: application/json`). Request bodies are capped at 64 KiB.
- Hex fields: lowercase or uppercase, an optional `0x` prefix is accepted on input. Sizes below are in bytes.
- Big integers (nonces) travel as decimal strings.
- Calls that queue an Arcium computation wait for its callback before answering: usually 4 to 12 s on devnet, once 125 s. The relayer gives up after 240 s with a 400 (`callback: "timeout"`) and keeps watching the computation in the background; the outcome may still land, so re-read `GET /stops` before retrying. Use a client timeout above 240 s.

## Errors

| Status | Body | Meaning |
|---|---|---|
| 200 | the result | success |
| 400 | `{"error": "<text>"}` | bad input (`bad request: <fields>`), a failed transaction or callback, an enclave error, or the control channel being down |
| 404 | `{"error": "no route"}` | unknown path or method |

`error` is a short text for logs, not a stable code. A 400 on `POST /stops` can mean the stop was stored but not sealed: if `GET /stops` lists the id as `live`, call `POST /stops/:id/seal`; never add the same id twice (the program refuses it).

## Units and the stop encoding

Every price and size is `value * 1e8` as u64 (BTC at 91,234.5 USD is `9123450000000`). The phone builds the stop as 8 field elements in this order (`docs/g2-design.md`, "Encrypted stop"):

```
key_id u64, coin u8, is_buy bool, above bool, reduce_only bool, trigger u64, size u64, cancel_key u128
```

- `coin` indexes the program's coin list: `program/deploy.json` `coins[].index` (BTC, ETH, SOL, HYPE).
- `above = true` fires when the mark is at or above `trigger`, else at or below.
- `key_id`: 64-bit secret the phone keeps; the enclave derives the trade key from it.
- `cancel_key`: 128-bit secret the phone keeps; the only way to cancel the stop.
- Encryption: `RescueCipher(x25519(ephemeralPriv, mxePub)).encrypt(values, nonce16)` with a fresh ephemeral X25519 key per stop and a 16-byte nonce whose high 8 bytes are zero (random low 8 bytes). `mxePub` is `program/deploy.json` `mxe_x25519`. Reference: `encryptForMxe` in `relayer/src/ion.ts`, `encryptStop` in `client/src/stop.ts`.
- `nonce` on the wire is that 16-byte little-endian nonce as a decimal string. The relayer refuses values at or above 2^64 (program nonces start at 2^64, so client nonces can never collide with them).

## Attestation: check before trusting the watcher

The phone must verify the enclave before it seals a stop to it or approves its trade key. Steps:

1. `GET /watcher`: take `x25519` (the registered watcher key, as on chain).
2. `POST /attest` with a fresh random 32-byte `nonce`: take `doc`.
3. Verify `doc` (base64 COSE_Sign1 Nitro attestation) with `watcher/verify/attestation.ts` or a port of it:
   - certificate chain to the AWS Nitro root, COSE ES384 signature;
   - `nonce` equals the nonce from step 2;
   - `public_key` equals `x25519` from step 1;
   - PCR0, PCR1 and PCR2 equal the values pinned in `watcher/pcrs.json`, shipped inside the app (all-zero PCRs mean a debug enclave: refuse);
   - document age under 5 minutes.
4. Any mismatch: do not seal, do not approve, show the watcher as untrusted. A new enclave key (after a restart) needs the full check again.

The relayer runs the same check before it registers a key on chain (`set_watcher`), but the phone must not rely on that.

## Endpoints

### GET /health

Liveness and state. Response:

```json
{ "ok": true, "relayer": "<base58>", "sol": 0.95,
  "watcher": { "chain_x25519": "<hex32>", "epoch": 2, "attested": "<hex32>|null", "connected": true,
               "last_hb_age_ms": 3192, "clock_offset_ms": -49 },
  "secret": "empty|pending|stored", "live_stops": 0,
  "backstop": { "active": false, "enabled": true, "streams": true }, "sse_clients": 1 }
```

`backstop.active = true` means the watcher is down and the Arcium backstop is checking stops; fires then arrive as `backstop_fired` and the phone must close with its fast key (see Events).

### GET /watcher

```json
{ "x25519": "<hex32>", "epoch": 2, "attested": true, "doc": "<base64>|null", "pcr0": "<hex48>|null",
  "last_hb": { "type": "hb", "seq": 1, "ts": 0, "x25519": "<hex32>", "stops": 3, "ids": ["<hex16>"], "secret_state": "ready" } | null,
  "clock_offset_ms": -49 }
```

`doc` is the last document the relayer verified, for display only; the phone verifies its own via `POST /attest`.

### POST /attest

Request `{ "nonce": "<hex32>" }`. Response `{ "doc": "<base64>", "store_secret"?: { "pubkey": "<hex32>", "nonce": "<hex16>", "cts": ["<hex32>", "<hex32>"] } }`. `store_secret` is present only while the enclave offers its seed (Secret empty); the document's `user_data` then binds exactly those bytes: check it with `storeSecretBinding` from `watcher/verify/attestation.ts` passed as the expected `userData` (`verifyWatcherDoc` in `client/src/watcher-verify.ts` does this). The relayer stores a seed only after the same check. Errors: `control channel off`, `no enclave connected`, `enclave attest timed out` (10 s).

### POST /trade-key

Gets the attested Hyperliquid agent address for the phone's secret `key_id` without the relayer learning it. Build the request with `buildRequest(watcherX25519, keyId)` from `watcher/verify/trade-key.ts`:

Request `{ "client_pub": "<hex32>", "box_nonce": "<hex12>", "box": "<hex>" }` where `box = ChaCha20-Poly1305(HKDF-SHA256(X25519(client, watcher), salt "ion-trade-key-v1"), box_nonce, key_id_le8 || challenge16)`.

Response `{ "address": "0x<hex20>", "doc": "<base64>" }`. Check it with `checkResponse` (same file): `doc` verifies as above with nonce = `challenge`, and `user_data = HKDF-SHA256(shared, salt "ion-trade-key-v1", info "user_data" || key_id_le8 || address)`. Only then approve `address` as an agent with the vault key (Hyperliquid `approveAgent`). The phone keeps `key_id`; the same `key_id` goes inside every stop that should trade through this agent.

### POST /stops

Stores an encrypted stop and seals it to the current watcher.

Request:

```json
{ "id": "<hex16>", "pubkey": "<hex32>", "nonce": "<decimal u64>", "cts": ["<hex32>", "... 8 total"] }
```

- `id`: 16 random bytes the phone picks; it names the stop everywhere (events, cancel, retire).
- `pubkey`: the ephemeral X25519 public key used for this stop; `cts`: the 8 ciphertexts in field order.

Response:

```json
{ "id": "<hex16>", "add_sig": "<base58>", "seal_sig": "<base58>", "stored_ms": 0, "sealed_ms": 0,
  "sealed": true, "epoch": 2, "total_ms": 11000 }
```

`sealed: false` (no `seal_sig`) means no watcher is registered: the stop is stored and only the backstop can fire it until a watcher onboards (the relayer reseals every live stop to a new watcher). Keep a public disaster stop on Hyperliquid until `sealed` is true. Measured: add plus seal about 11 s on devnet.

### POST /stops/:id/seal

Seals an already stored live stop to the current watcher: the retry when `POST /stops` stored the stop but its seal failed. Response `{ "id": "<hex16>", "seal_sig": "<base58>", "sealed": true, "epoch": 3, "sealed_ms": 0 }`. Errors: `no watcher registered`, or a program error when the stop is not live.

### POST /stops/:id/cancel

Request `{ "pubkey": "<hex32>", "nonce": "<decimal u64>", "ct": "<hex32>" }`: the stop's `cancel_key` encrypted alone with a fresh ephemeral key (`encryptCancel` in `client/src/stop.ts`).

Response `{ "id": "<hex16>", "sig": "<base58>", "cancelled": true|false, "rejected": true|false }`. `rejected: true` means the cancel key did not match; the stop stays live. The watcher drops a cancelled stop at once.

### POST /stops/:id/retire

Closes a stop that already fired. Call it after a `backstop_fired` close; the relayer retires watcher fires itself. Response `{ "id": "<hex16>", "sig": "<base58>" }`. In G2 any caller can retire any stop id (no ownership check yet; see the PR's review items).

### GET /stops

Every stop account: `[{ "id": "<hex16>", "status": "pending|live|fired", "sealedEpoch": 2, "createdAt": <unix s> }]`. No ciphertexts. Cancel and retire close the account, so those stops drop out of the list.

### POST /backstop

Operator switch, not for the phone: `{ "enabled": false }` pauses the backstop. Response `{ "enabled": bool, "active": bool }`.

## Events: GET /events (server-sent events)

One stream per client; `: ka` comments every 15 s. Each frame is `id: <seq>`, `event: <name>`, `data: <json>`; every payload carries `ts` (relayer ms). Reconnect after a drop; there is no replay, so re-read `GET /stops` after reconnecting.

| event | data | phone action |
|---|---|---|
| `chain` | a program event: `{name, ...}` with `name` one of `StopStored {id}`, `StopSealed {id, epoch}`, `StopCancelled {id}`, `CancelRejected {id}`, `StopRetired {id}`, `StopsFired {ids, round}`, `WatcherSet {epoch, x25519}`, `SecretStored`, `SecretSealed {epoch}` | update stop state |
| `fired` | `{id, ok, oid, err_kind, recv_ms, sent_ms, ack_ms, recv_to_ack_us, clock_offset_ms}` | the watcher sent the close; `ok` false means Hyperliquid refused it (`err_kind`): close with the fast key |
| `retired` | `{id, sig}` | stop done |
| `backstop` | `{on: true, last_hb_ms}` or `{on: false}` | show that the watcher is down / back |
| `backstop_fired` | `{ids, reason}` | the Arcium check found these stops crossed: the phone closes each with its fast key (reduce-only IOC), then calls `POST /stops/:id/retire` |
| `hb` | `{seq, x25519, attested, stops: [ids] or null, n_stops, secret_state, clock_offset_ms}` | watcher liveness, every 5 s |
| `watcher` | `{connected: false}`, `{onboarded: true, x25519, epoch, ...}`, `{onboarded: false, x25519, error}` | a new key means: attest it again before trusting it |

The phone cannot read a stop's trigger from the relayer; it keeps its own copy of each stop it placed (by `id`) to show the user and to size the fast-key close.

## Not in G2

- No authentication, rate limit or ownership check on any route (devnet, loopback only).
- No replay of missed events.
- Backstop fires need the phone online with its fast key; a phone that is offline when the watcher is down gets no close.
