"""Small, offline REAPI fixtures. No credentials or compiled application involved."""
import hashlib
from pathlib import Path
import tempfile
import unittest
import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Tools"))
import cache_subset as cache


def varint(n):
    if n < 128:
        return bytes([n])
    return bytes([128 | (n & 127)]) + varint(n >> 7)


def field(n, buf):
    return varint(n * 8 + 2) + varint(len(buf)) + buf


def output(path, blob):
    d = field(1, hashlib.sha256(blob).hexdigest().encode()) + varint(16) + varint(len(blob))
    return field(2, field(1, path) + field(2, d))


class CacheTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        base = Path(tmp.name)
        self.root, self.dest = base / "full", base / "published"
        (self.root / "ac").mkdir(parents=True)
        (self.root / "cas").mkdir()

    def put(self, data, kind="cas"):
        name = hashlib.sha256(data).hexdigest()
        f = self.root / kind / name[:2] / name
        f.parent.mkdir(exist_ok=True)
        f.write_bytes(data)
        return f

    def test_only_complete_objects_and_sidecars(self):
        obj = self.put(b"object")
        dep = self.put(b"header dependency")
        self.put(b"personal IPA")
        valid = output(b"bazel-out/cfg/bin/submodules/path/a.o", obj.read_bytes())
        ac = self.put(valid + output(b"bazel-out/cfg/bin/submodules/path/a.d", dep.read_bytes()), "ac")
        for path in (b"App.ipa", b"App.app/inside.o", b"secret.p12", b"Info.plist", b"token", b"../escape.o"):
            self.put(valid + output(b"bazel-out/cfg/bin/" + path, b"personal IPA"), "ac")
        self.put(valid + field(3, b"tree"), "ac")
        self.put(valid + field(5, b"inline stdout"), "ac")
        log = field(1, obj.name.encode()) + varint(16) + varint(obj.stat().st_size)
        self.put(valid + field(8, log), "ac")
        self.put(valid + output(b"bazel-out/cfg/bin/path/b.o", b"missing"), "ac")
        self.put(b"\x12\xff", "ac")
        self.put(b"\x12\x7fass", "ac")
        self.assertEqual(cache.stage(self.root, self.dest)[0], 1)
        self.assertEqual({f.name for f in self.dest.rglob("*") if f.is_file()}, {obj.name, dep.name, ac.name})

    def test_complete_native_lean_rust_and_shader_outputs(self):
        blob = self.put(b"compiled public output").read_bytes()
        for name in [b"Dependency.rlib", b"Model.rmeta", b"Camera.air", b"Camera.metallib"]:
            self.put(output(b"bazel-out/cfg/bin/external/" + name, blob), "ac")
        proof = b"bazel-out/cfg/bin/SyncCore/Theorem"
        self.put(output(proof + b".olean", blob) + output(proof + b".ilean", blob) +
                 output(proof + b".olean.private", blob), "ac")
        self.put(output(proof + b".olean", blob) + output(proof + b".log", blob), "ac")
        self.put(output(proof + b".ir", blob), "ac")
        self.assertEqual(cache.stage(self.root, self.dest)[0], 5)

    def test_proof_checks_and_generated_c_require_exact_paths(self):
        blob = self.put(b"checked").read_bytes()
        base = b"bazel-out/ios_arm64-opt/bin/submodules/TelegramCore/SyncCore/"
        for name in (b"SyncCoreProofsCheck.stamp", b"ModelProofsCheck.stamp", b"Unrelated.stamp",
                     b"Tmp/ModelProofsCheck.stamp", b"Build.c", b"../ModelProofsCheck.stamp"):
            self.put(output(base + name, blob), "ac")
        proof = base + b"Model/Foo"
        self.put(b"".join(output(proof + suffix, blob) for suffix in (b".c", b".olean", b".ilean")), "ac")
        self.put(output(proof + b".c", blob) + output(proof + b".olean", blob), "ac")
        self.put(output(b"bazel-out/cfg/bin/ModelProofsCheck.stamp", blob), "ac")
        self.assertEqual(cache.stage(self.root, self.dest)[0], 3)

    def test_implicit_empty_streams(self):
        blob = self.put(b"object")
        empty = field(1, hashlib.sha256(b"").hexdigest().encode())
        self.put(output(b"bazel-out/cfg/bin/tool/a.o", blob.read_bytes()) + field(6, empty) + field(8, empty), "ac")
        self.assertEqual(cache.stage(self.root, self.dest)[0], 1)
        self.assertEqual(len(list((self.dest / "cas").glob("??/*"))), 1)

    def test_budget_and_reuse(self):
        obj = self.put(b"x" * 2048)
        for i in range(3):
            self.put(output(f"bazel-out/cfg/bin/{i}.o".encode(), obj.read_bytes()), "ac")
        kept, cost = cache.stage(self.root, self.dest, limit=9000)
        self.assertEqual(kept, 2)
        self.assertLessEqual(cost, 9000)
        self.assertEqual(len(list((self.dest / "cas").glob("??/*"))), 1)
        with self.assertRaises(ValueError):
            cache.stage(self.root, self.dest)

    def test_symlinks_and_truncated_blob(self):
        for i, data in enumerate((b"shorter than recorded", b"symlink")):
            blob = self.put(data)
            self.put(output(f"bazel-out/cfg/bin/{i}.a".encode(), data), "ac")
            if i:
                blob.unlink()
                blob.symlink_to(self.put(b"not-the-requested-blob"))
            else:
                blob.write_bytes(b"short")
        self.assertEqual(cache.stage(self.root, self.dest)[0], 0)


if __name__ == "__main__":
    unittest.main()
