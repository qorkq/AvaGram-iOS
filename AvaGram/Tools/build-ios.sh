#!/usr/bin/env bash
# Run only in a freshly prepared source tree. No signing material is needed for an unsigned archive.
set -euo pipefail
cd "$(dirname "$0")/../.."
config="${1:?Supply a temporary Telegram build configuration}"
output="${2:?Supply an output directory}"
test -f "$config"
test -f AvaGram/RTC/LiveKitWebRTC.xcframework/Info.plist
test "$(git rev-parse HEAD)" = "$(cat AvaGram/Tools/pin.txt)"
umask 077
work=$(mktemp -d)
configuration=release_arm64
if test "${3:-}" = chat; then
  configuration=release_sim_arm64
  python3 AvaGram/Tools/prepare-chat.py
  git add --intent-to-add -- submodules/TelegramCore/Sources/AvaGram/AvaSimulatorChat.swift
else
  test ! -f submodules/TelegramCore/Sources/AvaGram/AvaSimulatorChat.swift
fi
rule=build-system/bazel-rules/rules_apple/apple/internal/ios_rules.bzl
td_rule=third-party/td/build-td-bazel.sh
cp "$td_rule" "$work/build-td-bazel.sh"
cp "$rule" "$work/ios_rules.bzl"
cp versions.json "$work/versions.json"
cp .bazelrc "$work/bazelrc"
cp build-system/Make/Make.py "$work/Make.py"
cp submodules/TelegramCore/BUILD "$work/TelegramCore.BUILD"
cleanup() {
  cp "$work/TelegramCore.BUILD" submodules/TelegramCore/BUILD
  cp "$work/build-td-bazel.sh" "$td_rule"
  cp "$work/ios_rules.bzl" "$rule"
  cp "$work/versions.json" versions.json
  cp "$work/bazelrc" .bazelrc
  cp "$work/Make.py" build-system/Make/Make.py
  rm -f build-input/configuration-repository/variables.bzl
  # Bazel's vendored Python distribution contains read-only directories.
  # The runner owns the disposable Bazel root. An EXIT hook must never replace
  # the build result or prevent upload of a verified IPA.
  if [[ "${GITHUB_ACTIONS:-}" != true ]]; then
    find -P "$work" -type d ! -perm -u+w -exec chmod u+w {} + || true
    rm -rf "$work" || echo "Could not remove every local Bazel cache entry" >&2
  fi
}
trap cleanup EXIT
python3 AvaGram/Tools/prepare-td.py "$td_rule"
python3 - "$rule" <<'PY'
from pathlib import Path
import sys
rule = Path(sys.argv[1])
s = rule.read_text()
prefix = 'if platform_prerequisites.platform.is_device:'
target = prefix + '\n        processor_partials.append(\n            partials.provisioning_profile_partial('
if target not in s:
    raise SystemExit("Review the pinned Apple rule before preparing an unsigned build.")
rule.write_text(s.replace(target, target.replace(prefix, 'if platform_prerequisites.platform.is_device and provisioning_profile:')))
# Device symbols for a private unsigned test build would exceed the hosted runner disk.
make = Path('build-system/Make/Make.py')
s = make.read_text().replace("'--apple_generate_dsym',", "'--noapple_generate_dsym',").replace("'--output_groups=+dsyms',", "")
make.write_text(s)
PY
cat >>.bazelrc <<'EOF'

# AvaGram device archive, distributed without credentials or unprovisioned plugins.
build --//Telegram:disableProvisioningProfiles
build --//Telegram:disableExtensions
build --features=disable_legacy_signing
# Four concurrent build actions on M2, preserving the two-worker Swift limit.
build --jobs=4
build --local_resources=memory=10500
build --worker_max_instances=2
build --copt=-g0
build --host_copt=-g0
build --@build_bazel_rules_swift//swift:copt=-gnone

EOF
if [[ "${AVAGRAM_INTEL_FALLBACK:-}" == 1 ]]; then
  [[ "${GITHUB_ACTIONS:-}" == true && "$(uname -m)" == x86_64 ]] || exit 2
  python3 - "$configuration" <<'PYINTEL'
import json, sys
from pathlib import Path
p = Path("versions.json")
values = json.loads(p.read_bytes())
if values["bazel"] != "9.2.0:dd466352a3e4d3581b8898740ee1ff208866ccbe25f8d367c5dcb950219587e6":
    sys.exit("Review the Bazel checksums after updating Telegram")
# Official bazelbuild release digest for the Intel host tool. The IPA still targets iPhone arm64.
values["bazel"] = "9.2.0:14c9bcb01303b38192e0e2895051c1bcf19bf89d7e416f5aeeeb48b6b624cfbf"
p.write_text(json.dumps(values))
if sys.argv[1] != "release_arm64":
    sys.exit("Use Xcode 27 for the simulator")
PYINTEL
elif [[ "${GITHUB_ACTIONS:-}" == true ]]; then
  # The standard ARM runner has 3 cores and 7 GiB of RAM.
  cat >>.bazelrc <<'EOF'
build --jobs=3
build --local_resources=memory=5500
build --worker_max_instances=1
EOF
fi
build_number="${AVAGRAM_BUILD_NUMBER:-$((70000 + ${GITHUB_RUN_NUMBER:-1}))}"
[[ "$build_number" =~ ^[0-9]{1,9}$ ]] || { echo "Invalid build number." >&2; exit 2; }
flags=()
# Opt in to an external Bazel disk cache. The ephemeral output base and
# credentials still disappear with the build workspace. Never share private
# build results with a public workflow, even if its environment is mis-set.
if [[ -n "${AVAGRAM_BAZEL_CACHE:-}" ]]; then
  [[ "$AVAGRAM_BAZEL_CACHE" == /* && "$AVAGRAM_BAZEL_CACHE" != / && ! -L "$AVAGRAM_BAZEL_CACHE" ]] || exit 2
  if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
    python3 - "$config" <<'PYCACHE'
import json, sys
from pathlib import Path
cfg = json.loads(Path(sys.argv[1]).read_bytes())
if (str(cfg.get("api_id")) != "1" or cfg.get("api_hash") != "0" * 32
        or cfg.get("bundle_id") != "com.example.AvaGram"):
    sys.exit("The shared cache is for placeholder-only builds.")
PYCACHE
  fi
  mkdir -p "$AVAGRAM_BAZEL_CACHE"
  flags+=(--cacheDir="$AVAGRAM_BAZEL_CACHE")
fi
xcode_version=$(xcodebuild -version)
case "$xcode_version" in
  "Xcode 27.1"$'\n'*) ;;
  "Xcode 27."*) flags+=(--overrideXcodeVersion) ;;
  "Xcode 26.6"*) [[ "${AVAGRAM_INTEL_FALLBACK:-}" == 1 ]] || exit 1; flags+=(--overrideXcodeVersion) ;;
  *) echo "Unexpected Xcode version." >&2; exit 1 ;;
esac
target_args=()
if [[ "${3:-}" == sync ]]; then
  # Keep the pinned model/runtime where available. A hosted Mac can ship
  # another iOS image. Only change the runner, never the suite or assertions.
  xcrun simctl list devices available -j > "$work/available.json"
  python3 - "$work/available.json" <<'PYSIM'
import json, re, sys
from pathlib import Path
choices = []
for runtime, devices in json.loads(Path(sys.argv[1]).read_text())["devices"].items():
    match = re.search(r"[.]iOS-([0-9]+)-([0-9]+)(?:-[0-9]+)?$", runtime)
    if not match:
        continue
    version = ".".join(match.groups())
    for device in devices:
        name = device["name"]
        if (not device.get("isAvailable") or not device.get("deviceTypeIdentifier")
                or not re.fullmatch(r"iPhone [A-Za-z0-9 +()-]+", name)):
            continue
        preference = {("iPhone 17", "26.5"): 0, ("iPhone 17", "27.1"): 1,
                      ("iPhone 18 Pro", "27.1"): 2}.get((name, version), 3)
        choices.append((preference, name, version))
if not choices:
    sys.exit("No iOS test runtime available")
_, name, version = min(choices)
path = Path("submodules/TelegramCore/BUILD")
text = path.read_text()
anchor = 'device_type = "iPhone 17",\n    os_version = "26.5",'
if text.count(anchor) != 1:
    sys.exit("Review the TelegramCore test runner")
path.write_text(text.replace(anchor, f'device_type = "{name}",\n    os_version = "{version}",'))
print(f"TelegramCore sync tests on {name} with iOS {version}")
PYSIM
  python3 -u build-system/Make/Make.py ${flags[@]+"${flags[@]}"} --bazelUserRoot="$work/bazel" \
    test --configurationPath="$config" --xcodeManagedCodesigning --suite sync
  exit 0
fi
if [[ "${3:-}" == td ]]; then
  target_args+=(--target=//AvaGram/Tests/TD:AvaTDCheck)
fi
python3 -u build-system/Make/Make.py ${flags[@]+"${flags[@]}"} --bazelUserRoot="$work/bazel" \
  build --continueOnError --configurationPath="$config" --xcodeManagedCodesigning \
  --configuration="$configuration" --buildNumber="$build_number" ${target_args[@]+"${target_args[@]}"}
if [[ "${3:-}" == td ]]; then
  python3 AvaGram/Tools/verify-td.py
  exit 0
fi
src=bazel-bin/Telegram/Telegram.ipa
test -s "$src"
mkdir -p "$output"
if test "$configuration" = release_sim_arm64; then
  AvaGram/Tools/record-chat.sh "$output"
else
  python3 AvaGram/Tools/verify-ipa.py "$src" "$output"
fi
df -h .
