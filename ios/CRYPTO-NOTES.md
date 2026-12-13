# Ion iOS: G4 crypto notes (Rescue, Nitro attestation, trade key)

To fold into NOTES.md. Code: `Ion/Crypto/{Field25519,Shake256,Rescue,ArciumCipher,CBOR,NitroAttestation,TradeKey,Base58,SolanaPDA}.swift`. Tests: `IonTests/{RescueTests,AttestationTests,SolanaTests}.swift`. Vectors: `IonTests/Vectors/` (copies of `watcher/vectors/rescue_ts.json`, `watcher/verify/fixtures/{attestation,trade-key-vector}.json`, `watcher/pcrs.json`, plus `stop_ts.json` from `scripts/vectors/gen-stop.mjs` and `solana_ts.json` from `scripts/vectors/gen-solana.mjs`). When the watcher image or its fixtures change, recopy them and update `WatcherPCRs.production`; a test compares it to `pcrs.json`.

## Decisions

| Decision | Why |
|---|---|
| Rescue is a line-for-line port of `watcher/src/rescue.rs` (same names, same constant generation, same CTR layout) | That file already reproduces Arcium's TS client; a second independent reading of arcis would be a second place to get it wrong. Pinned by all of `rescue_ts.json`: 6 KDF keys, 36 cases both directions plus decrypt at every start offset, 16 hashes. |
| Field: four `UInt64` limbs, schoolbook multiply unrolled, reduce with 2^256 = 38 | No bignum dependency. Not constant time: inputs are the phone's own stop values and public ciphertexts, and only the phone could time it. |
| `mac` uses `multipliedFullWidth` plus 64-bit carries, not `UInt128` arithmetic | Same speed in Release, 9x faster in Debug (UInt128 ops: 2.6 us per field multiply at -Onone vs 0.28 us). The vector tests went from 68 s to 3 s. |
| Exponentiation: left-to-right 4-bit window | x^(1/5) is a 255-bit exponent, 50 of them per Rescue block; the window cuts the non-squaring multiplies per exponentiation from about 128 to about 76. |
| SHAKE256 reuses `Keccak256`'s Keccak-f (now `absorb(_:pad:)` and `permute` are internal) | Same 136-byte rate; only the pad byte differs (0x1F). Keccak256.hash behavior and tests unchanged. |
| Round constants and MDS matrices are `static let` | Computed once per process (about 2 ms in Release on a Mac). |
| Tests use Swift Testing, not XCTest | Every existing file in IonTests uses Swift Testing; parameterized `@Test(arguments:)` lets the 36 cases run as separate cases. |
| StopData vector: `scripts/vectors/gen-stop.mjs` loads `@arcium-hq/client` 0.16.0 from `watcher/vectors/node_modules` and mirrors `stopValues` | `relayer/src/ion.ts` imports Anchor and web3.js, which the vectors package does not install. Fixed ephemeral keys (0x41.., 0x42.., 0x43..), fixed nonces below 2^64, peer = `mxe_x25519` from `watcher/pcrs.json`. Edge stop: every u64 field at 2^64 - 1, coin 255, cancel_key 2^128 - 1. |
| `ArciumCipher.sharedSecret` maps any CryptoKit agreement failure on a 32-byte key to `lowOrderPoint`, and also checks for an all-zero output | A 32-byte input only fails agreement when it is a bad point; the zero check holds whether or not CryptoKit rejects it first. |
| `encrypt(_:to:)` nonce: one `UInt64` from `SystemRandomNumberGenerator` | Same range as `clientNonce()` (8 random bytes in a 16-byte LE buffer). |
| Chain check: SecTrust (basic X.509 policy), pinned AWS root as the only anchor, network fetch off, verify date = document timestamp; then the chain SecTrust built must equal (leaf, cabundle reversed) byte for byte | SecTrust already checks each signature, issuer names, CA flags, path lengths and validity; doing it with CryptoKit means a hand DER parser for TBS, extensions and dates, which is more code to get wrong. The exact-path check keeps the TS semantics (every bundle cert used, in order). Before SecTrust: SHA-256 of the pinned DER must equal AWS's published fingerprint, and `cabundle[0]` must equal the pinned DER. COSE ES384 signature: CryptoKit P384 with the leaf key from `SecCertificateCopyKey`. |
| `SecTrustEvaluateWithError` is synchronous | Call `NitroAttestation.verify` and `TradeKeyRequest.check` off the main actor. About 5 ms per document in the simulator. |
| Debug-mode documents get their own error (`debugMode`, PCR0 all zero) before the PCR compare | Plainer message than "PCR0 does not match"; the real debug fixture fails with it. |
| `AttestationError` also carries `badAddress` for `TradeKeyRequest.check` | One error type for the whole "is this answer trustworthy" step; the spec left trade-key errors open. `build` throws `ArciumCipherError` (`lowOrderPoint`, `badLength` for a nonce not 12 bytes or a challenge not 16). |
| `verify(... root:rootSHA256:)` and `verifyChain` are internal | Only so tests can pin another root and move the clock; the public entry point always uses the AWS root. |
| Wrong-root test uses a throwaway self-signed P-384 cert (openssl, embedded in the test) | Forging a document under another root would need a new signature; the test covers both `cabundle[0]` mismatch and a corrupted pin, and `verifyChain` with that root as anchor. |
| `SolanaPDA.isOnCurve` = y (sign bit cleared) below p, then (y^2 - 1) / (d y^2 + 1) is zero or a square (Euler criterion), and x = 0 must not carry the sign bit | That is exactly when noble's `fromHex` (zip215 off, which web3.js 1.99 uses) succeeds; checking squareness skips the square root. Vectors cover 24 random keys (14 on the curve), real keys, and the y = 1, p - 1, p, p + 1, 2^255 - 1 edges with and without the sign bit. |
| `SolanaPDA.find` mirrors web3.js: seeds over 32 bytes throw, bumps 255 down to 1 (never 0), no 16-seed limit | The 16-seed cap is the runtime's, not web3.js's; the phone only rederives addresses it already expects, so matching web3.js is the useful contract. ATA vectors come from `getAssociatedTokenAddressSync` with spl-token's `TOKEN_PROGRAM_ID` and `ASSOCIATED_TOKEN_PROGRAM_ID`. |
| `gen-solana.mjs` loads the CommonJS builds from `shield/relayer/node_modules` | The web3.js ESM build has a directory import (jayson) that Node's ESM loader refuses. |

## Measurements

Mac (Apple silicon), swiftc, one stop (8 values):

| Build | Field multiply | KDF + key schedule | Encrypt 8 values |
|---|---|---|---|
| -O | 20 ns | 3 to 6 ms (first call includes constants) | 1 to 2 ms |
| -Onone | 0.28 us | 35 ms | 6 ms |

## Not done / limits

- No positive end-to-end trade_key test: a passing answer needs a live enclave to sign user_data for our request. Covered instead: the box and user_data are byte-identical to the Rust vector, a fresh box opens with the enclave-side derivation, and a replayed attest document fails on user_data.
- The `watcher error` case of trade-key.ts selfTest (`{err: ...}`) is a transport concern; `check` takes the address and document after the caller has parsed the reply.
- Not checked on a physical iPhone; SecTrust behaves the same on device, but it has only run in the simulator.
