#!/usr/bin/env bash
# Query Circle's CCTP V2 fee API (Iris) for the two Ion Shield routes.
# Domains: 5 = Solana, 19 = HyperEVM (HyperCore is reached through HyperEVM plus CctpForwarder).
# Usage: ./fees.sh > fees.out.txt
set -u
for host in iris-api-sandbox.circle.com iris-api.circle.com; do
  for route in "5/19?forward=true&hyperCoreDeposit=true" "19/5?forward=true" "5/19" "19/5"; do
    echo "## $(date -u +%FT%TZ) https://$host/v2/burn/USDC/fees/$route"
    curl -s -m 15 "https://$host/v2/burn/USDC/fees/$route" -o /dev/stdout
    echo
  done
done
