#!/bin/zsh
# Screenshots of every screen for design review, on Hyperliquid testnet with a fresh wallet.
# Sends no order. The funded screens use DEBUG sample positions (-ionFixtures).
#
#   ios/scripts/shots.sh <simulator-udid> <output-dir>
set -euo pipefail

udid=${1:?simulator udid}
out=${2:?output dir}
here=${0:A:h}
mkdir -p "$out"
dd=$(mktemp -d)

cd "$here/.."
xcodegen generate >/dev/null
xcrun simctl boot "$udid" 2>/dev/null || true
xcrun simctl bootstatus "$udid" -b >/dev/null
xcrun simctl status_bar "$udid" override --time 9:41 --batteryState charged --batteryLevel 100 --cellularBars 4 --wifiBars 3
# A fresh wallet per test: the simulator keychain survives app reinstalls, and a relaunch would
# stop at the trading key's passcode sheet.
for test in ${=TESTS:-testEveryScreen testFundedScreens testLargeText}; do
  xcrun simctl uninstall "$udid" com.karimbabasf.ion 2>/dev/null || true
  xcrun simctl keychain "$udid" reset
  TEST_RUNNER_SHOTS_DIR="$out" xcodebuild test \
    -project Ion.xcodeproj -scheme IonShots -only-testing:"IonUITests/RedesignShots/$test" \
    -destination "id=$udid" -derivedDataPath "$dd" >"$dd/$test.log" 2>&1 || {
    grep -E " error:|failed:|\*\* TEST" "$dd/$test.log" | cut -c1-300 | tail -20
    exit 1
  }
done
ls "$out"
