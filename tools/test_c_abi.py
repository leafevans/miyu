# SPDX-License-Identifier: MPL-2.0
"""Load the installed shared Miyu library with ctypes and smoke-test the phase-1 C ABI."""

import argparse
import ctypes
import sys
from pathlib import Path

from common import ROOT

MIYU_OK = 0
INVALID_ARGUMENT = 1
INVALID_MODEL = 3
BUFFER_TOO_SMALL = 7
INVALID_SAMPLE_RATE = 8


def find_library(explicit):
    if explicit is not None:
        path = Path(explicit).resolve()
        if not path.exists():
            raise SystemExit(f"shared library not found: {path}")
        return path
    names = ("miyu.dll", "libmiyu.so", "libmiyu.dylib", "libmiyu.so.1")
    for name in names:
        hits = sorted((ROOT / "zig-out").rglob(name))
        if hits:
            return hits[0].resolve()
    raise SystemExit("shared library not found under zig-out; run `zig build` first")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--library", type=Path, default=None)
    args = parser.parse_args()
    lib = ctypes.CDLL(str(find_library(args.library)))

    lib.miyu_abi_version.restype = ctypes.c_uint32
    lib.miyu_version_string.restype = ctypes.c_char_p
    lib.miyu_status_string.argtypes = [ctypes.c_int]
    lib.miyu_status_string.restype = ctypes.c_char_p
    lib.miyu_create.restype = ctypes.c_void_p
    lib.miyu_destroy.argtypes = [ctypes.c_void_p]
    lib.miyu_load_rom.argtypes = [
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_uint8),
        ctypes.c_size_t,
        ctypes.c_int,
        ctypes.c_int,
    ]
    lib.miyu_load_rom.restype = ctypes.c_int
    lib.miyu_reset.argtypes = [ctypes.c_void_p, ctypes.c_int64]
    lib.miyu_reset.restype = ctypes.c_int
    lib.miyu_run_frame.argtypes = [ctypes.c_void_p]
    lib.miyu_run_frame.restype = ctypes.c_int
    lib.miyu_frame_width.argtypes = [ctypes.c_void_p]
    lib.miyu_frame_width.restype = ctypes.c_uint32
    lib.miyu_frame_height.argtypes = [ctypes.c_void_p]
    lib.miyu_frame_height.restype = ctypes.c_uint32
    lib.miyu_frame_bgr555.argtypes = [ctypes.c_void_p]
    lib.miyu_frame_bgr555.restype = ctypes.POINTER(ctypes.c_uint16)
    lib.miyu_frame_rgb24.argtypes = [
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_uint8),
        ctypes.c_size_t,
    ]
    lib.miyu_frame_rgb24.restype = ctypes.c_int
    lib.miyu_set_keys.argtypes = [ctypes.c_void_p, ctypes.c_uint16]
    lib.miyu_set_keys.restype = ctypes.c_int
    lib.miyu_get_keys.argtypes = [ctypes.c_void_p]
    lib.miyu_get_keys.restype = ctypes.c_uint16
    lib.miyu_audio_sample_rate.argtypes = [ctypes.c_void_p]
    lib.miyu_audio_sample_rate.restype = ctypes.c_uint32
    lib.miyu_set_audio_sample_rate.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
    lib.miyu_set_audio_sample_rate.restype = ctypes.c_int
    lib.miyu_drain_audio.argtypes = [
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_int16),
        ctypes.c_size_t,
    ]
    lib.miyu_drain_audio.restype = ctypes.c_size_t
    lib.miyu_last_error.argtypes = [ctypes.c_void_p]
    lib.miyu_last_error.restype = ctypes.c_char_p

    assert lib.miyu_abi_version() == 1
    assert lib.miyu_version_string()
    assert lib.miyu_status_string(MIYU_OK) == b"ok"
    assert lib.miyu_status_string(999) == b"unknown status"

    core = lib.miyu_create()
    assert core
    try:
        assert lib.miyu_run_frame(core) == 6  # not loaded
        assert lib.miyu_frame_width(core) == 0 and lib.miyu_frame_height(core) == 0
        assert not lib.miyu_frame_bgr555(core)
        assert lib.miyu_load_rom(core, None, 0, 1, 0) == INVALID_ARGUMENT
        assert lib.miyu_last_error(core) != b""
        rom = (ctypes.c_uint8 * 0x8000)()
        rom[0x100] = 0x18
        rom[0x101] = 0xFE
        assert lib.miyu_load_rom(core, rom, len(rom), 999, 0) == INVALID_MODEL
        assert lib.miyu_load_rom(core, rom, len(rom), 1, 0) == MIYU_OK
        assert lib.miyu_last_error(core) == b""
        assert (lib.miyu_frame_width(core), lib.miyu_frame_height(core)) == (160, 144)
        assert lib.miyu_run_frame(core) == MIYU_OK
        pixels = 160 * 144
        rgb = (ctypes.c_uint8 * (pixels * 3))()
        assert lib.miyu_frame_rgb24(core, rgb, pixels * 3 - 1) == BUFFER_TOO_SMALL
        assert lib.miyu_frame_rgb24(core, rgb, pixels * 3) == MIYU_OK
        bgr = lib.miyu_frame_bgr555(core)
        for i in range(pixels):
            pixel = int(bgr[i])
            for channel in range(3):
                v = (pixel >> (channel * 5)) & 31
                assert rgb[i * 3 + channel] == ((v << 3) | (v >> 2))
        assert lib.miyu_set_keys(core, 3) == MIYU_OK
        assert lib.miyu_get_keys(core) == 3
        assert lib.miyu_set_keys(core, 0) == MIYU_OK and lib.miyu_get_keys(core) == 0
        assert lib.miyu_audio_sample_rate(core) == 48000
        assert lib.miyu_set_audio_sample_rate(core, 22050) == MIYU_OK
        assert lib.miyu_audio_sample_rate(core) == 22050
        assert lib.miyu_set_audio_sample_rate(core, 100) == INVALID_SAMPLE_RATE
        assert lib.miyu_set_audio_sample_rate(core, 48000) == MIYU_OK
        audio = (ctypes.c_int16 * (512 * 2))()
        assert lib.miyu_drain_audio(core, audio, 512) <= 512
        assert lib.miyu_reset(core, 0) == MIYU_OK
        assert lib.miyu_run_frame(core) == MIYU_OK
        assert lib.miyu_load_rom(core, rom, len(rom), 999, 0) == INVALID_MODEL
        assert lib.miyu_run_frame(core) == MIYU_OK
    finally:
        lib.miyu_destroy(core)
        lib.miyu_destroy(None)
    print(f"C ABI shared library (ctypes): OK ({find_library(args.library).name})")


if __name__ == "__main__":
    try:
        main()
    except AssertionError as exc:
        print(f"C ABI ctypes check failed: {exc}", file=sys.stderr)
        raise SystemExit(1)
