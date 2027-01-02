#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
AvaGram/Tools/device-test.sh
ios_sdk=$(xcrun --sdk iphoneos --show-sdk-path)
xcrun --sdk iphoneos swiftc -swift-version 5 -parse-as-library -typecheck -warnings-as-errors \
    -sdk "$ios_sdk" -target arm64-apple-ios15.0 -F AvaGram/RTC/LiveKitWebRTC.xcframework/ios-arm64 \
    submodules/TelegramCore/Sources/AvaGram/Ava{DeviceSecrets,LiveRules,Policies,Vault,TextDiff,ArchiveTools}.swift \
    submodules/GalleryUI/Sources/AvaMediaActions.swift \
    submodules/TelegramUI/Sources/AvaGram/*.swift
