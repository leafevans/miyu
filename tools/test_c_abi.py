# SPDX-License-Identifier: MPL-2.0
"""Load the installed shared Miyu library with ctypes and smoke-test the C ABI."""

import argparse
import binascii
import ctypes
import struct
import sys
import zlib
from pathlib import Path

from common import find_zig_out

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
EXPECTED_EREADER = 19
INVALID_CARD = 20
INVALID_PNG = 21
INVALID_REGION = 23
CARD_QUEUE_FULL = 25
INVALID_LOG_LEVEL = 26
INVALID_CHEAT = 27
BOOT_TIMEOUT = 28
LOG_LEVEL_ERROR = 0
LOG_LEVEL_INFO = 2
LOG_CATEGORY_CORE = 0
LOG_CATEGORY_SAVE = 7
LOG_CATEGORY_SYSTEM = 15


def make_rgb_png(width, height):
    def chunk(kind, body):
        crc = binascii.crc32(kind + body) & 0xFFFFFFFF
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", crc)

    rows = []
    for y in range(height):
        row = bytearray()
        for x in range(width):
            v = 0 if (x + y) % 3 == 0 else 255
            row += bytes((v, v, v))
        rows.append(bytes([0]) + bytes(row))
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    signature = bytes([137, 80, 78, 71, 13, 10, 26, 10])
    return (
        signature
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(b"".join(rows), 9))
        + chunk(b"IEND", b"")
    )


class EReaderOptions(ctypes.Structure):
    _fields_ = [
        ("region_x", ctypes.c_uint32),
        ("region_y", ctypes.c_uint32),
        ("region_width", ctypes.c_uint32),
        ("region_height", ctypes.c_uint32),
        ("threshold", ctypes.c_uint32),
        ("ink_percent", ctypes.c_uint32),
    ]


class MemoryBlock(ctypes.Structure):
    _fields_ = [
        ("ptr", ctypes.c_void_p),
        ("start", ctypes.c_uint32),
        ("length", ctypes.c_uint32),
        ("select", ctypes.c_uint32),
        ("flags", ctypes.c_uint32),
    ]


def find_library(explicit):
    if explicit is not None:
        path = Path(explicit).resolve()
        if not path.exists():
            raise SystemExit(f"shared library not found: {path}")
        return path
    return find_zig_out(
        ("miyu.dll", "libmiyu.so", "libmiyu.dylib", "libmiyu.so.1"),
        "shared library",
    )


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
    lib.miyu_queue_ereader_card.argtypes = [
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_uint8),
        ctypes.c_size_t,
    ]
    lib.miyu_queue_ereader_card.restype = ctypes.c_int
    lib.miyu_queue_ereader_png.argtypes = [
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_uint8),
        ctypes.c_size_t,
        ctypes.POINTER(EReaderOptions),
    ]
    lib.miyu_queue_ereader_png.restype = ctypes.c_int
    lib.miyu_set_tilt.argtypes = [ctypes.c_void_p, ctypes.c_uint16, ctypes.c_uint16]
    lib.miyu_set_tilt.restype = ctypes.c_int
    lib.miyu_set_gyro.argtypes = [ctypes.c_void_p, ctypes.c_uint16]
    lib.miyu_set_gyro.restype = ctypes.c_int
    lib.miyu_set_solar.argtypes = [ctypes.c_void_p, ctypes.c_uint8]
    lib.miyu_set_solar.restype = ctypes.c_int
    lib.miyu_rumble.argtypes = [ctypes.c_void_p]
    lib.miyu_rumble.restype = ctypes.c_int
    lib.miyu_set_sgb_border.argtypes = [ctypes.c_void_p, ctypes.c_int]
    lib.miyu_set_sgb_border.restype = ctypes.c_int
    lib.miyu_set_dmg_palette.argtypes = [
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_uint16),
    ]
    lib.miyu_set_dmg_palette.restype = ctypes.c_int
    lib.miyu_set_log_callback.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_void_p,
    ]
    lib.miyu_set_log_callback.restype = ctypes.c_int
    lib.miyu_set_log_level.argtypes = [ctypes.c_void_p, ctypes.c_int]
    lib.miyu_set_log_level.restype = ctypes.c_int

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
        assert (
            lib.miyu_save_state(core, None, 0, ctypes.byref(needed)) == BUFFER_TOO_SMALL
        )
        assert needed.value > 0
        state = (ctypes.c_uint8 * needed.value)()
        written = ctypes.c_size_t(0)
        assert (
            lib.miyu_save_state(
                core, ctypes.cast(state, ctypes.c_void_p), 7, ctypes.byref(written)
            )
            == BUFFER_TOO_SMALL
        )
        assert written.value == needed.value
        assert (
            lib.miyu_save_state(
                core,
                ctypes.cast(state, ctypes.c_void_p),
                needed.value,
                ctypes.byref(written),
            )
            == MIYU_OK
        )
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
        assert (
            lib.miyu_set_rtc_host_clock(
                core, ctypes.cast(host_cb, ctypes.c_void_p), context
            )
            == MIYU_OK
        )
        assert calls and all(c == 0x1234 for c in calls), calls
        assert lib.miyu_set_rtc_host_clock(core, None, None) == MIYU_OK
        assert lib.miyu_set_save_kind(core, 5) == MIYU_OK
        assert lib.miyu_battery_size(core) == 131072
        assert lib.miyu_save_size(core) == 131088
        assert lib.miyu_run_frame(core) == MIYU_OK
        assert lib.miyu_set_save_kind(core, 2) == SAVE_OVERRIDE

        # e-Reader queue and host device inputs.
        assert lib.miyu_load_rom(core, rom, len(rom), 1, 0) == MIYU_OK
        card = (ctypes.c_uint8 * 1308)()
        assert lib.miyu_queue_ereader_card(core, card, len(card)) == EXPECTED_EREADER
        colors = (ctypes.c_uint16 * 4)(0x7FFF, 0x56B5, 0x294A, 0x0000)
        assert lib.miyu_set_tilt(core, 0x8100, 0x8200) == MIYU_OK
        assert lib.miyu_set_gyro(core, 100) == MIYU_OK
        assert lib.miyu_set_solar(core, 9) == MIYU_OK
        assert lib.miyu_set_sgb_border(core, 1) == MIYU_OK
        assert lib.miyu_set_dmg_palette(core, colors) == MIYU_OK
        assert lib.miyu_set_dmg_palette(core, None) == INVALID_ARGUMENT
        assert lib.miyu_rumble(core) in (0, 1)

        ereader_rom = (ctypes.c_uint8 * 0x200)()
        ctypes.memmove(ctypes.byref(ereader_rom, 0xAC), b"PEAJ", 4)
        ereader_rom[0:4] = (ctypes.c_uint8 * 4)(0xFE, 0xFF, 0xFF, 0xEA)
        assert lib.miyu_load_rom(core, ereader_rom, len(ereader_rom), 6, 0) == MIYU_OK
        assert lib.miyu_queue_ereader_card(core, card, len(card)) == MIYU_OK
        small_card = (ctypes.c_uint8 * 10)()
        assert (
            lib.miyu_queue_ereader_card(core, small_card, len(small_card))
            == INVALID_CARD
        )
        tiny_png = (ctypes.c_uint8 * 3)(1, 2, 3)
        assert (
            lib.miyu_queue_ereader_png(core, tiny_png, len(tiny_png), None)
            == INVALID_PNG
        )
        assert lib.miyu_queue_ereader_card(core, card, len(card)) == MIYU_OK
        png = make_rgb_png(992, 40)
        png_buf = (ctypes.c_uint8 * len(png)).from_buffer_copy(png)
        assert lib.miyu_queue_ereader_png(core, png_buf, len(png), None) == MIYU_OK
        region_opts = EReaderOptions(region_x=1, region_width=992, region_height=40)
        assert (
            lib.miyu_queue_ereader_png(
                core, png_buf, len(png), ctypes.byref(region_opts)
            )
            == INVALID_REGION
        )
        ink_opts = EReaderOptions(ink_percent=101)
        assert (
            lib.miyu_queue_ereader_png(core, png_buf, len(png), ctypes.byref(ink_opts))
            == INVALID_ARGUMENT
        )
        threshold_opts = EReaderOptions(threshold=300)
        assert (
            lib.miyu_queue_ereader_png(
                core, png_buf, len(png), ctypes.byref(threshold_opts)
            )
            == INVALID_ARGUMENT
        )
        for _ in range(13):
            assert lib.miyu_queue_ereader_card(core, card, len(card)) == MIYU_OK
        assert lib.miyu_queue_ereader_card(core, card, len(card)) == CARD_QUEUE_FULL
        assert lib.miyu_set_tilt(core, 0x3A0, 0x3A0) == MIYU_OK
        assert lib.miyu_set_gyro(core, 1200) == MIYU_OK
        assert lib.miyu_set_solar(core, 9) == MIYU_OK
        assert lib.miyu_set_sgb_border(core, 0) == MIYU_OK
        assert lib.miyu_rumble(core) in (0, 1)
        assert lib.miyu_set_dmg_palette(core, colors) == INVALID_MODEL

        # Memory blocks, runtime cheats, host controls and GB palette presets.
        assert lib.miyu_load_rom(core, rom, len(rom), 1, 0) == MIYU_OK
        lib.miyu_memory_block_count.argtypes = [ctypes.c_void_p]
        lib.miyu_memory_block_count.restype = ctypes.c_size_t
        lib.miyu_memory_block_get.argtypes = [
            ctypes.c_void_p,
            ctypes.c_size_t,
            ctypes.POINTER(MemoryBlock),
        ]
        lib.miyu_memory_block_get.restype = ctypes.c_int
        lib.miyu_cheat_add.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
        lib.miyu_cheat_add.restype = ctypes.c_int
        lib.miyu_cheat_clear.argtypes = [ctypes.c_void_p]
        lib.miyu_cheat_clear.restype = ctypes.c_int
        lib.miyu_gb_palette_count.restype = ctypes.c_size_t
        lib.miyu_gb_palette_name.argtypes = [ctypes.c_size_t]
        lib.miyu_gb_palette_name.restype = ctypes.c_char_p
        lib.miyu_set_gb_palette.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
        lib.miyu_set_gb_palette.restype = ctypes.c_int
        lib.miyu_set_allow_opposing_directions.argtypes = [
            ctypes.c_void_p,
            ctypes.c_int,
        ]
        lib.miyu_set_allow_opposing_directions.restype = ctypes.c_int
        lib.miyu_set_idle_optimization.argtypes = [ctypes.c_void_p, ctypes.c_int]
        lib.miyu_set_idle_optimization.restype = ctypes.c_int
        lib.miyu_set_gbp_detection.argtypes = [ctypes.c_void_p, ctypes.c_int]
        lib.miyu_set_gbp_detection.restype = ctypes.c_int
        lib.miyu_boot_to_entry.argtypes = [ctypes.c_void_p, ctypes.c_uint64]
        lib.miyu_boot_to_entry.restype = ctypes.c_int
        assert lib.miyu_set_gb_palette(core, b"No Such Palette") == INVALID_ARGUMENT
        assert lib.miyu_set_gb_palette(core, b"DMG Green") == MIYU_OK
        assert lib.miyu_gb_palette_count() == 48
        assert lib.miyu_gb_palette_name(0) == b"Grayscale"
        assert lib.miyu_gb_palette_name(48) is None
        block_count = lib.miyu_memory_block_count(core)
        assert block_count > 0, block_count
        wram_ptr = None
        for index in range(block_count):
            block = MemoryBlock()
            assert (
                lib.miyu_memory_block_get(core, index, ctypes.byref(block)) == MIYU_OK
            )
            assert block.ptr and block.length > 0
            if block.start == 0xC000:
                assert block.length == 0x2000
                assert block.flags & 2  # MIYU_MEMORY_SYSTEM_RAM
                wram_ptr = block.ptr
        assert wram_ptr, block_count
        out_of_range = MemoryBlock()
        assert (
            lib.miyu_memory_block_get(core, 999, ctypes.byref(out_of_range))
            == INVALID_ARGUMENT
        )
        assert lib.miyu_cheat_add(core, b"not a code") == INVALID_CHEAT
        assert lib.miyu_cheat_add(core, b"C000:42") == MIYU_OK
        ctypes.memset(wram_ptr, 0, 1)
        assert lib.miyu_run_frame(core) == MIYU_OK
        assert ctypes.string_at(wram_ptr, 1) == b"\x42"
        assert lib.miyu_cheat_clear(core) == MIYU_OK
        ctypes.memset(wram_ptr, 0, 1)
        assert lib.miyu_run_frame(core) == MIYU_OK
        assert ctypes.string_at(wram_ptr, 1) == b"\x00"
        assert lib.miyu_set_allow_opposing_directions(core, 0) == MIYU_OK
        assert lib.miyu_set_allow_opposing_directions(core, 1) == MIYU_OK
        assert lib.miyu_set_idle_optimization(core, 0) == MIYU_OK
        assert lib.miyu_set_idle_optimization(core, 1) == MIYU_OK
        assert lib.miyu_set_idle_optimization(core, 2) == MIYU_OK
        assert lib.miyu_set_idle_optimization(core, 99) == INVALID_ARGUMENT
        assert lib.miyu_set_gbp_detection(core, 1) == MIYU_OK
        assert lib.miyu_boot_to_entry(core, 0) == MIYU_OK

        # Logging callback: context, level filter, categories and last_error parity.
        LOG_CALLBACK = ctypes.CFUNCTYPE(
            None, ctypes.c_void_p, ctypes.c_int, ctypes.c_int, ctypes.c_char_p
        )
        events = []

        def on_log(context, level, category, message):
            events.append((context, level, category, message))

        log_cb = LOG_CALLBACK(on_log)
        context = ctypes.c_void_p(0x2468)
        assert (
            lib.miyu_set_log_callback(
                core, ctypes.cast(log_cb, ctypes.c_void_p), context
            )
            == MIYU_OK
        )
        assert lib.miyu_set_log_level(core, LOG_LEVEL_INFO) == MIYU_OK
        assert lib.miyu_load_rom(core, rom, len(rom), 1, 0) == MIYU_OK
        assert len(events) == 1
        assert events[0][0] == 0x2468, events
        assert events[0][1] == LOG_LEVEL_INFO and events[0][2] == LOG_CATEGORY_CORE
        assert b"loaded" in events[0][3]
        assert lib.miyu_set_log_level(core, LOG_LEVEL_ERROR) == MIYU_OK
        assert lib.miyu_load_rom(core, rom, len(rom), 1, 0) == MIYU_OK
        assert len(events) == 1
        assert lib.miyu_set_save_kind(core, 99) == INVALID_SAVE_KIND
        assert len(events) == 2
        assert events[1][1] == LOG_LEVEL_ERROR and events[1][2] == LOG_CATEGORY_SAVE
        assert events[1][3].decode() == lib.miyu_last_error(core).decode()
        assert lib.miyu_set_log_level(core, 99) == INVALID_LOG_LEVEL
        assert len(events) == 3
        assert events[2][1] == LOG_LEVEL_ERROR and events[2][2] == LOG_CATEGORY_SYSTEM
        assert lib.miyu_set_log_callback(core, None, None) == MIYU_OK
        assert lib.miyu_set_rtc_time(core, 946684800) == RTC_UNAVAILABLE
        assert len(events) == 3
        assert b"RTC" in lib.miyu_last_error(core)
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
