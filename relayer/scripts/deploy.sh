#!/usr/bin/env bash
# Copy the relayer code to the AWS host and install its dependencies there. Secrets and the key
# never travel with it (they are created or copied once, see relayer/README.md).
# ION_NETWORK picks the instance: devnet lives in ~/ion-relayer, others in ~/ion-relayer-<network>.
set -euo pipefail
HOST="${ION_HOST:-ec2-user@35.74.239.95}"
SSH_KEY="${ION_SSH_KEY:-$HOME/.ssh/ion-g2-watcher}"
NET="${ION_NETWORK:-devnet}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
if [ "$NET" = devnet ]; then HOME_DIR=ion-relayer; PCRS=pcrs.json; else HOME_DIR="ion-relayer-$NET"; PCRS="pcrs-$NET.json"; fi
WATCHER="${ION_WATCHER_DIR:-$ROOT/watcher}"
[ -f "$WATCHER/$PCRS" ] || { echo "missing $WATCHER/$PCRS (the enclave PCRs this relayer pins)"; exit 1; }
ssh -i "$SSH_KEY" "$HOST" "mkdir -p ~/$HOME_DIR/app/watcher ~/$HOME_DIR/app/config && chmod 700 ~/$HOME_DIR"
rsync -az --delete -e "ssh -i $SSH_KEY" --exclude node_modules --exclude results "$ROOT/relayer/" "$HOST:$HOME_DIR/app/relayer/"
rsync -az --delete -e "ssh -i $SSH_KEY" "$ROOT/config/" "$HOST:$HOME_DIR/app/config/"
rsync -az --delete -e "ssh -i $SSH_KEY" --exclude node_modules "$WATCHER/verify/" "$HOST:$HOME_DIR/app/watcher/verify/"
rsync -az -e "ssh -i $SSH_KEY" "$WATCHER/$PCRS" "$HOST:$HOME_DIR/app/watcher/$PCRS"
ssh -i "$SSH_KEY" "$HOST" "cd ~/$HOME_DIR/app/relayer && npm ci --omit=dev --no-audit --no-fund 2>&1 | tail -1"
