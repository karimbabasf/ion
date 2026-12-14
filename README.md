# Ion

Ion is an iPhone app for trading perpetual futures on Hyperliquid. It keeps two things private that Hyperliquid normally shows to everyone:

- **Hidden stops.** Stop, take-profit and entry levels are encrypted in Arcium's MPC network (an MXE) and sealed to an attested AWS Nitro enclave that runs next to Hyperliquid. The enclave watches the mark price and fires the order when a level is crossed. Nobody sees the level until the order hits the book.
- **Shield.** A USDC pool on Solana with an encrypted balance sheet (also in Arcium) funds a fresh Hyperliquid address for each position, so a position cannot be traced back to the wallet that funded it.

Positions and fills stay public on Hyperliquid. Ion hides what happens before an order reaches the book.

> Ion is testnet software. It runs on Solana devnet and Hyperliquid testnet, it has not had an external audit, and it has known open issues (see Security). Use it at your own risk and do not put real money into it.

## Status

- Works end to end on Solana devnet and Hyperliquid testnet: one-tap market and limit orders from the phone, hidden stops sealed to the enclave and fired by it, and Shield deposits that fund a fresh Hyperliquid address per position.
- Mainnet is in progress. The list of what must change first is in [docs/security-review.md](docs/security-review.md#mainnet-blockers).
- Gate state lives in `status.json`; the plan behind it is `docs/build-plan.md`.

## Architecture at a glance

| Part | Path | What it does |
|---|---|---|
| iPhone app | `ios/` | SwiftUI hot wallet. Live Hyperliquid prices, signs orders, encrypts stops, verifies the enclave's attestation before sealing anything to it |
| Solana program | `program/` | Anchor program and Arcis circuits for hidden stops: stores encrypted stops, queues Arcium computations (seal to the enclave, backstop check against Pyth) |
| Watcher | `watcher/` | Rust app inside an AWS Nitro enclave in Tokyo. Holds decrypted stops in memory only, holds per-user trade keys derived from a seed kept in the MXE, fires reduce-only orders |
| Relayer | `relayer/` | TypeScript server. Submits Solana transactions, pays fees, proxies network traffic for the enclave. Holds no trading key and sees no stop |
| Shield | `shield/` | Pool program, circuits and relayer for Shield. Funds positions through a stand-in route on testnet; the production route is Circle CCTP V2 (`shield/CCTP.md`) |
| Test client | `client/` | Scripts that drive the full hidden-stop flow and summarize the results |
| Spikes | `spikes/` | Throwaway probes that answered design questions (`docs/g0-findings.md`) |

Key custody in short: the vault key lives on the phone wrapped by a Secure Enclave key and needs Face ID; the fast trading key is a Hyperliquid agent key that can trade but not withdraw; the enclave's keys never leave it. The full design, key table and stop lifecycle are in [docs/architecture.md](docs/architecture.md). Shield's design is in [docs/shield.md](docs/shield.md). Compiled circuits are published at [karimbabasf/ion-circuits](https://github.com/karimbabasf/ion-circuits), and each program pins their SHA-256.

## Build and test

Toolchain: Xcode 26 and xcodegen for the app; Node 26 (the relayer runs TypeScript with native type stripping); Rust, Anchor 1.0.2, Arcium 0.16.0 and Agave 4.4.2 (SBPF v3) for the programs; Docker and the Nitro CLI for the enclave image. Secrets (RPC URLs, API keys, testnet wallet keys) are read from the macOS Keychain or from files outside the repo, never from the tree.

### iPhone app

```sh
cd ios
xcodegen generate && open Ion.xcodeproj    # run the Ion scheme on an iPhone or simulator
xcodebuild test -project Ion.xcodeproj -scheme Ion -destination 'platform=iOS Simulator,name=<iPhone>'
scripts/bench.sh <simulator-udid> <out-dir>   # 20 orders through the real buttons on testnet, prints p50 and p95
```

Signing tests pin every signature to the Hyperliquid Python SDK's vectors. Notes: `ios/NOTES.md`.

### Solana program (hidden stops)

```sh
cd program
cargo test -p ion --lib            # layout, price scaling and price-age rules (circuit hash files are in build/)
PATH="<agave-4.4.2>/bin:$PATH" cargo-build-sbf --manifest-path programs/ion/Cargo.toml --sbf-out-dir target/deploy [--features mainnet|staging]
arcium build --skip-program        # only after a circuit change (plain `arcium build` builds the program as SBPF v0, which devnet refuses)
```

One setting picks the deployment everywhere: `ION_NETWORK=devnet|staging|mainnet` (default devnet) reads `config/networks.json`. The program is tested on devnet through the relayer's smoke test (below), which runs every instruction. Deploy records: `program/deploy.json` (devnet), `program/deploy.<network>.json`. Notes and deploy history: `program/NOTES.md`; mainnet: `docs/mainnet.md`.

### Relayer and end-to-end client

```sh
cd relayer && npm ci
npm test && npm run typecheck      # signing vectors, wire rules, backstop windows
npm run smoke                      # every program instruction on devnet, one JSON line per step
```

From the repo root, `node client/scripts/done-line.ts <step>` runs the full hidden-stop flow one step at a time (`setup`, `runs`, `backstop`, `restart`, `grep`, `cleanup`), and `node client/scripts/summary.ts` summarizes the results.

Host setup and API: `relayer/README.md`, `relayer/API.md`.

### Watcher (Nitro enclave)

```sh
cd watcher && cargo test --features local       # unit tests, devnet fixture, Rescue vectors (run npm ci in vectors/ first)
node verify/attestation.ts --self-test          # attestation document against pcrs.json, plus negative cases
```

The image build is reproducible: build it twice and compare PCRs (`watcher/README.md`).

### Shield

```sh
cd shield/relayer && npm ci && npm test && npm run typecheck
npm run e2e    # three deposits, one funding to a fresh Hyperliquid address, a trade, the return credited back
```

Program and circuit build steps: `shield/README.md`.

## Security

An internal review of every component is in [docs/security-review.md](docs/security-review.md): 2 Critical, 7 Important and 7 Low findings, plus the full list of mainnet blockers. The 2 Critical and 7 Important findings are fixed on `main`. The 7 Low findings and the accepted testnet shortcuts (for example the relayer holding the program admin key) are still open and listed there.

Trust model in one line: the relayer operator is untrusted for secrecy and funds, Arcium nodes are trusted only as a group, the enclave is trusted only when its attestation and PCRs check out, and the phone holds the vault key.

## License

[FSL-1.1-MIT](LICENSE) (Functional Source License 1.1, MIT future license). Copyright 2026 Karim Baba. Each version becomes MIT two years after its release.
