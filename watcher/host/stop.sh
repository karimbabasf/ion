#!/usr/bin/env bash
# Stops every running enclave on this host (the watcher is the only one).
set -euo pipefail
sudo nitro-cli terminate-enclave --all
