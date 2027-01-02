#!/usr/bin/env bash
# An isolated, short-lived UI test host. The fixture never logs into Telegram or places calls.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
output="${1:?Supply an output folder}"
device=
record=
cleanup_visual() {
  if test -n "$record"; then kill -INT "$record" 2>/dev/null || true; wait "$record" || true; fi
  if test -n "$device"; then xcrun simctl shutdown "$device" || true; xcrun simctl delete "$device" || true; fi
  rm -rf "$work"
}
trap cleanup_visual EXIT
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
arch=$(uname -m)
case "$arch" in arm64|x86_64) ;; *) echo "Unsupported simulator host" >&2; exit 2 ;; esac
slice=$(find AvaGram/RTC/LiveKitWebRTC.xcframework -maxdepth 1 -name 'ios-*-simulator' -type d | head -1)
test -d "$slice"
xcrun lipo "$slice/LiveKitWebRTC.framework/LiveKitWebRTC" -verify_arch "$arch"
app="$work/AvaGramVisual.app"
bundle=com.example.AvaGram.VisualChecks
mkdir -p "$output" "$app/Frameworks"
cp -R "$slice/LiveKitWebRTC.framework" "$app/Frameworks/"
python3 - "$app/Info.plist" "$bundle" <<'PY'
import plistlib, sys
info = dict(CFBundleIdentifier=sys.argv[2], CFBundleExecutable="AvaGramVisual", CFBundleName="AvaGramVisual",
    CFBundleDisplayName="AvaGram", MinimumOSVersion="15.0", CFBundlePackageType="APPL",
    CFBundleShortVersionString="1.0", CFBundleVersion="1", CFBundleSupportedPlatforms=["iPhoneSimulator"],
    UIDeviceFamily=[1], UILaunchScreen={}, NSFaceIDUsageDescription="Test access",
    UIApplicationSceneManifest={"UIApplicationSupportsMultipleScenes":False,"UISceneConfigurations":{}})
with open(sys.argv[1],"wb") as file: plistlib.dump(info,file)
PY
# The standalone simulator has no enrollment and makes no network request.
# Replace only the transport result in the ephemeral copy. Production source,
# server selection, cancellation and the real UIKit editor remain unchanged.
mkdir "$work/ui"
cp submodules/TelegramUI/Sources/AvaGram/*.swift "$work/ui/"
python3 - "$work/ui/AvaCallClient.swift" <<'PYHOST'
from pathlib import Path
import sys
p = Path(sys.argv[1])
text = p.read_text()
before = "try await AvaCallTransport.check(host: host, device: expected)"
assert text.count(before) == 1
p.write_text(text.replace(before, "try await VisualDelegate.checkFixture(host, device: expected)"))
PYHOST
xcrun --sdk iphonesimulator swiftc -swift-version 5 -parse-as-library -warnings-as-errors \
   -target "${arch}-apple-ios15.0-simulator" -sdk "$sdk" -F "$slice" -module-name AvaGramVisual \
   -Xlinker -rpath -Xlinker '@executable_path/Frameworks' \
   submodules/TelegramCore/Sources/AvaGram/Ava{DeviceSecrets,LiveRules,Policies,Vault,TextDiff,ArchiveTools}.swift \
    submodules/GalleryUI/Sources/AvaMediaActions.swift \
    "$work"/ui/*.swift AvaGram/Tests/VisualApp.swift -o "$app/AvaGramVisual"
codesign --force --sign - "$app/Frameworks/LiveKitWebRTC.framework"
codesign --force --sign - "$app"
# Xcode 27 ships model-specific runtimes. Choose a pair already known to be compatible.
xcrun simctl list devices available -j > "$work/devices.json"
python3 - "$work/devices.json" > "$work/pair" <<'PYDEVICE'
import json, sys
pairs = []
for runtime, devices in json.load(open(sys.argv[1]))["devices"].items():
    if ".iOS-" not in runtime:
        continue
    for device in devices:
        name = device["name"]
        if not name.startswith("iPhone") or not device.get("isAvailable") or not device.get("deviceTypeIdentifier"):
            continue
        priority = {"iPhone 17 Pro":0, "iPhone 18 Pro":1, "iPhone 17":2, "iPhone 16 Pro":3}.get(name, 10)
        pairs.append((priority, runtime, device["deviceTypeIdentifier"]))
if not pairs:
    sys.exit("No iOS runtime is installed on this runner.")
_, runtime, kind = sorted(pairs)[0]
print(runtime, kind)
PYDEVICE
read -r runtime kind < "$work/pair"
echo "Checking $kind with $runtime"
created=$(xcrun simctl create "AvaGram private QA" "$kind" "$runtime")
device=$created
xcrun simctl boot "$device"
xcrun simctl bootstatus "$device" -b
xcrun simctl install "$device" "$app"
xcrun simctl io "$device" recordVideo --codec=h264 --force "$output/preview.mp4" > "$work/record.log" 2>&1 &
record=$!
for i in {1..100}; do if grep -q 'Recording started' "$work/record.log"; then break; fi; sleep 0.1; done
cat "$work/record.log"
xcrun simctl launch "$device" "$bundle"
data=$(xcrun simctl get_app_container "$device" "$bundle" data)
for i in {1..240}; do
  if test -f "$data/Documents/qa-ok" || test -f "$data/Documents/qa-failed"; then break; fi
  sleep 1
done
kill -INT "$record"
wait "$record" || true
record=
cat "$work/record.log"
test -s "$output/preview.mp4"
if test -f "$data/Documents/qa-progress"; then
  cat "$data/Documents/qa-progress"
else
  echo "No scene progress recorded before the timeout." >&2
fi
test -f "$data/Documents/qa-ok" || { echo "The test host failed to reach its last screen."; exit 1; }
echo "PASS • real UIKit settings, archive, history, call screen and dismissal on $runtime"
