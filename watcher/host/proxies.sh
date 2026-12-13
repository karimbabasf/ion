#!/usr/bin/env bash
# Starts, stops or shows the three vsock-proxy units the enclave dials (vsock CID 3):
#   8443 -> api.hyperliquid-testnet.xyz:443 (marks WSS, orders HTTPS; TLS ends inside the enclave)
#   8899 -> api.devnet.solana.com:443       (chain reads; TLS ends inside the enclave)
#   7000 -> 127.0.0.1:7000                  (control channel to the relayer)
# Transient systemd units, so they outlive the SSH session. Usage: proxies.sh start|stop|status
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
sudo install -m 0644 "$here/vsock-proxy.yaml" /etc/nitro_enclaves/ion-vsock-proxy.yaml
cfg=/etc/nitro_enclaves/ion-vsock-proxy.yaml
units=(ion-vsock-hl ion-vsock-solana ion-vsock-control)
case "${1:-status}" in
  start)
    "$0" stop >/dev/null 2>&1 || true
    sudo systemd-run --unit=ion-vsock-hl --property=Restart=always vsock-proxy -4 -w 16 --config "$cfg" 8443 api.hyperliquid-testnet.xyz 443
    sudo systemd-run --unit=ion-vsock-solana --property=Restart=always vsock-proxy -4 -w 16 --config "$cfg" 8899 api.devnet.solana.com 443
    sudo systemd-run --unit=ion-vsock-control --property=Restart=always vsock-proxy -4 -w 4 --config "$cfg" 7000 127.0.0.1 7000
    ;;
  stop)
    for u in "${units[@]}"; do sudo systemctl stop "$u" 2>/dev/null || true; sudo systemctl reset-failed "$u" 2>/dev/null || true; done
    ;;
  status)
    for u in "${units[@]}"; do printf '%s: %s\n' "$u" "$(systemctl is-active "$u" 2>/dev/null || true)"; done
    ;;
esac
