# Relayer (G2)

TypeScript service on the AWS parent host. It is the program's operator and fee payer, the watcher's network proxy and liveness monitor, and the backstop when the watcher is down. It never sees a plaintext stop. Contract: `docs/g2-design.md`. Decisions: `NOTES.md`.

`ION_NETWORK` (devnet, staging, mainnet) picks the deployment from `config/networks.json`: program id, Arcium cluster, coins, ports, PCR file (`watcher/pcrs.json` on devnet, `watcher/pcrs-<network>.json` elsewhere).

## Roles

| Role | devnet | staging, mainnet |
|---|---|---|
| Operator (queue, seal, reseal, check, retire) and fee payer | relayer host key | relayer host key |
| Admin (`set_watcher`, `store_secret`, `reset_secret`, `set_roles`, comp defs) and Arcium MXE authority | the same host key | offline key in the Mac Keychain (`ion-<network>-admin`), used only by `scripts/admin.ts` and `scripts/setup.ts` |

With an operator-only key the relayer never registers a watcher or stores a seed: a new enclave waits (`watcher` event `awaiting_admin`, backstop on) until the admin runs `ION_NETWORK=<net> node scripts/admin.ts onboard` on the Mac through the API tunnel. That script asks the enclave for its own fresh attestation, checks it (AWS root, pinned PCRs, nonce, age, and the seed binding in `user_data`), then signs `set_watcher` and `store_secret` itself and sends them to the RPC. The relayer attests the key again and does the operator part (`seal_secret`, `reseal`). Also: `admin.ts status`, `set-roles <admin> <operator>`, `reset-secret --revokes-every-agent`.

| Path | What |
|---|---|
| `src/main.ts` | Entry: API on 127.0.0.1:8787, control channel on 127.0.0.1:7000 (`ION_CONTROL=1`), backstop |
| `src/chain.ts` | Program calls over `src/ion.ts` (the program agent's library): queue, callback, events, rent claims, check with the Pyth window |
| `src/watcher.ts`, `src/control.ts`, `src/attest.ts` | Enclave control channel, attestation check, `set_watcher`, seed, `reseal`, fire reports |
| `src/backstop/` | Heartbeat monitor (12 s), Hermes stream per feed, high and low windows, 0.1% or 60 s trigger |
| `src/hl/` | Hyperliquid testnet client (signing, orders, triggers, fills, marks), shared with the test client |
| `../client/scripts/summary.ts` | Recomputes the done line from `client/results/*.jsonl` |

## Run

Node 26 runs the TypeScript directly (type stripping, no build).

```
[ION_NETWORK=mainnet] relayer/scripts/deploy.sh   # from the Mac: code to ~/ion-relayer/app (devnet) or ~/ion-relayer-<network>/app
ssh -i ~/.ssh/ion-g2-watcher ec2-user@35.74.239.95 bash ~/ion-relayer/app/relayer/host/install.sh [mainnet]   # ion-relayer or ion-relayer@<network>
ssh -i ~/.ssh/ion-g2-watcher -N -L 8787:127.0.0.1:8787 ec2-user@35.74.239.95                       # API on the Mac
```

One-time host setup: `node scripts/keygen.ts` on the host (key in `~/ion-relayer/keys/relayer.json`, mode 600, only the public key printed), and `~/ion-relayer/relayer.env` (mode 600) with `SOLANA_RPC_URL` and `PYTH_API_KEY`, piped from the Mac Keychain over SSH stdin. Flags (`ION_CONTROL`, `ION_BACKSTOP`) go in `~/ion-relayer/relayer.flags`.

## Test

```
cd relayer && npm test && npm run typecheck     # signing vectors, wire rules, backstop windows
node client/scripts/done-line.ts setup | runs | backstop | restart | grep | cleanup
node client/scripts/summary.ts                 # the four done-line items from the raw rows
```
