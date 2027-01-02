"""Use the upstream non-foldable layout path for an optional Xcode 26.6 device build."""
import os
from pathlib import Path
import subprocess as sp


def prepare_intel_tools(root):
    # Keep both dependency versions and iOS targets fixed. Only the compilers
    # that execute on the Intel build machine need different distributions.
    # GitHub release asset digests from leanprover/lean4 v4.34.1 and
    # WebAssembly/wasi-sdk wasi-sdk-33.
    path = root / "MODULE.bazel"
    source = path.read_text()
    for old, new, count in [
        ("lean-4.34.1-darwin_aarch64", "lean-4.34.1-darwin", 2),
        ("65f22a4f047738ec742667b3247e836a86ebf06eabc12655c3dee00637e37866",
         "c2fee70250444e46c1106a27bddfef948d1e563eef431eaac05bb946b2f73d3a", 1),
        ("wasi-sdk-33.0-arm64-macos", "wasi-sdk-33.0-x86_64-macos", 2),
        ("85c997a2665ead91673b5bb88b7d0df3fc8900df3bfa244f720d478187bbdc78",
         "18f3f201ba9734e6a4455b0b6410690395a55e9ffa9f6f5066f66083a94b93b3", 1),
    ]:
        if source.count(old) != count:
            raise ValueError("Check host tool versions in MODULE.bazel")
        source = source.replace(old, new)
    path.write_text(source)


def prepare(root):
    prepare_intel_tools(root)
    # Xcode 26 has no UIView.reservedRegions. Keep the existing paths used
    # by Telegram on iOS before 27.1. No effect on the standard Xcode 27 job.
    for name in ("ReservedArea.swift", "WindowContent.swift"):
        path = root / "submodules/Display/Source" / name
        source = path.read_text()
        marker = "// Catalyst: UIView.reservedRegions(kind:)"
        if source.count(marker) != 1:
            raise ValueError("Check upstream display region fallbacks")
        at = source.index(marker)
        condition = "#if targetEnvironment(macCatalyst)"
        index = source.rfind(condition, 0, at)
        if index < 0 or source[index + len(condition):at].strip():
            raise ValueError("Unexpected conditional around iOS 27.1 regions")
        source = source[:index] + "#if true" + source[index + len(condition):]
        path.write_text(source)
    # This is an optional Debug Settings diagnostic. Its new CoreTelephony
    # types first shipped in the iOS 27 SDK. Keep a working information alert.
    path = root / "submodules/DebugSettingsUI/Sources/SimPlanStatusCheck.swift"
    source = path.read_text()
    start = "func presentSimPlanStatusCheck(context: AccountContext, present: @escaping (ViewController) -> Void) {"
    if source.count(start) != 1 or "CTCellularPlanStatusAuthorization" not in source:
        raise ValueError("Review SIM diagnostic for the pinned client")
    imports = "\n".join(line for line in source.splitlines() if line.startswith("import "))
    path.write_text(imports + "\n\n" + start + '''
    present(AlertScreen(context: context, content: [
        AnyComponentWithIdentity(id: "title", component: AnyComponent(AlertTitleComponent(title: "SIM Plan Check"))),
        AnyComponentWithIdentity(id: "text", component: AnyComponent(AlertTextComponent(content: .plain("This diagnostic requires the iOS 27 SDK."))))
    ], actions: [.init(title: "OK", type: .default)]))
}
''')


if __name__ == "__main__":
    root = Path.cwd()
    if not (os.environ.get("GITHUB_ACTIONS") == "true" and os.environ.get("AVAGRAM_INTEL_FALLBACK") == "1"
            and root.name == "telegram" and root.parent.name.startswith("avagram-build.")
            and (root / "AvaGram/Tools/pin.txt").read_text().strip() ==
            sp.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip()):
        raise SystemExit("SDK compatibility is limited to disposable GitHub checkouts of the pinned version")
    prepare(root)
    print("Using the iOS 26-compatible layout and Debug Settings diagnostic for this device build.")
