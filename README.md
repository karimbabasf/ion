# Ion

iPhone hot wallet for fast perps trades on Hyperliquid. Your positions are public; your plan and your identity are not.

- Hidden stops: stop, take-profit and entry levels stay encrypted in Arcium MPC and fire from an attested enclave next to Hyperliquid at exchange speed.
- Ion Shield: a pool with encrypted balances funds a fresh Hyperliquid address for every position, so nobody can trace a position to you.

Status: G0 (devnet spike). Testnet and devnet only.

## Layout

| Path | What |
|---|---|
| `docs/architecture.md` | The system: boxes, keys, transactions, circuits, risks |
| `docs/build-plan.md` | Gates, owners and the numbers each gate must hit |
| `status.json` | Live gate state (done, running, next), updated in each gate's PR |
| `spikes/` | Throwaway probes that answer open questions |
| `ios/` | SwiftUI app (G1) |
| `program/` | Solana program and Arcis circuits (G2, G3) |
| `relayer/` | TypeScript relayer (G2) |
| `watcher/` | Nitro enclave that watches prices and fires stops (G2) |

## How to run

iPhone app (G1), Hyperliquid testnet only. Needs Xcode 26+ and xcodegen.

```sh
cd ios && xcodegen generate && open Ion.xcodeproj   # run the Ion scheme on an iPhone or simulator
```

## How to test

```sh
cd ios && xcodebuild test -project Ion.xcodeproj -scheme Ion -destination 'platform=iOS Simulator,name=<iPhone>'
ios/scripts/bench.sh <simulator-udid> <out-dir>     # 20 orders through the real buttons on testnet, prints p50/p95
```

Signing tests pin every signature to the Hyperliquid Python SDK's vectors. Decisions and testnet facts: `ios/NOTES.md`.
