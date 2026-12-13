#!/usr/bin/env bash
# Run on the host after deploy.sh: installs and (re)starts the relayer unit.
set -euo pipefail
sudo install -m 644 ~/ion-relayer/app/relayer/host/ion-relayer.service /etc/systemd/system/ion-relayer.service
sudo systemctl daemon-reload
sudo systemctl enable --now ion-relayer
sudo systemctl restart ion-relayer
sleep 2
systemctl is-active ion-relayer
