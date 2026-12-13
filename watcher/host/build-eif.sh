#!/usr/bin/env bash
# Step 2 of the reproducible build, on the Nitro host: loads the image tar from step 1
# (scripts/build-image.sh) and builds the EIF with nitro-cli. Prints the measurements.
#   host/build-eif.sh ~/ion/out/ion-watcher-image.tar ~/ion/out/ion-watcher.eif
set -euo pipefail
tar_path="$1"
eif="$2"
sudo docker rmi -f ion-watcher:g2 >/dev/null 2>&1 || true
sudo docker load -i "$tar_path" >/dev/null
sudo nitro-cli build-enclave --docker-uri ion-watcher:g2 --output-file "$eif" 2>/dev/null
nitro-cli --version
