"""Make both TDLib build stages independent of tools outside Bazel's action PATH."""
from hashlib import sha256
from pathlib import Path
import sys

script = Path(sys.argv[1])
original = script.read_bytes()
if sha256(original).hexdigest() != "8e4e66dc7c64680fe6a20c61c61dc75bb56e24f78ed465edb82244d17363b58f":
    sys.exit("Review the TDLib build script after updating the pinned Telegram commit.")

# TDLib finds a Homebrew ccache by absolute path, then invokes it by bare
# name under a restricted PATH. Neither the host generator nor target build
# needs this accelerator. Keep the upstream CMake targets and SDKs intact.
text = original.decode()
for anchor in ("cmake -DTD_GENERATE_SOURCE_FILES", 'cmake -G"Unix Makefiles"'):
    text = text.replace(anchor, anchor.replace("cmake ", "cmake -DCCACHE_FOUND:BOOL=OFF "))
# sysctl is outside the genrule PATH. An empty -j means unlimited parallelism.
text = text.replace("-j$(sysctl -n hw.ncpu)", "-j3")
script.write_text(text)
