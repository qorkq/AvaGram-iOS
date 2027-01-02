#!/usr/bin/env bash
# Fast checks for the public iPhone overlay. No API credentials, device signing
# or installed simulator are needed. The complete app still needs an iOS build.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
base=$(cat AvaGram/Tools/pin.txt)
[[ "$base" =~ ^[0-9a-f]{40}$ ]]
model=submodules/TelegramUI/Components/DualVideoMessage/DualRoundVideoModel
if git cat-file -e HEAD:versions.json 2>/dev/null; then
    # In a developer's sparse checkout use the actual sources from the pin.
    git archive "$base" -- "$model" | tar -xf - -C "$work"
    git diff --name-only --no-renames --diff-filter=AM -z "$base" HEAD -- submodules Telegram > "$work/changes"
else
    # Fetch only the host model, without the rest of the Telegram tree or dependencies.
    git init -q "$work/upstream"
    git -C "$work/upstream" remote add origin https://github.com/TelegramMessenger/Telegram-iOS.git
    git -C "$work/upstream" -c protocol.version=2 fetch -q --no-tags --no-recurse-submodules --depth=1 --filter=blob:none origin "$base"
    test "$(git -C "$work/upstream" rev-parse FETCH_HEAD)" = "$base"
    git -C "$work/upstream" -c advice.detachedHead=false checkout -q FETCH_HEAD -- "$model"
    mkdir -p "$work/$(dirname "$model")"
    cp -R "$work/upstream/$model" "$work/$model"
    git ls-files -z -- submodules Telegram > "$work/changes"
fi
python3 -B - "$work" "$model" <<'PY'
from pathlib import Path
import shutil, subprocess, sys
work = Path(sys.argv[1])
model = Path(sys.argv[2])
paths = [Path(p) for p in (work / "changes").read_text().split("\0") if p]
swift = []
for p in paths:
    if p.is_absolute() or ".." in p.parts or p.is_symlink() or not p.is_file():
        raise SystemExit("Unexpected overlay entry")
    if model in p.parents:
        (work / p).parent.mkdir(exist_ok=True, parents=True)
        shutil.copyfile(p, work / p)
    if p.suffix == ".swift":
        swift.append(p)
assert swift and list((work / model / "Tests").glob("*.swift"))
subprocess.run(["xcrun", "swiftc", "-frontend", "-parse", *swift], check=True)
print(f"Verified the syntax of {len(swift)} Swift overlay files")
PY
python3 -B AvaGram/Tests/cache_subset_test.py
AvaGram/Tools/device-test.sh
cat > "$work/$model/Package.swift" <<'SWIFT'
// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "RoundVideoChecks",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "DualRoundVideoModel", path: "Sources"),
        .testTarget(name: "DualRoundVideoModelTests", dependencies: ["DualRoundVideoModel"], path: "Tests")
    ]
)
SWIFT
xcrun swift test --package-path "$work/$model" -c release -j 3
