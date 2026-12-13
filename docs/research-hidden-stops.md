# Hidden stops with low latency: research and recommendation

Date: 2026-12-12. Scope: how existing systems and papers keep conditional orders (stop-loss, take-profit, limit entries) hidden until they fire, and what Ion should build for sub-second hidden stops on Hyperliquid. Every number below has a source; anything without a primary source is marked **unconfirmed**.

## Recommendation

Nobody in production hides a trigger level from the machine that watches the price. Every live system that fires fast (Paradex, Hibachi, Aster, NEAR's unhuntable demo, and Nillion on Hyperliquid testnet) lets one party or a committee see the trigger in plaintext while it watches. Arcium can't close that gap fast enough. Each `check` is a Solana transaction, a slot in the cluster mempool, online MPC rounds and a callback transaction, and no documented path runs an Arcium computation without that on-chain loop (docs v0.16). Ion's spike also found a bigger hidden delay: Pyth push accounts on devnet update only every 30 to 37 s, so a `check` that reads them is up to half a minute stale whatever the MPC speed. **Build the hybrid (option 3).** Keep Arcium as the durable, encrypted store of every stop. Add one small `seal_to_watcher` circuit that re-encrypts each stop, once when it is placed, to the X25519 key of an attested enclave (Arcium's documented sealing pattern). The enclave (AWS Nitro or Intel TDX, run in Tokyo near Hyperliquid) holds the stops in memory, watches Hyperliquid's mark price over WebSocket and fires with the trade-only key. Trigger latency then comes down to Hyperliquid's own order latency (median 0.2 s, p99 0.9 s for a co-located client, per Hyperliquid docs), with no Arcium fee per tick. Keep today's `check` as a slow liveness backstop: a 30 to 60 s cadence using Pyth pull updates. Keep the public far-out disaster stop. The honest cost: while the enclave runs, its hardware vendor (and AWS, for Nitro) is trusted with stop levels, and TEE.fail (October 2025) showed that someone with physical access to TDX or SEV-SNP hardware can extract enclave secrets. That is the price of sub-second firing today. The only scheme that avoids it is a paper-grade one (oracle-gated witness encryption, option 4).

| Approach | Trigger latency | Who can learn stops early | What leaks | Cost | Effort (1 dev) |
|---|---|---|---|---|---|
| Today: Arcium `check` crank | Seconds per round (architecture.md says "up to 5 s"); plus up to 30 to 37 s of Pyth push staleness if it reads push accounts (Ion G0 spike). End-to-end devnet numbers not yet measured | Nobody, unless every Arx node in the cluster colludes (Cerberus, dishonest majority) | Fired stops only; check timing | Arcium fee plus SOL per check (G0 sets a kill line of about 20,060 lamports per check) | Already in progress |
| 1. Plain TEE watcher (phone encrypts straight to the enclave key) | About HL order latency: 0.2 s median, 0.9 s p99 co-located (HL docs). Enclave overhead unmeasured | Enclave hardware vendor, plus AWS for Nitro; anyone who breaks the TEE (TEE.fail needs physical access) | Same as an exchange stop once fired; host sees order timing | One enclave instance (AWS pricing not checked here); no per-tick fee | Medium: enclave build, attestation check in the app, sealed restart state (KMS) |
| 2. Arcium with tricks (own cluster, priority fees, batching, pull oracle) | Still seconds: Solana tx plus mempool plus MPC rounds plus callback every round. No published Cerberus latency numbers | Same as today; an all-Ion cluster means Ion alone can decrypt | Same as today | Lower per stop with batching; fee per round remains | Low to medium, but can't reach sub-second |
| **3. Hybrid (recommended): Arcium stores and re-seals, TEE fires, `check` as backstop** | Same as 1 for the fast path; backstop at 30 to 60 s | Same as 1 while the enclave runs; Arcium alone stays as safe as today | Same as 1 | Enclave plus one Arcium computation per placed stop, plus a slow backstop crank | Medium: option 1 plus one sealing circuit; enclave restarts are re-sealed by Arcium, so no KMS |
| 4. Oracle-gated witness encryption (bucket IBE, McFly style) | Oracle signing plus pairing decrypt: likely sub-second (no measured system exists) | Only a threshold of oracle signers who also sign a false price, which leaves a provable, slashable signature | Stop rounded to bucket width; existence and timing | Run or rent a BLS oracle committee | High: novel crypto, no audited implementation, epoch problem (see below) |

Optional hardening for option 3: seal only the stops within a band (for example plus or minus 3 to 5 percent) of the current price to the enclave, and refresh that band from Arcium every 30 s. A TEE breach then leaks the near stops, not the whole book. It adds complexity and a cascade risk (the next band arrives seconds late in a fast move), so it is not the default.

## Arcium internals

Sources: docs.arcium.com/llms.txt and the pages it lists, read 2026-12-12 against release v0.16.0; Cerberus whitepaper (June 5, 2026); Purplepaper (June 2026); Manticore paper (August 18, 2025); Ion's G0 notes (`spikes/g0/NOTES.md`, 2026-12-12 to 13).

### How one computation runs

From [Computation lifecycle](https://docs.arcium.com/developers/computation-lifecycle.md) and [Solana integration](https://docs.arcium.com/solana-integration-and-multichain-coordination/solana-integration-orchestration-and-execution.md):

1. Client (Ion relayer) sends a Solana transaction to the MXE program, which CPIs into the Arcium program.
2. The Arcium program queues the computation in the **cluster's on-chain mempool**. It waits there until promoted; it expires after **180 slots** if not picked up, and the fee can be reclaimed ([Queue ordering](https://docs.arcium.com/computations/queue-ordering-and-fault-handling.md)).
3. Arx nodes fetch it, run the online MPC phase off-chain, consuming preprocessing material made earlier.
4. The cluster submits a **callback transaction**; the Arcium program verifies the cluster signature and invokes the MXE callback.
5. The client learns the result by watching the callback (`awaitComputationFinalization`, default timeout 120 s, [Tracking callbacks](https://docs.arcium.com/developers/js-client-library/callback.md)).

### (1) Where the seconds go, and what Ion can shrink

| Stage | Cost driver | Can Ion shrink it? |
|---|---|---|
| Price freshness | Ion's program reads a Pyth account. G0 measured devnet push feeds updating every 30 to 37 s (`spikes/g0/pyth/poll-output-2026-12-12.txt`) | **Yes, and it matters most.** Post a Pyth pull update in the same transaction (Wormhole-verified, so the relayer still can't forge a price). Push accounts can't support a sub-minute stop |
| Queue transaction | One Solana transaction to land and be seen by nodes | Partly: good RPC, priority fees. A floor of at least one slot remains |
| Mempool wait | Priority price and account-lock ordering, optional leader choice; TTL 180 slots ([Pricing](https://docs.arcium.com/computations/pricing-and-incentives.md)) | Yes: priority price, or a cluster that only Ion uses (fee competition is per cluster) |
| Preprocessing | Offline, input-independent; Cerberus pushes work offline to keep the online phase short ([MPC protocols](https://docs.arcium.com/multi-party-execution-environments-mxes/mpc-protocols.md), Cerberus paper section 1). v0.15.0 added distributed preprocessing as an alternative to the trusted dealer | Not by Ion directly. It only hurts when nodes run out of material |
| Online MPC rounds | Communication rounds between Arx nodes; comparisons cost several rounds; circuit grows about 36 KB and 15.4M weight per trigger (G0) | Yes: co-locate a permissioned cluster's nodes (cuts round trip time), batch triggers, keep the circuit small. No published wall-clock numbers: the Cerberus paper has no latency benchmarks (checked the PDF text) |
| Callback transaction | Output must fit Solana's 1,232-byte transaction ([Limitations](https://docs.arcium.com/developers/limitations.md)) | Return a bitmask, not orders (G0's `check_N` design already does this) |

Ion's G0 spike has not yet recorded end-to-end devnet timings for `check_N`; that run is the number that settles the "seconds" figure. Until then the 5 s in `docs/architecture.md` is an estimate, not a measurement.

### (2) Can the online phase run without a Solana transaction per check?

No, not in the documented system. Every customer computation is commissioned through the Arcium program, queued in the on-chain mempool and finalized through a callback that the program verifies ([Lifecycle](https://docs.arcium.com/computations/lifecycle-of-an-arcium-computation.md)). The docs describe no off-chain invocation, no streaming input, and no persistent MXE state ("Arcium does not provide protocol-level state storage", [MXE encryption](https://docs.arcium.com/multi-party-execution-environments-mxes/mxe-encryption.md)). The Purplepaper mentions callback settings that "schedule future computations" and "persistent" MXEs, but the current developer docs show no recurring-computation feature: **unconfirmed** that it ships. Even if it did, each scheduled run would still pass through the mempool and a callback.

### (3) Can the MXE seal stops to an attested TEE key?

Mechanically, yes. [Sealing](https://docs.arcium.com/developers/encryption/sealing.md) re-encrypts any value to a given X25519 public key: a circuit takes `Enc<Mxe, Trigger>` and a `Shared` recipient and returns `Enc<Shared, Trigger>` for the enclave. Arcis has no attestation check, so something else has to decide that the key belongs to a genuine enclave:
- Ion's program stores the enclave key, set by an admin multisig that publishes the attestation document and the enclave image hash so anyone can audit it. This is simple and auditable after the fact, but the admin is trusted to register only attested keys.
- On-chain verification of a Nitro or TDX quote on Solana would remove that trust. Whether a production verifier exists on Solana is **unconfirmed** (not researched here).

Arcium itself already ships this pattern in another product. In [Blackthorn](https://docs.arcium.com/blackthorn/what-it-is.md), Arcium's MPC parties run the GPU's SPDM handshake in MPC, check NVIDIA attestation against a pinned policy, and only then inject an application key sealed so only the GPU can open it ([Attestation](https://docs.arcium.com/blackthorn/attestation.md)). That is strong evidence that "MPC holds the keys, an attested enclave does the fast work" is Arcium's own answer to latency. But it is Blackthorn-specific machinery (NVIDIA Confidential Computing GPUs, LLM engine). Running an arbitrary watcher through it is **unconfirmed**, and a CPU enclave is the simpler host for a price watcher.

### (4) Arcium features that help conditional orders

| Feature | Effect on stops |
|---|---|
| Permissioned cluster ([docs](https://docs.arcium.com/clusters/permissioned-clusters.md)) | Ion picks the nodes and has its own mempool, so no fee competition, and nodes can sit in one region to cut round trips. If every node is Ion's, Cerberus privacy reduces to "trust Ion". A mixed cluster (Ion plus one or two independent operators) keeps the at-least-one-honest guarantee |
| Priority price | Moves a check up the cluster queue; doesn't change MPC or Solana time |
| Manticore | The Purplepaper calls it a faster protocol for trusted operators. Current docs say tooling supports **only Cerberus**, so it isn't available today |
| Batching (one check over N stops) | Cuts cost per stop, not latency. The circuit grows linearly (about 36 KB per trigger, G0), so use fixed-size batches |
| Sealing | The bridge to the hybrid: one computation per placed stop, not per tick |
| Callback output limit | 1,232 bytes per transaction; a fired-stop bitmask fits, full orders in bulk don't |

Bottom line: Arcium can be made cheaper and somewhat faster (pull oracle, own co-located cluster, bitmask output). It can't reach sub-second, because every round is bound to Solana transactions. Its best role is the durable encrypted store and key source, not the per-tick watcher.

## Systems surveyed

### Nillion Covenants on Hyperliquid (testnet, 2026-12-11)
- Sources: [Blacklight L1 overview](https://docs.nillion.com/blacklight/l1/overview) and [Cryptography](https://docs.nillion.com/blacklight/l1/cryptography) (Nillion docs, read 2026-12-12); [ad-hoc-news report](https://www.ad-hoc-news.de/boerse/news/marktberichte/hyperliquid-price-nillion-brings-private-conditional-orders-to-testnet/70667933) (2026-12-11, credits BTCC); blocmates piece via TechFlow (403 on fetch; claims quoted from search summary, **unconfirmed** wording).
- Where the stop lives: the **payload** (a pre-signed Hyperliquid order) is split by threshold secret sharing; each share is encrypted to one committee node with Boneh-Franklin IBE on BLS12-381.
- What watches: committee nodes watch the Hyperliquid mark price. **The trigger condition is visible to the committee.** The docs only protect the condition "in private-condition mode, against on-chain observers". Hiding it from nodes is a later phase ("Neon") per blocmates.
- How it fires: on the condition, nodes swap shares over a "private relay", rebuild the order off-chain and send it to HyperCore (on Ethereum they post shares on-chain instead).
- Latency: none published. Watching method (poll vs stream) not stated: **unconfirmed**.
- Trust and leaks: a coalition of k nodes can open the payload early; trigger existence, committee, escrow and share timing are public.
- Takeaway for Ion: this is a committee watcher where the watchers see the level. It hides size and direction, not the stop price, so it doesn't solve Ion's problem.

### NEAR Confidential Intents and perps (2026-09-17)
- Sources: [Ricosworks1 comparative analysis](https://github.com/Ricosworks1/blockchain-payment-flow-analysis/releases/tag/comparative-analysis-near-confidential-perps-mev-sept-2026) (September 2026, secondary); [Memeburn](https://memeburn.com/near-price-nearly-doubled-in-a-week-but-the-privacy-behind-the-rally-is-narrower-than-traders-think/) (September 2026).
- What it hides: deposit origins and the wallet-to-position link, through a private shard run by seven permissioned validators and a TEE bridge. Positions and orders still appear on Hyperliquid. NEAR has not disclosed which TEE it uses.
- No hidden stops in the product itself.
- [unhuntable](https://github.com/Jennycruzy/unhuntable) (NEAR hackathon, 1 to 14 November 2026, live on mainnet) does add sealed stops. The browser seals the stop to a "guard" inside an OutLayer TEE that "checks prices every 2 minutes", fires when independent prices agree, and holds a trade-only key (Hyperliquid refuses money moves). It shows a mainnet fill from a sealed stop. Latency: up to 2 minutes by design. Trust: the TEE operator stack.

### Aster hidden orders (June 2025)
- Sources: [Aster announcement](https://medium.com/asterdex/aster-launches-hidden-orders-invisible-orders-visible-advantage-ee88efb3ba76) (403 on fetch); [Coin Bureau review](https://coinbureau.com/review/what-is-aster-crypto); [Asterpedia](https://asterpedia.com/privacy/aster-hidden-orders-explained) (third party).
- Hidden orders are **limit-only**: no hidden stops or market orders. They are kept off the public book and matched by Aster's operator. Trust: the exchange. Aster Chain (ZK privacy for positions) was in private testnet as of October 2025; current status **unconfirmed**.

### Paradex (privacy perps, 2025-12-15)
- Source: [Paradex blog](https://www.paradex.trade/blog/privacy-perps-are-now-live-on-mainnet); [A1 Research](https://a1research.io/blog/paradex-private-institutional-grade-trading-at-internet-scale).
- Orders, positions and trades are private to the account. State goes to Ethereum as encrypted blobs with ZK validity proofs. Paradex itself says operators still see pending orders and liquidation levels: "operator-trust privacy". Stops fire inside the matching engine, so latency is exchange-native.

### GRVT and Lighter
- Sources: [decentralised.news comparison](https://decentralised.news/lighter-vs-paradex-vs-apex-omni) (2026); [bex.co overview](https://bex.co/blog/2026/01/29/perp-dex-wars-2026-hyperliquid-lighter-aster-edgex-paradex-decentralized-derivatives) (2026-01-29).
- GRVT: a ZK Stack validium, so outside observers can't see positions or liquidation levels; the operator can. Lighter: a ZK rollup that proves matching was correct; no position or order privacy found.

### Hibachi
- Sources: [Succinct blog](https://blog.succinct.xyz/hibachi/); [Hibachi Wynn upgrade](https://x.com/hibachi_xyz/status/1935009540094701743) (2025-06-17); [Succinct private proving](https://blog.succinct.xyz/private-proving/).
- Off-chain CLOB (claims of 5 to 6 ms matching). Exchange state is encrypted and posted to Celestia with ZK proofs; proofs can be made inside an H200 TEE. Client-side encrypted orders with enclave matching were on the roadmap; shipped status **unconfirmed**. Trust: the operator sees orders.

### Renegade (MPC plus ZK dark pool)
- Sources: [renegade.fi](https://renegade.fi/); [arXiv 2609.27100](https://arxiv.org/html/2609.27100v1) (September 2026).
- Each relayer holds its users' orders in plaintext; relayers run 2-party SPDZ MPC to match and prove the match collaboratively. The paper says that with only a handful of active relayers it behaves "closer to a centralized orderbook". It contrasts TEE dark pools (low latency, hardware trust) with FHE (impractical for low latency). Midpoint crosses only, no conditional orders. Latency: no end-to-end numbers published.

### Penumbra
- Batch swaps per block with threshold-decrypted batch totals; no resting hidden stop orders, and concentrated-liquidity positions are public. Based on Penumbra protocol docs I did not re-read this session: **unconfirmed** for 2026.

### Shutter Network (threshold-encrypted mempool)
- Sources: [IACR ePrint 2024/1981](https://eprint.iacr.org/2024/1981.pdf); [Shutterized Optimism evaluation](https://shutternetwork.discourse.group/t/shutterized-optimism-performance-evaluation/764); [Shutter blog](https://blog.shutter.network/breaking-encrypted-mempool-limitations-with-advanced-cryptography/).
- Keypers (5 to 50, a 7-node set at Gnosis launch) derive per-block or per-epoch keys with identity-based threshold encryption. Key generation averages about 0.4 s. It is built for "decrypt at the next block", not "decrypt when price crosses X". With per-epoch keys, everything from the epoch decrypts together, which breaks resting orders.

### Flashbots, Unichain and TEE block building
- Sources: [Unichain whitepaper](https://docs.unichain.org/whitepaper.pdf) (October 2024); [Rollup-Boost intro](https://writings.flashbots.net/introducing-rollup-boost); [Flashbots L2 demo](https://collective.flashbots.net/t/l2-demo-august-2025/5073) (August 2025).
- Block building inside Intel TDX with 200 to 250 ms Flashblocks; building latency P90 cut from about 200 ms to about 30 ms. This shows TDX on the hot path of a sub-second system. TEE.fail (below) showed forged TDX attestations on BuilderNet. SUAVE: nothing current found.

### Oasis Sapphire and ROFL
- Sources: [Oasis build docs](https://docs.oasis.io/build/); [zkAGI Hyperliquid agent](https://docs.zkagi.ai/docs/Integrations/oasis); [demo-rofl-tgbot](https://github.com/oasisprotocol/demo-rofl-tgbot).
- ROFL runs containers in TEEs with an on-chain KMS; a zkAGI bot trades Hyperliquid perps with secrets decrypted only in the enclave. No dedicated hidden stop product found. A tracker reports that almost all running ROFL instances sit on one foundation-run provider (November 2026). ROFL is a ready-made "TEE watcher with attested KMS" host if Ion doesn't want to run Nitro itself.

### Zama fhEVM and Fhenix
- Sources: [Fhenix threshold decryption post](https://www.fhenix.io/blog/unlocking-private-defi-20-000x-throughput-and-37x-lower-latency-in-threshold-fhe-decryption) (ePrint 2025/1781, CCS 2025); [SoK ePrint 2025/527](https://eprint.iacr.org/2025/527.pdf).
- Fhenix's paper: 8.48 ms decrypt at 1 ms ping, about 56 ms at 10 ms ping. Live CoFHE still decrypts through a TEE component, and decryption is asynchronous (request, then settle in a later transaction). Zama decrypts through a 13-node threshold MPC. The SoK benchmarked encrypted order matching on Zama at 16 to 25 s. A price-triggered FHE stop would need a transaction per price update plus an async decrypt: the same shape as Arcium, not faster.

### Arcium ecosystem trading apps
- Sources: [Arcium dark pool demo](https://arcium.substack.com/p/arcium-dark-pool-demo); [Darklake blog](https://blog.darklake.fi/blog/from-exposure-to-evolution-the-next-step-for-lping-on-solana); [Castle Labs Solana privacy review](https://research.castlelabs.io/p/privacy-ecosystem-on-solana); [Trojan blog](https://trojan.com/blog/privacy-on-solana).
- Dark Pool demo and Ellisium: encrypted orders matched in MPC on demand. Darklake: a zk-AMM with hidden slippage plus Arcium coordination. Melee Markets: an encrypted prediction-market book that reveals at settlement. Vanish: shielded routing; Arcium use **unconfirmed**. None of them run price-triggered resting orders, so none had to solve trigger timing. All of them run at Solana-transaction pace.

### Cryptographic ideas

| Idea | How it would work | Status |
|---|---|---|
| Signature-based witness encryption / IBE gated by an oracle ([McFly, FC 2023](https://eprint.iacr.org/2022/433)) | Encrypt the stop to the tag "ETH below 1990, epoch e". A BLS threshold oracle signs that tag only when the price crosses it, and the signature is the decryption key (Boneh-Franklin). Boneh-Franklin ciphertexts don't reveal their identity, so a watcher trial-decrypts each new key against every stop | **Buildable, not off the shelf.** McFly measured 9.8 s to encrypt and 14.8 s to decrypt with a 500-member committee; with a small committee and a single aggregated key it is far cheaper. Hard part: time binding. A key for "below 1990" published last week would open a new stop at once, so tags need epochs and the phone must pre-encrypt each stop to many future epochs (for example hourly for 30 days = 720 ciphertexts). Pyth and Chainlink don't sign bucket tags, so Ion would need its own oracle committee |
| Order-revealing encryption with oracle-signed prices | Comparison tokens usable only on signed prices | Papers only; without the signature gate, ORE lets the holder sweep prices and find the stop exactly |
| Threshold decryption triggered by an oracle | Nillion and Shutter style committees | Live (Nillion), but the committee sees the condition |
| Precomputed price-bucket tokens | Same as the witness encryption row with bucket tags; the leak is the bucket width | Papers or custom only |
| FHE comparison | Evaluate `price <= stop` homomorphically, threshold-decrypt one bit | Live stacks exist; per-update transactions and async decrypt keep it at seconds |

## Supporting facts used above

- Hyperliquid end-to-end order latency: median 0.2 s, p99 0.9 s for a co-located client ([HyperCore overview](https://hyperliquid.gitbook.io/hyperliquid-docs/hypercore/overview), read 2026-12-12).
- From Karim's Mac in SF to the Hyperliquid testnet info API over keep-alive: time-to-first-byte median 123 ms, total median 233 ms (`spikes/g0/hyperliquid/latency.out.txt`, 2026-12-13). Run the watcher next to Hyperliquid, not in SF.
- TEE.fail ([BleepingComputer](https://www.bleepingcomputer.com/news/security/teefail-attack-breaks-confidential-computing-on-intel-amd-nvidia-cpus/), October 2025): a DDR5 memory interposer (about $1,000, physical access plus root) extracted Intel's attestation keys and forged TDX quotes that pass DCAP at "UpToDate". Whether AWS Nitro is exposed in the same way was not found: **unconfirmed**.
- Nitro vsock proxy latency and enclave instance cost: not measured or sourced here, so measure them in the build.

## Strongest counter-evidence to the recommendation

1. **The TEE trust is real, not theoretical.** TEE.fail forged TDX attestations and pulled keys out of BuilderNet enclaves. Arcium's own Purplepaper and MXE docs argue against hardware trust for exactly this reason, and Blackthorn was built to keep CPU TEEs out of the trust chain. A stop book is a juicy target: a compromised watcher leaks every user's stop. If Ion's pitch is "nobody can learn your stop", the hybrid weakens it to "nobody can learn your stop unless they break the enclave or AWS helps them". The Arcium-only path keeps the strong claim at the price of seconds of latency.
2. **The latency gap may matter less than it looks.** Hunting targets visible levels. A hidden stop that fires 2 to 5 s late can't be hunted, it can only slip, and the public disaster stop already caps the tail. unhuntable fires with a 2-minute check and still calls it protection. If G0 shows `check` landing in about 2 s once it uses Pyth pull, the extra enclave may not be worth its trust cost for most users.
3. **Committee designs are moving toward hiding the condition.** Nillion's roadmap names a phase ("Neon") where monitoring nodes can't see triggers. If that ships with sub-second firing, a third-party committee could beat an Ion-run enclave on trust. No date or design for it is public, so it can't be planned around today.
4. **Operational load for one developer.** Reproducible enclave builds, published measurements, attestation checks in the iOS app, key registration and failover all have to be right. A mistake there quietly removes the privacy guarantee, while the Arcium path fails loudly (slow) instead of silently (leaky).
