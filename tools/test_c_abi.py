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
INVALID_BIOS = 10
RTC_UNAVAILABLE = 11
INVALID_RTC_TIME = 12
INVALID_RTC_OFFSET = 13
INVALID_SAVE_SIZE = 14
INVALID_SAVE_KIND = 15
SAVE_OVERRIDE = 16
INVALID_STATE = 18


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
    lib.miyu_boot_rom.argtypes = [
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_uint8),
        ctypes.c_size_t,
        ctypes.POINTER(ctypes.c_uint8),
        ctypes.c_size_t,
        ctypes.c_int,
        ctypes.c_int,
    ]
    lib.miyu_boot_rom.restype = ctypes.c_int
    lib.miyu_set_save_kind.argtypes = [ctypes.c_void_p, ctypes.c_int]
    lib.miyu_set_save_kind.restype = ctypes.c_int
    lib.miyu_battery_size.argtypes = [ctypes.c_void_p]
    lib.miyu_battery_size.restype = ctypes.c_size_t
    lib.miyu_save_size.argtypes = [ctypes.c_void_p]
    lib.miyu_save_size.restype = ctypes.c_size_t
    lib.miyu_read_battery.argtypes = [
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_uint8),
        ctypes.c_size_t,
    ]
    lib.miyu_read_battery.restype = ctypes.c_int
    lib.miyu_write_battery.argtypes = [
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_uint8),
        ctypes.c_size_t,
    ]
    lib.miyu_write_battery.restype = ctypes.c_int
    lib.miyu_write_save.argtypes = [
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_uint8),
        ctypes.c_size_t,
        ctypes.c_int64,
    ]
    lib.miyu_write_save.restype = ctypes.c_int
    lib.miyu_load_save.argtypes = [
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_uint8),
        ctypes.c_size_t,
        ctypes.c_int64,
    ]
    lib.miyu_load_save.restype = ctypes.c_int
    lib.miyu_save_state.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_size_t,
        ctypes.POINTER(ctypes.c_size_t),
    ]
    lib.miyu_save_state.restype = ctypes.c_int
    lib.miyu_load_state.argtypes = [
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_uint8),
        ctypes.c_size_t,
    ]
    lib.miyu_load_state.restype = ctypes.c_int
    lib.miyu_set_rtc_time.argtypes = [ctypes.c_void_p, ctypes.c_int64]
    lib.miyu_set_rtc_time.restype = ctypes.c_int
    lib.miyu_set_rtc_utc_offset_minutes.argtypes = [ctypes.c_void_p, ctypes.c_int32]
    lib.miyu_set_rtc_utc_offset_minutes.restype = ctypes.c_int
    lib.miyu_set_rtc_host_clock.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_void_p,
    ]
    lib.miyu_set_rtc_host_clock.restype = ctypes.c_int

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
        rom[0x147] = 0x03  # MBC1 + RAM + battery
        rom[0x149] = 0x02  # 8 KiB RAM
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

        # Phase 2: battery/save images, snapshots, BIOS boot and RTC.
        assert lib.miyu_battery_size(core) == 8192
        assert lib.miyu_save_size(core) == 8192
        assert lib.miyu_set_save_kind(core, 2) == SAVE_OVERRIDE
        assert lib.miyu_set_save_kind(core, 99) == INVALID_SAVE_KIND
        battery = (ctypes.c_uint8 * 8192)(*((i * 13 + 7) & 0xFF for i in range(8192)))
        readback = (ctypes.c_uint8 * 8192)()
        assert lib.miyu_write_battery(core, battery, 8192) == MIYU_OK
        assert lib.miyu_read_battery(core, readback, 8192) == MIYU_OK
        assert bytes(readback) == bytes(battery)
        assert lib.miyu_read_battery(core, readback, 8191) == INVALID_SAVE_SIZE
        save_image = (ctypes.c_uint8 * 8192)()
        assert lib.miyu_write_save(core, save_image, 8192, 1000) == MIYU_OK
        assert bytes(save_image) == bytes(battery)
        assert lib.miyu_write_battery(core, readback, 8192) == MIYU_OK
        assert lib.miyu_load_save(core, save_image, 8192, 1001) == MIYU_OK
        assert lib.miyu_read_battery(core, readback, 8192) == MIYU_OK
        assert bytes(readback) == bytes(battery)

        rgb_before = (ctypes.c_uint8 * (pixels * 3))()
        assert lib.miyu_frame_rgb24(core, rgb_before, pixels * 3) == MIYU_OK
        needed = ctypes.c_size_t(0)
        assert lib.miyu_save_state(core, None, 0, ctypes.byref(needed)) == BUFFER_TOO_SMALL
        assert needed.value > 0
        state = (ctypes.c_uint8 * needed.value)()
        written = ctypes.c_size_t(0)
        assert lib.miyu_save_state(core, ctypes.cast(state, ctypes.c_void_p), 7, ctypes.byref(written)) == BUFFER_TOO_SMALL
        assert written.value == needed.value
        assert lib.miyu_save_state(core, ctypes.cast(state, ctypes.c_void_p), needed.value, ctypes.byref(written)) == MIYU_OK
        assert written.value == needed.value
        assert lib.miyu_run_frame(core) == MIYU_OK
        assert lib.miyu_run_frame(core) == MIYU_OK
        assert lib.miyu_load_state(core, state, needed.value) == MIYU_OK
        rgb_after = (ctypes.c_uint8 * (pixels * 3))()
        assert lib.miyu_frame_rgb24(core, rgb_after, pixels * 3) == MIYU_OK
        assert bytes(rgb_before) == bytes(rgb_after)
        state[0] ^= 1
        assert lib.miyu_load_state(core, state, needed.value) == INVALID_STATE
        assert lib.miyu_run_frame(core) == MIYU_OK

        bios = (ctypes.c_uint8 * 256)()
        assert lib.miyu_boot_rom(core, rom, len(rom), bios, len(bios), 1, 0) == MIYU_OK
        assert lib.miyu_run_frame(core) == MIYU_OK
        assert lib.miyu_boot_rom(core, rom, len(rom), bios, 10, 1, 0) == INVALID_BIOS
        assert lib.miyu_run_frame(core) == MIYU_OK
        assert lib.miyu_load_rom(core, rom, len(rom), 1, 0) == MIYU_OK
        assert lib.miyu_set_rtc_time(core, 946684800) == RTC_UNAVAILABLE
        assert lib.miyu_set_rtc_utc_offset_minutes(core, 60) == RTC_UNAVAILABLE

        HOST_CLOCK = ctypes.CFUNCTYPE(ctypes.c_int64, ctypes.c_void_p)
        calls = []

        def host_now(context):
            calls.append(context)
            return 946684800

        host_cb = HOST_CLOCK(host_now)
        gba = (ctypes.c_uint8 * 0x200)()
        ctypes.memmove(ctypes.byref(gba, 0x100), b"SIIRTC_V", 8)
        gba[0:4] = (ctypes.c_uint8 * 4)(0xFE, 0xFF, 0xFF, 0xEA)
        assert lib.miyu_load_rom(core, gba, len(gba), 6, 0) == MIYU_OK
        assert lib.miyu_set_rtc_time(core, 946684800) == MIYU_OK
        assert lib.miyu_set_rtc_time(core, 0) == INVALID_RTC_TIME
        assert lib.miyu_set_rtc_utc_offset_minutes(core, 60) == MIYU_OK
        assert lib.miyu_set_rtc_utc_offset_minutes(core, 900) == INVALID_RTC_OFFSET
        context = ctypes.c_void_p(0x1234)
        assert lib.miyu_set_rtc_host_clock(core, ctypes.cast(host_cb, ctypes.c_void_p), context) == MIYU_OK
        assert calls and all(c == 0x1234 for c in calls), calls
        assert lib.miyu_set_rtc_host_clock(core, None, None) == MIYU_OK
        assert lib.miyu_set_save_kind(core, 5) == MIYU_OK
        assert lib.miyu_battery_size(core) == 131072
        assert lib.miyu_save_size(core) == 131088
        assert lib.miyu_run_frame(core) == MIYU_OK
        assert lib.miyu_set_save_kind(core, 2) == SAVE_OVERRIDE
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
