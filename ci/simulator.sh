#!/bin/bash
set -euo pipefail
export HOMEBREW_NO_AUTO_UPDATE=1
cd "$(dirname "$0")/.."
mkdir -p dist

# Discover TWO distinct simulator widths on the latest available iOS runtime:
#   1) Large Pro Max (430–440pt) for full unit + RTSP + Modern + Legacy Light/Dark verification
#   2) Compact iPhone (375pt SE/mini preferred, else 390–402pt standard iPhone) for compact Legacy Light/Dark verification
read -r promax_udid promax_name compact_udid compact_name < <(
  xcrun simctl list devices available -j | python3 -c '
import json, sys
sets = json.load(sys.stdin)["devices"]
candidates = []
for runtime, devices in sorted(sets.items(), reverse=True):
    if ".iOS-" not in runtime:
        continue
    iphones = [d for d in devices if d["name"].startswith("iPhone")]
    if iphones:
        candidates = iphones
        break
assert candidates, "No available iPhone simulator found"

def pick(preds):
    for pred in preds:
        for d in candidates:
            if pred(d["name"]):
                return d
    return candidates[0]

promax = pick([
    lambda n: "Pro Max" in n,
    lambda n: "Plus" in n,
    lambda n: "Air" in n,
    lambda n: True,
])
def not_promax(d): return d["udid"] != promax["udid"]
compact = None
for pred in [
    lambda d: not_promax(d) and "SE" in d["name"],
    lambda d: not_promax(d) and "mini" in d["name"].lower(),
    lambda d: not_promax(d) and "16e" in d["name"],
    lambda d: not_promax(d) and ("Pro Max" not in d["name"] and "Plus" not in d["name"] and "Air" not in d["name"] and "Pro" not in d["name"]),
    lambda d: not_promax(d) and ("Pro Max" not in d["name"] and "Plus" not in d["name"]),
    lambda d: not_promax(d),
]:
    hit = next((d for d in candidates if pred(d)), None)
    if hit:
        compact = hit
        break

c_udid = compact["udid"] if compact else "NONE"
c_name = (compact["name"] if compact else "NONE").replace(" ", "_")
p_name = promax["name"].replace(" ", "_")
print(promax["udid"], p_name, c_udid, c_name)
'
)

echo "Pass 1 (Large):   $promax_name ($promax_udid)"
echo "Pass 2 (Compact): $compact_name ($compact_udid)"

xcrun simctl bootstatus "$promax_udid" -b
if ! command -v mediamtx >/dev/null; then brew install mediamtx; fi
if ! command -v ffmpeg >/dev/null; then brew install ffmpeg; fi
rm -rf "$PWD/dist/Smoke.xcresult" "$PWD/dist/Smoke-compact.xcresult" "$PWD/dist/screenshots"
mkdir -p "$PWD/dist/screenshots/promax" "$PWD/dist/screenshots/compact"

# Build ONCE for simulator testing
xcodebuild build-for-testing -workspace PatrolCheckin.xcworkspace -scheme PatrolCheckin \
  -destination "platform=iOS Simulator,id=$promax_udid" \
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
trap 'kill "${rtsp_pid:-}" 2>/dev/null || true; if [ -n "${publisher_pid:-}" ]; then kill "$publisher_pid" 2>/dev/null || true; fi; rm -rf "$fixture_dir"' EXIT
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

# Pass 1: Full suite (Unit tests + RTSP camera tests + Modern + Legacy Light/Dark) on Pro Max
test_exit=0
xcodebuild test-without-building -workspace PatrolCheckin.xcworkspace -scheme PatrolCheckin \
  -destination "platform=iOS Simulator,id=$promax_udid" -parallel-testing-enabled NO \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 240 \
  -resultBundlePath "$PWD/dist/Smoke.xcresult" -derivedDataPath "$PWD/build/simulator" \
  2>&1 | tee "$PWD/dist/simulator.log" || test_exit=$?

if [ -d "$PWD/dist/Smoke.xcresult" ]; then
  xcrun xcresulttool export attachments --path "$PWD/dist/Smoke.xcresult" \
    --output-path "$PWD/dist/screenshots/promax" || echo "Could not export promax attachments."
fi

# Stop RTSP fixture & shut down Pro Max before Compact pass
kill "$publisher_pid" 2>/dev/null || true
kill "$rtsp_pid" 2>/dev/null || true
publisher_pid=""
rtsp_pid=""
xcrun simctl shutdown "$promax_udid" 2>/dev/null || true

# Pass 2: Compact iPhone (375pt / 390pt) Legacy Light/Dark + Login/Patrol visual verification (no rebuild!)
compact_exit=0
if [ "$compact_udid" != "NONE" ] && [ "$compact_udid" != "$promax_udid" ]; then
  xcrun simctl bootstatus "$compact_udid" -b
  xcodebuild test-without-building -workspace PatrolCheckin.xcworkspace -scheme PatrolCheckin \
    -destination "platform=iOS Simulator,id=$compact_udid" -parallel-testing-enabled NO \
    -test-timeouts-enabled YES -default-test-execution-time-allowance 180 \
    -only-testing:PatrolCheckinUITests/PatrolUITests/testLegacyChromeVisualAuditLight \
    -only-testing:PatrolCheckinUITests/PatrolUITests/testLegacyChromeVisualAuditDark \
    -only-testing:PatrolCheckinUITests/PatrolUITests/testLoginAndLocalPatrol \
    -resultBundlePath "$PWD/dist/Smoke-compact.xcresult" -derivedDataPath "$PWD/build/simulator" \
    2>&1 | tee "$PWD/dist/simulator-compact.log" || compact_exit=$?
  if [ -d "$PWD/dist/Smoke-compact.xcresult" ]; then
    xcrun xcresulttool export attachments --path "$PWD/dist/Smoke-compact.xcresult" \
      --output-path "$PWD/dist/screenshots/compact" || echo "Could not export compact attachments."
  fi
  xcrun simctl shutdown "$compact_udid" 2>/dev/null || true
fi

if [ "$test_exit" -ne 0 ]; then exit "$test_exit"; fi
exit "$compact_exit"
