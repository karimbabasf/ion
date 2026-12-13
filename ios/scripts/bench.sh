#!/bin/zsh
# Tap-to-answer bench on Hyperliquid testnet: fresh wallet, 20 orders through the real buttons,
# screenshots of every screen, then p50 and p95 from the app's own latency log.
#
#   ios/scripts/bench.sh <simulator-udid> <output-dir>
set -euo pipefail

udid=${1:?simulator udid}
out=${2:?output dir}
here=${0:A:h}
mkdir -p "$out/shots"

cd "$here/.."
xcodegen generate >/dev/null
xcrun simctl boot "$udid" 2>/dev/null || true
xcrun simctl bootstatus "$udid" -b >/dev/null
# A fresh wallet each run: the simulator keychain survives app reinstalls.
xcrun simctl uninstall "$udid" com.karimbabasf.ion 2>/dev/null || true
xcrun simctl keychain "$udid" reset

TEST_RUNNER_SHOTS_DIR="$out/shots" xcodebuild test \
  -project Ion.xcodeproj -scheme IonBench -configuration Release \
  -destination "id=$udid" -derivedDataPath "$out/dd" >"$out/bench.log" 2>&1 || {
  grep -E " error:|failed:|\*\* TEST" "$out/bench.log" | cut -c1-300 | tail -20
  exit 1
}

container=$(xcrun simctl get_app_container "$udid" com.karimbabasf.ion data)
cp "$container/Documents/latency.csv" "$out/latency.csv"
python3 - "$out/latency.csv" <<'EOF'
import csv, math, sys
rows = [r for r in csv.DictReader(open(sys.argv[1])) if r["kind"] in ("Market", "Limit", "Close")]
ms = sorted(int(r["ms"]) for r in rows)
def pct(p):
    return ms[max(0, math.ceil(p * len(ms)) - 1)]
print(f"orders={len(ms)} p50={pct(0.5)} ms p95={pct(0.95)} ms min={ms[0]} max={ms[-1]}")
outcomes = {}
for r in rows:
    key = r["outcome"].split(":")[0]
    outcomes[key] = outcomes.get(key, 0) + 1
print("outcomes:", outcomes)
signers = {r["signer"] for r in rows}
echoed = sum(1 for r in rows if r["signer"] and r["signer"] in r["outcome"].lower())
print(f"venue echoed our signer in {echoed} of {len(rows)} answers (signer {', '.join(signers)})")
EOF
