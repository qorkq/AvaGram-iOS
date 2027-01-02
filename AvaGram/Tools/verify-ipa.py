"""Verify the assembled iPhone product, including dynamic linkage and app metadata."""
import hashlib
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

src, dest = map(Path, sys.argv[1:3])
with zipfile.ZipFile(src) as z, tempfile.TemporaryDirectory() as work:
    assert z.testzip() is None, "corrupt IPA"
    files = set(z.namelist())
    [plist] = [f for f in files if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", f)]
    info = plistlib.loads(z.read(plist))
    root = plist.removesuffix("Info.plist")
    assert info["CFBundleIdentifier"] == "com.example.AvaGram"
    assert info["CFBundleDisplayName"] == "AvaGram"
    assert info["CFBundleIcons"]["CFBundlePrimaryIcon"]["CFBundleIconName"] == "Telegram"
    assert any(f.startswith(root + "Telegram60x60") and f.endswith(".png") for f in files), "Missing home screen icon"
    assert info["CFBundleSupportedPlatforms"] == ["iPhoneOS"]
    localized = [f for f in files if re.fullmatch(re.escape(root) + r"[^/]+\.lproj/InfoPlist\.strings", f)]
    assert len(localized) >= 19, "Review missing permission translations"
    for name in localized:
        raw = z.read(name)
        try:
            strings = plistlib.loads(raw)
        except plistlib.InvalidFileException:
            strings = plistlib.loads(subprocess.check_output(["plutil", "-convert", "xml1", "-o", "-", "--", "-"], input=raw))
        assert strings.get("CFBundleDisplayName", "AvaGram") == "AvaGram", name
    print("Verified the Home Screen name for", len(localized), "localizations")
    assert not any(f.startswith(root + "PlugIns/") or f.endswith(("/Voice.ogg", "/Apollo17.jpg", "/RoundLayout.mp4")) for f in files)
    assert {"audio", "voip"}.issubset(info["UIBackgroundModes"])
    assert "avagram" in {scheme for group in info["CFBundleURLTypes"] for scheme in group["CFBundleURLSchemes"]}
    for key in ("NSCameraUsageDescription", "NSMicrophoneUsageDescription", "NSFaceIDUsageDescription", "NSPhotoLibraryAddUsageDescription"):
        assert info.get(key)
    assert root + info["CFBundleExecutable"] in files
    assert not any(f.endswith((".p8", ".p12", ".mobileprovision", "avagram-build.json")) for f in files)
    fw = root + "Frameworks/"
    engine = fw + "LiveKitWebRTC.framework/LiveKitWebRTC"
    assert engine in files, "WebRTC must be embedded at the app's framework root"
    assert z.getinfo(engine).file_size > 1_000_000
    version = tuple(int(n) for n in info["MinimumOSVersion"].split("."))
    assert version >= (15, 0)
    executables = [root + info["CFBundleExecutable"]]
    for name in sorted(files):
        if not name.startswith(fw) or not name.endswith(".framework/Info.plist"):
            continue
        description = plistlib.loads(z.read(name))
        executables.append(name.removesuffix("Info.plist") + description["CFBundleExecutable"])
    assert engine in executables
    for executable in executables:
        path = z.extract(executable, work)
        assert subprocess.check_output(["lipo", "-archs", path], text=True).strip() == "arm64", executable
        build = subprocess.check_output(["vtool", "-show-build", path], text=True)
        assert re.search(r"platform\s+IOS\s", build), executable
        assert tuple(map(int, re.search(r"minos\s+([0-9.]+)", build)[1].split(".")[:2])) <= version, executable
    print("Verified", len(executables), "arm64 device executables and their OS requirements")
    [ui] = [f for f in files if re.fullmatch(re.escape(fw) + r"TelegramUI(?:Framework)?\.framework/TelegramUI(?:Framework)?", f)]
    main = z.extract(ui, work)
    libs = subprocess.check_output(["otool", "-L", main], text=True)
    assert "LiveKitWebRTC.framework/LiveKitWebRTC" in libs, "missing WebRTC linkage"
    raw = Path(main).read_bytes()
    local = info.get("AvaGramLocal")
    if local is not None:
        # Local parameters stay in Info.plist. A binary containing the
        # user's host instead of the placeholder did not use this workflow.
        from personalize import SERVER_PROOF_BUILD, validate
        assert isinstance(local, dict)
        assert validate(str(local.get("AppId")), local.get("AppHash"), local.get("CallHost"), local.get("CallServerKey"), local.get("RulesPublicKey")) == local
        if int(info["CFBundleVersion"]) >= SERVER_PROOF_BUILD:
            assert local.get("CallServerKey"), "Missing AvaCall deployment public key"
        assert b"calls.example.invalid" in raw
        assert any(b"AvaGramLocal" in z.read(exe) and b"AppHash" in z.read(exe) for exe in executables), "Missing local app configuration"
    else:
        assert b"calls.example.invalid" in raw
    assert b"AvaSimulatorChat" not in raw
    [core] = [f for f in files if re.fullmatch(re.escape(fw) + r"TelegramCore(?:Framework)?\.framework/TelegramCore(?:Framework)?", f)]
    assert b"AvaSimulatorChat" not in z.read(core)
    if local and "RulesPublicKey" in local:
        assert b"RulesPublicKey" in z.read(core)
        assert any(b"/avagram/v1.json" in z.read(exe) for exe in executables), "Missing rules reader"
    print("Verified", info["CFBundleDisplayName"], info["CFBundleShortVersionString"], info["CFBundleVersion"], "for iPhone")
dest.mkdir(exist_ok=True, parents=True)
result = dest / "AvaGram-unsigned.ipa"
shutil.copyfile(src, result)
with result.open("rb") as file:
    digest = hashlib.sha256()
    for chunk in iter(lambda: file.read(1 << 20), b""):
        digest.update(chunk)
(dest / "SHA256SUMS").write_text(f"{digest.hexdigest()}  {result.name}\n")
print("IPA verification passed. Apple signing is required before installation.")
