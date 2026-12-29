"""Run real NSBundle lookups on a disposable macOS app with synthetic metadata."""
from pathlib import Path
import importlib.util
import plistlib
import subprocess as sp
import tempfile
import zipfile


ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("personalize", ROOT / "AvaGram/Tools/personalize.py")
app = importlib.util.module_from_spec(spec)
spec.loader.exec_module(app)
wire = ROOT / "submodules/TelegramUI/Sources/AvaGram/AvaCallProtocol.swift"
config = (ROOT / "submodules/BuildConfig/Sources/BuildConfig.m").read_text()
a = config.index("_apiId = APP_CONFIG_API_ID;")
b = config.index("#endif", a) + len("#endif")
snippet = config[a:b]
assert "AvaGramLocal" in snippet and "AppId" in snippet and "AppHash" in snippet

with tempfile.TemporaryDirectory() as work:
    folder = Path(work)
    original = folder / app.TEMPLATE
    original_info = dict(CFBundleIdentifier=app.PUBLIC_BUNDLE, CFBundleDisplayName="AvaGram",
                         CFBundleExecutable="Telegram", CFBundleVersion="80521", CFBundleSupportedPlatforms=["iPhoneOS"])
    with zipfile.ZipFile(original, "w") as archive:
        archive.writestr(app.INFO, plistlib.dumps(original_info))
        archive.writestr(app.PRODUCT + "Telegram", b"fixture")
        archive.writestr(app.PRODUCT + "Frameworks/LiveKitWebRTC.framework/LiveKitWebRTC", b"fixture")
    sums = folder / "SHA256SUMS"
    sums.write_text(app.digest(original) + "  " + app.TEMPLATE + "\n")
    fixture = app.validate("450137", "a" * 32, "media.example.org")
    result = app.personalize(original, sums, folder, fixture, bundle="org.example.AvaTest")
    with zipfile.ZipFile(result) as archive:
        info = plistlib.loads(archive.read(app.INFO))
    assert info["AvaGramLocal"] == fixture
    bundle = folder / "Verify.app/Contents"
    mac = bundle / "MacOS"
    mac.mkdir(parents=True)
    objc = folder / "Test.m"
    objc.write_text("""#import <Foundation/Foundation.h>
#define APP_CONFIG_API_HASH "00000000000000000000000000000000"
#ifndef APP_CONFIG_API_ID
#define APP_CONFIG_API_ID 1
#endif
int main(int argc, char **argv) {
    @autoreleasepool {
        int32_t _apiId;
        NSString *_apiHash;
""" + snippet + """
        if (argc != 2 || _apiId != atoi(argv[1])) return 2;
        NSString *expected = _apiId == 450137 ? @"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" : @APP_CONFIG_API_HASH;
        return [_apiHash isEqualToString:expected] ? 0 : 3;
    }
}
""")
    swift = folder / "Test.swift"
    swift.write_text('''import Foundation
@main struct Test {
    static func main() {
        let host = CommandLine.arguments[1]
        precondition(AvaWire.host == host)
        precondition(AvaWire.enroll.absoluteString == "https://" + host + "/v1/enroll")
        precondition(AvaWire.signaling.absoluteString == "wss://" + host + "/v1/calls")
        precondition(AvaWire.allowedRelays == ["turn:" + host + ":3478?transport=udp", "turns:" + host + ":5349?transport=tcp"])
    }
}
''')
    for exe, flag in [("Config", "1"), ("Private", "1522")]:
        sp.run(["xcrun", "clang", "-fobjc-arc", "-Werror", "-framework", "Foundation",
                "-DAPP_CONFIG_API_ID=" + flag, objc, "-o", mac / exe], check=True)
    sp.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library", "-warnings-as-errors",
            wire, swift, "-o", mac / "Wire"], check=True)

    def verify(exe, expected, local):
        doc = dict(info, CFBundleExecutable=exe, CFBundlePackageType="APPL")
        if local is None:
            del doc["AvaGramLocal"]
        else:
            doc["AvaGramLocal"] = local
        (bundle / "Info.plist").write_bytes(plistlib.dumps(doc, fmt=plistlib.FMT_BINARY))
        sp.run([mac / exe, expected], check=True)

    verify("Config", "450137", fixture)
    verify("Private", "1522", fixture)
    verify("Config", "1", None)
    verify("Config", "1", dict(fixture, AppHash="x" * 32))
    verify("Config", "1", dict(fixture, AppId="450137"))
    verify("Wire", "media.example.org", fixture)
    verify("Wire", app.CALL_HOST, None)
    verify("Wire", app.CALL_HOST, dict(fixture, CallHost="wrong.example.org/path"))
    print("PASS • packaged Info.plist, native API configuration, private-build isolation, HTTPS, WSS and both relay endpoints")
