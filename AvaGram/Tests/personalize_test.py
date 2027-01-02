"""Offline distribution tests. The recipient, settings and app files are all disposable."""
import importlib.util
import os
from pathlib import Path
import plistlib
import stat
import subprocess
import sys
import tempfile
import unittest
import warnings
import zipfile

script = Path(__file__).resolve().parents[1] / "Tools" / "personalize.py"
spec = importlib.util.spec_from_file_location("personalize", script)
app = importlib.util.module_from_spec(spec)
spec.loader.exec_module(app)


class SetupTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.source = self.root / app.TEMPLATE
        self.sums = self.root / "SHA256SUMS"
        self.settings = app.validate("412345", "a" * 32, "calls.example.org")
        self.info = {"CFBundleIdentifier": app.PUBLIC_BUNDLE, "CFBundleDisplayName": "AvaGram",
                     "CFBundleExecutable": "Telegram", "CFBundleSupportedPlatforms": ["iPhoneOS"],
                     "CFBundleVersion": "80463", "BGTaskSchedulerPermittedIdentifiers": [app.PUBLIC_BUNDLE + ".sync"],
                     "CFBundleURLTypes": [{"CFBundleURLName": app.PUBLIC_BUNDLE, "CFBundleURLSchemes": ["avagram"]}]}
        self.fixture()

    def fixture(self, extra=None):
        with zipfile.ZipFile(self.source, "w", compression=zipfile.ZIP_DEFLATED) as z:
            binary = zipfile.ZipInfo(app.PRODUCT + "Telegram")
            binary.external_attr = (stat.S_IFREG | 0o755) << 16
            z.writestr(binary, b"executable")
            z.writestr(app.INFO, plistlib.dumps(self.info))
            z.writestr(app.PRODUCT + "Frameworks/LiveKitWebRTC.framework/LiveKitWebRTC", b"fixture")
            z.writestr(app.PRODUCT + "ru.lproj/InfoPlist.strings", "Ава")
            if extra:
                with warnings.catch_warnings():
                    warnings.simplefilter("ignore", UserWarning)
                    z.writestr(extra, b"no")
        self.sums.write_text(app.digest(self.source) + "  " + app.TEMPLATE + "\n")

    def test_deployment_key_only_in_local_ipa(self):
        pin = "A" * 42 + "E"
        with self.assertRaises(app.SetupError):
            app.server_key(self.root)
        (self.root / "avacall.pub").write_text(pin + "\n", encoding="ascii")
        local = app.validate("412345", "a" * 32, "calls.example.org", app.server_key(self.root))
        result = app.personalize(self.source, self.sums, self.root / "pinned", local)
        with zipfile.ZipFile(result) as image:
            self.assertEqual(plistlib.loads(image.read(app.INFO))["AvaGramLocal"]["CallServerKey"], pin)
        with zipfile.ZipFile(self.source) as image:
            self.assertNotIn("AvaGramLocal", plistlib.loads(image.read(app.INFO)))
        for bad in ["", pin + "=", pin[:41], pin[:-1] + "!", 1]:
            with self.assertRaises(app.SetupError):
                app.validate("412345", "a" * 32, "calls.example.org", bad)

    def test_device(self):
        original = self.source.read_bytes()
        dest = self.root / "ready"
        target = app.personalize(self.source, self.sums, dest, self.settings, "org.example.private")
        self.assertEqual(self.source.read_bytes(), original)
        self.assertEqual(target.name, "AvaGram-80463.ipa")
        self.assertEqual(target.stat().st_mode & 0o777, 0o600)
        with zipfile.ZipFile(target) as z:
            info = plistlib.loads(z.read(app.INFO))
            self.assertEqual(info["CFBundleIdentifier"], "org.example.private")
            self.assertEqual(info["AvaGramLocal"], self.settings)
            self.assertEqual(info["BGTaskSchedulerPermittedIdentifiers"], ["org.example.private.sync"])
            self.assertEqual(info["CFBundleURLTypes"][0]["CFBundleURLName"], "org.example.private")
            self.assertEqual(z.read(app.PRODUCT + "Telegram"), b"executable")
            self.assertEqual((z.getinfo(app.PRODUCT + "Telegram").external_attr >> 16) & 0o777, 0o755)
        with self.assertRaises(app.SetupError):
            app.personalize(self.source, self.sums, dest, self.settings)
        self.assertEqual(list(dest.iterdir()), [target])

    def test_bad_inputs(self):
        for bad in ["1", "00123", "-2", "0", str(2**31), "12.5"]:
            with self.assertRaises(app.SetupError):
                app.validate(bad, "b" * 32, "calls.example.org")
        for value in ["a" * 31, "a" * 33, "0" * 32, "x" * 32, "\n" * 32]:
            with self.assertRaises(app.SetupError):
                app.validate("41", value, "calls.example.org")
        for host in ["a", "m@x.dev", "https://x.example.org", ".x.org", "e..org", "x-.org", "a" * 64 + ".com"]:
            with self.assertRaises(app.SetupError):
                app.validate("41", "b" * 32, host)

    def test_refuse_malformed_templates(self):
        self.sums.write_text("0" * 64 + "  " + app.TEMPLATE + "\n")
        with self.assertRaises(app.SetupError):
            app.verify_template(self.source, self.sums)
        link = zipfile.ZipInfo(app.PRODUCT + "test")
        link.external_attr = (stat.S_IFLNK | 0o777) << 16
        for path in ["../other", app.INFO, app.INFO.lower(), "Payload/Other.app/test",
                     app.PRODUCT + "../other", app.PRODUCT + "_CodeSignature/CodeResources",
                     app.PRODUCT + "embedded.mobileprovision", app.PRODUCT + "PlugIns/other.appex", link]:
            self.fixture(path)
            with self.assertRaises(app.SetupError):
                app.verify_template(self.source, self.sums)
        self.info["AvaGramLocal"] = self.settings
        self.fixture()
        with self.assertRaises(app.SetupError):
            app.verify_template(self.source, self.sums)

    def test_public_rules_key(self):
        pin = "A" * 42 + "E="
        settings = app.validate("412345", "a" * 32, "calls.example.org", rules_key=pin)
        result = app.personalize(self.source, self.sums, self.root / "signed-rules", settings)
        with zipfile.ZipFile(result) as image:
            self.assertEqual(plistlib.loads(image.read(app.INFO))["AvaGramLocal"]["RulesPublicKey"], pin)
        for bad in (pin[:-1], pin + "=", pin[:-2] + "F=", 1):
            with self.assertRaises(app.SetupError):
                app.validate("412345", "a" * 32, "calls.example.org", rules_key=bad)

    def test_cms_and_command(self):
        key = self.root / "recipient.key"
        cert = self.root / "recipient.pem"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                        "-keyout", key, "-out", cert, "-subj", "/CN=Offline check"], capture_output=True, check=True)
        key.chmod(0o600)
        app.save_config(self.root, self.settings)
        self.assertNotIn(self.settings["AppHash"].encode(), (self.root / "telegram.cms").read_bytes())
        self.assertEqual(app.read_config(self.root), self.settings)
        encrypted = app.cms(self.root, self.source.read_bytes(), encrypt=True)
        path = self.root / "device.cms"
        check = [sys.executable, script, "--keys", self.root, "--artifact", self.root, "--output", self.root / "out"]
        path.write_bytes(encrypted[:-1])
        result = subprocess.run(check, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "out").exists())
        path.write_bytes(encrypted)
        saved = self.root / "telegram.cms"
        saved.rename(self.root / "unavailable")
        result = subprocess.run(check + ["--verify-only"], capture_output=True, stdin=subprocess.DEVNULL)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(b"80463", result.stdout)
        self.assertFalse((self.root / "out").exists())
        (self.root / "unavailable").rename(saved)
        result = subprocess.run(check, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"avacall.pub", result.stderr + result.stdout)
        self.assertFalse((self.root / "out").exists())
        pin = "A" * 42 + "E"
        (self.root / "avacall.pub").write_text(pin + "\n", encoding="ascii")
        result = subprocess.run(check, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        with zipfile.ZipFile(self.root / "out/AvaGram-80463.ipa") as image:
            self.assertEqual(plistlib.loads(image.read(app.INFO))["AvaGramLocal"]["CallServerKey"], pin)
        self.assertNotIn(self.settings["AppHash"].encode(), result.stdout + result.stderr)
        self.assertNotIn(str(self.settings["AppId"]).encode(), result.stdout + result.stderr)
        self.assertTrue((self.root / "out/AvaGram-80463.ipa").is_file())
        result = subprocess.run(check, env=dict(os.environ, CI="true"), capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        key.chmod(0o644)
        with self.assertRaises(app.SetupError):
            app.read_config(self.root)


if __name__ == "__main__":
    unittest.main()
