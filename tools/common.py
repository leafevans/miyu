# SPDX-License-Identifier: MPL-2.0
"""Shared paths and executable names for the scripts in tools/."""

import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BIN = ROOT / "zig-out" / "bin"


def executable(name: str) -> Path:
    """Return the built CLI/helper path for the current platform."""
    return BIN / (name + (".exe" if os.name == "nt" else ""))


MIYU = executable("miyu")
MEASURE = executable("measure")


def libretro_default() -> Path:
    """Default location of a locally supplied mGBA libretro core."""
    if os.name == "nt":
        name = "mgba_libretro.dll"
    elif sys.platform == "darwin":
        name = "mgba_libretro.dylib"
    else:
        name = "mgba_libretro.so"
    return ROOT / ".zig-cache" / "reference" / name
