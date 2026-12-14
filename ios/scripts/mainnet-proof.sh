#!/bin/zsh
# Hyperliquid MAINNET proof with zero funds: a fresh mainnet wallet approves its trading key and
# taps Long through the real screens; the venue rejects both and names the keys it recovered.
# Pulls the app's mainnet.latency.csv (the venue's exact words) and checks that the approve answer
# names the vault and the order answer names the fast key. Screenshots: ios/screenshots/g7-*.png.
#
#   ios/scripts/mainnet-proof.sh <simulator-udid> <output-dir>
#
# Never deposits: the keys are new on every run and every mainnet write is refused.
set -euo pipefail

udid=${1:?simulator udid}
out=${2:?output dir}
here=${0:A:h}
rm -rf "$out/shots"
mkdir -p "$out/shots"

cd "$here/.."
xcodegen generate >/dev/null
xcrun simctl boot "$udid" 2>/dev/null || true
xcrun simctl bootstatus "$udid" -b >/dev/null
# A fresh wallet each run: the simulator keychain survives app reinstalls.
xcrun simctl uninstall "$udid" com.karimbabasf.ion 2>/dev/null || true
xcrun simctl keychain "$udid" reset

code=0
TEST_RUNNER_SHOTS_DIR="$out/shots" xcodebuild test \
  -project Ion.xcodeproj -scheme IonMainnet -only-testing:IonUITests/G7MainnetProof \
  -destination "id=$udid" -derivedDataPath "$out/dd" >"$out/proof.log" 2>&1 || code=$?

grep -E "^G7 " "$out/proof.log" | cut -c1-300 || true
grep -E " error:|failed:|\*\* TEST|Test Case .* (passed|failed)" "$out/proof.log" | cut -c1-300 | tail -20 || true
container=$(xcrun simctl get_app_container "$udid" com.karimbabasf.ion data)
csv="$container/Documents/mainnet.latency.csv"
if [[ -f $csv ]]; then cp "$csv" "$out/mainnet.latency.csv"; else echo "no mainnet.latency.csv in the app"; code=1; fi
if ls "$out"/shots/g7-*.png >/dev/null 2>&1; then
  rm -f screenshots/g7-*.png(N)
  cp "$out"/shots/g7-*.png screenshots/
fi
[[ -f $out/mainnet.latency.csv ]] && python3 - "$out/mainnet.latency.csv" <<'EOF' || code=1
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1])))
ok = True
for kind, want in (("Approve", "Must deposit before performing actions. User: "), ("Market", "does not exist")):
    hits = [r for r in rows if r["kind"] == kind]
    for r in hits:
        named = r["signer"] and r["signer"].lower() in r["outcome"].lower()
        print(f"{kind}: signer {r['signer']} named by the venue: {'yes' if named else 'NO'} ({r['ms']} ms) {r['outcome']}")
        ok = ok and named and want in r["outcome"]
    ok = ok and bool(hits)
print("proof", "passed" if ok else "FAILED")
sys.exit(0 if ok else 1)
EOF
echo "proof run $([[ $code == 0 ]] && echo passed || echo failed), log $out/proof.log"
exit $code
