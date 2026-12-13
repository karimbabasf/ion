#!/usr/bin/env bash
# Copy the relayer code to the AWS host and install its dependencies there. Secrets and the key
# never travel with it (they are created or copied once, see relayer/README.md).
set -euo pipefail
HOST="${ION_HOST:-ec2-user@35.74.239.95}"
SSH_KEY="${ION_SSH_KEY:-$HOME/.ssh/ion-g2-watcher}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
ssh -i "$SSH_KEY" "$HOST" 'mkdir -p ~/ion-relayer/app/watcher && chmod 700 ~/ion-relayer'
rsync -az --delete -e "ssh -i $SSH_KEY" --exclude node_modules --exclude results "$ROOT/relayer/" "$HOST:ion-relayer/app/relayer/"
WATCHER="${ION_WATCHER_DIR:-$ROOT/watcher}"
[ -d "$WATCHER/verify" ] || WATCHER="$ROOT/../ion-g2-watcher/watcher"
if [ -d "$WATCHER/verify" ]; then
  rsync -az --delete -e "ssh -i $SSH_KEY" --exclude node_modules "$WATCHER/verify/" "$HOST:ion-relayer/app/watcher/verify/"
  [ -f "$WATCHER/pcrs.json" ] && rsync -az -e "ssh -i $SSH_KEY" "$WATCHER/pcrs.json" "$HOST:ion-relayer/app/watcher/pcrs.json"
fi
ssh -i "$SSH_KEY" "$HOST" 'cd ~/ion-relayer/app/relayer && npm ci --omit=dev --no-audit --no-fund 2>&1 | tail -1'
