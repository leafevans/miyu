# SPDX-License-Identifier: MPL-2.0
"""Shared paths, executable names and temporary directories for tools/."""

import os
import shutil
import uuid
from contextlib import contextmanager
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BIN = ROOT / "zig-out" / "bin"


def executable(name: str) -> Path:
    """Return the built CLI/helper path for the current platform."""
    return BIN / (name + (".exe" if os.name == "nt" else ""))


def encoder_command(value: str | os.PathLike[str] | None) -> str | None:
    """Resolve an encoder path or PATH name for the CLI and test subprocesses."""
    candidate = (
        os.fspath(value)
        if value
        else os.environ.get("MIYU_ENCODER") or shutil.which("ffmpeg")
    )
    if not candidate:
        return None
    path = Path(candidate)
    if path.is_file():
        return str(path.resolve())
    return shutil.which(candidate) or candidate


@contextmanager
def workspace_tempdir(prefix: str = "tmp-"):
    """Yield a fresh directory under the workspace cache and remove it afterwards.

    Keeping fixtures out of the OS temp directory avoids restricted ACLs on some
    Windows sandboxes while staying ignored by git and easy to clean up.
    """
    cache = ROOT / ".cache"
    cache.mkdir(exist_ok=True)
    path = cache / f"{prefix}{uuid.uuid4().hex}"
    path.mkdir()
    try:
        yield path
    finally:
        shutil.rmtree(path, ignore_errors=True)


MIYU = executable("miyu")
