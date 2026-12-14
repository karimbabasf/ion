#!/usr/bin/env bash
# Run on the host after deploy.sh: installs and (re)starts the relayer unit for one network.
#   bash install.sh            devnet: ion-relayer.service, ~/ion-relayer
#   bash install.sh mainnet    ion-relayer@mainnet, ~/ion-relayer-mainnet (ION_NETWORK=mainnet)
set -euo pipefail
NET="${1:-devnet}"
if [ "$NET" = devnet ]; then
  UNIT=ion-relayer; SRC=~/ion-relayer/app/relayer/host/ion-relayer.service; DEST=/etc/systemd/system/ion-relayer.service
else
  UNIT="ion-relayer@$NET"; SRC=~/ion-relayer-$NET/app/relayer/host/ion-relayer@.service; DEST=/etc/systemd/system/ion-relayer@.service
fi
sudo install -m 644 "$SRC" "$DEST"
sudo systemctl daemon-reload
sudo systemctl enable --now "$UNIT"
sudo systemctl restart "$UNIT"
sleep 2
systemctl is-active "$UNIT"
