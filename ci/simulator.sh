#!/bin/bash
set -euo pipefail
export HOMEBREW_NO_AUTO_UPDATE=1
cd "$(dirname "$0")/.."
mkdir -p dist
udid="$(xcrun simctl list devices available -j | python3 -c '
import json,sys
sets=json.load(sys.stdin)["devices"]
print(next(d["udid"] for runtime,devices in sorted(sets.items(), reverse=True)
           if ".iOS-" in runtime for d in devices if d["name"].startswith("iPhone")))
')"
xcrun simctl bootstatus "$udid" -b
if ! command -v mediamtx >/dev/null; then brew install mediamtx; fi
if ! command -v ffmpeg >/dev/null; then brew install ffmpeg; fi
rm -rf "$PWD/dist/Smoke.xcresult" "$PWD/dist/screenshots"
xcodebuild build-for-testing -workspace PatrolCheckin.xcworkspace -scheme PatrolCheckin \
  -destination "platform=iOS Simulator,id=$udid" \
  -derivedDataPath "$PWD/build/simulator" \
  2>&1 | tee "$PWD/dist/simulator-build.log"
fixture_dir="$(mktemp -d)"
cat > "$fixture_dir/mediamtx.yml" <<'YAML'
rtspAddress: 127.0.0.1:18554
rtspTransports: [tcp]
rtmp: no
hls: no
webrtc: no
srt: no
paths:
  patrol-fixture: {}
YAML
mediamtx "$fixture_dir/mediamtx.yml" > dist/rtsp-fixture.log 2>&1 &
rtsp_pid=$!
trap 'kill "$rtsp_pid" 2>/dev/null || true; if [ -n "${publisher_pid:-}" ]; then kill "$publisher_pid" 2>/dev/null || true; fi; rm -rf "$fixture_dir"' EXIT
for _ in {1..20}; do
  if nc -z 127.0.0.1 18554; then break; fi
  sleep 1
done
if ! nc -z 127.0.0.1 18554; then
  cat dist/rtsp-fixture.log || true
  exit 1
fi
ffmpeg -loglevel error -re -f lavfi -i color=c=green:s=320x180:r=15 -an \
  -c:v libx264 -preset ultrafast -tune zerolatency -g 15 -pix_fmt yuv420p \
  -f rtsp -rtsp_transport tcp rtsp://127.0.0.1:18554/patrol-fixture > dist/rtsp-publisher.log 2>&1 &
publisher_pid=$!
for _ in {1..20}; do
  if grep -q "is publishing to path 'patrol-fixture'" dist/rtsp-fixture.log; then break; fi
  sleep 1
done
if ! grep -q "is publishing to path 'patrol-fixture'" dist/rtsp-fixture.log; then
  cat dist/rtsp-fixture.log dist/rtsp-publisher.log
  exit 1
fi
xcodebuild test-without-building -workspace PatrolCheckin.xcworkspace -scheme PatrolCheckin \
  -destination "platform=iOS Simulator,id=$udid" -parallel-testing-enabled NO \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 240 \
  -resultBundlePath "$PWD/dist/Smoke.xcresult" -derivedDataPath "$PWD/build/simulator" \
  2>&1 | tee "$PWD/dist/simulator.log" || test_exit=$?
if [ -d "$PWD/dist/Smoke.xcresult" ]; then
  xcrun xcresulttool export attachments --path "$PWD/dist/Smoke.xcresult" \
    --output-path "$PWD/dist/screenshots" || echo "Could not export simulator attachments."
fi
exit "${test_exit:-0}"

