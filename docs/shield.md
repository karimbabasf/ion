# Ion Shield

Goal: a position on a fresh Hyperliquid address, funded by the Ion pool, where the only on-chain link to the depositor is "deposited into the pool". Testnet and devnet only until the security review.

## The link to break

Everything Shield writes to Solana is public: which accounts a transaction touches, which accounts a computation reads, which accounts its callback writes. Encrypting a balance hides how much, not who.

The obvious design (one encrypted balance slot per user, the deposit credits it, the funding request debits it) puts the same slot account in the deposit and in the funding request. Depositor, slot and Hyperliquid destination are then linked in plain sight.

Shield keeps one encrypted slot per user balance, keyed by a random id, and makes sure no credit ever names its slot in plaintext:

1. A deposit moves USDC into the vault and appends an **inbox entry**: the amount (public, it is a token transfer anyway) and the slot id encrypted to the MXE. The deposit transaction touches no slot.
2. A slot **reads the inbox** in windows of 8 entries. Inside MPC, every entry whose encrypted id equals the slot id is added to the slot's encrypted balance. Every slot reads every entry after its start position, matching or not, so a read says nothing about which entries were its own.
3. A **funding request** names the slot, reads one more window, checks the balance covers one set size, debits it and reveals only "approved". The size and the Hyperliquid destination are plaintext arguments of the request.
4. A **return** from a closed position becomes a new inbox entry for an encrypted owner, exactly like a deposit.

On chain an observer sees: depositor to vault; inbox entries with amounts; slots reading inbox windows; slot X funding destination D. The step from an inbox entry to a slot happens only inside the MPC. A slot's money could have come from any credit since its start position.

## Accounts

| Account | Address | Holds |
|---|---|---|
| Pool | PDA `["pool", mint]` | authority, mint, vault, mirror, inbox, set sizes, batch interval, route, running totals |
| Vault | PDA `["vault", pool]` | the pool's USDC, a token account owned by the pool PDA |
| Mirror | PDA `["mirror", pool]` | stand-in only: test USDC that stands for the pool's Hyperliquid treasury |
| Inbox | client-created, zero copy, 512 entries | per entry: MXE nonce, encrypted slot id, amount |
| Slot | PDA `["slot", pool, slot_id]` | owner (ed25519 key that signs requests), view key (X25519), balance encrypted to the view key, inbox cursor, lock |
| Op | PDA `["op", pool, computation_offset]` | what a queued computation does when its callback lands |
| Batch | PDA `["batch", pool, batch_id]` | up to 16 approved fundings of one time window, and who paid its rent |
| Receipt | PDA `["ret", pool, nonce]` | exists: the signed return credit with this ciphertext nonce was used |
| Funded | PDA `["funded", pool, address]` | exists once the pool released a funding to that Hyperliquid address; the total released. Token accounts it owns are the address's **return accounts** |
| Denied | PDA `["deny", pool, address]` | exists: the address may not deposit |

The slot key and the view key are random per slot. Nothing ties them to a Hyperliquid key, a depositor or each other.

## Circuits (Arcis, `shield/encrypted-ixs`)

| Circuit | Input | Output |
|---|---|---|
| `deposit_credit` | slot id under a one-time X25519 key | slot id under the MXE key, for the inbox |
| `close_credit` | same | same |
| `absorb` | slot id, fresh flag, balance under the view key, 8 inbox entries, their amounts, how many are real | new balance under the view key |
| `fund_request` | `absorb` inputs plus the size | new balance, approved (revealed) |
| `withdraw` | `absorb` inputs plus the amount | new balance, approved (revealed) |

Each output fits one callback transaction (80 bytes for a balance, 48 for an inbox entry). Inbox entries are re-encrypted to the MXE once at deposit, so a window read needs one key exchange (the slot's), not one per entry.

## Flows

| Step | Solana instruction | Signed by | Public |
|---|---|---|---|
| Open a slot | `open_slot` | relayer (fees) and the slot key | a new slot with a random id and start position |
| Deposit | `deposit` -> `deposit_credit` callback | depositor (token transfer) and relayer | depositor, amount, a new inbox entry |
| Read credits | `absorb` -> callback | relayer and slot key | slot X read inbox window [a, b) |
| Fund | `fund_request` -> callback | relayer and slot key | slot X asked for size S to destination D; approved or not |
| Release | `release_cctp` (production) or `release_standin` (testnet) | CCTP: the pool authority once the window closed, anyone one window later at the full 1% fee cap (a stranger cannot pick a fee too low to forward); stand-in: pool authority. Creates D's Funded marker | size S left the pool for D |
| Return arrives | CCTP mint into D's return account (production) or `attest_return` (testnet: mirror to D's return account) | Circle, or the pool authority after it sees D's transfer to the treasury | amount R reached D's return account |
| Return | `close_credit` -> callback | anyone (fees) and the funded address D (secp256k1, in the same transaction) | D, amount R moved from D's return account into the vault, a new inbox entry |
| Reclaim | `reclaim_funding` | anyone (fees) and the funded address D (secp256k1, in the same transaction) | an approved funding nobody released, paid to a Solana token account |
| Close a batch | `close_batch` | anyone | the spent batch's rent goes back to its first requester |
| Withdraw | `withdraw` -> callback pays out | relayer and slot key | slot X paid amount W to a Solana account |

Rules the program enforces:
- Fundings only in set sizes: 100, 1,000 or 10,000 USDC (`Pool.sizes`).
- Fundings leave in batches: a request approved in window `floor(t / interval)` is released only after that window ends and no computation is still adding to it. Production interval 300 s; tests use 30 s.
- One computation per slot at a time (lock plus version). A callback for a stale or cancelled op changes nothing.
- A computation pending for 1,500 slots (about 10 minutes) can be cancelled by anyone: the slot unlocks, the batch seat frees, a deposit goes back to the depositor.
- Callbacks never create, resize or close accounts (Arcium rule); `close_op` returns op rent afterwards.
- A batch closes once its window has ended, nothing is pending and every approved funding has been released; its rent (1,743,275 lamports) goes back to whoever paid the window's first request.
- A return is credited only from the funded address's own return account. The funded address D signs the exact credit (pool, amount, the one-time key, nonce and encrypted owner) with its Hyperliquid key; the program reads that secp256k1 instruction through the instructions sysvar, requires D's Funded marker, and moves exactly the signed amount from D's return account into the vault. No authority signs a credit, so nobody can credit an amount that did not reach D's account, credit another address's return, or pick the owner D signed. A failed or cancelled credit goes back to D's return account. A receipt per ciphertext nonce stops a signed credit from being used twice.
- An approved funding nobody released (a relayer that stalls, a burn Circle refuses) can be reclaimed: 10 windows after its batch window ended (50 minutes at 300 s), D signs the pool, batch, index and a Solana token account, and the size is paid there. Anyone may submit it. The payout is public like a withdrawal; D and its slot are already public from the request.

## Funding routes

Relayer interface `FundingRoute` with two implementations.

| Route | How the fresh address gets USDC | Trust |
|---|---|---|
| CCTP (production) | `release_cctp` CPIs Circle CCTP V2 `deposit_for_burn_with_hook` from the vault: Solana domain 5 to HyperEVM domain 19, mint recipient and destination caller the HyperCore forwarder, hook data names D. Circle's forwarder credits D on HyperCore. The return leg is `sendToEvmWithData` with `destinationRecipient` the USDC ATA of D's Funded PDA and the createATA hook naming that PDA (shield/CCTP.md section 4) | The destination comes from the batch account and the release is open to anyone, so the relayer can neither redirect nor hold a funding. Returns are credited from what CCTP minted into D's return account, with no authority |
| Stand-in (testnet only) | `release_standin` moves S from the vault to the mirror; the relayer pays D with `usdSend` from a pool treasury key it holds on Hyperliquid testnet | **Custody shortcut, must not ship.** The relayer holds the treasury key and could pay anyone or no one; return amounts are vouched for by the pool authority (`attest_return` moves them from the mirror into D's return account; D signs who gets them) |

Fees on the CCTP route (G0, measured): about 0.24 USDC plus 1 bp in, about 0.07 out, plus 1 USDC once per new HyperCore address. On the stand-in, the first `usdSend` to a new address arrives 1 USDC short.

## What still leaks

| Leak | Status |
|---|---|
| Few users | Inherent: with one depositor, every funding is theirs. Privacy grows with the number of credits a slot's window covers |
| Amounts | Deposits are any amount and public. A slot's first approved size S means it read credits worth at least S; a lone large deposit can be singled out. Set sizes and batching blur the funding side only |
| Timing | A slot opened right before a deposit, or reading the inbox right after one, narrows the guess. The phone opens slots early and starts their cursor a few entries back |
| Slot reuse | Every funding from one slot is linkable to the others. Use a fresh slot per position: returns land as new inbox entries, so a fresh slot can pick them up |
| Relayer | Sees request timing and IP; batching now, Tor later |
| Return attribution | `close_credit` names D (its signature and nothing else). D is already public from its funding, and its transfer back to the pool is public on Hyperliquid, so this adds no link; the owner of the return stays encrypted |
| Same trading habits | None |

## Scaling limits (MVP)

- Inbox: one account of 512 entries. Production pages it (one account per page, cursor across pages).
- Cost of a funding request, measured on devnet (2026-12-13): 10,000 lamports transaction fee (two signatures) plus about 10,600 lamports Arcium fee, so about 20,600 lamports net once the computation rent (3,156,950) and op rent (906,400) are reclaimed. The first request of a window also fronts the batch rent (1,743,275), which `close_batch` returns after the release. G0's single-signature estimate was 16,406.
- Cost of reading: one computation per 8 entries a slot has not read. At about 20,600 lamports net per computation (two signatures, relayer and slot key, plus the Arcium fee) and 1,000 credits a day, an active slot pays about 125 reads a day (about 2.6 million lamports, 0.15 USD at 57.69 USD per SOL), lazily, only before it acts.
- A return leaves a 350,200-lamport receipt behind for good (closing it would allow a replay).
- Batch: 16 fundings per window; a full window sends requests to the next one.

## Compliance

- Deposit screening: the program refuses a depositor that has a Denied account (`deny` and `allow`, pool authority). The relayer runs an off-chain screening hook first (`shield/relayer/src/screening.ts`: a local denylist file now, a sanctions API later).
- Viewing keys (design, not built): see below.

### Viewing keys

A user must be able to prove their own history to an auditor without exposing anyone else's.

- What the user already holds: per slot, the view key secret (decrypts every balance the slot ever had, from the account history) and the slot id; per deposit, the one-time key that encrypted the slot id.
- Disclosure: the user hands an auditor a bundle per slot: slot id, view key secret, and the deposit transaction signatures with their one-time keys. The auditor decrypts the slot's balances from chain history and decrypts each listed deposit's encrypted slot id to check it names this slot.
- What it proves: the listed deposits funded this slot, and every funding, withdrawal and balance of the slot. What it cannot prove: that a deposit not listed is not theirs. That needs an MXE-side check: a `prove_history` circuit that takes the slot id and an auditor X25519 key and returns, sealed to the auditor, the sum of every inbox entry that names the slot. Planned, not built.
- Scope: a view key reveals one slot. Users with one slot per position disclose per position.

## Known gaps

- Stand-in return amounts are vouched for by the pool authority (`attest_return`), custodial like the treasury key: it can move mirror USDC into the return account of any address the pool funded. On the CCTP route the authority has no part in returns.
- USDC sent straight to the vault, or to any account but D's return account, can never be credited.
- The CCTP return leg into a PDA-owned ATA (Circle's forwarder running the createATA hook for an owner off the curve) is built but not run live yet, like `release_cctp` (shield/CCTP.md section 6).
- One return per signed credit: a D that wants to split a return signs one credit per part.
- The inbox is append-only and capped at 512 entries.
- Arcium devnet requires the SBPF v3 build workaround (see `spikes/g0/NOTES.md`).
