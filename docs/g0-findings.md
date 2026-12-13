# G0 findings

Date: 2026-12-13 UTC. Devnet program `EFuet5qSmYeuJbxhxmC4eeurGwRVeT3wMR1QkSCaat1j`, MXE on Arcium cluster 456 (2 Arx nodes). Raw data, one JSON line per run with every transaction signature: `spikes/g0/arcium/ion_spike/results/` (`check_*.jsonl`, `seal_*.jsonl`, `probe_out_*.jsonl`, `claims.jsonl`, `init.json`, `books.json`, `chain.json`, `summary.json`). Harness: `spikes/g0/arcium/ion_spike/scripts/measure.mjs`. Decisions and dead ends: `spikes/g0/NOTES.md`.

Every USD figure uses SOL = 57.69 USD (CoinGecko simple price, 2026-12-13T04:15:19Z; Coinbase spot 57.68).

## Verdicts

**Latency: Arcium alone misses the 2 s rule, so the enclave watcher stays in G2.** From sending the queue transaction to seeing the callback event at confirmed commitment: check_1 median 3.42 s (3.33 to 3.73 s, 5 runs), check_32 median 3.77 s (3.22 to 4.40 s, 5 runs). That is with the price passed in as an argument, before any oracle post. A fresh price adds at least one confirmed transaction ahead of the queue (our queue transaction confirms in 0.73 to 1.05 s) plus a Hermes fetch, so Arcium with a fresh price lands at about 4.5 to 5 s (estimate; the Pyth run itself was cut for time and can only add time). Per `docs/build-plan.md` line 17, G2 keeps the watcher and Arcium `check` is the backstop.

**Kill line: passes, but only if the relayer reclaims computation rent.** Every queued computation leaves 1,588,775 lamports (check) or 1,696,925 (seal) in its computation account. Arcium's `claim_computation_rent` gives it back (30 accounts reclaimed in 4 transactions). With batched claims a check_32 costs 16,406 lamports: one check every 2 s is 40.89 USD per day, under the 50 USD line. Without claims the same check costs 1,604,556 lamports and even the move model costs 85 to 120 USD per day.

**Sealing works on devnet.** `seal_1` and `seal_8` re-encrypted stored triggers to a fresh watcher X25519 key, and the local watcher decrypted them to the original values in 5 of 5 runs. 3.47 s median per seal, 16,039 lamports net. One computation returns at most 9 sealed triggers (callback transaction limit), so `reseal_all` needs ceil(stops / 9) computations.

## Cost models (kill line 50 USD per day)

Net per check: 16,406 lamports (check_32: 5,000 Solana fee + 10,781 Arcium fee + 625, its share of one claim transaction for 8 computations). Without claims: 1,604,556 lamports.

| Model | Checks per day | SOL per day | USD per day | USD per day, rent never claimed | Verdict |
|---|---|---|---|---|---|
| (a) Worst case, one check every 2 s | 43,200 | 0.709 | 40.89 | 3,999 | Passes with claims (82% of the line) |
| (b) 0.1% move, BTC, ETH, SOL, HYPE in one computation | 921 to 1,298 | 0.015 to 0.021 | 0.87 to 1.23 | 85 to 120 | Passes with claims |
| (c) Backstop: 0.1% move or 60 s, whichever comes first | 1,440 to 1,817 | 0.024 to 0.030 | 1.36 to 1.72 | 133 to 168 | Passes with claims |

Move counts: Hyperliquid mainnet 1-minute candles (high and low), window 2026-12-09T16:20Z to 2026-12-13T04:14Z. That is 3.49 days, not 7: Hyperliquid serves only the latest 5,000 one-minute candles, so rates are per day of real data. Per coin, moves per day (anchor to steps): BTC 517 to 700, ETH 464 to 619, SOL 514 to 676, HYPE 720 to 965. "Anchor" counts at most one move per minute (lower bound); "steps" counts floor(excursion / 0.1%) per minute (upper side). Model (c) gives a quiet minute one timer check and a busy minute its move checks. Evidence: `node spikes/g0/moves/count-moves.mjs 7 0.001`, output in `spikes/g0/moves/moves-output-2026-12-13.txt`. Priority fees are not included: devnet needed none. Solana charges them on the requested CU limit, so with a limit set near the measured 109k to 125k CU of the queue transaction, 10,000 micro-lamports per CU adds about 1,100 to 1,300 lamports per check (7 to 8%).

## Q1: Arcium fee per computation (devnet)

| Question | Answer | Evidence | Verdict |
|---|---|---|---|
| Solana fee per check | 5,000 lamports: one signature, no priority fee. The queue transaction uses 109k to 125k CU | `queue_tx.fee` and `queue_tx.cu` in `results/check_*.jsonl`, e.g. check_32 queue `5gcwAZHjCp3CcSif...` | Measured |
| Arcium fee | 10,000 lamports flat plus circuit weight times the cluster CU price, paid into the fee pool `G2sRWJvi...` inside the queue transaction: check_1 10,311, check_8 10,424, check_32 10,781, check_128 12,263, seal_1 10,414, seal_8 10,578. CU price is 1 micro-lamport per CU on devnet cluster 456 and mainnet cluster 2026. The callback transaction fee (5,000) is paid by the Arx node, not by Ion | `queue_tx.flows`; `node scripts/measure.mjs chain` printed `cu_price 1` for both clusters (`results/chain.json`) | Measured. Batching is almost free: 128 triggers cost 1,952 lamports more than 1 |
| Computation account rent | 1,588,775 lamports per check and 1,696,925 per seal stay in the computation account after the callback. `claim_computation_rent` returns them minus the claim fee: 8 claims per transaction, 5,000 lamports, about 5.9k CU per claim | `results/claims.jsonl`, e.g. `4rkjADKHAe9b96Vz...`: 8 claims, rent 12,710,200, payer +12,705,200 | Measured. G2's relayer must batch claims |
| Net SOL per check | check_1 15,936, check_32 16,406, seal_1 16,039 lamports (about 0.00095 USD) | Sum of the rows above | Under the per-check budget of 20,060 lamports (50 USD / 43,200 / 57.69) |
| One-time costs | Sign PDA 352,775 lamports (first queue only); comp def init 0.90M to 1.56M lamports each, about 90% rent (devnet rent 2,575 lamports per byte); program upgrade to add the seal circuits 0.17 SOL net (64,512-byte extend plus 690 write fees, buffer refunded) | `results/init.json`; upgrade tx `GZetrbnNUQzajE1G...` | Measured |

## Q2: Arcium latency from queue to callback

| Question | Answer | Evidence | Verdict |
|---|---|---|---|
| End to end, queue send to callback event (confirmed) | check_1 median 3,419 ms (3,333 to 3,725, n=5); check_8 3,516 (3,303 to 3,868, n=5); check_32 3,770 (3,224 to 4,404, n=5); check_128 4,558 (4,036 to 7,060, 4 of 5 ok) | `phases_ms.event_confirmed`; `results/summary.json` | Fails the 2 s rule with a stale price |
| Phase 1: queue transaction | Processed at 336 to 533 ms, confirmed at 725 to 933 ms (check_1); confirmed at 750 to 1,050 ms (check_32) | Websocket account notifications, `phases_ms.queue_processed` and `queue_confirmed` | One Solana confirmation is the floor |
| Phase 2: queue wait, MPC and callback submission | Median 2,546 ms between the queue and callback processed notifications (check_1), 2,975 ms (check_32), 11 to 12 slots. Arcium writes nothing on chain between queue and callback, so queue wait and MPC cannot be split. Across N the size-dependent part is about 8 to 14 ms per trigger; about 2.5 s is fixed | `phases_ms`, `slot_delta` | The fixed 2.5 s is out of Ion's reach from the client side |
| Phase 3: callback confirmation | Median 379 ms from processed to confirmed (check_1) | `phases_ms.callback_processed` vs `callback_confirmed` | Firing on processed saves about 0.4 s and adds rollback risk |
| With a fresh price (Pyth pull in the same flow) | Not run, cut for time. `measure.mjs pyth <circuit> <k>` is written (Hermes fetch, full Wormhole-verified post, then check) but untested. Estimate: 4.5 s or more | Not run | Follow-up. Cannot change the verdict |
| Devnet push feed staleness | BTC, ETH, SOL push accounts update every 30 to 37 s; HYPE core not updated since 2026-12-05 | `spikes/g0/pyth/poll-output-2026-12-12.txt` | A check reading push accounts is up to 37 s stale |

## Q3: How many encrypted triggers one `check` can compare

| Question | Answer | Evidence | Verdict |
|---|---|---|---|
| Largest N that runs | 128 runs (4 of 5 ok; run 5's callback landed but the client missed the event). N=512 cannot start: its comp def init fails inside the Arcium program with `memory allocation failed, out of memory` at 36,122 CU, and `requestHeapFrame` of 64 KB or 256 KB gives the same error. The limit lies between 128 and 512 | `results/init.json`; `scripts/heap-probe.mjs` (simulation only) | Fixed batches of 32 to 128 per computation |
| Circuit growth | About 36 KB and 15.4M weight per trigger (check_1: 112 KB, 311M; check_512: 18.2 MB, 8.14G) | `build/*.weight`, `spikes/g0/NOTES.md` | Production `check` runs fixed-size batches over several computations |
| Output limit | The callback is one transaction with one signature: message plus 65 bytes, so check_1 580 B (8 B output), seal_1 685 B (112 B), seal_8 1,133 B (560 B) of the 1,232-byte limit. Overhead is about 573 bytes, leaving about 659 bytes for output. probe_out_96 (768 B) and probe_out_128 (1,024 B) fail: the nodes retry the callback for about 22 s (`Custom 6000`, the program's `AbortedComputation`) and then stop; no result arrives | `callback_tx.bytes` (message only) and `callback_tx.signatures` in `results/*.jsonl`; `results/probe_out_*.jsonl` (`comp_account_sigs`) | A fired-trigger bitmask fits; full orders do not |

## Sealing proof (`seal_to_watcher`, plan v2)

| Question | Answer | Evidence | Verdict |
|---|---|---|---|
| Does sealing to a watcher key work? | Yes, on devnet cluster 456. `seal_K(book: Enc<Shared, [Trigger; K]>, watcher: Shared) -> Enc<Shared, [Trigger; K]>` is `watcher.from_arcis(book.to_arcis())`. The local script plays the watcher: fresh X25519 keypair, public key and nonce in, output decrypted with its private key. seal_1 3 of 3 and seal_8 2 of 2 decrypted to the original triggers (100500, 0), (99500, 0), ... | `results/seal_*.jsonl` (`seal.decrypted` vs `seal.expected`); circuits in `spikes/g0/arcium/ion_spike/encrypted-ixs/src/lib.rs` | Works |
| Latency per seal | seal_1 median 3,468 ms (3,315 to 4,052); seal_8 3,847 and 3,965 ms | `phases_ms.event_confirmed` | Fine: one computation per placed stop, off the firing path |
| SOL per seal | 1,712,339 lamports gross; 16,039 net after the rent claim (5,000 fee + 10,414 Arcium + 625 claim share) | `queue_tx.flows`, `results/claims.jsonl` | About 0.00093 USD per stop |
| Output size per sealed trigger | 64 bytes (two ciphertexts) plus 48 bytes per computation (32-byte key, 16-byte nonce). seal_8's callback transaction is 1,133 of 1,232 bytes (1,068-byte message plus the signature); seal_16 fails like the probes | `callback_tx.bytes`, `callback_tx.signatures`; `results/seal_16.jsonl` | At most 9 triggers per reseal computation ((659 - 48) / 64; seal_9 not tested) |
| Input format | The spike seals from Enc<Shared> (its book format). Production stores Enc<Mxe> per slot, which drops one X25519 derivation (check_mxe_32 weighs 615M vs check_32 781M), so these costs are upper bounds | `spikes/g0/NOTES.md` | Conservative |

## Q4: Are mainnet MXE deploys open to anyone?

| Question | Answer | Evidence | Verdict |
|---|---|---|---|
| Can anyone deploy an MXE on mainnet? | Yes per docs and IDL: `init_mxe_part1` and `init_mxe_part2` need only the program's upgrade authority, no cluster-authority signature or allowlist. Mainnet clusters 10000 and 2026 hold 40 and 53 MXEs | `arcium list-clusters -u m` (read-only); Arcium IDL; `docs.arcium.com/developers/deployment.md` | From docs. Not proven by a deploy (no mainnet transactions allowed) |
| Same toolchain on mainnet? | Devnet only accepts SBPF v3 programs (SIMD-0500); Arcium 0.16 crates need a local `solana-nostd-sha256` patch and the Agave 4.4.2 build tools. Mainnet hits the same wall once SIMD-0500 activates there | `spikes/g0/NOTES.md`, "Big finding" | Change needed for G2 builds |

## Q5: Circle CCTP, Solana devnet to HyperCore testnet and back

| Question | Answer | Evidence | Verdict |
|---|---|---|---|
| Solana to HyperCore | Yes, not direct: CCTP V2 `depositForBurnWithHook` from Solana (domain 5) to HyperEVM (domain 19), with `mintRecipient` and `destinationCaller` both the `CctpForwarder` (a wrong value strands funds), hook data `cctp-forward` plus the HyperCore recipient | `spikes/g0/research/g0-cctp-hyperliquid.md` 4.1 | From docs |
| HyperCore to Solana | Yes, one Hyperliquid action `sendToEvmWithData` (USDC, `destinationChainId: 5`, base58 recipient ATA); anyone can relay | Same file, 4.2 | From docs |
| Fees | In: Fast 1 bp plus forward fee 0.225 / 0.236 / 0.247 USDC (low, med, high); Standard 0 bp plus the forward fee. Out: 0 bp | `spikes/g0/cctp/fees.out.txt` (measured 2026-12-13T03:11Z) | Measured |
| Real test transfer | Blocked: Circle's devnet USDC faucet is behind reCAPTCHA or needs a mainnet-upgraded API key; Hyperliquid's testnet faucet pays only addresses with a mainnet deposit | Same file, 4.4 | Unknown. Needs Karim's faucet access |

## Q6: Hyperliquid

| Question | Answer | Evidence | Verdict |
|---|---|---|---|
| Agent key permissions | Agents sign L1 actions (trade). Withdraw and send actions (`withdraw3`, `usdSend`, `spotSend`, `sendAsset`, `sendToEvmWithData`, ...) are user-signed EIP-712, so main key only | `spikes/g0/research/g0-cctp-hyperliquid.md` 5.1 | From docs. Fits the hot-wallet plan |
| Nonce rules | The 100 highest nonces are kept per signer; a new nonce must beat the smallest and be unused; window T - 2 days to T + 1 day; each agent has its own nonce set | Same file, 5.2 | From docs |
| Bridge2 permit deposits | `batchedDepositWithPermit(DepositWithPermit[])` exists on mainnet `0x2Df1c51E...` and Arbitrum Sepolia | `spikes/g0/hyperliquid/bridge2_selector.out.txt` | Measured (selector check) |
| Testnet faucet | 1,000 mock USDC per address, only for addresses that deposited on mainnet; frequency unknown | Hyperliquid docs, testnet-faucet page | From docs. Fund one eligible master and move from it |
| API latency | Mac in SF to testnet `/info`, keep-alive: median 233 ms total, 123 ms to first byte (20 requests) | `spikes/g0/hyperliquid/latency.out.txt` | Measured. Run the watcher in Tokyo, not SF |

## Q7: Pyth feeds on Solana devnet

| Question | Answer | Evidence | Verdict |
|---|---|---|---|
| Push feeds for BTC, ETH, SOL, HYPE | BTC, ETH, SOL exist under both push programs (134 bytes, `verif=Full`) and update every 30 to 37 s; HYPE core is stale since 2026-12-05, HYPE compat is missing. No devnet SLA is published | `spikes/g0/research/g0-pyth-blackthorn.md`; `spikes/g0/pyth/poll-output-2026-12-12.txt` | Measured. Use pull updates for fresh prices |
| Pull update cost | Pyth Core fee 0; a 134-byte `PriceUpdateV2` holds 674,650 lamports of devnet rent, refunded on close; plus Solana fees for the post transactions | Same research file | From docs plus a rent read. Post latency not measured (Pyth run cut) |

## Q8: Arcium Blackthorn

| Question | Answer | Evidence | Verdict |
|---|---|---|---|
| Access | Private alpha: apply in the portal, wait for approval email, then prepaid credits (from 5 USD) and an API key | `spikes/g0/research/g0-pyth-blackthorn.md` | From docs. Karim applies |
| Price | Sealed model 0.50 USD input, 0.05 cached input, 2.00 output per million tokens, prepaid, no monthly fee | `https://www.arcium.com/api/blackthorn/v1/models` | From docs |
| Model | Docs say `qwen3.8-27b-bllm`; the pricing API names "Qwen4-35B-A3B Abliterated". Which is live: unknown until `blackthorn status` runs with a key | Same research file | Unknown |

## Not run, follow-up

- check_512 timing (its comp def cannot be created) and a bisect of the largest N between 128 and 512.
- The fresh-price run (`node scripts/measure.mjs pyth check_32 3`, written, untested).
- Mainnet chain reads beyond the CU price (comp def CU amounts on mainnet, priority fee levels).
- seal_9 to confirm the 9-per-computation limit; parallel reseal throughput.
- A mainnet MXE deploy and a real CCTP transfer (blocked as above).

## Notes for G2

- The relayer must reclaim computation rent with `claim_computation_rent`, batched; it decides the kill line.
- Wallet event: 3.000 SOL left `~/.config/solana/ion-g0.json` at 2026-12-13T04:16:36Z to `5mx3rhWx6hm5dgCFcKiykAt3ErtvkpKkJkDUCGNPJWNL` (tx `26zxc4SXPsLZcdJ1...`), not sent by G0. It fell inside probe_out_128 run 2, so that run's `payer_total_lamports` is 3 SOL too high; its per-transaction numbers are right.
- Rerun: `cd spikes/g0/arcium/ion_spike`, then `node scripts/measure.mjs chain | init | books | run check_32 5 | run seal_1 3 | claim 8 | summary`. To change the program: edit `gen_program.py`, `python3 gen_program.py > programs/ion_spike/src/lib.rs`, `arcium build --skip-program` (circuits), `anchor idl build -p ion_spike -o target/idl/ion_spike.json`, build with Agave 4.4.2 `cargo-build-sbf` (SBPF v3), upload new `.arcis` files to the `g0` release of `karimbabasf/ion-circuits`, then `solana program deploy --buffer` with the 4.4.2 CLI. Never run plain `arcium build` before a deploy: it rebuilds the program as SBPF v0.
