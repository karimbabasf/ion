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
| AWS account | Account `150239151135`, created 2026-12-13, upgraded to the Paid plan on 2026-12-13 (the Free plan runs only free-tier types, and none of those support Nitro Enclaves); 120 USD credits left | `aws freetier get-account-plan-state` = PAID, ACTIVE |
| AWS CLI profile `ion` (IAM user `ion-g2-cli`, policy `IonG2WatcherEC2` from `spikes/g2-setup/aws/iam-policy.json`) | `~/.aws/config` `[profile ion]`, region ap-northeast-1; the access key sits in Keychain `ion-aws-g2-cli` and is read by `credential_process`; there is no `~/.aws/credentials` file | `sts get-caller-identity` = `user/ion-g2-cli`. Dry runs (they check IAM only, not plan limits): tagged `c7g.large` with enclaves = allowed; untagged = denied; `c7g.4xlarge` = denied; `iam list-users` = denied |
| Billing alerts | AWS Budgets, both net of credits so they fire only on real money: `ion-any-real-charge` (email once real charges pass 1 USD in a month) and `ion-monthly-50` (email at 80% and 100% actual and 100% forecast of 50 USD) | `describe-budgets` lists both |
| Hyperliquid testnet wallet 1 (funded) | Keychain `ion-hl-testnet-wallet-1` (private key), address `0xc77CF6566E70e0697bFAd8Eb86E1bD2e5f28cA55` | 500 USDC from Karim's faucet claim, then 490 after the usdSend test (`clearinghouseState.withdrawable`) |
| Hyperliquid testnet wallet 2 | Keychain `ion-hl-testnet-wallet-2`, address `0x125AbBe9B626c1515c7392f1b2B27f9f40192C6D` | Received 9 USDC from wallet 1 by script |
| Programmatic usdSend | `spikes/g2-setup/hyperliquid/usd-send.mjs` | `{"status":"ok"}` in 1,172 ms; wallet 1 -10, wallet 2 +9 |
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

## AWS watcher host

The policy lets profile `ion` run only instances tagged `Project=ion-g2` in ap-northeast-1, of these types: c7g/c6g/m7g large and xlarge, c7i/c6i/m6i xlarge. It can stop, start and terminate only those, and manage only its own tagged security group, key pair and volumes. To widen it, edit `iam-policy.json` and re-run `setup-iam.sh` after `aws login --profile ion-admin` (root console session; log out after with `aws logout --profile ion-admin`). The admin session was logged out after setup.

| Fact | Value |
|---|---|
| Nitro Enclaves capable types in ap-northeast-1 | 841 (families include c6g, c7g, c8g, c9g, m7g, c6i, c7i, m6i) |
| vCPU quota, Running On-Demand Standard instances (L-1216C47A) | 5 vCPUs: one 2 or 4 vCPU watcher fits |
| Default type | `c7g.large`: 2 vCPU Graviton3, 4 GiB. Enclave gets 1 vCPU and 2 GiB (AWS allows 1 vCPU on 2-vCPU Graviton) |
| Price (AWS Pricing API, on demand, Linux, Tokyo) | c6g.large 0.0856, c7g.large 0.0910, c8g.large 0.1001, c7g.xlarge 0.1819, c6i.xlarge 0.2140 USD/hour. c7g.large is about 66 USD/month plus 1.54 USD for the 16 GB gp3 disk |
| Credits | 120 USD pay for the running host for about 55 days (0.091 USD/hour); after that it bills the card on file, and `ion-any-real-charge` emails Karim |

### Running host (launched 2026-12-13 with Karim's yes on 0.091 USD/hour)

| Item | Value |
|---|---|
| Instance | `i-047aff760308b6dbd`, c7g.large, ap-northeast-1d, AMI `ami-0afb3c599d5ec2b9b` (AL2023 arm64), launched 2026-12-13 06:14 UTC |
| Public IP | `35.74.239.95` (changes if the instance is stopped and started) |
| SSH | `ssh -i ~/.ssh/ion-g2-watcher ec2-user@35.74.239.95` (security group allows only the launching IP) |
| Verified on the host | Nitro CLI 1.5.4; `nitro-enclaves-allocator` and `docker` active; allocator holds 1 vCPU and 2048 MiB; `/dev/nitro_enclaves` present; no enclave running yet |
| Cost | 0.091 USD/hour plus about 1.54 USD/month of disk, from credits |
| Stop it | `spikes/g2-setup/aws/teardown-watcher.sh` (terminates it and deletes its security group, key pair and disk) |

Commands:

```
spikes/g2-setup/aws/launch-watcher.sh             # plan and price only, creates nothing
spikes/g2-setup/aws/launch-watcher.sh --yes       # launches c7g.large; TYPE=c7g.xlarge to change
spikes/g2-setup/aws/teardown-watcher.sh --dry-run # list what exists
spikes/g2-setup/aws/teardown-watcher.sh           # terminate everything tagged ion-g2 and prove it is gone
```

Launch makes an ed25519 key at `~/.ssh/ion-g2-watcher`, a security group open only to SSH from the launching machine's public IP, IMDSv2 only, an encrypted 16 GB gp3 root disk, and user data that installs `aws-nitro-enclaves-cli` and its devel package, sets the allocator, and enables the allocator and Docker. Launch only with Karim's yes on that exact action and cost.

## Hyperliquid testnet

| Fact | Value |
|---|---|
| Faucet | `app.hyperliquid-testnet.xyz/drip` pays 1,000 mock USDC once per address that has deposited on mainnet. Karim's Rabby account `0x1f17...cbaF` claimed on 2026-12-13 ("Drip confirmed"); his `0x774b...F3D0` claimed earlier and its USDC went to Phosphor's `0xd7b2de5862008D949dD6e5d70D4c68Ad1D4d5050` (888 USDC spot left, behind Phosphor's Touch ID vault) |
| Account after the claim | 999 USDC in perps |
| How Ion's wallets get USDC | Karim sends from a funded account in the testnet UI (Portfolio, Send, Perps Account, USDC); after that, Ion's own wallets move it with `usdSend` signed in code (EIP-712, `signatureChainId` 0x66eee, `hyperliquidChain` "Testnet") |
| New-address fee | The first transfer to a never-used address arrives 1 USDC short (10 sent, 9 received) |
| No mainnet | Nothing here touched mainnet funds; the script only knows `api.hyperliquid-testnet.xyz` |

Fund another testnet address (for example G1's iOS vault, unfunded per `ios/NOTES.md` as of G1 (#6)):

```
cd spikes/g2-setup && node hyperliquid/usd-send.mjs --send 50 --to 0x<address>
```

## Blocked or limited

| Item | Why | What unblocks it |
|---|---|---|
| G2 wallet has 3 of the planned 10 devnet SOL | faucet.solana.com allows 2 requests per 8 hours per GitHub account; G0 used both on 2026-12-13. Helius `requestAirdrop` is rate limited too | Two 5 SOL requests at faucet.solana.com (Karim's GitHub is connected there) once the window resets |
| Pyth key is a 7-day trial | Pyth Terminal shows "Custom trial expires in 6d 23h" on 2026-12-13 04:27 UTC, so about 2026-12-20. The docs do not say what Hermes access remains after the trial | Check `app.pyth.com/account/api-keys` before 2026-12-20; if Hermes stops, pick a plan or a third-party Hermes provider |
| G0's harness `spikes/g0/arcium/ion_spike/scripts/measure.mjs` `pyth` mode | It calls `https://hermes.pyth.network` without a key, which now returns 401 | Point it at the endpoint above with the Keychain key |
