# G0 notes: decisions and dead ends

Running log for the G0 spike. Newest entries at the bottom of each section.

## Setup (2026-12-12)

- Branch `g0-spike`, fast-forwarded onto main at b6e5748 (status.json landed there after the branch was cut).
- Solana CLI 3.1.10 (Agave) from the Anza installer script, downloaded to a file and read first. The installer added the PATH line to ~/.profile and ~/.zprofile.
- Devnet keypair: ~/.config/solana/ion-g0.json (outside the repo), pubkey `8dAAF5wbWfFhVix67BtpyfXgM2Hj9bAZe6tn5Hbhf1Jf`. CLI config points at devnet with this keypair.
- Anchor 1.0.2 through avm (the version Arcium's install page pins). The GitHub release ships a prebuilt aarch64-apple-darwin binary, so avm downloads instead of compiling.
- Arcium installer script read before running: it checks rust, solana, yarn, anchor, docker plus compose, downloads arcup into ~/.cargo/bin, then runs `arcup install`. Nothing else.
- Research split: two background agents took Q4 plus Q5 (CCTP, Hyperliquid) and Q6 plus Q7 (Pyth, Blackthorn). The lead kept the Arcium measurements and Q3 (mainnet MXE access).

## Dead end: devnet SOL from the CLI

- `solana airdrop` fails for 5, 2 and 1 SOL. The raw RPC call shows why, and it is not rate limiting:
  `requestAirdrop` returns `{"code": 410, "message": "The RPC faucet is closed on this cluster. Request test SOL at https://faucet.solana.com"}`.
  Retrying with backoff cannot fix a closed faucet.
- Same answer from devnet.rpcpool.com. Ankr, dRPC and Helius devnet endpoints need an API key or a paid plan.
- Proof-of-work faucet (crate devnet-pow 0.1.4, program `PoWSNH2hEZogtCg1Zgm51FnkmJperzYDgPK4fvs8taL`): source read, 24 faucet specs found on devnet, every source account holds 0 SOL except one paying 100 lamports per claim. Dead. It would also need SOL up front for the claim fee and receipt rent.
- faucet.solana.com is a web form; the vault records that it bars agents.
- Call: asked the coordinator for Karim to send about 10 devnet SOL by hand. Meanwhile measure on Arcium localnet (Docker) and read real devnet computations from chain history. Run the devnet spike the moment SOL lands; a background loop polls the balance every 2 minutes.

## Toolchain result (2026-12-12)

- Docker Desktop was running but its VM was dead (backend log: `dialing 192.168.65.7:2376: no route to host`, every API call 500). `arcup install` refuses without a live daemon because it pulls the Arx node image. Fixed with `docker desktop restart`; engine 29.5.3 answered within 5 s.
- `arcup install` then installed CLI 0.16.0, arx-node v0.16.0, trusted-dealer v0.16.0 (first try timed out reaching bin.arcium.com, the retry passed).
- Karim funded the devnet wallet: 10 SOL, verified with `solana balance` (2 transactions in history).
- `arcium init` names the project oddly (`g0_spike` became `g_0_spike`) and creates a nested `.git`; removed both, re-created as `ion_spike` without the nested repo.
- Hello World (template `add_together`) compiled: `build/add_together.arcis` is 100.2 KB for a two-number add, `weight` 309,437,174 in `add_together.weight`. Most of that is the X25519 key derivation and Rescue cipher, not the add. On-chain storage at 6,960 lamports per byte would be about 0.70 SOL of rent (refundable when the comp def is closed).

## Design of the spike circuit (decided)

- `check_N(price: u64, book: Enc<Shared, [Trigger; N]>) -> [u64; W]` revealed bitmask, W = ceil(N/64). Trigger = { price: u64, side: u8 }; side 0 fires when price <= level, side 1 when price >= level.
- Why Shared and one key for the book: an `Enc<Mxe, [Trigger; N]>` can only be produced by a computation whose output is 64N bytes, which hits the 1,232-byte callback limit above N of about 15. Shared adds one X25519 derivation per check, a fixed cost, so the spike over-states the real `check` cost slightly (conservative for the kill line). The add_together baseline measures that fixed overhead.
- The book ciphertexts live in a program account written by plain instructions; `check` passes them by reference with `ArgBuilder::account(book, offset, len)`, the pattern the official voting and sealed-bid examples use. One account reference regardless of N.
- Finding for G2: storing all triggers as one `Enc<Mxe>` array fails once an update has to re-emit more than about 15 triggers. Store each trigger as its own `Enc<Mxe, Trigger>` slot (80 bytes with nonce) instead.

## Next

Build check_1, check_8, check_32, check_64, check_128 and bigger until compile or upload fails; read circuit sizes; deploy one program to devnet (cluster offset 456); run 5 timed runs each with balance deltas; read cluster CU price and comp def CU amounts on chain (devnet and mainnet cluster 2026).

## Circuit sizes and hosting (2026-12-12)

- Compiled sizes: check_1 112 KB, check_8 370 KB, check_32 1.21 MB, check_64 2.35 MB, check_128 4.61 MB, check_256 9.13 MB, check_512 18.2 MB. About 36 KB per trigger. check_mxe_32 is the same size as check_32, so the X25519 step is small in bytes; it is 166M of weight (781M Shared vs 615M Mxe at N=32).
- On-chain circuit storage costs 6,960 lamports per byte (check_32 alone 8.4 SOL), so every comp def uses Arcium's off-chain source instead. Coordinator relayed Karim's call: public repo karimbabasf/ion-circuits, .arcis files as release assets plus a README (name, N, SHA-256), kept after G0 because production needs off-chain hosting too.
- Release asset URLs answer 302 to release-assets.githubusercontent.com; the downloaded bytes hash to the same SHA-256 that `circuit_hash!` embeds (checked for all 7 files).
- Design consequence for G2 (coordinator): the circuit grows about 36 KB and 15.4M weight per trigger, so production `check` must run fixed-size batches over several computations, not one giant circuit.

## Deploy (2026-12-13 UTC)

- Program with 7 circuits (check_1, 8, 32, 128, 512, probe_out_96, probe_out_128) is 775,024 bytes, about 5.4 SOL of rent. add_together is compiled but not deployed (check_1 has the same weight within 1%).
- First `arcium deploy -u d` failed after 320 s: `Data writes to account failed: Custom error: Max retries exceeded`. The public devnet RPC answered `429 Too many requests from your IP`. The orphan buffer held 1.996 SOL; closed it with `solana program close`, balance back to 9.99989 SOL.
- Alternatives probed: devnet.rpcpool.com shares the same limit; Tatum's free gateway blocks getBalance ("paid plans only"); OnFinality's public endpoint works but 429s after one fast request.
- Retry: `solana program write-buffer` with a buffer keypair kept in the scratchpad so a failed attempt resumes, then `solana program deploy --buffer`, then `arcium deploy --skip-deploy` for the MXE init.
- SOL price for the kill line: 57.69 USD (CoinGecko simple price, 2026-12-13T03:43Z; Coinbase spot 57.665). Kill line per check = 50 / 43,200 = 0.001157 USD = about 20,060 lamports.

## Big finding: devnet only accepts SBPF v3 deployments, Arcium 0.16 cannot build v3 unpatched

- Devnet runs Agave 4.5.0 (`solana cluster-version -u d`). Feature `B8JJXCy5amZyWG9r7EnUYLwzXSXTxG7GZ1qZ1qggo83g` "SIMD-0500: Disable deployment of SBPF v0, v1 and v2" is active since epoch 1224 (slot 528,768,000). SBPF v3 is on under the re-keyed feature `5cC3foj77CWun58pC51ebHFUWavHWKarWyR5UUik7dnC` (epoch 1069). The 3.1.10 CLI only knows the old v3 key (BUwGLe..., inactive), so it lists v3 as off and cannot parse a v3 ELF at all.
- Arcium's pinned toolchain (Solana CLI 3.1.10, Anchor 1.0.2 calling `build-sbf --tools-version v1.52`) emits SBPF v0. v0, v1 and v2 builds all fail on chain: `Detected sbpf_version required by the executable which are not enabled`.
- v3 builds fail too: platform-tools v1.57 (Agave 4.4.2 default) stops at link time with `rust-lld: error: undefined symbol: sol_sha256`; v1.58 links but the 4.4.2 verifier rejects it (`Invalid function at instruction 39475`). Root cause: arcium-anchor 0.16.0 and arcium-client 0.16.0 pull solana-alt-bn128-bls 0.1.0, which pulls solana-nostd-sha256 0.1.3, which declares `sol_sha256` as a dynamic `extern "C"` symbol. SBPF v3 only has static syscalls.
- Workaround used for the spike: a local `[patch.crates-io]` copy of solana-nostd-sha256 that declares the syscall with `solana_define_syscall::define_syscall!` (2.3.0, which has the static-syscalls branch). Build with Agave 4.4.2's `cargo-build-sbf` (default arch v3, platform-tools v1.57), deploy with the 4.4.2 `solana` CLI (downloaded to the scratchpad, the active 3.1.10 install untouched).
- Result: program `EFuet5qSmYeuJbxhxmC4eeurGwRVeT3wMR1QkSCaat1j` deployed in slot 532,494,283, 631,040 bytes, programdata rent 1.625 SOL. Devnet rent is 2,575 lamports per byte (not 6,960), so earlier on-chain storage estimates in these notes are 2.7x too high for devnet.
- Cost of the detour: 4 failed buffers, all closed and refunded; net about 0.02 SOL in fees.
- For G2: until Arcium ships v3-ready crates, every Ion program build needs this patch and the 4.x toolchain. Mainnet will hit the same wall once SIMD-0500 activates there.

## MXE init (2026-12-13T03:55Z)

- `arcium deploy --skip-deploy --cluster-offset 456 --recovery-set-size 4 --keypair-path ~/.config/solana/ion-g0.json -u d`: EXIT 0 in 20.5 s, txs `2q33BQXU...` and `4bnjcVGS...`. Wallet 8.355589225 -> 8.306345375 SOL, so MXE init cost 0.049244 SOL.

## Facts gathered so far (for docs/g0-findings.md)

- Q4 mainnet clusters, read-only `arcium list-clusters -u m`: offset 10000 (3/3 nodes, 40 MXEs), 2026 (3/3, 53 MXEs, the docs' mainnet offset), 202601 (2/2, 0), 999 (2/2, 0), 2027000 (2/2, 0), 20000 (3/3, 0); 3 more skipped (no nodes or an inactive node).
- Q4 gating: Arcium IDL `init_mxe_part1` and `init_mxe_part2` take one signer (checked against the MXE program's `program_data`, so the upgrade authority) and no cluster-authority signature or allowlist account. docs/deployment.md describes mainnet as the same flow with `--cluster-offset 2026` and real SOL. Verdict: open to anyone (docs + IDL + 93 live MXEs on two clusters), not proven by a mainnet deploy (no mainnet transactions allowed).
- Circuit weights (compiler `build/*.weight`, embedded at compile time as the comp def CU amount by arcium-macros utils.rs): check_1 311,233,138; check_8 424,366,718; check_32 781,049,654; check_64 1,275,208,126; check_128 2,263,443,662; check_256 4,221,332,998; check_512 8,137,111,670; check_mxe_32 614,900,016; add_together 309,437,174; probe_out_96 49,664; probe_out_128 66,048. Linear fit: about 295M + 15.4M x N (Shared).
- Research agents' drafts (spot-checked against their raw outputs): spikes/g0/research/g0-cctp-hyperliquid.md and spikes/g0/research/g0-pyth-blackthorn.md. One fix: the CCTP draft says "No Solana CLI on this Mac"; that is stale, the blocker is devnet USDC. Injection seen: Circle's llms.txt and .md pages carry an "Agent Instructions" block telling AIs to install plugins; ignored.

## HANDOFF (2026-12-13T03:57Z, previous agent retired at 401k context)

State: branch `g0-spike` (based on main b6e5748). Program and MXE live on devnet. Comp defs, books and runs NOT done yet. Harness `spikes/g0/arcium/ion_spike/scripts/measure.mjs` is written but never run: expect small fixes on first use (event names `checkEvent`/`probeEvent`, the `book` account in accountsPartial, BN args).

Coordinator instructions still open:
1. Flip G0 to "done" in `status.json` inside the PR (a menu bar item reads it from main).
2. Measure N=32 and N=128 off-chain for latency; skip check_512 unless cheap.
3. Findings must state: the circuit grows about 36 KB (15.4M weight) per trigger, so production `check` runs fixed-size batches over several computations.
4. Two cost models in docs/g0-findings.md: (a) 2 s timer = worst case, 43,200 checks/day; (b) Karim's plan: `check` runs when any coin moves >= 0.1% since the last check, circuit takes high and low since then, all coins in one computation. Use `spikes/g0/moves/count-moves.mjs` (HL mainnet 1m candles, 7 days; prints per-coin and ALL4 counts). Cost/day = checks/day x measured fee per check. The high/low variant still does one comparison per trigger, so the measured check_N fee applies.

Exact next steps:
1. `cd spikes/g0/arcium/ion_spike` (PATH needs ~/.cargo/bin and ~/.local/share/solana/install/active_release/bin). Check keygen: `arcium mxe-info EFuet5qSmYeuJbxhxmC4eeurGwRVeT3wMR1QkSCaat1j -u d`.
2. `node scripts/measure.mjs init` then `node scripts/measure.mjs books`.
3. `node scripts/measure.mjs run check_1 5`, then check_8, check_32, check_128 (5 each); probe_out_96 and probe_out_128 (2 each, to find the callback size limit and its error); check_512 once if cheap. The first check_32/128 run includes the Arx nodes fetching the circuit from the 302 GitHub release URL: if every run fails there, test whether nodes follow redirects.
4. `node scripts/measure.mjs chain` (devnet cluster 456 and mainnet cluster 2026 `cuPrice`, comp def CU amounts) and confirm the comp def CU amount equals the `.weight` value.
5. `node ../../moves/count-moves.mjs 7 0.001 > ../../moves/moves-output-<date>.txt`.
6. Refetch SOL/USD (CoinGecko simple price). Kill line per check = 50 / 43,200 USD.
7. Write docs/g0-findings.md (kill-line verdict on top, one table per build-plan question Q1..Q8: Question | Answer | Evidence | Verdict) and spikes/g0/README.md (how to rerun, including the SBPF v3 patch and the Agave 4.4.2 CLI).
8. Commit, push, PR to main, harsh self-review posted with `gh pr review --comment`, fix, `gh pr merge --squash --delete-branch`.

Tools and paths:
- Agave 4.4.2 CLI (build and deploy for SBPF v3): /private/tmp/claude-501/-Users-karimbaba/45480430-2fb0-4b19-8783-a591c133df44/scratchpad/agave-4.4.2/solana-release/bin (download again from https://release.anza.xyz/v4.4.2/solana-release-aarch64-apple-darwin.tar.bz2 if the scratchpad is gone). Build: `PATH="<that bin>:$HOME/.cargo/bin:$PATH" cargo-build-sbf --manifest-path programs/ion_spike/Cargo.toml --sbf-out-dir target/deploy`. Circuits: `arcium build --skip-program`. Do not run plain `arcium build` before a deploy: it rebuilds the program as SBPF v0.
- Program regeneration: `python3 gen_program.py > programs/ion_spike/src/lib.rs`.
- Circuit hosting: public repo karimbabasf/ion-circuits, release `g0`, README lists SHA-256 per file. Keep it (coordinator: production needs it).
- RPC: public devnet 429s under bursts ("Too many requests from your IP"); wait a minute and retry. https://solana-devnet.api.onfinality.io/public works at low rate.
- Docker Desktop was running with a dead VM before G0; `docker desktop restart` fixed it. No containers were started by G0 (arcup only pulled images). Leave it running.

## G0 finish (second agent, 2026-12-13 from 04:00Z)

- Merged origin/main twice into g0-spike: 5db25f2 (research) and 02a8e89 (plan v2: enclave watcher, `seal_to_watcher`, `reseal_all`, backstop check). New rule (build-plan.md line 17): if Arcium alone fires within about 2 s end to end with a fresh price, the watcher moves after the MVP.
- `measure.mjs chain`: cu_price is 1 micro-lamport per CU on devnet cluster 456 and mainnet cluster 2026 (BN fields were printed as hex before; the harness now prints decimals).
- Comp def init: check_1, 8, 32, 128 and both probes OK. Cost 0.90 to 1.56M lamports each, of which 0.80 to 1.46M is rent for a 183 to 440 byte account (devnet rent 2,575 lamports per byte incl. the 128-byte header). The first init run's output was lost; `init` now backfills cost from chain history.
- check_512 comp def init FAILS inside the Arcium program: `Error: memory allocation failed, out of memory` after 36,122 CU (MXE ix 62,846 CU of 200k). `requestHeapFrame` 64 KB and 256 KB do not help (same OOM; scripts/heap-probe.mjs, simulation only). The comp def stores about 1 byte per parameter (440 B for N=128), so the limit is the Arcium program's 32 KB heap while it builds the parameter list. Max N per check is between 128 (works) and 512 (fails). Not bisected (needs a redeploy per probe).
- Books: check_1 64 B, check_8 512 B, check_32 2 KB, check_128 8 KB; setup 0.51M, 1.66M, 5.63M, 21.48M lamports (almost all rent).
- First check_1 run: ok, queue processed 336 ms, confirmed 725 ms, callback processed 3,324 ms, confirmed 3,730 ms, 12 slots. Payer paid 1,956,861 lamports = 5,000 tx fee + 10,311 to G2sRW... (Arcium fee? 311 = CU fee, 10,000 unexplained) + 352,775 sign PDA rent (one-time) + 1,588,775 left as rent in the computation account (still there after the callback; Arcium has `claim_computation_rent(comp_offset, cluster_offset)`). Callback tx fee 5,001 paid by node 2fYMT...; the second node's callback attempt failed with Custom 6204 in the same slot.
- Cost model consequence: per-check cost hinges on reclaiming the computation account rent. Without a claim: about 1.6M lamports per check. With claims folded into later queue txs: about 15,311 lamports (5,000 fee + 10,311 Arcium). TODO: test claim_computation_rent and record refund and fee.
- Harness rewritten: per-circuit init errors, books only for initialised comp defs, websocket timing at processed and confirmed, full lamport flows, `pyth` mode (Hermes fetch, full Wormhole-verified post, then check), `summary`. Pyth SDK @pythnetwork/pyth-solana-receiver 0.17.0 installed with --ignore-engines (declares node ^24; we run 26) and loaded through its CJS build (ESM build imports jito-ts by an extensionless path).
- Coordinator additions (after the check runs): seal_probe proof on devnet (circuits seal_1/8/12/16 written, generator `seal` kind added, not built yet) and a third cost model (check on a 0.1% move or after 60 s, whichever first).

Next: wait for the background runs (check_1 x4, check_8/32/128 x5, probes x2), then `arcium build --skip-program`, `anchor idl build -p ion_spike -o target/idl/ion_spike.json`, Agave 4.4.2 cargo-build-sbf, upload seal_*.arcis to ion-circuits release g0, extend plus upgrade the program, init seal comp defs, run seal probes with a watcher keypair, then pyth runs, claim test, moves (with the 60 s backstop model), findings.

## G0 close (2026-12-13 ~04:45Z)

- Scope cut by Karim at ~04:13Z (45 minutes): check_1 and check_32, the sealing proof, three cost models. check_8 and check_128 and the probes had already run, so their data stays in; the Pyth fresh-price run and mainnet comp def reads are follow-ups.
- Runs: check_1 5/5 (event median 3,419 ms), check_8 5/5 (3,516), check_32 5/5 (3,770), check_128 4/5 (4,558; run 5 callback landed, client missed the event). Arcium fee = 10,000 + weight x 1 micro-lamport. Computation rent 1,588,775 per check stays until `claim_computation_rent`.
- Probes: probe_out_96 and probe_out_128 fail; nodes retry the callback about 22 s with Custom 6000 then stop. Callback tx overhead about 573 B (message plus one 65-byte signature), output budget about 659 B, so at most 9 sealed triggers per computation (review fix: the recorded bytes were message only).
- Seal: program upgraded with seal_1/8/16 (695,552 bytes, upgrade tx GZetrbnN..., 0.17 SOL net), circuits added to the ion-circuits g0 release (commit 2c943d6). seal_1 3/3 and seal_8 2/2 decrypt to the original triggers; seal_16 fails like the probes.
- Claims: 30 computation accounts reclaimed in 4 txs (results/claims.jsonl).
- Moves: count-moves.mjs only ever got 3.49 days (Hyperliquid serves the latest 5,000 one-minute candles) and divided by 7; fixed to page in 4,000-minute windows and divide by the real span. Added the 60 s backstop count.
- Wallet event: 3.000 SOL left the G0 wallet at 04:16:36Z to 5mx3rhWx6hm5dgCFcKiykAt3ErtvkpKkJkDUCGNPJWNL (tx 26zxc4SX...), not sent by G0; reported to the coordinator. Balance after G0 work: about 5.1 SOL.
- Findings: docs/g0-findings.md. Docker: G0 started no containers (localnet not used).
