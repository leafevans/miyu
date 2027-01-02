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

from common import find_zig_out, gba_red_rom, workspace_tempdir


def find_library(explicit):
    if explicit is not None:
        path = Path(explicit).resolve()
        if not path.exists():
            raise SystemExit(f"libretro core not found: {path}")
        return path
    return find_zig_out(
        (
            "miyu_libretro.dll",
            "libmiyu_libretro.so",
            "libmiyu_libretro.dylib",
            "miyu_libretro.so",
            "miyu_libretro.dylib",
        ),
        "libretro core",
    )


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


class RetroMemoryDescriptor(ctypes.Structure):
    _fields_ = [
        ("flags", ctypes.c_uint64),
        ("ptr", ctypes.c_void_p),
        ("offset", ctypes.c_size_t),
        ("start", ctypes.c_size_t),
        ("select", ctypes.c_size_t),
        ("disconnect", ctypes.c_size_t),
        ("len", ctypes.c_size_t),
        ("addrspace", ctypes.c_char_p),
    ]


class RetroMemoryMap(ctypes.Structure):
    _fields_ = [
        ("descriptors", ctypes.POINTER(RetroMemoryDescriptor)),
        ("num_descriptors", ctypes.c_uint),
    ]


class RetroCoreOptionValue(ctypes.Structure):
    _fields_ = [("value", ctypes.c_char_p), ("label", ctypes.c_char_p)]


class RetroCoreOptionV2Category(ctypes.Structure):
    _fields_ = [
        ("key", ctypes.c_char_p),
        ("desc", ctypes.c_char_p),
        ("info", ctypes.c_char_p),
    ]


class RetroCoreOptionV2Definition(ctypes.Structure):
    _fields_ = [
        ("key", ctypes.c_char_p),
        ("desc", ctypes.c_char_p),
        ("desc_categorized", ctypes.c_char_p),
        ("info", ctypes.c_char_p),
        ("info_categorized", ctypes.c_char_p),
        ("category_key", ctypes.c_char_p),
        ("values", RetroCoreOptionValue * 128),
        ("default_value", ctypes.c_char_p),
    ]


class RetroCoreOptionsV2(ctypes.Structure):
    _fields_ = [
        ("categories", ctypes.POINTER(RetroCoreOptionV2Category)),
        ("definitions", ctypes.POINTER(RetroCoreOptionV2Definition)),
    ]


class RetroSensorInterface(ctypes.Structure):
    _fields_ = [
        ("set_sensor_state", ctypes.c_void_p),
        ("get_sensor_input", ctypes.c_void_p),
    ]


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
SENSOR_SET_STATE_FUNC = ctypes.CFUNCTYPE(
    ctypes.c_bool, ctypes.c_uint, ctypes.c_int, ctypes.c_uint
)
SENSOR_GET_INPUT_FUNC = ctypes.CFUNCTYPE(ctypes.c_float, ctypes.c_uint, ctypes.c_uint)


def make_gb_battery_rom():
    rom = bytearray(0x8000)
    rom[0x100] = 0x18  # JR -2: stay in a loop
    rom[0x101] = 0xFE
    rom[0x147] = 0x03  # MBC1 + RAM + battery
    rom[0x149] = 0x02  # 8 KiB RAM
    return bytes(rom)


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


def make_gba_keyinput_rom():
    """GBA ROM that copies KEYINPUT (0x04000130) into EWRAM[0..2] every frame."""
    rom = bytearray(0x200)
    words = [
        0xE59F0010,  # ldr r0, [pc, #16] -> 0x18: KEYINPUT
        0xE59F2010,  # ldr r2, [pc, #16] -> 0x1C: EWRAM
        0xE1D010B0,  # ldrh r1, [r0]
        0xE1C210B0,  # strh r1, [r2]
        0xEAFFFFFC,  # b 0x08
        0xE1A00000,  # nop
        0x04000130,  # KEYINPUT
        0x02000000,  # EWRAM
    ]
    for i, word in enumerate(words):
        struct.pack_into("<I", rom, i * 4, word)
    return bytes(rom)


def make_gba_bios(marker=False):
    """Synthetic 16 KiB GBA BIOS that jumps (or marks EWRAM first) to the ROM."""
    bios = bytearray(0x4000)
    if marker:
        # EWRAM[0] = 0x1234, then ldr pc, =0x08000000.
        words = [
            0xE59F0014,  # ldr r0, [pc, #20] -> 0x1C: 0x02000000
            0xE59F1014,  # ldr r1, [pc, #20] -> 0x20: 0x00001234
            0xE5801000,  # str r1, [r0]
            0xE59FF010,  # ldr pc, [pc, #16] -> 0x24: 0x08000000
            0xE1A00000,
            0xE1A00000,
            0xE1A00000,
            0x02000000,
            0x00001234,
            0x08000000,
        ]
        for i, word in enumerate(words):
            struct.pack_into("<I", bios, i * 4, word)
    else:
        # ldr pc, [pc, #-4] with the ROM entry address right after it.
        struct.pack_into("<II", bios, 0, 0xE51FF004, 0x08000000)
    return bytes(bios)


def descriptor_at(front, start):
    for desc in front.memory_maps:
        if desc["start"] == start:
            return desc
    raise AssertionError(
        f"no memory descriptor at {start:#x}: "
        f"{[hex(d['start']) for d in front.memory_maps]}"
    )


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
        self.core_options_version = 2
        self.v2_options = {}
        self.v2_option_categories = {}
        self.v2_option_calls = 0
        self.system_dir = None
        self.bitmasks = False
        self.sensor_enabled = False
        self.sensor_values = {}
        self.sensor_state_calls = []
        self.sensor_input_calls = []
        self.sensor_input_values = []
        self.memory_maps = []
        self.memory_map_updates = 0
        self.achievements_supported = False
        self.achievement_updates = 0
        self.variable_update = False
        self._system_dir_buffer = None
        self._system_dir_text = None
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
        self.sensor_set_state_cb = SENSOR_SET_STATE_FUNC(self._sensor_set_state)
        self.sensor_get_input_cb = SENSOR_GET_INPUT_FUNC(self._sensor_get_input)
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
        if cmd == 9:  # GET_SYSTEM_DIRECTORY
            if self.system_dir is None:
                return False
            text = str(self.system_dir)
            if self._system_dir_buffer is None or self._system_dir_text != text:
                self._system_dir_buffer = ctypes.create_string_buffer(text.encode())
                self._system_dir_text = text
            ctypes.cast(data, ctypes.POINTER(ctypes.c_void_p))[0] = ctypes.addressof(
                self._system_dir_buffer
            )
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
                if buf is None or buf.value != value.encode():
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
            ctypes.c_bool.from_address(data).value = self.variable_update
            self.variable_update = False
            return True
        if cmd == 23:  # GET_RUMBLE_INTERFACE
            self.rumble_queries += 1
            iface = ctypes.cast(data, ctypes.POINTER(RetroRumbleInterface)).contents
            iface.set_rumble_state = ctypes.cast(self.rumble_cb, ctypes.c_void_p).value
            return True
        if cmd == (25 | 0x10000):  # GET_SENSOR_INTERFACE
            if not self.sensor_enabled:
                return False
            iface = ctypes.cast(data, ctypes.POINTER(RetroSensorInterface)).contents
            iface.set_sensor_state = ctypes.cast(
                self.sensor_set_state_cb, ctypes.c_void_p
            ).value
            iface.get_sensor_input = ctypes.cast(
                self.sensor_get_input_cb, ctypes.c_void_p
            ).value
            return True
        if cmd == (36 | 0x10000):  # SET_MEMORY_MAPS
            mm = ctypes.cast(data, ctypes.POINTER(RetroMemoryMap)).contents
            entries = []
            for i in range(mm.num_descriptors):
                desc = mm.descriptors[i]
                entries.append(
                    {
                        "flags": int(desc.flags),
                        "ptr": desc.ptr,
                        "offset": int(desc.offset),
                        "start": int(desc.start),
                        "select": int(desc.select),
                        "disconnect": int(desc.disconnect),
                        "len": int(desc.len),
                        "addrspace": (
                            desc.addrspace.decode() if desc.addrspace else None
                        ),
                    }
                )
            self.memory_maps = entries
            self.memory_map_updates += 1
            return True
        if cmd == (42 | 0x10000):  # SET_SUPPORT_ACHIEVEMENTS
            self.achievements_supported = bool(ctypes.c_bool.from_address(data).value)
            self.achievement_updates += 1
            return True
        if cmd == (51 | 0x10000):  # GET_INPUT_BITMASKS
            return self.bitmasks
        if cmd == 52:  # GET_CORE_OPTIONS_VERSION
            ctypes.c_uint.from_address(data).value = self.core_options_version
            return True
        if cmd == 67:  # SET_CORE_OPTIONS_V2
            opts = ctypes.cast(data, ctypes.POINTER(RetroCoreOptionsV2)).contents
            categories = {}
            if opts.categories:
                index = 0
                while True:
                    cat = opts.categories[index]
                    if not cat.key:
                        break
                    categories[cat.key.decode()] = {
                        "desc": cat.desc.decode() if cat.desc else None,
                        "info": cat.info.decode() if cat.info else None,
                    }
                    index += 1
            options = {}
            if opts.definitions:
                index = 0
                while True:
                    definition = opts.definitions[index]
                    if not definition.key:
                        break
                    values = []
                    for value_index in range(128):
                        value = definition.values[value_index]
                        if not value.value:
                            break
                        values.append(
                            (
                                value.value.decode(),
                                value.label.decode() if value.label else None,
                            )
                        )
                    options[definition.key.decode()] = {
                        "desc": (definition.desc.decode() if definition.desc else None),
                        "info": (definition.info.decode() if definition.info else None),
                        "category": (
                            definition.category_key.decode()
                            if definition.category_key
                            else None
                        ),
                        "values": values,
                        "default": (
                            definition.default_value.decode()
                            if definition.default_value
                            else None
                        ),
                    }
                    index += 1
            self.v2_option_categories = categories
            self.v2_options = options
            self.v2_option_calls += 1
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
        if identifier == 256:
            if not self.bitmasks:
                return 0
            mask = 0
            for key in self.pressed:
                if 0 <= key < 16:
                    mask |= 1 << key
            return ctypes.c_int16(mask).value
        if port == 0 and device == 1 and index == 0 and identifier in self.pressed:
            return 1
        return 0

    def _sensor_set_state(self, port, action, rate):
        self.sensor_state_calls.append((port, action, rate))
        return True

    def _sensor_get_input(self, port, identifier):
        value = float(self.sensor_values.get(identifier, 0.0))
        self.sensor_input_calls.append((port, identifier))
        self.sensor_input_values.append((port, identifier, value))
        return value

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
        self.sensor_state_calls = []
        self.sensor_input_calls = []
        self.sensor_input_values = []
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
    expected_defaults = {
        "miyu_model": "auto",
        "miyu_save_kind": "auto",
        "miyu_rtc_mode": "emulated",
        "miyu_rtc_utc_offset": "0",
        "miyu_pixel_format": "xrgb8888",
        "miyu_sgb_border": "enabled",
        "miyu_use_bios": "enabled",
        "miyu_skip_bios": "disabled",
        "miyu_gb_colors": "Grayscale",
        "miyu_audio_low_pass_filter": "disabled",
        "miyu_audio_low_pass_range": "60",
        "miyu_allow_opposing_directions": "no",
        "miyu_solar_sensor_level": "0",
        "miyu_force_gbp": "OFF",
        "miyu_idle_optimization": "Remove Known",
        "miyu_frameskip": "0",
    }
    # Legacy SET_VARIABLES strings are "Label; default|value|...".
    assert set(front.variables) == set(expected_defaults), front.variables
    for key, default in expected_defaults.items():
        label, separator, choices = front.variables[key].partition("; ")
        assert separator and label, front.variables[key]
        assert choices.split("|")[0] == default, (key, front.variables[key])
    assert "miyu_gb_colors_preset" not in front.variables
    assert len(front.variables["miyu_gb_colors"].split("; ", 1)[1].split("|")) == 48

    # ---- Core options v2 metadata and v0/v1 legacy fallback ----
    assert len(front.v2_options) == 16, sorted(front.v2_options)
    assert set(front.v2_options) == set(expected_defaults)
    assert set(front.v2_option_categories) == {
        "system",
        "video",
        "audio",
        "input",
        "performance",
    }, front.v2_option_categories
    for key, default in expected_defaults.items():
        option = front.v2_options[key]
        assert option["default"] == default, (key, option)
        assert option["desc"], (key, option)
        assert option["category"] in front.v2_option_categories, (key, option)
    assert front.v2_options["miyu_gb_colors"]["values"][0][0] == "Grayscale"
    assert len(front.v2_options["miyu_gb_colors"]["values"]) == 48
    model_values = [entry[0] for entry in front.v2_options["miyu_model"]["values"]]
    assert model_values == [
        "auto",
        "gb",
        "gbc",
        "gbc_auto",
        "sgb",
        "sgb2",
        "scgb",
        "agb",
        "mgb",
        "dmg0",
        "cgb0",
        "cgbe",
        "gba",
    ], model_values
    assert [
        entry[0] for entry in front.v2_options["miyu_idle_optimization"]["values"]
    ] == [
        "Remove Known",
        "Detect and Remove",
        "Don't Remove",
    ]
    assert [entry[0] for entry in front.v2_options["miyu_frameskip"]["values"]] == [
        str(i) for i in range(11)
    ]
    assert len(front.v2_options["miyu_audio_low_pass_range"]["values"]) == 19
    assert [
        entry[0] for entry in front.v2_options["miyu_solar_sensor_level"]["values"]
    ] == [
        "sensor",
        "0",
        "1",
        "2",
        "3",
        "4",
        "5",
        "6",
        "7",
        "8",
        "9",
        "10",
    ]
    # A v0/v1 frontend still receives the legacy flat variables table.
    v2_calls_before = front.v2_option_calls
    front.core_options_version = 0
    front.variables.clear()
    lib.retro_set_environment(ctypes.cast(front.env_cb, ctypes.c_void_p))
    assert front.v2_option_calls == v2_calls_before
    assert set(front.variables) == set(expected_defaults), front.variables
    front.core_options_version = 2
    front.variables.clear()
    lib.retro_set_environment(ctypes.cast(front.env_cb, ctypes.c_void_p))
    assert front.v2_option_calls == v2_calls_before + 1
    assert set(front.variables) == set(expected_defaults), front.variables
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
        14: b"Darken Solar Sensor",
        15: b"Brighten Solar Sensor",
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
    red_rom = gba_red_rom()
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

    # ---- Memory maps, achievements, and runtime cheats ----
    front.reset_video_audio()
    front.memory_maps = []
    front.achievements_supported = False
    assert front.load(gb_rom, {"miyu_use_bios": "disabled"})
    assert front.memory_maps
    gb_maps = {desc["start"]: desc for desc in front.memory_maps}
    for start in (0x0000, 0x4000, 0x8000, 0xC000, 0xFE00, 0xFF00, 0xFF80, 0xA000):
        assert start in gb_maps, sorted(hex(start) for start in gb_maps)
    assert all(desc["ptr"] for desc in front.memory_maps)
    assert gb_maps[0x8000]["len"] == 0x2000
    assert gb_maps[0xC000]["len"] == 0x2000
    assert gb_maps[0xC000]["flags"] & (1 << 2)  # SYSTEM_RAM
    assert gb_maps[0x8000]["flags"] & (1 << 4)  # VIDEO_RAM
    assert gb_maps[0x0000]["flags"] & (1 << 0)  # CONST
    assert gb_maps[0xA000]["flags"] & (1 << 3)  # SAVE_RAM
    assert front.achievements_supported is True
    gb_reset_updates = front.memory_map_updates
    lib.retro_reset()
    assert front.memory_map_updates == gb_reset_updates + 1
    assert {desc["start"] for desc in front.memory_maps} >= {
        0x0000,
        0x8000,
        0xC000,
    }
    lib.retro_unload_game()

    front.reset_video_audio()
    front.memory_maps = []
    front.achievements_supported = False
    assert front.load(red_rom, {"miyu_use_bios": "disabled"}, path="red.gba")
    gba_maps = {desc["start"]: desc for desc in front.memory_maps}
    assert gba_maps[0x02000000]["len"] == 0x40000
    assert gba_maps[0x02000000]["flags"] & (1 << 2)
    assert gba_maps[0x03000000]["len"] == 0x8000
    assert gba_maps[0x06000000]["len"] == 0x18000
    assert gba_maps[0x06000000]["flags"] & (1 << 4)
    assert gba_maps[0x08000000]["len"] == len(red_rom)
    assert gba_maps[0x08000000]["flags"] & (1 << 0)
    assert gba_maps[0x0E000000]["flags"] & (1 << 3)
    assert front.achievements_supported is True
    gba_reset_updates = front.memory_map_updates
    lib.retro_reset()
    assert front.memory_map_updates == gba_reset_updates + 1
    assert {desc["start"] for desc in front.memory_maps} >= {
        0x02000000,
        0x06000000,
        0x08000000,
    }

    # GBA runtime cheat (CodeBreaker 8+4) writes through the EWRAM descriptor.
    ewram_ptr = descriptor_at(front, 0x02000000)["ptr"]
    ctypes.memset(ewram_ptr, 0, 4)
    lib.retro_cheat_set(0, True, b"82000000 FFFF")
    lib.retro_run()
    assert ctypes.string_at(ewram_ptr, 2) == b"\xff\xff", ctypes.string_at(
        ewram_ptr, 4
    ).hex()
    # Static ROM-patch cheats are rejected and leave the active set unchanged.
    front.messages = []
    lib.retro_cheat_set(0, True, b"08000100:42")
    assert any(
        "ROM" in message or "cheat" in message.lower() for message in front.messages
    ), front.messages
    ctypes.memset(ewram_ptr, 0, 4)
    lib.retro_run()
    assert ctypes.string_at(ewram_ptr, 2) == b"\xff\xff"
    # retro_cheat_reset clears the active runtime cheat.
    lib.retro_cheat_reset()
    ctypes.memset(ewram_ptr, 0, 4)
    lib.retro_run()
    assert ctypes.string_at(ewram_ptr, 4) == b"\x00\x00\x00\x00"
    lib.retro_unload_game()

    # GB runtime cheat writes through the WRAM descriptor.
    front.reset_video_audio()
    assert front.load(gb_rom, {"miyu_use_bios": "disabled"})
    wram_ptr = descriptor_at(front, 0xC000)["ptr"]
    ctypes.memset(wram_ptr, 0, 2)
    lib.retro_cheat_set(0, True, b"C000:42")
    lib.retro_run()
    assert ctypes.string_at(wram_ptr, 1) == b"\x42", ctypes.string_at(wram_ptr, 2).hex()
    lib.retro_cheat_reset()
    lib.retro_unload_game()

    # ---- Bitmask input via KEYINPUT, and live allow-opposing update ----
    key_rom = make_gba_keyinput_rom()
    front.pressed = set()
    front.bitmasks = True
    lib.retro_set_environment(ctypes.cast(front.env_cb, ctypes.c_void_p))
    front.reset_video_audio()
    assert front.load(
        key_rom,
        {"miyu_use_bios": "disabled", "miyu_allow_opposing_directions": "yes"},
        path="keys.gba",
    )
    ewram_ptr = descriptor_at(front, 0x02000000)["ptr"]
    all_keys = {8, 0, 2, 3, 7, 6, 4, 5, 11, 10}
    front.pressed = set(all_keys)
    front.input_state_calls = []
    lib.retro_run()
    assert front.input_state_calls, front.input_state_calls
    assert all(call[3] == 256 for call in front.input_state_calls), (
        front.input_state_calls
    )
    assert len(front.input_state_calls) == 1, front.input_state_calls
    # KEYINPUT is active-low: pressing every mapped key clears bits 0..9.
    assert struct.unpack_from("<H", ctypes.string_at(ewram_ptr, 2))[0] == 0x0000
    front.pressed = set()
    lib.retro_run()
    assert struct.unpack_from("<H", ctypes.string_at(ewram_ptr, 2))[0] == 0x03FF
    front.pressed = {8}  # libretro A -> KEYINPUT bit 0
    lib.retro_run()
    assert struct.unpack_from("<H", ctypes.string_at(ewram_ptr, 2))[0] == 0x03FE
    lib.retro_unload_game()
    front.bitmasks = False
    lib.retro_set_environment(ctypes.cast(front.env_cb, ctypes.c_void_p))
    front.pressed = set()

    front.reset_video_audio()
    assert front.load(key_rom, {"miyu_use_bios": "disabled"}, path="keys.gba")
    ewram_ptr = descriptor_at(front, 0x02000000)["ptr"]
    front.pressed = {6, 7}  # libretro Left + Right
    lib.retro_run()
    assert struct.unpack_from("<H", ctypes.string_at(ewram_ptr, 2))[0] == 0x03FF
    front.options["miyu_allow_opposing_directions"] = "yes"
    front.variable_update = True
    lib.retro_run()
    assert not front.variable_update
    # With opposing directions allowed, KEYINPUT clears Right (bit 4) and Left (bit 5).
    assert struct.unpack_from("<H", ctypes.string_at(ewram_ptr, 2))[0] == 0x03CF, (
        ctypes.string_at(ewram_ptr, 2).hex()
    )
    lib.retro_unload_game()
    front.pressed = set()

    # ---- Frameskip: skip video only; audio and simulation continue ----
    front.reset_video_audio()
    assert front.load(gb_rom, {"miyu_use_bios": "disabled", "miyu_frameskip": "1"})
    audio_per_frame = []
    for _ in range(4):
        before = front.audio["batch_frames"]
        lib.retro_run()
        audio_per_frame.append(front.audio["batch_frames"] - before)
    assert front.video["calls"] == 4, front.video
    assert front.video["null_calls"] == 2, front.video
    assert all(frames > 0 for frames in audio_per_frame), audio_per_frame
    lib.retro_unload_game()

    # Live frameskip change takes effect without reloading the ROM.
    front.reset_video_audio()
    assert front.load(gb_rom, {"miyu_use_bios": "disabled"})
    lib.retro_run()
    assert front.video["null_calls"] == 0, front.video
    front.options["miyu_frameskip"] = "1"
    front.reset_video_audio()
    front.variable_update = True
    lib.retro_run()  # applies frameskip=1, renders this frame and arms the counter
    assert front.video["calls"] == 1 and front.video["null_calls"] == 0, front.video
    lib.retro_run()  # skipped frame is reported as a NULL video refresh
    assert front.video["calls"] == 2 and front.video["null_calls"] == 1, front.video
    lib.retro_unload_game()

    # ---- Sensors: enable, per-frame reads, and disable on unload ----
    front.sensor_enabled = True
    front.sensor_values = {0: 0.5, 1: -0.5, 5: 0.25, 6: 4.0}
    front.reset_video_audio()
    assert front.load(
        red_rom,
        {"miyu_use_bios": "disabled", "miyu_solar_sensor_level": "sensor"},
        path="sensor.gba",
    )
    assert front.sensor_state_calls == [(0, 0, 60), (0, 2, 60), (0, 4, 60)], (
        front.sensor_state_calls
    )
    front.sensor_input_calls = []
    front.sensor_input_values = []
    lib.retro_run()
    assert {identifier for _, identifier in front.sensor_input_calls} == {
        0,
        1,
        5,
        6,
    }, front.sensor_input_calls
    assert len(front.sensor_input_calls) == 4, front.sensor_input_calls
    read_values = {
        identifier: value for _, identifier, value in front.sensor_input_values
    }
    assert read_values == {0: 0.5, 1: -0.5, 5: 0.25, 6: 4.0}, read_values
    lib.retro_unload_game()
    assert (0, 1, 60) in front.sensor_state_calls, front.sensor_state_calls
    assert (0, 3, 60) in front.sensor_state_calls, front.sensor_state_calls
    assert (0, 5, 60) in front.sensor_state_calls, front.sensor_state_calls

    # Missing sensor interface is a no-op.
    front.sensor_enabled = False
    front.reset_video_audio()
    assert front.load(red_rom, {"miyu_use_bios": "disabled"}, path="sensor.gba")
    lib.retro_run()
    assert front.sensor_state_calls == [], front.sensor_state_calls
    lib.retro_unload_game()

    # ---- BIOS lookup, skip_bios, and HLE fallback ----
    with workspace_tempdir("libretro-bios-") as bios_dir:
        bios_path = bios_dir / "gba_bios.bin"
        bios_path.write_bytes(make_gba_bios(marker=False))
        front.system_dir = str(bios_dir)
        front.reset_video_audio()
        assert front.load(
            red_rom,
            {"miyu_use_bios": "enabled", "miyu_skip_bios": "enabled"},
            path="red.gba",
        )
        assert not any("BIOS" in message for message in front.messages), front.messages
        lib.retro_run()
        assert front.video["data"][:4] == b"\x00\x00\xff\xff"
        lib.retro_unload_game()

        # With skip_bios at its default (disabled) the BIOS starts from 0: a
        # marker BIOS writes EWRAM[0] before jumping to the cartridge entry.
        bios_path.write_bytes(make_gba_bios(marker=True))
        front.reset_video_audio()
        assert front.load(red_rom, {"miyu_use_bios": "enabled"}, path="red.gba")
        assert not any("BIOS" in message for message in front.messages), front.messages
        ewram_ptr = descriptor_at(front, 0x02000000)["ptr"]
        ctypes.memset(ewram_ptr, 0, 4)
        lib.retro_run()
        assert struct.unpack_from("<I", ctypes.string_at(ewram_ptr, 4))[0] == 0x1234, (
            ctypes.string_at(ewram_ptr, 4).hex()
        )
        assert front.video["data"][:4] == b"\x00\x00\xff\xff"
        lib.retro_unload_game()

        # An empty system directory falls back to HLE boot with one message.
        bios_path.unlink()
        front.reset_video_audio()
        assert front.load(red_rom, {"miyu_use_bios": "enabled"}, path="red.gba")
        bios_messages = [message for message in front.messages if "BIOS" in message]
        assert len(bios_messages) == 1, front.messages
        ewram_ptr = descriptor_at(front, 0x02000000)["ptr"]
        ctypes.memset(ewram_ptr, 0, 4)
        lib.retro_run()
        assert struct.unpack_from("<I", ctypes.string_at(ewram_ptr, 4))[0] == 0
        assert front.video["data"][:4] == b"\x00\x00\xff\xff"
        lib.retro_unload_game()
        front.system_dir = None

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
