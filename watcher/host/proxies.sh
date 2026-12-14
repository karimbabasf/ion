#!/usr/bin/env bash
# Starts, stops or shows the vsock-proxy units an enclave dials (vsock CID 3). Each unit forwards
# one vsock port to one allowlisted host; TLS ends inside the enclave, so the parent relays
# ciphertext it can delay or drop but not read or change. Ports per profile (src/network.rs and
# relayer control_port in config/networks.json):
#   devnet   8443 -> api.hyperliquid-testnet.xyz:443, 8899 -> api.devnet.solana.com:443, 7000 -> 127.0.0.1:7000
#   staging  8444 -> api.hyperliquid.xyz:443,         8899 (shared),                     7001 -> 127.0.0.1:7001
#   mainnet  8444 (shared),                            8900 -> api.mainnet-beta.solana.com:443, 7002 -> 127.0.0.1:7002
# Transient systemd units, so they outlive the SSH session.
#   proxies.sh start [devnet|staging|mainnet]   (default devnet; starting one profile leaves the others running)
#   proxies.sh stop [profile|all]               (default all)
#   proxies.sh status
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
cfg=/etc/nitro_enclaves/ion-vsock-proxy.yaml

# unit port host remote_port workers
units_for() {
  case "$1" in
    devnet) printf '%s\n' "ion-vsock-hl 8443 api.hyperliquid-testnet.xyz 443 16" "ion-vsock-solana 8899 api.devnet.solana.com 443 16" "ion-vsock-control 7000 127.0.0.1 7000 4" ;;
    staging) printf '%s\n' "ion-vsock-hl-mainnet 8444 api.hyperliquid.xyz 443 16" "ion-vsock-solana 8899 api.devnet.solana.com 443 16" "ion-vsock-control-staging 7001 127.0.0.1 7001 4" ;;
    mainnet) printf '%s\n' "ion-vsock-hl-mainnet 8444 api.hyperliquid.xyz 443 16" "ion-vsock-solana-mainnet 8900 api.mainnet-beta.solana.com 443 16" "ion-vsock-control-mainnet 7002 127.0.0.1 7002 4" ;;
    *) echo "unknown profile $1" >&2; exit 2 ;;
  esac
}
all_units() { for p in devnet staging mainnet; do units_for "$p"; done | awk '{print $1}' | sort -u; }

case "${1:-status}" in
  start)
    sudo install -m 0644 "$here/vsock-proxy.yaml" "$cfg"
    units_for "${2:-devnet}" | while read -r unit port host rport workers; do
      if systemctl is-active --quiet "$unit"; then continue; fi
      sudo systemctl reset-failed "$unit" 2>/dev/null || true
      sudo systemd-run --unit="$unit" --property=Restart=always vsock-proxy -4 -w "$workers" --config "$cfg" "$port" "$host" "$rport"
    done
    ;;
  stop)
    if [ "${2:-all}" = all ]; then list=$(all_units); else list=$(units_for "$2" | awk '{print $1}'); fi
    for u in $list; do sudo systemctl stop "$u" 2>/dev/null || true; sudo systemctl reset-failed "$u" 2>/dev/null || true; done
    ;;
  status)
    for u in $(all_units); do printf '%s: %s\n' "$u" "$(systemctl is-active "$u" 2>/dev/null || true)"; done
    ;;
esac
