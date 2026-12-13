# Ion Shield

A USDC pool on Solana whose balance sheet is encrypted in Arcium, so a fresh Hyperliquid address can be funded per position without an on-chain link back to the depositor. Design and threat model: `docs/shield.md`. Decisions and dead ends: `NOTES.md`. Devnet and Hyperliquid testnet only.

| Path | What |
|---|---|
| `programs/ion_shield` | Anchor program (devnet `CGARbtNupMSdeCGT1qvULvRcaxmRqZPikhY9H6y6MHDY`), Arcium MXE on cluster 456 |
| `encrypted-ixs` | Arcis circuits: `deposit_credit`, `close_credit`, `absorb`, `fund_request`, `withdraw` (hosted at `karimbabasf/ion-circuits`, release `shield-v1`) |
| `relayer` | TypeScript relayer: submits transactions, runs funding batches, reclaims Arcium rent; setup and end-to-end scripts |
| `CCTP.md` | Circle CCTP V2 spec and probe results for the production funding route |

## Build

Same toolchain as G0 (`spikes/g0/NOTES.md`): Arcium 0.16.0, Anchor 1.0.2, and Agave 4.4.2 for SBPF v3, because devnet only accepts v3 programs and Arcium 0.16 needs the `patches/solana-nostd-sha256` patch to build one.

```sh
cd shield
arcium build --skip-program                      # circuits -> build/*.arcis (never plain `arcium build`: it builds SBPF v0)
PATH="<agave-4.4.2>/bin:$HOME/.cargo/bin:$PATH" cargo-build-sbf --manifest-path programs/ion_shield/Cargo.toml --sbf-out-dir target/deploy
mkdir -p target/idl && anchor idl build -p ion_shield -o target/idl/ion_shield.json && cp target/idl/ion_shield.json relayer/idl/
```

Deploy (upgrade authority `~/.config/solana/ion-shield.json`): `solana program write-buffer` then `solana program deploy --buffer` with the 4.4.2 CLI, then `arcium deploy --skip-deploy -o 456 -r 4 -n ion_shield -p <program keypair> -k <authority>` once for the MXE. New circuits go to a new `ion-circuits` release; the program embeds their SHA-256.

## Run

```sh
cd shield/relayer && npm ci
npm run setup -- --interval 30 --treasury-usdc 110   # comp defs, test USDC mint, stand-in pool, HL testnet treasury
npm run e2e                                          # the G3 done line, writes state/trail-<time>.json
npm run relayer -- --pool <pool> --route standin     # batch release and rent reclaim loop
```

Secrets: Solana keypairs live in `~/.config/solana/`, everything else in the macOS Keychain (account `ion`): `ion-solana-devnet-rpc`, `ion-hl-testnet-wallet-1`, `ion-shield-hl-treasury` (stand-in treasury), `ion-shield-e2e-position` (the last e2e's fresh Hyperliquid key).

## Test

```sh
cd shield/relayer && npm test     # Hyperliquid signing pinned to the SDK vectors, CCTP hook bytes, screening, close_credit signature layout
npm run typecheck
```

## Stand-in funding route (testnet only, must not ship)

Circle's devnet USDC faucet needs a human, so the end-to-end run funds the fresh Hyperliquid address from a pool treasury key the relayer holds, with `usdSend`, after `release_standin` moves the same amount of test USDC out of the vault. That is a custody shortcut: nothing on chain forces the payment or its destination. The production route is `release_cctp` (Circle CCTP V2 burn to the HyperCore forwarder, destination read from the batch account on chain).
