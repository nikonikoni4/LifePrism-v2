#!/usr/bin/env bash
# Run after xcodegen generate in ios/. Never boot the user's existing simulator.
set -euo pipefail
cd "$(dirname "$0")/../ios"
runtime=$(xcrun simctl list runtimes -j | python3 -c '
import json, sys
ios = [r for r in json.load(sys.stdin)["runtimes"]
       if r["isAvailable"] and r["name"].startswith("iOS 18.")]
if not ios:
    raise SystemExit("Install the Xcode 16 iOS 18 simulator runtime.")
print(max(ios, key=lambda r: tuple(map(int, r["version"].split("."))))["identifier"])
')
device=$(xcrun simctl create "LifePrism-Navigation-$$" com.apple.CoreSimulator.SimDeviceType.iPhone-16 "$runtime")
trap 'xcrun simctl shutdown "$device" || true; xcrun simctl delete "$device"' EXIT
xcrun simctl boot "$device"
mkdir -p build
result="build/Navigation.xcresult"
if [[ -e "$result" ]]; then result="build/Navigation-$$.xcresult"; fi
xcodebuild test -project LifePrism.xcodeproj -scheme NavigationTests \
    -destination "platform=iOS Simulator,id=$device" -parallel-testing-enabled NO \
    -derivedDataPath build/NavigationDerivedData -resultBundlePath "$result"
xcrun xcresulttool get test-results summary --path "$result" | python3 -c '
import json, sys
result = json.load(sys.stdin)
passed, total = result["passedTests"], result["totalTestCount"]
print(f"iOS edge swipe: {passed}/{total} passed")
if not total or passed != total or result["skippedTests"] or result["result"] != "Passed":
    raise SystemExit("Navigation tests must all run and pass")
'
