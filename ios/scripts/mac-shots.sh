#!/bin/zsh
# Every Mac screen for design review (the Mac twin of shots.sh): builds IonMac in Debug, opens it
# once per state with -ionShot (and -ionFixtures for the funded-account samples), and captures the
# window with whatever popover or sheet it has open. Sends no order; the trading key stays locked.
# Needs an unlocked screen and a vault key on this Mac (create one in the app first).
# Usage: scripts/mac-shots.sh <out-dir>
set -euo pipefail
out=${1:?usage: mac-shots.sh <out-dir>}
mkdir -p $out
root=${0:A:h:h}
dd=${TMPDIR:-/tmp/}ion-mac-shots
xcodebuild -project $root/Ion.xcodeproj -scheme IonMac -configuration Debug -derivedDataPath $dd build -quiet
app=$dd/Build/Products/Debug/Ion.app

# Window bounds of the app's main window, in screen points: "x,y,w,h".
bounds=$dd/bounds
if [[ ! -x $bounds ]]; then
  cat > $dd/bounds.swift <<'SWIFT'
import CoreGraphics
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]
let main = list.filter { ($0[kCGWindowOwnerName as String] as? String) == "Ion" && ($0[kCGWindowLayer as String] as? Int) == 0 }
    .max { (($0[kCGWindowBounds as String] as! [String: Double])["Width"]!) < (($1[kCGWindowBounds as String] as! [String: Double])["Width"]!) }
if let b = main?[kCGWindowBounds as String] as? [String: Double] {
    print("\(Int(b["X"]!)),\(Int(b["Y"]!)),\(Int(b["Width"]!)),\(Int(b["Height"]!))")
}
SWIFT
  swiftc -O $dd/bounds.swift -o $bounds
fi

shot() {
  local name=$1; shift
  open -n $app --args -ionNoUnlock "$@"
  sleep 15
  local rect=$($bounds)
  [[ -n $rect ]] && screencapture -x -R$rect $out/$name.png || print "no window for $name"
  pkill -f "$app/Contents/MacOS/Ion" || true
  sleep 1
}

shot 02-trade-empty
shot 03-trade-fixtures -ionFixtures
shot 04-ticket-limit-hidden-stop -ionFixtures -ionShot ticket
shot 05-stop-refused -ionFixtures -ionShot refused
shot 06-market-picker -ionShot picker
shot 07-margin-popover -ionFixtures -ionShot leverage
shot 08-add-hidden-stop -ionFixtures -ionShot stop
shot 09-open-orders -ionFixtures -ionShot orders
shot 10-hidden-stops -ionFixtures -ionShot stops
shot 11-wallet-closed -ionFixtures -ionShot nowallet
shot 12-margin-per-coin -ionShot levels
shot 13-backup -ionShot backup
print "shots in $out"
