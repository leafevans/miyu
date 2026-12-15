# SPDX-License-Identifier: MPL-2.0
"""Shared paths and executable names for the scripts in tools/."""

import os
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BIN = ROOT / "zig-out" / "bin"


def executable(name: str) -> Path:
    """Return the built CLI/helper path for the current platform."""
    return BIN / (name + (".exe" if os.name == "nt" else ""))


MIYU = executable("miyu")
