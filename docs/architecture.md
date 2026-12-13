# Ion architecture

## What is public and what is hidden

| Public | Hidden |
|---|---|
| Positions and fills on Hyperliquid | Stop, take-profit and entry levels |
| Deposits into and withdrawals out of the Ion pool | Liquidation guard level |
| | Full size of a sliced order (until it is done) |
| | Agent chat |
| | Which user owns which Hyperliquid address (Ion Shield) |

The Hyperliquid order book is public and matched in plaintext, so an order is public the moment it reaches Hyperliquid. Ion hides everything before that moment.

## Components

| Component | Job |
|---|---|
| Phone app (SwiftUI) | Hot wallet, live Hyperliquid prices over WebSocket, signs trades, encrypts triggers |
| Hyperliquid | Order book and settlement |
| Blackthorn | Sealed LLM inference. Turns chat into order proposals. Holds no keys |
| Relayer | Ion's server. Submits Solana transactions, runs the check crank, fires triggers |
| Ion Solana program | Stores encrypted triggers and pool balances, reads Pyth, queues Arcium computations |
| Arcium MXE | Runs the Arcis circuits on encrypted data across Arx nodes |
| Pyth | Price feed read on chain by the program, so nobody can feed it fake prices |
| Circle CCTP | Moves USDC between the Solana pool and Hyperliquid accounts |

## Keys

| Key | Lives | Can do | Unlock |
|---|---|---|---|
| Vault key (secp256k1) | Phone, wrapped by a Secure Enclave P-256 key | Withdraw, approve agent keys | Face ID on every use |
| Fast key | Phone Keychain | Trade only (Hyperliquid agent key) | Once per session |
| Relayer HL key | Relayer, one per user or position | Trade only | Always on |
| Relayer Solana key | Relayer | Pays Solana fees | Always on |
| Relayer Arbitrum gas key | Relayer | Pays gas for permit deposits | Always on |
| MXE key | Secret-shared across Arx nodes | Decrypts only as a group | n/a |
| One-time X25519 key | Phone, per encryption | Encrypts to the MXE | n/a |

Backup: the vault key is encrypted with a passkey and stored in iCloud, and the backup is required before the first deposit. Seed export is optional.

## Who sends each transaction

| Action | Chain | Signed by | Sent by | Fee |
|---|---|---|---|---|
| Approve agent keys | Hyperliquid | Vault key | Phone | Free |
| Deposit USDC | Arbitrum | Vault key (permit) | Relayer gas key | Relayer, ETH |
| Fast trade | Hyperliquid | Fast key | Phone | User, trading fee |
| Set or cancel trigger | Solana | Relayer Solana key | Relayer | Relayer, SOL |
| Check triggers | Solana | Relayer Solana key | Relayer | Relayer, SOL + Arcium |
| Callback with fired triggers | Solana | Arx node | Arx node | Covered by the check |
| Fire a trigger | Hyperliquid | Relayer HL key | Relayer | User, trading fee |
| Withdraw | Hyperliquid, then Arbitrum | Vault key | Phone, then the Hyperliquid bridge | User, 1 USDC |

Hyperliquid books every trade under the account address, whichever key signs it.

Rules that keep users unlinkable:
- One relayer HL key per user (or per position), never one shared key. Agent approvals are public on Hyperliquid.
- Trigger accounts on Solana are keyed by a random id, never by a Hyperliquid address.
- The relayer submits every Solana transaction, so users never need a Solana wallet.

## Hidden trigger lifecycle

1. The phone encrypts `{coin, side, price, size}` to the MXE public key (X25519 + Rescue) and sends only the ciphertext to the relayer.
2. The relayer submits it and pays the SOL.
3. The program stores the ciphertext in a Solana account. MXE state is transient, so persistent state lives in Solana accounts.
4. Every N seconds the relayer calls `check`. The program reads Pyth, so the relayer cannot fake a price to probe for triggers. The MXE compares all triggers and reveals only the fired ones.
5. The callback emits the fired orders. The relayer signs each with the trade-only key and sends it to Hyperliquid.

## Circuits (Arcis)

| Circuit | Input | Output |
|---|---|---|
| `add_trigger` | Encrypted stop, take-profit, entry or guard | Stored ciphertext |
| `check` | Coin, Pyth price | Fired triggers in plaintext, in chunks |
| `cancel` | Trigger id | Removed |
| `slice_next` | Order id, price | Next slice size; the rest stays hidden |

Callback output shares Solana's 1,232-byte transaction limit, so `check` returns fired triggers across several callback transactions when many fire at once.

## Ion Shield

1. The user deposits USDC into the Ion pool (a Solana program). The deposit is public.
2. Arcium keeps the pool's balance sheet encrypted: who owns how much.
3. For each position the phone creates a fresh Hyperliquid key.
4. The pool funds that address through Circle CCTP, Solana to HyperCore (about 8 s).
5. The phone trades with the fresh key. Hyperliquid charges no gas, so the address needs nothing but its margin.
6. On close, the USDC goes back to the pool and the owner is credited in encrypted form.
7. Withdrawals go to any new address.

Leaks and their fixes:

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
| Hidden triggers fire up to 5 s late | Pair each with a public, further-out disaster stop |
| Relayer down, triggers do not fire | The disaster stop covers it. The relayer is trusted to stay up, never with secrets or funds |
| Stolen relayer key trades into a thin book | Liquid coins only, slippage cap on every relayer order |
| Slicing only delays the reveal | Slices come from one address and can be added up afterward |
| Pyth price differs from Hyperliquid mark price | Accept a small gap; document it in the app |
