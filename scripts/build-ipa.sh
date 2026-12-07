#!/bin/sh
# Builds LunaTV.ipa for sideloading (Sideloadly etc. re-sign it with your Apple ID).
# The app is ad-hoc signed with its entitlements, so a re-signer keeps the app group (Top Shelf)
# and the per-user sign-in entitlement. Downloads LiveKitWebRTC into vendor/ if it's missing.
set -eu
cd "$(dirname "$0")/.."

LK_VERSION=150.7871.10
LK_SHA256=8a521ec9ce843b143310c92260077717d3ddb4df82c21f3d99da92c455b7dd60
if [ ! -d vendor/LiveKitWebRTC.xcframework ]; then
  zip="$(mktemp -d)/lkwebrtc.zip"
  curl -fL --retry 3 -o "$zip" "https://github.com/livekit/webrtc-xcframework/releases/download/$LK_VERSION/LiveKitWebRTC.xcframework.zip"
  echo "$LK_SHA256  $zip" | shasum -a 256 -c -
  mkdir -p vendor && unzip -q "$zip" -d vendor/ && rm "$zip"
fi

rm -rf build/ipa LunaTV.ipa
xcodebuild -project LunaTV.xcodeproj -scheme LunaTV -configuration Release -destination 'generic/platform=tvOS' \
  -derivedDataPath build/release CODE_SIGNING_ALLOWED=NO -quiet build

app=build/ipa/Payload/LunaTV.app
mkdir -p build/ipa/Payload
cp -R build/release/Build/Products/Release-appletvos/LunaTV.app "$app"
# Inside out: framework, extension, then the app.
codesign -f -s - "$app/Frameworks/LiveKitWebRTC.framework"
codesign -f -s - --entitlements LunaTVTopShelf/LunaTVTopShelf.entitlements "$app/PlugIns/LunaTVTopShelf.appex"
codesign -f -s - --entitlements LunaTV/LunaTV.entitlements "$app"
(cd build/ipa && zip -qry ../../LunaTV.ipa Payload)
echo "Built $(pwd)/LunaTV.ipa"
