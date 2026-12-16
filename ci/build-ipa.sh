#!/bin/bash
set -euo pipefail
export HOMEBREW_NO_AUTO_UPDATE=1
cd "$(dirname "$0")/.."
if ! command -v xcodegen >/dev/null; then brew install xcodegen; fi
if ! command -v pod >/dev/null; then brew install cocoapods; fi
xcodebuild -version
xcodegen --version
xcodegen generate --spec project.yml
pod install
xcodebuild -list -workspace PatrolCheckin.xcworkspace
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
out="$PWD/dist"
mkdir -p "$out" "$stage/Payload"
xcodebuild -workspace PatrolCheckin.xcworkspace -scheme PatrolCheckin \
  -configuration Release -destination 'generic/platform=iOS' -sdk iphoneos \
  -derivedDataPath "$stage/products" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" build
app="$stage/products/Build/Products/Release-iphoneos/PatrolCheckin.app"
info="$app/Info.plist"
revision="$(git rev-parse HEAD 2>/dev/null || echo unknown)"
plutil -replace PatrolBuildRevision -string "$revision" "$info"
plutil -lint "$info"
test "$(plutil -extract CFBundleIdentifier raw "$info")" = "com.patrol.checkin"
test "$(plutil -extract DTPlatformName raw "$info")" = "iphoneos"
exe="$(plutil -extract CFBundleExecutable raw "$info")"
test -x "$app/$exe"
xcrun lipo "$app/$exe" -verify_arch arm64
test -s "$app/Assets.car"
# 校验 iOS 15 兼容基线：ActivityKit 必须弱链接，绝不可强链接导致 iOS 15 冷启动 dyld 闪退
if otool -L "$app/$exe" | grep -q "ActivityKit.framework/ActivityKit" && ! otool -L "$app/$exe" | grep "ActivityKit.framework/ActivityKit" | grep -qi "weak"; then
  echo "ERROR: ActivityKit is hard-linked (will crash on iOS 15)!"
  otool -L "$app/$exe" | grep ActivityKit
  exit 1
fi
test -d "$app/PlugIns/PatrolAlarmWidgets.appex"
ditto "$app" "$stage/Payload/PatrolCheckin.app"
(cd "$stage" && /usr/bin/zip -qr -y "$stage/current.ipa" Payload)
unzip -tq "$stage/current.ipa"
cp "$stage/current.ipa" "$out/PatrolCheckin-unsigned.ipa"
version="$(plutil -extract CFBundleShortVersionString raw "$info")"
(cd "$out" && /usr/bin/zip -q -0 "Operations-Management-${version}.zip" PatrolCheckin-unsigned.ipa)
ditto -c -k --keepParent PatrolCheckin.xcodeproj "$out/XcodeProject.zip"
(cd "$out" && shasum -a 256 PatrolCheckin-unsigned.ipa > SHA256.txt)
printf '%s\n' "$revision" > "$out/commit.txt"

