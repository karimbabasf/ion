# Ion

iPhone hot wallet for fast perps trades on Hyperliquid, run by an agent, with Arcium MPC keeping the trader's plan secret.

Your positions are public. Your plan is not: stop, take-profit and entry levels, the liquidation guard, the full size of big orders and the agent chat stay encrypted. Ion Shield adds a pool with encrypted balances that funds a fresh Hyperliquid address for every position.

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

## How to run

Nothing runnable yet. Each gate adds its own run and test commands here.
