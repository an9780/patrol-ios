#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
udid="$(xcrun simctl list devices available -j | python3 -c '
import json,sys
sets=json.load(sys.stdin)["devices"]
print(next(d["udid"] for runtime,devices in sorted(sets.items(), reverse=True)
           if ".iOS-" in runtime for d in devices if d["name"].startswith("iPhone")))
')"
xcrun simctl bootstatus "$udid" -b
xcodebuild test -workspace PatrolCheckin.xcworkspace -scheme PatrolCheckin \
  -destination "platform=iOS Simulator,id=$udid" -parallel-testing-enabled NO \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 180 \
  -resultBundlePath "$PWD/dist/Smoke.xcresult" -derivedDataPath "$PWD/build/simulator" \
  2>&1 | tee "$PWD/dist/simulator.log" || test_exit=$?
if [ -d "$PWD/dist/Smoke.xcresult" ]; then
  xcrun xcresulttool export attachments --path "$PWD/dist/Smoke.xcresult" \
    --output-path "$PWD/dist/screenshots" || echo "Could not export simulator attachments."
fi
exit "${test_exit:-0}"

