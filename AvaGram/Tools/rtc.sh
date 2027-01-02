#!/usr/bin/env bash
# Extract only the device library and metadata needed by the arm64 build.
set -euo pipefail
cd "$(dirname "$0")/../RTC"
version=150.7871.10
sha=8a521ec9ce843b143310c92260077717d3ddb4df82c21f3d99da92c455b7dd60
artifact="LiveKitWebRTC.xcframework"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
curl -fLsS --retry 4 --retry-all-errors --connect-timeout 30 \
  "https://github.com/livekit/webrtc-xcframework/releases/download/$version/$artifact.zip" -o "$work/sdk.zip"
echo "$sha  $work/sdk.zip" | shasum -a 256 -c -
slices=("$artifact/Info.plist" "$artifact/ios-arm64/*")
if [[ ${1:-} == visual || ${1:-} == chat || ${1:-} == sync || ${1:-} == relay ]]; then slices+=("$artifact/ios-*-simulator/*"); fi
unzip -qo "$work/sdk.zip" "${slices[@]}" -d "$work"
test -f "$work/$artifact/ios-arm64/LiveKitWebRTC.framework/LiveKitWebRTC"
test ! -e "$artifact" || mv "$artifact" "$work/prior.xcframework"
mv "$work/$artifact" .
file "$artifact/ios-arm64/LiveKitWebRTC.framework/LiveKitWebRTC"
