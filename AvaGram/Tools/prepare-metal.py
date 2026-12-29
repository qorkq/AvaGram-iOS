"""Use Xcode's own downloaded Metal tools if its launchers cannot locate them."""
from hashlib import sha256
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile


def extract(work):
    log = (work / "metal-download.log").read_text()
    images = re.findall(
        r"Downloaded asset to: (/System/Library/AssetsV2/com_apple_MobileAsset_MetalToolchain/"
        r"[0-9a-fA-F]+\.asset/AssetData/Restore/[\w.-]+\.dmg)", log)
    if images and Path(images[-1]).is_file():
        image = Path(images[-1])
    else:
        # Some Xcode versions return only a status for a previously cached asset.
        export = work / "metal-export"
        export.mkdir()
        subprocess.run(["xcodebuild", "-downloadComponent", "metalToolchain",
                        "-exportPath", export], check=True)
        [image] = list(export.rglob("*.dmg"))

    dest = work / "Metal.xctoolchain"
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
        mount = Path(tmp) / "volume"
        mount.mkdir()
        subprocess.run(["hdiutil", "attach", "-readonly", "-nobrowse",
                        "-mountpoint", mount, image], check=True)
        try:
            shutil.copytree(mount / "Metal.xctoolchain", dest, symlinks=True)
        finally:
            subprocess.run(["hdiutil", "detach", mount], check=True)

    # Test the actual executables with the same flags used by rules_apple.
    sdk = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], text=True).strip()
    env = dict(os.environ, SDKROOT=sdk)
    tools = dest / "usr/bin"
    air, lib = work / "direct.air", work / "direct.metallib"
    subprocess.run([tools / "metal", "-c", "-target", "air64-apple-ios15.0", "-ffast-math",
                    "-o", air, work / "probe.metal"], check=True, env=env)
    subprocess.run([tools / "metallib", "-o", lib, air], check=True, env=env)
    if lib.read_bytes()[:4] != b"MTLB":
        raise SystemExit("Unexpected Metal library format")
    print("PASS direct Metal toolchain from Xcode's read-only image")


def configure(work):
    # Only the disposable Telegram checkout is changed. No global Xcode settings.
    rules = work / "telegram/build-system/bazel-rules/rules_apple/apple/internal"
    tools = work / "Metal.xctoolchain/usr/bin"
    for path, digest, commands in [
        ("resource_actions/metals.bzl", "5648c27ff9d2356eceace7488b3e5a6f3e35d6062a761daddf85b55855d06ac4", ["metal", "metallib"]),
        ("resource_rules/apple_metal_library.bzl", "3c81ba6198cad1ff055b089d071be844e981a117d5808dae322e1eba3db2cccb", ["metal"]),
    ]:
        rule = rules / path
        data = rule.read_bytes()
        if sha256(data).hexdigest() != digest:
            raise SystemExit("Review Metal actions after updating rules_apple")
        text = data.decode()
        for tool in commands:
            if not os.access(tools / tool, os.X_OK):
                raise SystemExit("Missing Metal tool: " + tool)
            text = text.replace(f'args.add("{tool}")', "", 1)
            text = text.replace('executable = "/usr/bin/xcrun"', f'executable = "{tools / tool}"', 1)
        rule.write_text("\n".join(line.rstrip() for line in text.split("\n")))
    print("Using the verified Apple compiler and linker for Bazel Metal actions")


if __name__ == "__main__":
    command, folder = sys.argv[1:]
    if not (os.environ.get("CM_BUILD_ID") or os.environ.get("GITHUB_ACTIONS") == "true") or not re.fullmatch(r"/private/tmp/avagram-build\.[a-zA-Z0-9]{8}", folder):
        sys.exit("Use a disposable hosted build directory.")
    {"extract": extract, "configure": configure}[command](Path(folder))
