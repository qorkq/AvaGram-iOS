#!/usr/bin/env bash
# Manual build using Xcode 27.1 or the explicit GitHub Intel fallback. Uses an isolated checkout,
# so the original project and any installed simulators stay untouched.
set -euo pipefail
umask 077
cd "$(dirname "$0")/../.."
mode="${1:-}"
case "$mode" in
  chat|td|ipa|sync) ;;
  *) echo "Usage: $0 chat|td|ipa|sync /absolute/path/to/output" >&2; exit 2 ;;
esac
out="${2:?Choose an output directory}"
[[ "$out" == /* ]] || { echo "Use an absolute output path." >&2; exit 2; }
if [[ -n "${CM_BUILD_ID:-}" ]]; then
  [[ "${CM_BRANCH:-}" == main && "${CM_PULL_REQUEST:-false}" != true && -z "${CM_PULL_REQUEST_NUMBER:-}" ]] || { echo "Use the main branch." >&2; exit 2; }
fi
if [[ "$mode" == chat || "$mode" == td || "$mode" == sync ]]; then
  export API_ID=1 API_HASH=00000000000000000000000000000000
fi
python3 AvaGram/Tools/configure.py
if [[ "${AVAGRAM_INTEL_FALLBACK:-}" == 1 ]]; then
  [[ "${GITHUB_ACTIONS:-}" == true && "$(uname -m)" == x86_64 && "$mode" == ipa ]] || exit 2
  required='26\.6'
else
  test "$(uname -m)" = arm64 || { echo "This build requires Apple silicon." >&2; exit 2; }
  required='27\.1'
fi
if ! version=$(xcodebuild -version 2>/dev/null) || ! grep -Eq "^Xcode $required([. ]|$)" <<<"$version"; then
  echo "Check the selected Xcode version on the build Mac. Installing an existing IPA does not require Xcode." >&2
  exit 2
fi
if [[ "$mode" == chat || "$mode" == sync ]]; then
  xcrun simctl list devices available | grep 'iPhone' >/dev/null || { echo "No iPhone simulator runtime found." >&2; exit 2; }
fi

# Keep socket paths short even on a hosted Mac with a long per-user TMPDIR.
scratch=$(mktemp -d "/private/tmp/avagram-build.XXXXXXXX")
cleanup_build() {
  # Only the private scratch directory created above, never the source or output.
  if [[ -d "$scratch" && "$scratch" == */avagram-build.???????? ]]; then
    find -P "$scratch" -type d ! -perm -u+w -exec chmod u+w {} + || true
    rm -rf "$scratch" || echo "Some temporary build files could not be removed." >&2
  fi
}
trap cleanup_build EXIT
export RUNNER_TEMP="$scratch"
export TMPDIR="$scratch"
python3 AvaGram/Tools/configure.py "$scratch/avagram-build.json"
unset API_ID API_HASH
number="${PROJECT_BUILD_NUMBER:-${BITRISE_BUILD_NUMBER:-1}}"
[[ "$number" =~ ^[0-9]{1,7}$ ]] || { echo "Invalid build number." >&2; exit 2; }
export AVAGRAM_BUILD_NUMBER="$((80000 + 10#$number))"

# Xcode can provide a metal launcher even when the optional compiler is absent.
# Exercise the same device target as Telegram's camera shaders before fetching
# the full source tree. Only install Apple components on disposable hosted workers.
if [[ "$mode" != td && ( -n "${CM_BUILD_ID:-}" || "${GITHUB_ACTIONS:-}" == true ) ]]; then
  cat >"$scratch/probe.metal" <<'METAL'
#include <metal_stdlib>
using namespace metal;
kernel void probe(device uint *out [[buffer(0)]], uint i [[thread_position_in_grid]]) {
    out[i] = i;
}
METAL
  check_metal() {
    xcrun --sdk iphoneos metal -c -target air64-apple-ios15.0 -ffast-math \
      -o "$scratch/probe.air" "$scratch/probe.metal" &&
    xcrun --sdk iphoneos metallib "$scratch/probe.air" -o "$scratch/probe.metallib" &&
    test -s "$scratch/probe.metallib"
  }
  if ! check_metal >/dev/null 2>&1; then
    echo "Installing the Apple Metal Toolchain on the build worker."
    if ! xcodebuild -downloadComponent metalToolchain 2>&1 | tee "$scratch/metal-download.log"; then
      echo "Retrying the Apple component download once."
      sleep 5
      xcodebuild -downloadComponent metalToolchain 2>&1 | tee "$scratch/metal-download.log"
    fi
    xcrun --kill-cache || true
    if ! check_metal; then
      echo "Using the Apple toolchain directly from the downloaded image."
      python3 AvaGram/Tools/prepare-metal.py extract "$scratch" || {
        echo "The Metal compiler or linker is still unavailable." >&2
        exit 2
      }
    fi
  fi
  echo "PASS Metal shader compilation and linking for iPhone"
fi

# When enabled by the private device workflow, exercise the actual settings,
# detail and export views in a disposable Simulator while fetching upstream.
# No login, real messages or signing secrets enter the visual test host.
visual_pid=
if [[ "$mode" == ipa && "${AVAGRAM_VERIFY_UI:-}" == 1 && -n "${CM_BUILD_ID:-}" ]]; then
  mkdir -p "$out"
  (
    set -e
    AvaGram/Tools/rtc.sh visual
    AvaGram/Tools/visual.sh "$out"
  ) >"$out/visual-check.log" 2>&1 &
  visual_pid=$!
fi
AvaGram/Tools/prepare.sh "$scratch/telegram"
if [[ -d "$scratch/Metal.xctoolchain" ]]; then
  python3 AvaGram/Tools/prepare-metal.py configure "$scratch"
fi
if [[ -n "$visual_pid" ]]; then
  if wait "$visual_pid"; then
    echo "PASS Simulator archive, revision list and export menu"
  else
    echo "Simulator check incomplete. Review visual-check.log separately from device packaging." >&2
    tail -n 12 "$out/visual-check.log" >&2
  fi
fi
(
  cd "$scratch/telegram"
  if [[ -n "$visual_pid" && -d "$OLDPWD/AvaGram/RTC/LiveKitWebRTC.xcframework" ]]; then
    mv "$OLDPWD/AvaGram/RTC/LiveKitWebRTC.xcframework" AvaGram/RTC/
  else
    AvaGram/Tools/rtc.sh "$mode"
  fi
  AvaGram/Tools/check-ios.sh
  if [[ "${AVAGRAM_INTEL_FALLBACK:-}" == 1 ]]; then
    python3 AvaGram/Tools/prepare-sdk26.py
  fi
  if [[ "$mode" == chat ]]; then
    # prepare-chat.py requires both this sentinel and the isolated checkout path.
    touch "$scratch/.avagram-chat-test"
  fi
  AvaGram/Tools/build-ios.sh "$scratch/avagram-build.json" "$out" "$mode"
)
