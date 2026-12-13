#!/usr/bin/env bash
# Starts the watcher enclave. Production runs are non-debug: debug mode zeroes the PCRs in every
# attestation, so no correct client would seal stops to it.
#   host/run.sh ~/ion/out/ion-watcher.eif           # production
#   host/run.sh ~/ion/out/ion-watcher.eif --debug   # dev only, console readable, PCRs zero
set -euo pipefail
eif="$1"
extra=()
if [ "${2:-}" = "--debug" ]; then extra=(--debug-mode); fi
sudo nitro-cli run-enclave --eif-path "$eif" --cpu-count 1 --memory 2048 --enclave-cid 16 "${extra[@]}"
