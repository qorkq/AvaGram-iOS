#!/usr/bin/env bash
# Launch the full Telegram simulator target on a new disposable device.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
output="$1"
device=
record=
cleanup_chat() {
  if test -n "$record"; then kill -INT "$record" 2>/dev/null || true; wait "$record" || true; fi
  if test -n "$device"; then xcrun simctl shutdown "$device" || true; xcrun simctl delete "$device" || true; fi
  rm -rf "$work"
}
trap cleanup_chat EXIT
mkdir -p "$output"
unzip -q bazel-bin/Telegram/Telegram.ipa -d "$work"
app="$work/Payload/Telegram.app"
bundle=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Info.plist")
test -x "$app/Telegram"
xcrun vtool -show-build "$app/Telegram" | grep -i simulator
cp AvaGram/Tests/Fixtures/{Apollo17.jpg,Voice.ogg,RoundLayout.mp4} "$app/"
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
xcrun simctl ui "$device" appearance light
xcrun simctl io "$device" recordVideo --codec=h264 --force "$output/preview.mp4" > "$work/record.log" 2>&1 &
record=$!
for i in {1..100}; do if grep -q 'Recording started' "$work/record.log"; then break; fi; sleep 0.1; done
cat "$work/record.log"
data=$(xcrun simctl get_app_container "$device" "$bundle" data)
xcrun simctl launch "$device" "$bundle" --ui-test -AppleLanguages '(ru)' -AppleLocale ru_RU
wait_for_qa_phase() {
  local phase=$1
  for i in {1..720}; do
    if test -f "$data/Documents/qa-$phase"; then return 0; fi
    if compgen -G "$data/Documents/qa-timeout-*" >/dev/null; then break; fi
    sleep 0.25
  done
  echo "Timed out waiting for $phase"
  touch "$data/Documents/qa-timeout-$phase"
  return 1
}
capture_qa_phase() {
  local name=$1
  xcrun simctl io "$device" screenshot "$output/$name.png" || return 1
  test -s "$output/$name.png" || return 1
  touch "$data/Documents/captured-$name"
}
if wait_for_qa_phase before && capture_qa_phase before && wait_for_qa_phase after; then
  capture_qa_phase after
  xcrun simctl ui "$device" appearance dark
  sleep 3
  capture_qa_phase dark
  if wait_for_qa_phase voice-check; then capture_qa_phase voice; fi
  if wait_for_qa_phase quick; then
    xcrun simctl io "$device" screenshot "$output/quick-dark.png"
    xcrun simctl ui "$device" appearance light
    sleep 2
    capture_qa_phase quick
  fi
  if wait_for_qa_phase quick-open; then capture_qa_phase quick-open; fi
  if wait_for_qa_phase incoming-open; then
    xcrun simctl io "$device" screenshot "$output/incoming-light.png"
    xcrun simctl ui "$device" appearance dark
    sleep 2
    capture_qa_phase incoming-open
  fi
  if wait_for_qa_phase paired; then
    sleep 1
    xcrun simctl io "$device" screenshot "$output/paired-dark.png"
    xcrun simctl ui "$device" appearance light
    sleep 3
    capture_qa_phase paired
  fi
  if wait_for_qa_phase unlinked; then capture_qa_phase unlinked; fi
  if wait_for_qa_phase unpaired; then capture_qa_phase unpaired; fi
  for phase in quote history-archived extras-root extras-messages extras-mediaStories; do
    if ! wait_for_qa_phase "$phase"; then break; fi
    xcrun simctl ui "$device" appearance dark
    sleep 2
    xcrun simctl io "$device" screenshot "$output/$phase-dark.png"
    xcrun simctl ui "$device" appearance light
    sleep 2
    capture_qa_phase "$phase"
  done
  if wait_for_qa_phase gallery; then
    sleep 3
    capture_qa_phase gallery
    # A second launch creates its own isolated account and clean Postbox. The
    # first launch's QA acknowledgements are in the app's Documents folder.
    xcrun simctl terminate "$device" "$bundle"
    xcrun simctl launch "$device" "$bundle" --ui-test --ava-round-qa -AppleLanguages '(ru)' -AppleLocale ru_RU
    if wait_for_qa_phase round-before; then
      sleep 9
      capture_qa_phase round-before
      if wait_for_qa_phase round-after; then
        sleep 9
        capture_qa_phase round-after
        xcrun simctl ui "$device" appearance dark
        sleep 9
        capture_qa_phase round-after-dark
      fi
    fi
  fi
else
  xcrun simctl io "$device" screenshot "$output/timeout.png"
fi
kill -INT "$record" 2>/dev/null || true
wait "$record" || true
record=
find "$data/Documents" -maxdepth 1 -name 'qa-*' -exec basename {} \; | sort > "$output/phases.log"
cat "$output/phases.log"
failed=0
for phase in receipt-committed pair-isolation telegram-calls-disabled private-voice-route private-video-route ringback-verified quick-action quick-verified invalid-incoming-rejected incoming-verified decline-verified quick-removed paired unpaired quote-swipe quote-verified quote-payload quote-cancelled history-verified extras-root extras-messages extras-mediaStories round-before round-deleted round-after; do
  if ! test -f "$data/Documents/qa-$phase"; then echo "Missing $phase"; failed=1; fi
done
if grep -Eq '^qa-(projected-3-0|capture-timeout-.*|timeout-.*)$' "$output/phases.log"; then failed=1; fi
if test "$failed" -ne 0 || ! grep -Eq '^qa-visible-[34]$' "$output/phases.log" || ! test -f "$data/Documents/qa-verified" || \
   ! test -f "$data/Documents/qa-photo-verified" || ! test -f "$data/Documents/qa-emoji-verified" || ! test -f "$data/Documents/qa-communities-verified" || ! test -f "$data/Documents/qa-opacity-verified" || \
   ! test -f "$data/Documents/qa-voice-playing" || ! test -f "$data/Documents/qa-gallery"; then
  xcrun simctl spawn "$device" log show --last 90s --style compact --predicate 'process == "Telegram" AND (messageType == error OR messageType == fault)' 2>/dev/null \
    | cut -c1-245 | tail -25 || true
  python3 - "$HOME/Library/Logs/DiagnosticReports" "$data" <<'PY'
import json, sys
from pathlib import Path
for directory in [Path(sys.argv[1]),Path(sys.argv[2]).parents[4]/"Library/Logs/CrashReporter"]:
    for path in sorted(directory.glob("Telegram*.ips"))[-2:]:
        try:
            obj=json.loads(path.read_text().split("\n",1)[1])
            print("Simulator exception", obj.get("exception",{}), str(obj.get("termination"))[:300])
            for t in obj["threads"]:
                if t.get("triggered"):
                    print([f.get("symbol","unknown")[:160] for f in t["frames"][:12]])
        except Exception as e:
            print(type(e).__name__)
PY
  echo "Check the full chat, archived media playback and gallery phases in phases.log."
  exit 1
fi
test -s "$output/preview.mp4"
for shot in before after quote history-archived extras-root extras-messages extras-mediaStories round-before round-after round-after-dark; do
  test -s "$output/$shot.png"
done
echo "PASS • Telegram chat, inline custom emoji, opacity, group, topic and channel revisions, photo, voice, document, AvaCall pairing and outgoing ringback, swipe reply, local payload, history and extras settings and archived video timeline"
