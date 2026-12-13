# Build plan

Testnet and devnet only until the security review is done.

## Gates

| Gate | Scope | Done when |
|---|---|---|
| G0 Spike | Toolchain, Arcium devnet probes, CCTP and Hyperliquid facts | `docs/g0-findings.md` answers every open question with evidence |
| G1 App core | Hot wallet, Hyperliquid testnet prices, one-tap orders, margin setting, close | 20 testnet trades, tap to fill p50 under 400 ms, p95 under 800 ms |
| G2 Hidden triggers | Program, four circuits, relayer | 10 of 10 triggers fire within 5 s (p95) of the Pyth cross; 0 plaintext triggers in relayer storage and logs |
| G3 Shield and agent | Pool, encrypted balances, CCTP funding of fresh addresses, Blackthorn agent | A trade on a fresh address with no traceable link but the pool; 50 agent commands at 95% or better, never auto-trades |
| Review | Security audit of the whole repo | Critical and important findings fixed |

G0 and G1 run in parallel. G2 and G3 start after G0's numbers are in.

## Kill line

If a `check` computation costs more than 50 USD per day at one check every 2 s, triggers are checked only when the price moves more than 0.1%.

## Open questions for G0

1. Arcium fee per computation on devnet.
2. Arcium latency from queue to callback.
3. How many encrypted triggers one `check` can compare.
4. Whether mainnet MXE deploys are open to anyone.
5. Circle CCTP: Solana devnet to HyperCore testnet, and the return path.
6. Hyperliquid: agent key permissions, nonce rules, Bridge2 permit deposits, testnet faucet rules, API latency.
7. Pyth feeds on Solana devnet for BTC, ETH, SOL, HYPE.
8. Blackthorn access and pricing.

## Workflow

Every change lands through a pull request with a description and a review comment, then a squash merge. No waiting on manual approval.
