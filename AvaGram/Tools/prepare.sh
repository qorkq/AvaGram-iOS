#!/usr/bin/env bash
# Reconstruct the editable iOS fork in a clean destination from a pinned, public source tree.
set -euo pipefail
cd "$(dirname "$0")/../.."
dest="${1:?Usage: prepare.sh /absolute/path/to/new/folder}"
test ! -e "$dest" || { echo "Destination already exists" >&2; exit 2; }
pin=$(cat AvaGram/Tools/pin.txt)
git init -q "$dest"
git -C "$dest" remote add origin https://github.com/TelegramMessenger/Telegram-iOS.git
git -C "$dest" fetch --no-tags --depth=1 origin "$pin"
git -C "$dest" -c advice.detachedHead=false checkout -q --detach FETCH_HEAD
test "$(git -C "$dest" rev-parse HEAD)" = "$pin"
git -C "$dest" submodule sync --recursive
for attempt in 1 2 3; do
  git -C "$dest" -c protocol.version=2 submodule update --init --recursive --depth 1 --jobs 4 && break
  test "$attempt" != 3 || exit 1
done
# The private GitHub checkout contains the overlay only. A developer can also
# run this script from a sparse Telegram fork without archiving all upstream blobs.
# Only committed paths are eligible. Local invites and signing material never enter it.
if git cat-file -e HEAD:versions.json 2>/dev/null; then
  git merge-base --is-ancestor "$pin" HEAD || { echo "This checkout is not based on the pinned Telegram release." >&2; exit 1; }
  git diff --cached --quiet -- AvaGram Telegram submodules third-party/ZipArchive || { echo "Commit staged changes before preparing a local build." >&2; exit 1; }
  git diff --name-only -z --no-renames --diff-filter=AM "$pin" HEAD -- AvaGram Telegram submodules third-party/ZipArchive |
    git checkout-index --force --prefix="$dest/" --stdin -z
  test -f "$dest/AvaGram/Tools/build-ios.sh"
else
  git archive --format=tar HEAD -- AvaGram Telegram submodules third-party/ZipArchive | tar -xf - -C "$dest"
fi
git -C "$dest" add --intent-to-add -- submodules/TelegramCore/Sources/AvaGram submodules/TelegramUI/Sources/AvaGram
