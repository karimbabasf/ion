# Relayer (G2)

TypeScript service on the AWS parent host. It is the program's operator, admin and fee payer on Solana devnet, the watcher's network proxy and liveness monitor, and the backstop when the watcher is down. It never sees a plaintext stop. Contract: `docs/g2-design.md`. Decisions: `NOTES.md`.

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
relayer/scripts/deploy.sh                       # from the Mac: code to ec2-user@35.74.239.95:~/ion-relayer/app
ssh -i ~/.ssh/ion-g2-watcher ec2-user@35.74.239.95 bash ~/ion-relayer/app/relayer/host/install.sh   # systemd unit ion-relayer
ssh -i ~/.ssh/ion-g2-watcher -N -L 8787:127.0.0.1:8787 ec2-user@35.74.239.95                       # API on the Mac
```

One-time host setup: `node scripts/keygen.ts` on the host (key in `~/ion-relayer/keys/relayer.json`, mode 600, only the public key printed), and `~/ion-relayer/relayer.env` (mode 600) with `SOLANA_RPC_URL` and `PYTH_API_KEY`, piped from the Mac Keychain over SSH stdin. Flags (`ION_CONTROL`, `ION_BACKSTOP`) go in `~/ion-relayer/relayer.flags`.

## Test

```
cd relayer && npm test && npm run typecheck     # signing vectors, wire rules, backstop windows
node client/scripts/done-line.ts setup | runs | backstop | restart | grep | cleanup
node client/scripts/summary.ts                 # the four done-line items from the raw rows
```
