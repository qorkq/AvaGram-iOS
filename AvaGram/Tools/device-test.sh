#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -f "$work/device-tests"; rmdir "$work"' EXIT
xcrun swiftc -parse-as-library -swift-version 5 -warnings-as-errors \
    submodules/TelegramCore/Sources/AvaGram/Ava{DeviceSecrets,Policies,Vault,TextDiff,ArchiveTools}.swift \
    submodules/TelegramUI/Sources/AvaGram/Ava{CallProtocol,Ringback}.swift \
    AvaGram/Tests/DeviceTests.swift -o "$work/device-tests"
"$work/device-tests"
