# G2 setup: accounts and infrastructure

State as of 2026-12-13. Every secret lives in the macOS Keychain (account `ion`) or the AWS CLI profile `ion`. No secret is in this repo. Read a Keychain value with:

```
security find-generic-password -s <service> -a ion -w
```

## Ready

| Item | Where it lives | How it was verified |
|---|---|---|
| Solana devnet RPC (Helius, free plan: 1M credits a month) | Keychain `ion-solana-devnet-rpc` (full URL with key) | `getHealth` returned `ok`; `getGenesisHash` returned `EtWTRABZaYq6iMfeYKouRu166VU2xqa1wcaWoxPkrZBG` (devnet) |
| G2 devnet wallet | `~/.config/solana/ion-g2.json`, pubkey `5mx3rhWx6hm5dgCFcKiykAt3ErtvkpKkJkDUCGNPJWNL` | `solana balance` = 3 SOL (before the Pyth run) |
| Pyth API key (Pyth Terminal, Elite plan trial) | Keychain `ion-pyth-api-key` | Hermes returned a signed BTC/USD update; posted and verified on devnet (below) |
| Pyth pull update on devnet | `spikes/g2-setup/pyth/post-btc-update.mjs`, results in `spikes/g2-setup/pyth/results.jsonl` | One BTC/USD update posted with full Wormhole verification, read back on chain, accounts closed |

### Pyth facts

| Fact | Value |
|---|---|
| Hermes endpoint | `https://pyth.dourolabs.app/hermes` with `Authorization: Bearer <key>`. The old `https://hermes.pyth.network` now returns 401 for every route |
| Receiver program (Pyth Core, devnet and mainnet) | `rec5EKMGg6MxZYaMdyBfgwp4d5rB9T1VQH5pJv5LtFJ` (executable on devnet) |
| Wormhole receiver | `HDwcJBJXjL9FpJ7UBsYBtaDjsBUhuLCUYoz3zr8SWWaQ` (executable on devnet) |
| Pyth Core Compatible set (also works) | receiver `rec2HHDDnjLfj4kE7VyEtFA1HPGQLK33259532cRyHp`, price feed `pyt2F414BA6dPttK6RddPZUdHfapoBN24GL5wbrPCou` |
| BTC/USD feed id | `0xe62df6c8b4a85fe1a67db44dc12de5db330f7ac66b72dc658afedf0f4a415b43` |
| Hermes fetch | 326 ms; update was 515 ms old when fetched |
| Post (2 transactions, full guardian verification) | 1,893 ms; fetch to verified on chain 2,219 ms |
| Cost | 25,000 lamports (0.000025 SOL) net in fees; 1,874,600 lamports of rent locked during the post and returned on close |
| On-chain check | `PriceUpdateV2` feed id matched, price equal to the Hermes price, verification level `full` |

Run it again: `cd spikes/g2-setup && npm ci && node pyth/post-btc-update.mjs`. The receiver SDK declares Node ^24 (we run 26, works) and is loaded through its CJS build. `package.json` overrides `jito-ts`'s pinned `@solana/web3.js` 1.77 (its `rpc-websockets` import crashes on load); nothing here uses jito-ts.

## Blocked or limited

| Item | Why | What unblocks it |
|---|---|---|
| G2 wallet has 3 of the planned 10 devnet SOL | faucet.solana.com allows 2 requests per 8 hours per GitHub account; G0 used both on 2026-12-13. Helius `requestAirdrop` is rate limited too | Two 5 SOL requests at faucet.solana.com (Karim's GitHub is connected there) once the window resets |
| Pyth key is a 7-day trial | Pyth Terminal shows "Custom trial expires in 6d 23h" on 2026-12-13 04:27 UTC, so about 2026-12-20. The docs do not say what Hermes access remains after the trial | Check `app.pyth.com/account/api-keys` before 2026-12-20; if Hermes stops, pick a plan or a third-party Hermes provider |
| G0's harness `spikes/g0/arcium/ion_spike/scripts/measure.mjs` `pyth` mode | It calls `https://hermes.pyth.network` without a key, which now returns 401 | Point it at the endpoint above with the Keychain key |
