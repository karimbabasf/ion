#!/bin/zsh
# Starts the Shield bridge for the app on the simulator (test only, devnet and Hyperliquid testnet).
# Reuses shield/relayer's dependencies and code; secrets come from the Keychain and
# ~/.config/solana/ion-shield.json exactly as the Shield relayer reads them.
set -euo pipefail
here=${0:A:h}
relayer=$here/../../shield/relayer
[[ -d $relayer/node_modules ]] || (cd $relayer && npm ci --silent)
ln -sfn ../../shield/relayer/node_modules "$here/node_modules"
exec "$relayer/node_modules/.bin/tsx" "$here/shield-bridge.ts"
