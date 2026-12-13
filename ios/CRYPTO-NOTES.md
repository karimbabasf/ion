# Ion iOS: G4 crypto notes (Rescue, Nitro attestation, trade key)

To fold into NOTES.md. Code: `Ion/Crypto/{Field25519,Shake256,Rescue,ArciumCipher}.swift`, tests in `IonTests/RescueTests.swift`, vectors in `IonTests/Vectors/`.

## Decisions

| Decision | Why |
|---|---|
| Rescue is a line-for-line port of `watcher/src/rescue.rs` (same names, same constant generation, same CTR layout) | That file already reproduces Arcium's TS client; a second independent reading of arcis would be a second place to get it wrong. Pinned by all of `rescue_ts.json`: 6 KDF keys, 36 cases both directions plus decrypt at every start offset, 16 hashes. |
| Field: four `UInt64` limbs, schoolbook multiply unrolled, reduce with 2^256 = 38 | No bignum dependency. Not constant time: inputs are the phone's own stop values and public ciphertexts, and only the phone could time it. |
| `mac` uses `multipliedFullWidth` plus 64-bit carries, not `UInt128` arithmetic | Same speed in Release, 9x faster in Debug (UInt128 ops: 2.6 us per field multiply at -Onone vs 0.28 us). The vector tests went from 68 s to 3 s. |
| Exponentiation: left-to-right 4-bit window | x^(1/5) is a 255-bit exponent, 50 of them per Rescue block; the window saves about half the multiplies. |
| SHAKE256 reuses `Keccak256`'s Keccak-f (now `absorb(_:pad:)` and `permute` are internal) | Same 136-byte rate; only the pad byte differs (0x1F). Keccak256.hash behavior and tests unchanged. |
| Round constants and MDS matrices are `static let` | Computed once per process (about 2 ms in Release on a Mac). |
| Tests use Swift Testing, not XCTest | Every existing file in IonTests uses Swift Testing; parameterized `@Test(arguments:)` lets the 36 cases run as separate cases. |
| StopData vector: `scripts/vectors/gen-stop.mjs` loads `@arcium-hq/client` 0.16.0 from `watcher/vectors/node_modules` and mirrors `stopValues` | `relayer/src/ion.ts` imports Anchor and web3.js, which the vectors package does not install. Fixed ephemeral keys (0x41.., 0x42.., 0x43..), fixed nonces below 2^64, peer = `mxe_x25519` from `watcher/pcrs.json`. Edge stop: every u64 field at 2^64 - 1, coin 255, cancel_key 2^128 - 1. |
| `ArciumCipher.sharedSecret` maps any CryptoKit agreement failure on a 32-byte key to `lowOrderPoint`, and also checks for an all-zero output | A 32-byte input only fails agreement when it is a bad point; the zero check holds whether or not CryptoKit rejects it first. |
| `encrypt(_:to:)` nonce: one `UInt64` from `SystemRandomNumberGenerator` | Same range as `clientNonce()` (8 random bytes in a 16-byte LE buffer). |

## Measurements

Mac (Apple silicon), swiftc, one stop (8 values):

| Build | Field multiply | KDF + key schedule | Encrypt 8 values |
|---|---|---|---|
| -O | 20 ns | 3 to 6 ms (first call includes constants) | 1 to 2 ms |
| -Onone | 0.28 us | 35 ms | 6 ms |
