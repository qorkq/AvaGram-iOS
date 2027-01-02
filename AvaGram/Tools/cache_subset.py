"""Keep only complete, public compilation results from Bazel's disk cache.

The producer is the placeholder-only workflow on the main branch. Nothing in
the job's temporary root, checkout, config, app bundle or IPA is archived.
Unknown record types are cheap misses. No external Python packages required.
"""
import argparse
from pathlib import Path
import os
import re
import stat

# Keep a bounded set per SDK and platform. A newer Telegram revision can
# start from a previous snapshot. Bazel still selects by exact action digest.
LIMIT = 3_600_000_000
HEX = re.compile(r"[0-9a-f]{64}")
OBJECT = (b".o", b".a", b".pcm", b".swiftmodule", b".swiftinterface", b".bc",
          b".rlib", b".rmeta", b".olean", b".air", b".metallib")
SIDECAR = (b".d", b".dia", b".swiftdeps", b".swiftdoc", b".swiftsourceinfo",
           b".swiftconstvalues", b".abi.json", b".swiftmodule.json", b".h",
           b".modulemap", b".indexstore", b".yaml", b".params", b".autolink",
           b".ilean", b".olean.private", b".olean.server", b".ir")
FORBIDDEN = (b".app/", b".appex/", b".ipa", b".p12", b".plist", b".p8",
             b".mobileprovision", b"_CodeSignature", b"/configuration-repository/")


def integer(buf, pos):
    result = 0
    for i in range(10):
        part = buf[pos]
        pos += 1
        result |= (part & 127) << (7 * i)
        if part < 128:
            return result, pos
    raise ValueError("invalid varint")


def fields(buf):
    # Only the length-delimited and integer fields of REAPI ActionResult,
    # OutputFile and Digest are needed. Unexpected layouts are never copied.
    pos = 0
    while pos < len(buf):
        key, pos = integer(buf, pos)
        if key < 8 or (key & 7) not in (0, 2):
            raise ValueError("unsupported field")
        value, pos = integer(buf, pos)
        if key & 7:
            end = pos + value
            if end > len(buf):
                raise ValueError("short record")
            value, pos = buf[pos:end], end
        yield key >> 3, value


def digest(value):
    obj = dict(fields(value))
    name = obj[1].decode("ascii")
    size = obj.get(2, 0)
    if not HEX.fullmatch(name) or not isinstance(size, int):
        raise ValueError("unexpected digest format")
    return name, size


LEAN_BASE = rb"bazel-out/[a-zA-Z0-9_.+-]+/bin/submodules/TelegramCore/SyncCore/"
LEAN_STAMP = re.compile(LEAN_BASE + rb"(?:ModelProofsCheck|SyncCoreProofsCheck)\.stamp")
LEAN_C = re.compile(LEAN_BASE + rb"[a-zA-Z0-9_./+-]+\.c")


def eligible(buf):
    paths, outputs = [], {}
    for field, value in fields(buf):
        if field == 2:  # OutputFile. Reject inline contents and tree outputs.
            obj = dict(fields(value))
            path = obj[1]
            if (not isinstance(path, bytes) or not path.startswith(b"bazel-out/") or
                    (not path.endswith(OBJECT + SIDECAR) and not LEAN_C.fullmatch(path) and not LEAN_STAMP.fullmatch(path))
                    or any(s in path for s in FORBIDDEN)
                    or obj.get(5) or b".." in path.split(b"/")):
                return None
            paths.append(path)
            name, size = digest(obj[2])
            outputs[name] = size
        elif field in (6, 8):  # Do not keep compiler logs, even through a digest.
            if digest(value)[1] != 0:
                return None
        elif field in (4, 5, 7) and value:
            return None
        elif field not in (4, 5, 7, 9):
            return None
    if any(LEAN_C.fullmatch(path) and (path[:-2] + b".olean" not in paths or
                                       path[:-2] + b".ilean" not in paths) for path in paths):
        return None
    if not any(path.endswith(OBJECT) or LEAN_STAMP.fullmatch(path) for path in paths):
        return None
    # Prefer stable, expensive dependencies, followed by other compilation.
    priority = 0 if any(b"/third-party/" in path or b"/external/" in path or
                        b"/SyncCore/" in path or path.endswith((b".olean", b".rlib"))
                        for path in paths) else 1
    return priority, outputs


def regular(file, root):
    return (not file.parent.is_symlink() and file.parent.parent == root
            and not root.is_symlink() and stat.S_ISREG(file.lstat().st_mode))


def stage(source, dest, limit=LIMIT):
    ac, cas = source / "ac", source / "cas"
    if (source.is_symlink() or not ac.is_dir() or ac.is_symlink() or
            not cas.is_dir() or cas.is_symlink() or dest.exists() or dest.is_symlink()):
        raise ValueError("expected a dedicated cache directory and a new destination")
    dest.mkdir(mode=0o700)
    candidates = []
    for action in ac.glob("??/*"):
        if not HEX.fullmatch(action.name) or action.parent.name != action.name[:2]:
            continue
        try:
            if not regular(action, ac) or action.stat().st_size > 256 * 1024:
                continue
            result = eligible(action.read_bytes())
            if result is not None:
                candidates.append((result[0], action, result[1]))
        except (OSError, ValueError, IndexError, KeyError, AttributeError, TypeError):
            continue
    kept, total, blobs = 0, 0, set()
    for _, action, outputs in sorted(candidates):
        missing = []
        cost = action.stat().st_size + 2048
        try:
            for name, size in outputs.items():
                # Zero-length stdout, stderr and output files are implicit in Bazel's CAS.
                if size == 0 or name in blobs:
                    continue
                blob = cas / name[:2] / name
                if not regular(blob, cas) or blob.stat().st_size != size:
                    raise ValueError("incomplete record")
                missing.append(blob)
                cost += size + 2048
        except (OSError, ValueError):
            continue
        if total + cost > limit:
            continue
        for f in missing + [action]:
            target = dest / f.relative_to(source)
            target.parent.mkdir(parents=True, exist_ok=True)
            os.link(f, target, follow_symlinks=False)
        blobs.update(outputs)
        total += cost
        kept += 1
    return kept, total


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    count, maximum = stage(args.source, args.output)
    print(f"Selected {count} compilation actions, about {maximum // 1_000_000} MB including tar headers.")
    if count and os.environ.get("GITHUB_OUTPUT"):
        with open(os.environ["GITHUB_OUTPUT"], "a") as log:
            print("ready=true", file=log)
