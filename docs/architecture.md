# Ion architecture

Ion is an iPhone hot wallet for fast perps trades on Hyperliquid. The MVP closes three pains:

1. Anyone can see that a Hyperliquid account is yours, then track or copy it. Ion Shield fixes this.
2. Anyone can see your stops and hunt them. Hidden stops fix this.
3. Trading has to be fast. The hot wallet with one-tap orders handles this.

## What is public and what is hidden

| Public | Hidden |
|---|---|
| Positions and fills on Hyperliquid | Stop, take-profit and entry levels, until they fire |
| Deposits into and withdrawals out of the Ion pool | Which user owns which Hyperliquid address (Shield) |

The Hyperliquid order book is public and matched in plaintext, so an order is public the moment it reaches Hyperliquid. Ion hides everything before that moment.

## Components

| Component | Job |
|---|---|
| Phone app (SwiftUI) | Hot wallet, live Hyperliquid prices over WebSocket, signs trades, encrypts stops, verifies the watcher's attestation |
| Hyperliquid | Order book and settlement |
| Watcher | AWS Nitro Enclave in Tokyo, next to Hyperliquid. Holds decrypted stops in memory only, watches the Hyperliquid mark price, fires stops at exchange speed |
| Relayer | Ion's server. Submits Solana transactions, pays fees, proxies network traffic for the watcher. Holds no trading key and sees no stop |
| Ion Solana program | Stores encrypted stops and pool balances, queues Arcium computations |
| Arcium MXE | Master copy of every stop, encrypted. Seals stops to the watcher, runs the backstop check and the Shield balance sheet |
| Pyth | Price for the backstop check, posted as a pull update in the same flow (devnet push feeds update only every 30 s) |
| Circle CCTP | Moves USDC between the Solana pool and Hyperliquid accounts |

## Keys

| Key | Lives | Can do | Unlock |
|---|---|---|---|
| Vault key (secp256k1) | Phone, wrapped by a Secure Enclave P-256 key | Withdraw, approve agent keys | Face ID on every use |
| Fast key | Phone Keychain | Trade only (Hyperliquid agent key) | Once per session |
| Watcher trade key | Inside the enclave, derived per user from one seed (HKDF of the seed and the user's secret key id) | Trade only (Hyperliquid agent key) | Never leaves the enclave; the seed is kept in the MXE (`store_secret`) and sealed to each new attested watcher (`seal_secret`), so approved trade keys survive a restart |
| Watcher X25519 key | Inside the enclave | Decrypts stops sealed to it | Never leaves the enclave |
| Relayer Solana key | Relayer host, file mode 600, generated on the host | Pays Solana fees; program operator (and admin on devnet only) | Always on |
| Admin key (staging, mainnet) | Mac Keychain, never on a server | `set_watcher`, `store_secret`, `reset_secret`, `set_roles`, comp defs, Arcium MXE authority; Shield pool authority | Run by hand (`relayer/scripts/admin.ts`) |
| Relayer Arbitrum gas key | Relayer | Pays gas for permit deposits | Always on |
| MXE key | Secret-shared across Arx nodes | Decrypts only as a group | n/a |

Backup: the vault key is encrypted with a passkey and stored in iCloud, and the backup is required before the first deposit. Seed export is optional.

## Hidden stop lifecycle

1. The phone encrypts `{coin, side, price, size}` to the MXE public key and sends only the ciphertext to the relayer.
2. The relayer submits it and pays the SOL. Users never need a Solana wallet.
3. The program stores it in its own encrypted slot (one slot per stop: one array of stops breaks Solana's 1,232-byte callback limit past about 15 stops).
4. `seal_to_watcher` re-encrypts the stop once to the watcher's attested X25519 key.
5. The watcher decrypts it in enclave memory and compares it against every Hyperliquid mark price update.
6. When the price crosses, the watcher signs the order with its trade key and sends it to Hyperliquid. Target: under 1 s from the cross to the order.
7. Backstop: the watcher sends a heartbeat every 5 s. Only when heartbeats stop for 12 s does the relayer start the Arcium `check`, on every 0.1% move per coin or every 60 s (whichever comes first), with the Pyth high and low since the last check, posted as verified pull updates that must be newer than the last window. `check` runs over every live stop in batches of 8 and returns the fired ids in plaintext. The phone then fires each one with its own fast key: the watcher's trade keys are down with the watcher, and the relayer holds no trading key. Phone offline and watcher down: the public disaster stop. Normal days run zero checks and cost nothing. Every computation is followed by `claim_computation_rent` (batched, 8 per transaction): each computation locks about 1.6M to 2.4M lamports of rent that only comes back through that claim.

Watcher restarts lose all memory by design. The new enclave proves itself with a fresh attestation, the relayer registers its key (`set_watcher`, which starts a new epoch), `seal_secret` hands it the trade-key seed, and `reseal_all` re-seals every live stop to its new key from the Arcium master copy, 5 stops per computation.

Attestation: the enclave image is built reproducibly from this repo. The phone checks the AWS-signed attestation document and the image measurement (PCRs) against the published build before it lets any stop be sealed to that key.

## Circuits (Arcis)

| Circuit | Input | Output |
|---|---|---|
| `add_stop` | Encrypted stop, take-profit or entry | Stored in its own slot |
| `seal_to_watcher` | Stop slot, watcher key | The stop encrypted to the watcher |
| `reseal_all` | Up to 5 stop slots, new watcher key | Each stop sealed to it (5 per computation: the callback output limit) |
| `check` | Up to 8 stop slots, Pyth-verified high and low per coin | Fired-stop bitmask (8 per computation) |
| `cancel_stop` | Stop slot, the phone's encrypted cancel key | Closed if the key matches; the watcher drops a closed stop |
| `store_secret`, `seal_secret` | The watcher's trade-key seed | Kept under the MXE key; sealed to each new watcher |

Circuit size grows about 36 KB per stop checked, so `check` runs fixed-size batches over several computations. Compiled circuits are hosted off-chain at github.com/karimbabasf/ion-circuits (Arx nodes fetch them and verify the SHA-256).

## Who sends each transaction

| Action | Chain | Signed by | Sent by | Fee |
|---|---|---|---|---|
| Approve fast and watcher keys | Hyperliquid | Vault key | Phone | Free |
| Deposit USDC | Arbitrum | Vault key (permit) | Relayer gas key | Relayer, ETH |
| Fast trade | Hyperliquid | Fast key | Phone | User, trading fee |
| Add, seal or cancel a stop | Solana | Relayer Solana key | Relayer | Relayer, SOL + Arcium |
| Backstop check | Solana | Relayer Solana key | Relayer | Relayer, SOL + Arcium |
| Fire a stop | Hyperliquid | Watcher trade key | Watcher, via the relayer's proxy | User, trading fee |
| Fire a backstop stop (watcher down) | Hyperliquid | Phone fast key | Phone, after the relayer's fired event | User, trading fee |
| Withdraw | Hyperliquid, then Arbitrum | Vault key | Phone, then the Hyperliquid bridge | User, 1 USDC |

Hyperliquid books every trade under the account address, whichever key signs it.

Rules that keep users unlinkable:
- One watcher trade key per user (or per position), never one shared key. Agent approvals are public on Hyperliquid.
- Stop slots on Solana are keyed by a random id, never by a Hyperliquid address.
- The relayer submits every Solana transaction, so users never need a Solana wallet.

## Ion Shield

1. The user deposits USDC into the Ion pool (a Solana program). The deposit is public.
2. Arcium keeps the pool's balance sheet encrypted: who owns how much.
3. For each position the phone creates a fresh Hyperliquid key.
4. The pool funds that address through Circle CCTP (about 0.24 USDC plus 0.01% in, 0.07 USDC out, plus 1 USDC one time per new HyperCore address).
5. The phone trades with the fresh key. Hyperliquid charges no gas, so the address needs nothing but its margin.
6. On close, the USDC goes back to the pool and the owner is credited in encrypted form.
7. Withdrawals go to any new address.

| Leak | Fix |
|---|---|
| Same amount in and out | Fund only in set sizes: 100, 1,000, 10,000 |
| Deposit, then funding right after | Fund in batches every 5 minutes |
| Few users in the pool | None; privacy grows with users |
| Relayer sees request timing | Batching; Tor later |
| Same trading habits | None |

Compliance: deposit screening against sanctioned addresses, and viewing keys so a user can prove their own history.

## Known weak points

| Weak point | Answer |
|---|---|
| The watcher's privacy rests on AWS Nitro hardware (TDX attestation was broken with physical access in 2025) | Reproducible builds, attestation checked on the phone, Arcium stays the master copy |
| Admin trust (G2 gap): the relayer holds the program's admin key so a watcher restart re-seals without a human. A malicious admin could register a key it controls and call `reseal_all` and `seal_secret`, which exposes every live stop and the trade-key seed | Fix before mainnet: verify the Nitro attestation on chain (zk proof) or make admin a multisig of independent verifiers. Phone inputs carry no MAC in G2 for the same reason; add one once admin and relayer split |
| Relayer down | No lease: the watcher fires without any grant from the relayer, so a relayer outage never stops a stop from firing (the watcher reaches Hyperliquid and Solana through the host's vsock proxies, not through the relayer process) |
| Double fire: a fire report lost across a watcher restart or a control-only partition leaves the stop live, and the next watcher (or the backstop) can fire it again | Accepted for G2 because hidden orders are reduce-only only, enforced in the enclave (it never arms a stop that is not reduce-only and signs reduce-only orders only): a second fire cannot open or grow a position. Entry orders stay off until fire dedup exists. Two relayer guards narrow it: backstop checks skip every id the watcher reported fired, and `reseal` skips every id whose `retire_stop` is pending |
| Rescue is CTR mode with additive masking: a repeated (key, nonce) pair leaks the difference of two plaintexts, and ciphertexts are public | The program, never the caller, supplies every nonce for an output owned by the MXE or the watcher (a counter from 2^64, +2 per computation); client nonces stay below 2^64 |
| Watcher down, stops not watched | Missed heartbeats switch on the Arcium backstop (3.4 to 3.8 s per check, measured in G0); a public, further-out disaster stop covers the rest |
| Pyth push feeds are 30 s stale on devnet | The backstop posts a Pyth pull update in the same flow |
| Arcium 0.16 toolchain builds programs that devnet rejects since SIMD-0500 (SBPF v3 only) | Patched build (see spikes/g0/NOTES.md); mainnet will need the same until Arcium ships a fix |
| Pyth price differs from the Hyperliquid mark price | The watcher uses the mark price; only the backstop uses Pyth |
| The host can delay the Hyperliquid stream (TLS stops forging, not delaying) | Marks are dated by Hyperliquid's own clock on the same TLS stream (an l2Book time request every 500 ms); the enclave ignores marks over 3 s old, older than one already applied, or from before the stop was created, and sends no heartbeat while the stream clock is stale, so the backstop takes over. Residual: a delay under about 3 s minus the normal lag (p99 1.75 s in Tokyo) goes unnoticed |
| The host relays the enclave's seed offer and could swap it | `attest` binds the offer in user_data and returns it; the seed is stored only after that document verifies against the exact bytes stored. Residual: a later enclave adopts whatever seed the MXE holds, so the store step is the control, and after the admin split its verifiers must run the same check |

## After the MVP

- Agent that turns chat into order proposals. Testing uses Claude; Arcium Blackthorn (private alpha) replaces it once access lands.
- App Store release (needs an organization developer account).
- UI polish beyond clean and fast.
