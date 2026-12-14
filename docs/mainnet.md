# Ion on Solana mainnet (gate G6)

What is ready, what was proven without spending funds and how, what still needs money or a decision, the SOL budget, and the deploy runbook. Date of every measurement: 2026-12-13 UTC unless stated.

Status words: **merged** means the code is on `main`; **deployed** means it is on a chain. Nothing in this gate is deployed on mainnet, and no mainnet transaction was signed or sent.

## At a glance

| Item | State |
|---|---|
| One network setting (`ION_NETWORK` and `config/networks.json`) for both programs, both relayers, the enclave and the app | merged (#23) |
| Hidden-stops program: per-network ids (`--features mainnet`), Pyth price age rule | merged (#23) |
| Admin key off the relayer: operator-only relayer, admin in the Keychain, `relayer/scripts/admin.ts` | merged (#25) |
| Shield on the Circle CCTP route only, stand-in compiled out of the mainnet build, both legs run against real mainnet CCTP code on a fork | merged: stand-in compiled out of the mainnet build, operator role and on-chain fee bounds; both CCTP legs simulated against mainnet (`deploy/evidence/mainnet-simulations.json`); never run with real USDC |
| Deploy scripts, exact SOL budget, fork rehearsal of the whole deploy | merged: build, budget, deploy and read-only check scripts. The fork rehearsal was not finished and is not in the repo |
| Staging (devnet program with Hyperliquid mainnet ids) | deployed on devnet; the attested staging run is a follow-up |
| Mainnet deploy | needs SOL in the deployer and the decisions under "Yours" |

## One setting

`config/networks.json` holds three profiles, `devnet`, `staging` and `mainnet`; `config/networks.ts` loads one by `ION_NETWORK` (default devnet). Each profile carries the program ids and MXE keys, the Arcium cluster offset, a public Solana RPC host (no key; the enclave bakes it) and the Keychain service of the key-bearing RPC URL (relayers and scripts), the Hyperliquid network, API, chain name, signature chain id and per-coin asset ids, the Pyth feeds and Hermes endpoint, the CCTP addresses, the Shield route, sizes and batch interval, and the relayer ports. `checkRpcUrl` refuses an RPC whose host does not match the profile's cluster.

The programs take their id from a cargo feature: `--features mainnet`, `--features staging`, devnet by default. The Shield mainnet build also pins the mainnet USDC mint and HyperCore forwarder and leaves the stand-in out.

Mainnet ids (keypairs outside the repo, mode 600): hidden stops `ASBMKAvf1TUFLTGYreLryBrcr2irVg582y2hqNy2xGtn` (`~/.config/solana/ion-mainnet-program.json`), Shield `8e3gX4foSEe8nz3N3TCPU5h6dU2RqDZUyr9yhoPWpooc` (`~/.config/solana/ion-shield-mainnet-program.json`). MXE keys are filled in after the MXE init.

## Keys and roles on mainnet

| Key | Address | Lives | Does |
|---|---|---|---|
| Deployer | `2Z88uPx9AgoPMY1Rnbr3YnSsDUBou3ECKPcBZGQw2V2X` | `~/.config/solana/ion-mainnet-deployer.json` (Mac) | Pays the deploy; upgrade authority of both programs until the handover below; signs `initialize` and `init_pool` (both require the upgrade authority) |
| Admin | `6yk2vSpdTo3RBkZzD1aLzABMr97MdDqvmPY1xEZuUasZ` | Mac Keychain `ion-mainnet-admin`, never on a server | Hidden stops: `set_watcher`, `store_secret`, `reset_secret`, `set_roles`, comp defs. Shield: pool authority. Arcium MXE authority of both programs |
| Relayer operator | generated on the relayer host at deploy | host file, mode 600 | Queues every computation, seals, reseals, backstop checks, retires, pays fees |
| Shield operator | generated at deploy | relayer host | SHIELD_OPERATOR_ROLE |

Why the MXE authority goes to the admin: Arcium requires the MXE authority to sign every `init_computation_definition` (`InvalidAuthority` otherwise, seen on staging), and the same key can start Arcium key recovery of the MXE into a backup MXE, which would expose every stop and the trade-key seed. `relayer/scripts/setup.ts` hands it from the deployer to the admin with Arcium's `set_mxe_authority` right after the MXE init (staging tx `2oyPjir9...`).

How the admin works without being online: the relayer is operator only. A new enclave waits (backstop on) until the admin runs `ION_NETWORK=mainnet node relayer/scripts/admin.ts onboard` on the Mac through the API tunnel. The script asks the enclave for an attestation with its own fresh nonce, verifies it on the Mac (AWS root, PCRs pinned in `watcher/pcrs-mainnet.json`, key, age, and on first boot the seed binding in `user_data`), then signs `set_watcher` and `store_secret` and sends them to the RPC. The relayer attests the key again and seals the seed and every live stop. A fresh mainnet deployment therefore starts from a fresh seed stored only through the attested offer (security review blocker 4b).

## Pyth: pull updates stay

The brief asked whether sponsored push feeds on mainnet update often enough to drop the pull update and the trial Hermes key. They do not.

| Feed | Mainnet push account (shard 0) | 120 s poll | Devnet, same account |
|---|---|---|---|
| BTC | `4cSM2e6rvbGQUFiJbqytoVMi5GgghSMr8LwVrT9VPSPo` | 0 updates, price 12,928 s old | 7 updates, age p50 15 s |
| ETH | `42amVS4KgzR9rA28tkVYqVXjq9Qa8dcZQMbH5EYFX6XC` | 0 updates, 12,928 s old | 7 updates, age p50 16 s |
| SOL | `7UVimffxr9ow1uXYxsr4LHAcV58mLzhmwaeKvJ1pjLiE` | 4 updates, age p50 30 s, max 53 s | 7 updates |
| HYPE | `6usXZCEM4kf1KHGDTzgQLAWtDMNdzLjfAUYSwGKJm19Y` | 0 updates, 26.5 days old | 0 updates, 8 days old |

Decision: the backstop keeps posting Hermes pull updates (Wormhole-verified, fresh to the second). Hermes needs a key everywhere: `hermes.pyth.network` and `pyth.dourolabs.app/hermes` both answer 401 without one; with the trial key (`ion-pyth-api-key`) the latest update was 1 s old. The program now refuses any window price older than 300 s against the chain clock (`PriceTooOld`), which also keeps a stale push account out; the relayer never posts an extreme older than 240 s.

## Arcium

Arcium is live on mainnet with the same program bytes as devnet (0.16.0), so the devnet runs carry over. Ion uses cluster 10000: 3 of 3 nodes active, current epoch, 40 MXEs. The other listed clusters are idle. Detail and the init_mxe ordering rule: `deploy/NOTES.md`.

## Shield: Circle CCTP route

The mainnet Shield build has only `release_cctp`; `release_standin` and the mirror are compiled out (`#[cfg(not(feature = "mainnet"))]`). The operator releases a batch once its window closes with a fee between the on-chain floor and cap; anyone may release one window later at the cap. 100 USDC burns from Solana (domain 5) to HyperEVM (domain 19) with the HyperCore forwarder as recipient were simulated on mainnet with `sigVerify: false` and passed every check (destination, forwarder, hook data, amount, fast finality); quoted fee about 0.26 USDC.

## What the fork proves and what it cannot

No fork rehearsal exists yet. `deploy/src/fork.ts` was started and stopped unfinished, so it is not in the repo. What is proven without funds: both mainnet builds (SBPF v3, program ids embedded, circuit hashes match), the live budget, the read-only account and feature check (`deploy/evidence/mainnet-check.json`) and the CCTP simulations. What only a live run proves: the deploy itself, the MXE keygen on cluster 10000, a real Circle attestation and the forward on HyperCore.

## SOL budget

`node deploy/src/budget.ts --network mainnet`, run 2026-12-14 against mainnet rent and priority fees: **5.50 SOL** for the deployer (ion program 1.87, Shield program 2.04, two MXE inits 0.10, comp defs and pool 1.08 including the admin top-up, relayer floats 0.40). Peak during the sequence is the same 5.50, because each upload buffer is drained back at its deploy. Program rent comes back if a program is closed.

Measured inputs that do not depend on the fork: mainnet rent equals devnet rent today (1.870987275 SOL for a 726,469-byte ProgramData on both, about 2,575 lamports per byte, so the old 6,960 figure in the vault notes is out of date); seven hidden-stops comp defs cost the admin 6,733,625 lamports on staging; `initialize` 10,000 lamports in fees.

## Deploy runbook

1. Send 5.6 SOL to the deployer.
2. `node deploy/src/budget.ts --network mainnet` until it says the deployer is funded.
3. `ION_CONFIRM_MAINNET=1 node deploy/src/deploy.ts --network mainnet`: builds, checks hashes, deploys both programs, inits both MXEs, tops up the admin, runs both setup scripts. Idempotent; every signature goes to `deploy/evidence/`.
4. Fill the MXE keys into `config/networks.json`, build the mainnet watcher image, pin its PCRs in `watcher/pcrs-mainnet.json`, start it, then `ION_NETWORK=mainnet node relayer/scripts/admin.ts onboard`.
5. First live CCTP round trip with 100 USDC.

## Mainnet blockers from docs/security-review.md

| # | Blocker | State after G6 |
|---|---|---|
| 1 | Admin key off the relayer | Done in code: operator-only relayer, admin offline in the Keychain. Open: the admin is one key, not a multisig of verifiers or an on-chain attestation check |
| 2 | Upgrade authorities to a multisig with a timelock, or frozen | Open, Karim's call (see "Yours"). The deployer holds them right after the deploy |
| 3 | Shield pool authority not a relayer key; no fund path on it | Done in code: pool authority is the admin, releases go through a separate operator role with on-chain fee bounds |
| 4, 4a | Phone MAC over stop fields; enclave reduce-only; marks timing; seed binding | Enclave and phone parts are G7 and fix round B; seed binding verified by admin.ts before every store |
| 4b | Fresh seed through the attested offer | Done: the mainnet Secret starts empty and only `admin.ts onboard` stores it, after the binding check |
| 5, 6 | Fire dedup; backstop without the phone | Open (design) |
| 7 | Authenticated control channel and API auth | Open |
| 8 | Bind check and cancel callbacks to a stop instance, Pyth maximum age, ... | Pyth maximum age done (300 s). The rest open |
| 9 | Two independent RPCs for the watcher key | Open (G7 and app) |
| 10 | Remove the stand-in | Done: compiled out of the mainnet build |
| 11 | Run `release_cctp` live, mainnet forwarder, HyperCore limits | Simulated on mainnet; never run live |
| 12 | Page the inbox | Open |
| 13 | Viewing keys | Open |
| 14 | L1, L2, L3 | L1 and L3 done; L2 open |
| 17 | Dependencies | Open |
| 18 | Mainnet constants and toolchain | Done: `config/networks.json`, per-network builds, SBPF decision below |

## Yours (Karim)

| What | Why it is yours | Detail |
|---|---|---|
| Fund the deployer | money | Send 5.6 SOL to `2Z88uPx9AgoPMY1Rnbr3YnSsDUBou3ECKPcBZGQw2V2X`, then run the runbook. The budget command stops before any send while it is short |
| A permanent Hermes key | an account and maybe money | The backstop needs Pyth pull updates on mainnet (push feeds are stale, above). The trial key in `ion-pyth-api-key` ends about 2026-12-20. Put the new key in the same Keychain item and in the relayer host's `relayer.env` |
| Upgrade authorities | irreversible either way | After `initialize` and `init_pool`, move both programs' upgrade authority from the deployer to a Squads multisig with a timelock, or freeze them (`solana program set-upgrade-authority --final`) once the code has soaked. Until then the deployer file can ship new code (blocker 2) |
| First live CCTP round trip | real USDC | The fork runs Circle's mainnet program code but cannot get a real attestation or forward on HyperEVM; one 100 USDC funding and its return is the last proof (fees about 0.25 USDC in, 0.5 out, 1 USDC HyperCore activation) |
| Legal | outward risk | Shield is a mixer by design; deposit screening is an off-chain list today. A lawyer before real users |

## Staging follow-up

Staging is the hidden-stops program on devnet with Hyperliquid mainnet asset ids, so the enclave can arm far-from-market stops on mainnet prices with no funds. Deployed: program `BQFxp88SSkbkTQUAL1yvRrga7Eg9FhcCsjjibiWUC27N` (deploy `SU99W9mU...`), MXE x25519 `aa6df890...a838` on cluster 456, Config read back from chain with BTC 0, ETH 1, SOL 5, HYPE 159, admin `Cs6axJe1` in the Keychain (`ion-staging-admin`, also the MXE authority), operator `5rdgCQwT` (key on the relayer host in `~/ion-relayer-staging`), seven comp defs. Not done: the staging relayer instance (`ION_NETWORK=staging relayer/scripts/deploy.sh`, then `host/install.sh staging` once `watcher/pcrs-staging.json` exists) and the attested run with `admin.ts onboard`.
