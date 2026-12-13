#!/bin/zsh
# G4 end to end on Solana devnet and Hyperliquid testnet: fresh wallet, private balance, a private
# BTC position, hidden stops sealed to the enclave, close and withdraw, all through the real
# screens. Screenshots land in ios/screenshots/g4-*.png.
#
#   ios/scripts/e2e.sh <simulator-udid> <output-dir> [recover]
#
# recover: keeps the install and its keychain and sends every private position's funds back to
# the pool (for a run that crashed before its own cleanup).
#
# Needs the relayer tunnel on 127.0.0.1:8787 and the Shield bridge (ios/bridge/run.sh) on 8788.
set -euo pipefail

udid=${1:?simulator udid}
out=${2:?output dir}
mode=${3:-run}
here=${0:A:h}
rm -rf "$out/shots"
mkdir -p "$out/shots"

nc -z 127.0.0.1 8787 2>/dev/null || { echo "relayer tunnel down on 127.0.0.1:8787"; exit 1; }
nc -z 127.0.0.1 8788 2>/dev/null || { echo "Shield bridge down on 127.0.0.1:8788 (ios/bridge/run.sh)"; exit 1; }

cd "$here/.."
xcodegen generate >/dev/null
xcrun simctl boot "$udid" 2>/dev/null || true
xcrun simctl bootstatus "$udid" -b >/dev/null
test=IonUITests/G4Recover
if [[ $mode != recover ]]; then
  test=IonUITests/G4EndToEnd
  # A fresh wallet each run: the simulator keychain survives app reinstalls.
  xcrun simctl uninstall "$udid" com.karimbabasf.ion 2>/dev/null || true
  xcrun simctl keychain "$udid" reset
fi

start=$(date +%s)
code=0
TEST_RUNNER_SHOTS_DIR="$out/shots" xcodebuild test \
  -project Ion.xcodeproj -scheme IonE2E -only-testing:"$test" \
  -destination "id=$udid" -derivedDataPath "$out/dd" >"$out/e2e.log" 2>&1 || code=$?

grep -E "^E2E " "$out/e2e.log" | cut -c1-300 || true
grep -E " error:|failed:|\*\* TEST" "$out/e2e.log" | cut -c1-300 | tail -20 || true
if ls "$out"/shots/g4-*.png >/dev/null 2>&1; then
  rm -f screenshots/g4-*.png(N)
  cp "$out"/shots/g4-*.png screenshots/
fi
echo "e2e $([[ $code == 0 ]] && echo passed || echo failed) in $(( $(date +%s) - start )) s, log $out/e2e.log"
exit $code
