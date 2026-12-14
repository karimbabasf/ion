# G6c deploy notes: decisions and dead ends

Worktree `../ion-g6-deploy`, branch `g6-deploy` off `origin/g6-mainnet-chain` (4184cc7). Mainnet is
read-only in this gate: reads and `simulateTransaction` with `sigVerify: false` only.

## Arcium mainnet (2026-12-14 01:30Z)

- Mainnet Arcium program `Arcj82pX...` and staking program `ArcStnN9...` are byte-identical to devnet's
  (ELF sha256 with trailing zero padding trimmed: Arcium `55ae7aed...`, 1,675,217 bytes; staking
  `b1ad32a9...`, 806,249 bytes). Devnet is where G0, G2 and G3 ran the 0.16.0 crates end to end, so
  the 0.16.0 account layouts and instruction set match mainnet exactly. Every mainnet cluster account
  also decodes with the 0.16.0 IDL. Mainnet deploy slot 462,822,557, authority `DH2CyMFY...`.
- Cluster pick: **10000**. Arcium clock epoch 657. Cluster 10000: last_updated_epoch 657 (current),
  3/3 nodes active, callback authorities signed 193 s before the read, 24 mempool transactions in the
  last hour, Large mempool, 40 MXEs, CU price 1 micro-lamport. The provisional 2026 is idle: nodes
  last signed a callback 34.5 days ago, mempool last touched 22 days ago, last_updated_epoch 584.
  20000, 202601, 999 and 2027000: no activity for 85 days to a year, 0 MXEs each.
- Callback authorities on 10000 show about 2 failed transactions in 3: the 3 nodes race to submit
  each callback and the losers fail. Not a health problem.
- init_mxe: `init_mxe_part1/part2` take no cluster-authority signer; part 2 must be followed in the
  same transaction by the staking program's `init_mxe_recovery_stake_state` (instruction
  introspection), so the fork must clone the staking program too.

## SBPF (2026-12-14 01:20Z)

- Mainnet runs Agave 4.5.0 (devnet 4.5.0-rc.1). `solana feature status` (4.4.2 CLI) on mainnet:
  SIMD-0500 `B8JJXCy5...` "Disable deployment of SBPF v0, v1 and v2" active since slot 479,952,000
  (devnet 528,768,000); SBPF v3 `5cC3foj7...` active since 428,976,000; v1 `JE86WkYv...` and v2
  `F6UVKh1u...` active; SIMD-0161 (disable v0 execution) inactive. Decision: mainnet accepts SBPF v3
  deploys only, the same patched build as devnet (Agave 4.4.2 `cargo-build-sbf`, default arch v3,
  `patches/solana-nostd-sha256`).
- SIMD-0433 `EhisBfVt...` active on mainnet since 480,384,000: `Upgrade` resizes ProgramData to the
  new ELF length both ways (grow funded from the buffer, shrink refunds the spill account). So the
  first deploy needs no headroom: `--max-len` = .so size, and an upgrade costs a temporary buffer
  only. SIMD-0431 `YbbRLkve...` active: `ExtendProgram` minimum 10,240 bytes.
