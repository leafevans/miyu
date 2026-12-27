# SPDX-License-Identifier: MPL-2.0
"""Headless libretro frontend smoke test for the installed Miyu core adapter.

Defines a minimal ABI-compatible fake frontend (environment, video, audio,
input and rumble callbacks), loads zig-out/**/miyu_libretro.*, and exercises the
full lifecycle, options, both pixel formats, pad polling, audio, memory,
serialization and geometry on GB and GBA ROMs. Standard library only.
"""

import argparse
import ctypes
import struct
import threading
from pathlib import Path

from common import ROOT


def find_library(explicit):
    if explicit is not None:
        path = Path(explicit).resolve()
        if not path.exists():
            raise SystemExit(f"libretro core not found: {path}")
        return path
    names = (
        "miyu_libretro.dll",
        "libmiyu_libretro.so",
        "libmiyu_libretro.dylib",
        "miyu_libretro.so",
        "miyu_libretro.dylib",
    )
    for name in names:
        hits = sorted((ROOT / "zig-out").rglob(name))
        if hits:
            return hits[0].resolve()
    raise SystemExit("libretro core not found under zig-out; run `zig build` first")


class RetroGameInfo(ctypes.Structure):
    _fields_ = [
        ("path", ctypes.c_char_p),
        ("data", ctypes.c_void_p),
        ("size", ctypes.c_size_t),
        ("meta", ctypes.c_char_p),
    ]


class RetroSystemInfo(ctypes.Structure):
    _fields_ = [
        ("library_name", ctypes.c_char_p),
        ("library_version", ctypes.c_char_p),
        ("valid_extensions", ctypes.c_char_p),
        ("need_fullpath", ctypes.c_bool),
        ("block_extract", ctypes.c_bool),
    ]


class RetroGameGeometry(ctypes.Structure):
    _fields_ = [
        ("base_width", ctypes.c_uint),
        ("base_height", ctypes.c_uint),
        ("max_width", ctypes.c_uint),
        ("max_height", ctypes.c_uint),
        ("aspect_ratio", ctypes.c_float),
    ]


class RetroSystemTiming(ctypes.Structure):
    _fields_ = [("fps", ctypes.c_double), ("sample_rate", ctypes.c_double)]


class RetroSystemAvInfo(ctypes.Structure):
    _fields_ = [("geometry", RetroGameGeometry), ("timing", RetroSystemTiming)]


class RetroVariable(ctypes.Structure):
    _fields_ = [("key", ctypes.c_void_p), ("value", ctypes.c_void_p)]


class RetroInputDescriptor(ctypes.Structure):
    _fields_ = [
        ("port", ctypes.c_uint),
        ("device", ctypes.c_uint),
        ("index", ctypes.c_uint),
        ("id", ctypes.c_uint),
        ("description", ctypes.c_char_p),
    ]


class RetroMessage(ctypes.Structure):
    _fields_ = [("msg", ctypes.c_void_p), ("frames", ctypes.c_uint)]


class RetroRumbleInterface(ctypes.Structure):
    _fields_ = [("set_rumble_state", ctypes.c_void_p)]


ENV_FUNC = ctypes.CFUNCTYPE(ctypes.c_bool, ctypes.c_uint, ctypes.c_void_p)
VIDEO_FUNC = ctypes.CFUNCTYPE(
    None, ctypes.c_void_p, ctypes.c_uint, ctypes.c_uint, ctypes.c_size_t
)
AUDIO_SAMPLE_FUNC = ctypes.CFUNCTYPE(None, ctypes.c_int16, ctypes.c_int16)
AUDIO_BATCH_FUNC = ctypes.CFUNCTYPE(ctypes.c_size_t, ctypes.c_void_p, ctypes.c_size_t)
INPUT_POLL_FUNC = ctypes.CFUNCTYPE(None)
INPUT_STATE_FUNC = ctypes.CFUNCTYPE(
    ctypes.c_int16, ctypes.c_uint, ctypes.c_uint, ctypes.c_uint, ctypes.c_uint
)
RUMBLE_FUNC = ctypes.CFUNCTYPE(
    ctypes.c_bool, ctypes.c_uint, ctypes.c_int, ctypes.c_uint16
)


def make_gb_battery_rom():
    rom = bytearray(0x8000)
    rom[0x100] = 0x18  # JR -2: stay in a loop
    rom[0x101] = 0xFE
    rom[0x147] = 0x03  # MBC1 + RAM + battery
    rom[0x149] = 0x02  # 8 KiB RAM
    return bytes(rom)


def make_gba_red_rom():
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


def make_gba_logo_rom():
    """A real-header GBA ROM with the Nintendo logo and a branch to red-screen code."""
    rom = bytearray(0x200)
    rom[0:4] = struct.pack("<I", 0xEA00002E)  # B 0xC0
    logo = bytes(
        (
            0x24,
            0xFF,
            0xAE,
            0x51,
            0x69,
            0x9A,
            0xA2,
            0x21,
            0x3D,
            0x84,
            0x82,
            0x0A,
            0x84,
            0xE5,
            0x0A,
        )
    )
    rom[4 : 4 + len(logo)] = logo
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
    rom[0xC0 : 0xC0 + len(body)] = body
    return bytes(rom)


def make_gba_rtc_rom():
    rom = bytearray(0x200)
    rom[0x100:0x108] = b"SIIRTC_V"
    rom[0:4] = b"\xfe\xff\xff\xea"  # B self
    return bytes(rom)


class FakeFrontend:
    def __init__(self, lib):
        self.lib = lib
        self.variables = {}
        self.options = {}
        self.option_buffers = {}
        self.pixel_formats = []
        self.accept_rgb565 = True
        self.input_descriptors = []
        self.messages = []
        self.geometry = []
        self.rumble_queries = 0
        self.rumble_events = []
        self.rumble_cb = RUMBLE_FUNC(self._rumble)
        self.pressed = set()
        self.input_poll_calls = 0
        self.input_state_calls = []
        self.video = {
            "calls": 0,
            "null_calls": 0,
            "data": b"",
            "width": 0,
            "height": 0,
            "pitch": 0,
        }
        self.audio = {
            "batch_calls": 0,
            "batch_frames": 0,
            "sample_calls": 0,
            "sample_frames": 0,
        }
        self.audio_data = bytearray()
        self.video_cb = VIDEO_FUNC(self._video)
        self.audio_sample_cb = AUDIO_SAMPLE_FUNC(self._audio_sample)
        self.audio_batch_cb = AUDIO_BATCH_FUNC(self._audio_batch)
        self.input_poll_cb = INPUT_POLL_FUNC(self._input_poll)
        self.input_state_cb = INPUT_STATE_FUNC(self._input_state)
        self.env_cb = ENV_FUNC(self._environment)
        self.lib.retro_set_environment(ctypes.cast(self.env_cb, ctypes.c_void_p))
        self.lib.retro_set_video_refresh(ctypes.cast(self.video_cb, ctypes.c_void_p))
        self.lib.retro_set_audio_sample(
            ctypes.cast(self.audio_sample_cb, ctypes.c_void_p)
        )
        self.lib.retro_set_audio_sample_batch(
            ctypes.cast(self.audio_batch_cb, ctypes.c_void_p)
        )
        self.lib.retro_set_input_poll(ctypes.cast(self.input_poll_cb, ctypes.c_void_p))
        self.lib.retro_set_input_state(
            ctypes.cast(self.input_state_cb, ctypes.c_void_p)
        )

    def _environment(self, cmd, data):
        if cmd == 2:  # GET_OVERSCAN
            ctypes.c_bool.from_address(data).value = False
            return True
        if cmd == 3:  # GET_CAN_DUPE
            ctypes.c_bool.from_address(data).value = True
            return True
        if cmd == 6:  # SET_MESSAGE
            message = ctypes.cast(data, ctypes.POINTER(RetroMessage)).contents
            text = ctypes.string_at(message.msg).decode() if message.msg else ""
            self.messages.append(text)
            return True
        if cmd == 10:  # SET_PIXEL_FORMAT
            fmt = ctypes.c_int.from_address(data).value
            self.pixel_formats.append(fmt)
            return fmt == 1 or (fmt == 2 and self.accept_rgb565)
        if cmd == 11:  # SET_INPUT_DESCRIPTORS
            arr = (RetroInputDescriptor * 64).from_address(data)
            for item in arr:
                if item.description is None:
                    break
                self.input_descriptors.append(
                    (item.port, item.device, item.id, item.description)
                )
            return True
        if cmd == 15:  # GET_VARIABLE
            var = ctypes.cast(data, ctypes.POINTER(RetroVariable)).contents
            key = ctypes.string_at(var.key).decode() if var.key else ""
            if key in self.options:
                value = self.options[key]
                buf = self.option_buffers.get(key)
                if buf is None:
                    buf = ctypes.create_string_buffer(value.encode())
                    self.option_buffers[key] = buf
                var.value = ctypes.addressof(buf)
                return True
            var.value = None
            return False
        if cmd == 16:  # SET_VARIABLES
            arr = (RetroVariable * 64).from_address(data)
            for item in arr:
                if not item.key:
                    break
                key = ctypes.string_at(item.key).decode()
                value = ctypes.string_at(item.value).decode() if item.value else ""
                self.variables[key] = value
            return True
        if cmd == 17:  # GET_VARIABLE_UPDATE
            ctypes.c_bool.from_address(data).value = False
            return True
        if cmd == 23:  # GET_RUMBLE_INTERFACE
            self.rumble_queries += 1
            iface = ctypes.cast(data, ctypes.POINTER(RetroRumbleInterface)).contents
            iface.set_rumble_state = ctypes.cast(self.rumble_cb, ctypes.c_void_p).value
            return True
        if cmd == 37:  # SET_GEOMETRY
            geometry = ctypes.cast(data, ctypes.POINTER(RetroGameGeometry)).contents
            self.geometry.append(
                (
                    geometry.base_width,
                    geometry.base_height,
                    geometry.max_width,
                    geometry.max_height,
                )
            )
            return True
        return False

    def _video(self, data, width, height, pitch):
        self.video["calls"] += 1
        if not data:
            self.video["null_calls"] += 1
            return
        self.video["width"] = int(width)
        self.video["height"] = int(height)
        self.video["pitch"] = int(pitch)
        self.video["data"] = ctypes.string_at(data, int(pitch) * int(height))

    def _audio_sample(self, left, right):
        self.audio["sample_calls"] += 1
        self.audio["sample_frames"] += 1
        self.audio_data += struct.pack("<hh", left, right)

    def _audio_batch(self, data, frames):
        n = int(frames)
        self.audio["batch_calls"] += 1
        self.audio["batch_frames"] += n
        self.audio_data += ctypes.string_at(data, n * 4)
        return n

    def _input_poll(self):
        self.input_poll_calls += 1

    def _input_state(self, port, device, index, identifier):
        self.input_state_calls.append((port, device, index, identifier))
        if port == 0 and device == 1 and index == 0 and identifier in self.pressed:
            return 1
        return 0

    def _rumble(self, port, effect, strength):
        self.rumble_events.append((port, effect, strength))
        return True

    def reset_video_audio(self):
        self.video.update(
            {
                "calls": 0,
                "null_calls": 0,
                "data": b"",
                "width": 0,
                "height": 0,
                "pitch": 0,
            }
        )
        self.audio.update(
            {"batch_calls": 0, "batch_frames": 0, "sample_calls": 0, "sample_frames": 0}
        )
        self.audio_data = bytearray()
        self.input_poll_calls = 0
        self.input_state_calls = []
        self.messages = []
        self.pixel_formats = []
        self.input_descriptors = []
        self.geometry = []
        self.rumble_events = []

    def load(self, rom, options, path=None):
        self.options = dict(options)
        self.option_buffers = {}
        self.messages = []
        self.input_descriptors = []
        self.pixel_formats = []
        buf = ctypes.create_string_buffer(rom, len(rom))
        info = RetroGameInfo()
        info.path = path.encode() if path else None
        info.data = ctypes.addressof(buf)
        info.size = len(rom)
        info.meta = None
        ok = bool(self.lib.retro_load_game(ctypes.byref(info)))
        del buf
        return ok


def configure(lib):
    lib.retro_api_version.argtypes = []
    lib.retro_api_version.restype = ctypes.c_uint
    for name in (
        "retro_set_environment",
        "retro_set_video_refresh",
        "retro_set_audio_sample",
        "retro_set_audio_sample_batch",
        "retro_set_input_poll",
        "retro_set_input_state",
        "retro_set_controller_port_device",
        "retro_init",
        "retro_deinit",
        "retro_reset",
        "retro_run",
        "retro_unload_game",
        "retro_cheat_reset",
        "retro_cheat_set",
        "retro_get_system_info",
        "retro_get_system_av_info",
    ):
        pass
    for name in (
        "retro_set_environment",
        "retro_set_video_refresh",
        "retro_set_audio_sample",
        "retro_set_audio_sample_batch",
        "retro_set_input_poll",
        "retro_set_input_state",
    ):
        getattr(lib, name).argtypes = [ctypes.c_void_p]
        getattr(lib, name).restype = None
    lib.retro_set_controller_port_device.argtypes = [ctypes.c_uint, ctypes.c_uint]
    lib.retro_set_controller_port_device.restype = None
    lib.retro_init.argtypes = []
    lib.retro_init.restype = None
    lib.retro_deinit.argtypes = []
    lib.retro_deinit.restype = None
    lib.retro_reset.argtypes = []
    lib.retro_reset.restype = None
    lib.retro_run.argtypes = []
    lib.retro_run.restype = None
    lib.retro_unload_game.argtypes = []
    lib.retro_unload_game.restype = None
    lib.retro_cheat_reset.argtypes = []
    lib.retro_cheat_reset.restype = None
    lib.retro_cheat_set.argtypes = [ctypes.c_uint, ctypes.c_bool, ctypes.c_char_p]
    lib.retro_cheat_set.restype = None
    lib.retro_get_system_info.argtypes = [ctypes.POINTER(RetroSystemInfo)]
    lib.retro_get_system_info.restype = None
    lib.retro_get_system_av_info.argtypes = [ctypes.POINTER(RetroSystemAvInfo)]
    lib.retro_get_system_av_info.restype = None
    lib.retro_load_game.argtypes = [ctypes.POINTER(RetroGameInfo)]
    lib.retro_load_game.restype = ctypes.c_bool
    lib.retro_load_game_special.argtypes = [
        ctypes.c_uint,
        ctypes.c_void_p,
        ctypes.c_size_t,
    ]
    lib.retro_load_game_special.restype = ctypes.c_bool
    lib.retro_get_region.argtypes = []
    lib.retro_get_region.restype = ctypes.c_uint
    lib.retro_serialize_size.argtypes = []
    lib.retro_serialize_size.restype = ctypes.c_size_t
    lib.retro_serialize.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
    lib.retro_serialize.restype = ctypes.c_bool
    lib.retro_unserialize.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
    lib.retro_unserialize.restype = ctypes.c_bool
    lib.retro_get_memory_data.argtypes = [ctypes.c_uint]
    lib.retro_get_memory_data.restype = ctypes.c_void_p
    lib.retro_get_memory_size.argtypes = [ctypes.c_uint]
    lib.retro_get_memory_size.restype = ctypes.c_size_t


def av_info(lib):
    av = RetroSystemAvInfo()
    lib.retro_get_system_av_info(ctypes.byref(av))
    return av


def check_av(av, width, height):
    g = av.geometry
    assert (g.base_width, g.base_height) == (width, height), (
        g.base_width,
        g.base_height,
    )
    assert (g.max_width, g.max_height) == (256, 224), (g.max_width, g.max_height)
    assert abs(g.aspect_ratio - width / height) < 1e-4, g.aspect_ratio
    assert abs(av.timing.fps - 59.72750056960583) < 0.01, av.timing.fps
    assert av.timing.sample_rate == 48000.0, av.timing.sample_rate


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--library", type=Path, default=None)
    args = parser.parse_args()
    lib = ctypes.CDLL(str(find_library(args.library)))
    configure(lib)
    assert lib.retro_api_version() == 1

    sysinfo = RetroSystemInfo()
    lib.retro_get_system_info(ctypes.byref(sysinfo))
    assert sysinfo.library_name == b"Miyu", sysinfo.library_name
    assert sysinfo.library_version, sysinfo.library_version
    assert sysinfo.valid_extensions == b"gb|gbc|gba", sysinfo.valid_extensions
    assert not sysinfo.need_fullpath and not sysinfo.block_extract

    front = FakeFrontend(lib)
    # Empty lifecycle: no ROM, no memory, no state, no crash.
    assert not lib.retro_get_memory_data(0)
    assert lib.retro_get_memory_size(0) == 0
    assert lib.retro_serialize_size() == 0
    assert not front.load(b"", {})  # empty ROM rejected before init/load state
    lib.retro_init()
    assert front.variables == {
        "miyu_model": "auto",
        "miyu_save_kind": "auto",
        "miyu_rtc_mode": "emulated",
        "miyu_rtc_utc_offset": "0",
        "miyu_pixel_format": "xrgb8888",
        "miyu_sgb_border": "enabled",
    }, front.variables
    lib.retro_run()  # no-op without a game
    lib.retro_reset()  # no-op without a game
    assert lib.retro_get_region() == 0

    # ---- GB: lifecycle, XRGB8888 video, audio, input, battery, serialize ----
    gb_rom = make_gb_battery_rom()
    front.reset_video_audio()
    front.pressed = {8, 0, 2, 3, 7, 6, 4, 5, 11, 10}
    assert front.load(gb_rom, {})
    assert front.pixel_formats == [1], front.pixel_formats
    check_av(av_info(lib), 160, 144)
    ids = {entry[2]: entry[3] for entry in front.input_descriptors}
    assert ids == {
        8: b"A",
        0: b"B",
        2: b"Select",
        3: b"Start",
        4: b"Up",
        5: b"Down",
        6: b"Left",
        7: b"Right",
        10: b"L",
        11: b"R",
    }, ids
    assert front.rumble_queries >= 1
    assert lib.retro_get_memory_size(0) == 8192
    assert lib.retro_get_memory_size(1) == 0
    battery_ptr = lib.retro_get_memory_data(0)
    assert battery_ptr
    pattern = bytes(((i * 37 + 11) & 0xFF) for i in range(8192))
    ctypes.memmove(battery_ptr, pattern, len(pattern))

    lib.retro_run()
    assert front.input_poll_calls == 1
    queried = {entry[3] for entry in front.input_state_calls}
    assert {8, 0, 2, 3, 7, 6, 4, 5, 11, 10} <= queried, queried
    assert (
        front.video["calls"] == 1
        and front.video["width"] == 160
        and front.video["height"] == 144
    )
    assert front.video["pitch"] == 640
    xrgb_frame = front.video["data"]
    assert len(xrgb_frame) == 640 * 144
    assert xrgb_frame[3::4] == b"\xff" * (160 * 144)  # alpha is always opaque
    assert front.audio["batch_calls"] >= 1 and front.audio["batch_frames"] > 0
    assert len(front.audio_data) == front.audio["batch_frames"] * 4
    assert bytes(ctypes.string_at(battery_ptr, 8192)) == pattern

    # Serialize/restore reproduces the next frame; damaged data is rejected.
    state_size = lib.retro_serialize_size()
    assert state_size > 0
    state = (ctypes.c_ubyte * state_size)()
    assert lib.retro_serialize(ctypes.cast(state, ctypes.c_void_p), state_size)
    raw_state = bytes(state)
    assert raw_state[:4] == b"MIYU" and int.from_bytes(raw_state[4:6], "little") == 3
    lib.retro_run()
    next_frame = front.video["data"]
    assert lib.retro_unserialize(ctypes.cast(state, ctypes.c_void_p), state_size)
    lib.retro_run()
    assert front.video["data"] == next_frame
    bad = bytearray(raw_state)
    bad[0] ^= 1
    bad_buf = (ctypes.c_ubyte * len(bad)).from_buffer_copy(bytes(bad))
    assert not lib.retro_unserialize(ctypes.cast(bad_buf, ctypes.c_void_p), state_size)
    lib.retro_run()
    assert lib.retro_reset() is None
    lib.retro_run()
    assert front.video["width"] == 160
    lib.retro_unload_game()
    assert not lib.retro_get_memory_data(0) and lib.retro_get_memory_size(0) == 0

    # ---- GB: MBC6 flash+RAM save image (1 MiB flash + 32 KiB RAM) ----
    mbc6_rom = bytearray(0x8000)
    mbc6_rom[0x100] = 0x18
    mbc6_rom[0x101] = 0xFE
    mbc6_rom[0x147] = 0x20  # MBC6
    mbc6_rom[0x149] = 0x03  # 32 KiB RAM
    front.reset_video_audio()
    assert front.load(bytes(mbc6_rom), {})
    assert lib.retro_get_memory_size(0) == 0x108000, lib.retro_get_memory_size(0)
    mbc6_ptr = lib.retro_get_memory_data(0)
    assert mbc6_ptr
    # v3 serialization carries the attached MBC6 flash; a frontend buffer edit
    # survives run/serialize/unserialize through the same memory view.
    flash_off = 0x8000 + 0x1234
    flash_pattern = bytes((i * 37 + 11) & 0xFF for i in range(64))
    ctypes.memmove(mbc6_ptr + flash_off, flash_pattern, len(flash_pattern))
    lib.retro_run()
    assert ctypes.string_at(mbc6_ptr + flash_off, len(flash_pattern)) == flash_pattern
    mbc6_state_size = lib.retro_serialize_size()
    assert mbc6_state_size > 0x108000
    mbc6_state = (ctypes.c_ubyte * mbc6_state_size)()
    assert lib.retro_serialize(
        ctypes.cast(mbc6_state, ctypes.c_void_p), mbc6_state_size
    )
    assert (
        bytes(mbc6_state[:6])[:4] == b"MIYU"
        and int.from_bytes(bytes(mbc6_state[4:6]), "little") == 3
    )
    ctypes.memset(mbc6_ptr + flash_off, 0, len(flash_pattern))
    lib.retro_run()
    assert ctypes.string_at(mbc6_ptr + flash_off, len(flash_pattern)) == bytes(
        len(flash_pattern)
    )
    assert lib.retro_unserialize(
        ctypes.cast(mbc6_state, ctypes.c_void_p), mbc6_state_size
    )
    assert ctypes.string_at(mbc6_ptr + flash_off, len(flash_pattern)) == flash_pattern
    lib.retro_unload_game()

    # ---- GB: RGB565 conversion and audio-sample fallback ----
    front.reset_video_audio()
    front.pressed = {8, 0, 2, 3, 7, 6, 4, 5, 11, 10}
    lib.retro_set_audio_sample_batch(None)
    assert front.load(gb_rom, {"miyu_pixel_format": "rgb565"})
    assert front.pixel_formats == [2], front.pixel_formats
    check_av(av_info(lib), 160, 144)
    lib.retro_run()
    assert (
        front.video["pitch"] == 320
        and front.video["width"] == 160
        and front.video["height"] == 144
    )
    rgb565_frame = front.video["data"]
    assert len(rgb565_frame) == 320 * 144
    assert front.audio["sample_calls"] > 0 and front.audio["batch_calls"] == 0
    # Compare the same first frame with the XRGB8888 capture: 5/6/5 packing.
    for y in range(144):
        for x in range(160):
            xo = y * 640 + x * 4
            r, g, b = xrgb_frame[xo], xrgb_frame[xo + 1], xrgb_frame[xo + 2]
            expected = ((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3)
            actual = struct.unpack_from("<H", rgb565_frame, y * 320 + x * 2)[0]
            assert actual == expected, (x, y, hex(actual), hex(expected))
    lib.retro_unload_game()
    lib.retro_set_audio_sample_batch(ctypes.cast(front.audio_batch_cb, ctypes.c_void_p))

    # ---- RGB565 rejection falls back to XRGB8888 ----
    front.reset_video_audio()
    front.accept_rgb565 = False
    assert front.load(gb_rom, {"miyu_pixel_format": "rgb565"})
    assert front.pixel_formats == [2, 1], front.pixel_formats
    assert any("RGB565" in message for message in front.messages), front.messages
    assert av_info(lib).geometry.base_width == 160
    lib.retro_unload_game()
    front.accept_rgb565 = True

    # ---- GB: forced SGB model and border option change geometry ----
    front.reset_video_audio()
    assert front.load(gb_rom, {"miyu_model": "sgb"})
    assert front.pixel_formats == [1]
    check_av(av_info(lib), 256, 224)
    lib.retro_run()
    assert (
        front.video["width"] == 256
        and front.video["height"] == 224
        and front.video["pitch"] == 1024
    )
    lib.retro_unload_game()
    assert front.load(gb_rom, {"miyu_model": "sgb", "miyu_sgb_border": "disabled"})
    check_av(av_info(lib), 160, 144)
    lib.retro_run()
    assert front.video["width"] == 160 and front.video["height"] == 144
    lib.retro_unload_game()

    # ---- GBA: red ROM conversion in both pixel formats ----
    red_rom = make_gba_red_rom()
    front.reset_video_audio()
    assert front.load(red_rom, {}, path="red.gba")  # auto model via path extension
    check_av(av_info(lib), 240, 160)
    lib.retro_run()
    assert (
        front.video["width"] == 240
        and front.video["height"] == 160
        and front.video["pitch"] == 960
    )
    assert front.video["data"][:4] == b"\x00\x00\xff\xff", front.video["data"][:4].hex()
    lib.retro_unload_game()

    front.reset_video_audio()
    assert front.load(red_rom, {"miyu_pixel_format": "rgb565"}, path="red.gba")
    lib.retro_run()
    assert front.video["pitch"] == 480
    assert struct.unpack_from("<H", front.video["data"], 0)[0] == 0xF800
    lib.retro_unload_game()

    # ---- Pathless GBA content: Nintendo logo in the header selects GBA ----
    front.reset_video_audio()
    assert front.load(make_gba_logo_rom(), {})
    check_av(av_info(lib), 240, 160)
    lib.retro_run()
    assert front.video["data"][:4] == bytes((0, 0, 255, 255))
    lib.retro_unload_game()

    # ---- Non-.gba path still uses the GBA header logo (zip/temp/.bin content) ----
    front.reset_video_audio()
    assert front.load(make_gba_logo_rom(), {}, path="uploaded.bin")
    check_av(av_info(lib), 240, 160)
    lib.retro_run()
    assert front.video["data"][:4] == bytes((0, 0, 255, 255))
    lib.retro_unload_game()

    # ---- GBA RTC + save kind + RTC memory + options ----
    rtc_rom = make_gba_rtc_rom()
    front.reset_video_audio()
    assert front.load(
        rtc_rom,
        {
            "miyu_save_kind": "flash128",
            "miyu_rtc_mode": "host",
            "miyu_rtc_utc_offset": "60",
        },
        path="rtc.gba",
    )
    check_av(av_info(lib), 240, 160)
    assert lib.retro_get_memory_size(0) == 131072, lib.retro_get_memory_size(0)
    assert lib.retro_get_memory_size(1) == 131088, lib.retro_get_memory_size(1)
    save_ptr = lib.retro_get_memory_data(0)
    rtc_ptr = lib.retro_get_memory_data(1)
    assert save_ptr and rtc_ptr
    assert bytes(ctypes.string_at(rtc_ptr, 131072)) == bytes(
        ctypes.string_at(save_ptr, 131072)
    )
    lib.retro_run()
    assert front.video["width"] == 240 and front.video["height"] == 160
    assert front.rumble_queries >= 1
    state_size = lib.retro_serialize_size()
    assert state_size > 0
    state = (ctypes.c_ubyte * state_size)()
    assert lib.retro_serialize(ctypes.cast(state, ctypes.c_void_p), state_size)
    assert bytes(state)[:4] == b"MIYU"
    assert lib.retro_unserialize(ctypes.cast(state, ctypes.c_void_p), state_size)
    lib.retro_run()
    lib.retro_unload_game()

    # ---- Direct GBA battery view: SAVE_RAM/RTC edits, snapshot, save kinds ----
    front.reset_video_audio()
    assert front.load(
        rtc_rom,
        {"miyu_save_kind": "flash128", "miyu_rtc_mode": "host"},
        path="rtc.gba",
    )
    lib.retro_run()
    save_ptr = lib.retro_get_memory_data(0)
    rtc_ptr = lib.retro_get_memory_data(1)
    assert save_ptr and rtc_ptr
    pattern = bytes((i * 37 + 11) & 0xFF for i in range(256))
    ctypes.memmove(save_ptr, pattern, len(pattern))
    lib.retro_run()
    # The live battery pointer and the RTC save image agree after the frame.
    assert bytes(ctypes.string_at(save_ptr, len(pattern))) == pattern
    assert bytes(ctypes.string_at(rtc_ptr, len(pattern))) == pattern

    # Frontend writes to RTC memory win before the next state-changing call.
    rtc_pattern = bytes((i * 53 + 5) & 0xFF for i in range(256))
    ctypes.memmove(rtc_ptr, rtc_pattern, len(rtc_pattern))
    lib.retro_run()
    assert bytes(ctypes.string_at(save_ptr, len(rtc_pattern))) == rtc_pattern
    assert bytes(ctypes.string_at(rtc_ptr, len(rtc_pattern))) == rtc_pattern

    # Snapshot restore replaces the battery in place; the direct view stays valid.
    state_size = lib.retro_serialize_size()
    state = (ctypes.c_ubyte * state_size)()
    assert lib.retro_serialize(ctypes.cast(state, ctypes.c_void_p), state_size)
    before = bytes(ctypes.string_at(save_ptr, 131072))
    ctypes.memmove(save_ptr, b"\xa5" * 256, 256)
    lib.retro_run()
    assert bytes(ctypes.string_at(save_ptr, 256)) == b"\xa5" * 256
    assert lib.retro_unserialize(ctypes.cast(state, ctypes.c_void_p), state_size)
    assert lib.retro_get_memory_data(0) == save_ptr
    assert bytes(ctypes.string_at(save_ptr, 131072)) == before
    lib.retro_run()
    assert bytes(ctypes.string_at(rtc_ptr, 131072)) == before
    lib.retro_unload_game()

    # Every GBA save kind keeps the battery contiguous and survives frames.
    for kind, size in (
        ("sram", 32768),
        ("sram64", 65536),
        ("flash64", 65536),
        ("flash128", 131072),
        ("eeprom512", 512),
        ("eeprom8k", 8192),
    ):
        front.reset_video_audio()
        assert front.load(
            rtc_rom, {"miyu_save_kind": kind, "miyu_rtc_mode": "host"}, path="rtc.gba"
        )
        assert lib.retro_get_memory_size(0) == size, (
            kind,
            lib.retro_get_memory_size(0),
        )
        assert lib.retro_get_memory_size(1) == size + 16
        save_ptr = lib.retro_get_memory_data(0)
        rtc_ptr = lib.retro_get_memory_data(1)
        assert save_ptr and rtc_ptr
        marker = bytes((i * 29 + 3) & 0xFF for i in range(16))
        ctypes.memmove(save_ptr, marker, len(marker))
        lib.retro_run()
        assert bytes(ctypes.string_at(save_ptr, len(marker))) == marker
        assert bytes(ctypes.string_at(rtc_ptr, len(marker))) == marker
        lib.retro_unload_game()

    # ---- Error paths are reported via SET_MESSAGE ----
    front.reset_video_audio()
    assert not front.load(rtc_rom, {"miyu_model": "bogus"})
    assert any("miyu_model" in message for message in front.messages), front.messages
    assert not front.load(gb_rom, {"miyu_pixel_format": "bogus"})
    assert any("miyu_pixel_format" in message for message in front.messages), (
        front.messages
    )

    lib.retro_deinit()
    print(f"libretro headless frontend: OK ({find_library(args.library).name})")


def _main_on_frontend_thread():
    # Debug Zig builds have much larger stack frames than release cores; real
    # frontends run cores on their own roomy threads, so emulate that here.
    errors = []

    def target():
        try:
            main()
        except Exception as exc:  # noqa: BLE001 - re-raised on the calling thread
            errors.append(exc)

    threading.stack_size(16 * 1024 * 1024)
    thread = threading.Thread(target=target, name="libretro-headless")
    thread.start()
    thread.join()
    if errors:
        raise errors[0]


if __name__ == "__main__":
    _main_on_frontend_thread()
