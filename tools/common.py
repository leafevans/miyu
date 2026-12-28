# SPDX-License-Identifier: MPL-2.0
"""Shared paths, executable names and temporary directories for tools/."""

import os
import shutil
import struct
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


def gba_red_rom() -> bytes:
    """Return a minimal GBA ROM that clears forced blank and shows red."""
    code = [
        0xE3A00301,
        0xE3A03000,
        0xE1C030B0,
        0xE3A01405,
        0xE3A0201F,
        0xE1C120B0,
        0xEAFFFFFE,
    ]
    body = b"".join(struct.pack("<I", word) for word in code)
    return body + bytes(0x200 - len(body))


def gb_loop_rom() -> bytes:
    """Return a minimal Game Boy ROM that loops forever at the entry point."""
    rom = bytearray(0x8000)
    rom[0x100:0x102] = b"\x18\xfe"  # JR $
    return bytes(rom)


def parse_ppm(data: bytes) -> tuple[int, int, bytes]:
    """Parse the exact P6 PPM format Miyu writes and return its RGB pixels."""
    if not data.startswith(b"P6\n"):
        raise ValueError("invalid or truncated PPM")
    header, separator, pixels = data.partition(b"\n255\n")
    if not separator:
        raise ValueError("invalid or truncated PPM")
    try:
        width, height = map(int, header[3:].split())
    except ValueError:
        raise ValueError("invalid or truncated PPM") from None
    if len(pixels) != width * height * 3:
        raise ValueError("invalid or truncated PPM")
    return width, height, pixels


def find_zig_out(names: tuple[str, ...], label: str) -> Path:
    """Return the first artifact matching `names` installed under zig-out."""
    for name in names:
        hits = sorted((ROOT / "zig-out").rglob(name))
        if hits:
            return hits[0].resolve()
    raise SystemExit(f"{label} not found under zig-out; run `zig build` first")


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
