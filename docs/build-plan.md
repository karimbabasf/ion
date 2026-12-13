# Build plan

Testnet and devnet only until the security review is done.

## Gates

| Gate | Scope | Done when |
|---|---|---|
| G0 Spike | Toolchain, Arcium devnet measurements, CCTP and Hyperliquid facts | `docs/g0-findings.md` answers every open question with evidence, including Arcium latency and fee per check |
| G1 App core | Hot wallet, Hyperliquid testnet prices, one-tap orders, margin setting, close | 20 testnet trades, tap to fill p50 under 400 ms, p95 under 800 ms |
| G2 Hidden stops | Program, `add_stop`, `seal_to_watcher`, `reseal_all`, `check`, `cancel`, Nitro watcher, relayer | Stop fires within 1 s (p95) of the mark price crossing in 10 of 10 runs; the backstop fires a stop with the watcher off; a watcher restart re-seals every stop; 0 plaintext stops outside the phone, the enclave and the MXE |
| G3 Shield | Pool, encrypted balances, CCTP funding of a fresh address per position | A trade on a fresh address with no traceable link but the pool |
| G4 App wiring | Hidden stops and Shield in the iPhone app: attestation check, Rescue encryption in Swift, disaster stop, private balance, private positions | A UI test on the simulator places a hidden stop and a private position end to end against devnet and testnet |
| Review | Security audit of the whole repo | Critical and important findings fixed |

G0 and G1 run in parallel. G2 starts after G0's numbers are in. G3 follows G2.

If G0 shows Arcium alone fires a stop within about 2 s end to end with a fresh price, the watcher moves from G2 to after the MVP and G2 ships with the Arcium check only.

## Cost limits

| Item | Limit |
|---|---|
| Backstop checks | 0 USD on days the watcher stays up (checks run only on missed heartbeats); 1.36 to 1.72 USD per day of outage at G0's measured fee, with rent reclaimed |
| Watcher | one Nitro-capable instance in Tokyo, about 100 to 200 USD per month |

## After the MVP

Agent (Claude for testing, Blackthorn later), App Store release, UI polish.

## Workflow

Every change lands through a pull request with a description and a review comment, then a squash merge. No waiting on manual approval.
