# SPDX-License-Identifier: MPL-2.0
"""Compare three Cinema snapshots with a live mGBA libretro core (Python + Pillow).

On Windows x64 extract mgba_libretro.dll into .zig-cache/reference from
https://buildbot.libretro.com/nightly/windows/x86_64/latest/mgba_libretro.dll.zip
Run python tools/mgba_compare.py after building Miyu. Nightlies change; keep
the DLL matching the reported SHA-256 to reproduce a particular run.
"""

import argparse
import ctypes as C
import hashlib
import subprocess
from pathlib import Path

from PIL import Image

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / ".zig-cache" / "reference"
CASES = (
    ("gb/acid/dmg-acid2/test.gb", "gb", 30, b"Game Boy"),
    ("gb/acid/cgb-acid2/test.gbc", "gbc", 30, b"Game Boy Color"),
    ("gba/obj/2d-wrap/test.gba", "gba", 2, b"Game Boy Advance"),
)


class Info(C.Structure):
    _fields_ = [
        ("name", C.c_char_p),
        ("version", C.c_char_p),
        ("extensions", C.c_char_p),
        ("fullpath", C.c_bool),
        ("block_extract", C.c_bool),
    ]


class Game(C.Structure):
    _fields_ = [
        ("path", C.c_char_p),
        ("data", C.c_void_p),
        ("size", C.c_size_t),
        ("meta", C.c_char_p),
    ]


def capture(core, rom, count, model, menu=None):
    options = {
        b"mgba_gb_model": model,
        b"mgba_use_bios": b"OFF",
        b"mgba_skip_bios": b"ON",
    }
    frames_seen: list[tuple[int, int, int, bytes]] = []
    pixel_format = None

    def environment(command, data):
        nonlocal pixel_format
        if menu is not None and command & 0xFFFF == 36:
            return menu.memory(data)
        if command == 10:  # SET_PIXEL_FORMAT
            pixel_format = C.cast(data, C.POINTER(C.c_int))[0]
            return pixel_format == 2  # RGB565
        if command == 15:  # GET_VARIABLE
            pair = C.cast(data, C.POINTER(C.c_char_p))
            pair[1] = options.get(pair[0])
            return pair[1] is not None
        return False

    def video(data, width, height, pitch):
        if data and pixel_format == 2 and pitch >= width * 2:
            frames_seen[:] = [(width, height, pitch, C.string_at(data, pitch * height))]

    # Keep callback wrappers and the ROM buffer alive until retro_deinit.
    u, ptr = C.c_uint, C.c_void_p
    callbacks = {
        "environment": C.CFUNCTYPE(C.c_bool, u, ptr)(environment),
        "video_refresh": C.CFUNCTYPE(None, ptr, u, u, C.c_size_t)(video),
        "audio_sample": C.CFUNCTYPE(None, C.c_short, C.c_short)(lambda l, r: None),
        "audio_sample_batch": C.CFUNCTYPE(C.c_size_t, ptr, C.c_size_t)(lambda p, n: n),
        "input_poll": C.CFUNCTYPE(None)(lambda: None),
        "input_state": C.CFUNCTYPE(C.c_int16, u, u, u, u)(
            lambda port, device, index, key: int(
                menu is not None and port == 0 and key == menu.key
            )
        ),
    }
    for name, callback in callbacks.items():
        setter = getattr(core, "retro_set_" + name)
        setter.restype = None
        setter(callback)
    buf = C.create_string_buffer(rom.read_bytes())
    game = Game(str(rom).encode(), C.addressof(buf), len(buf) - 1, None)
    core.retro_init()
    try:
        if not core.retro_load_game(C.byref(game)):
            raise RuntimeError(f"mGBA rejected {rom}")
        try:
            if menu is not None:
                menu.run(core, count)
            else:
                for _ in range(count):
                    core.retro_run()
        finally:
            core.retro_unload_game()
    finally:
        core.retro_deinit()
    if not frames_seen or pixel_format != 2:
        raise RuntimeError(f"expected RGB565 video, format={pixel_format}")
    width, height, pitch, raw = frames_seen[0]
    # Pillow raw BGR;16 reads little-endian RGB565 and honors row padding.
    return Image.frombytes("RGB", (width, height), raw, "raw", "BGR;16", pitch)


def compare(expected, actual):
    if expected.size != actual.size:
        raise ValueError(f"expected {expected.size}, got {actual.size}")
    lut = [v >> 3 for v in range(256)] * 3
    a, b = expected.point(lut), actual.point(lut)
    different = 0
    for y in range(a.height):
        for x in range(a.width):
            if a.getpixel((x, y)) != b.getpixel((x, y)):
                if not different:
                    print(
                        f"first=({x},{y}) mGBA={a.getpixel((x, y))} Miyu={b.getpixel((x, y))}"
                    )
                different += 1
    return different


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--core", type=Path, default=CACHE / "mgba_libretro.dll")
    parser.add_argument("--cinema", type=Path, default=ROOT / ".zig-cache/mgba/cinema")
    parser.add_argument("--miyu", type=Path, default=ROOT / "zig-out/bin/miyu.exe")
    args = parser.parse_args()
    CACHE.mkdir(parents=True, exist_ok=True)
    core = C.CDLL(str(args.core.resolve()))
    for name in ("init", "deinit", "get_system_info", "run", "unload_game"):
        getattr(core, "retro_" + name).restype = None
    core.retro_load_game.restype = C.c_bool
    info = Info()
    core.retro_get_system_info(C.byref(info))
    if info.fullpath:
        parser.error("expected an in-memory libretro core")
    print(
        info.name.decode(),
        info.version.decode(),
        "RGB565, BIOS off, no keys, RGB5 comparison",
    )
    for path in [args.core, args.miyu]:
        print(path.name, hashlib.sha256(path.read_bytes()).hexdigest())
    failures = 0
    for relative, mode, count, model in CASES:
        rom = (args.cinema / relative).resolve()
        print(relative, hashlib.sha256(rom.read_bytes()).hexdigest(), model.decode())
        expected = capture(core, rom, count, model)
        stem = rom.parent.name
        expected.save(CACHE / f"{stem}-mgba.ppm")
        ppm = CACHE / f"{stem}-miyu.ppm"
        subprocess.run(
            [args.miyu.resolve(), mode, rom, str(count), ppm],
            cwd=CACHE,
            check=True,
            timeout=30,
        )
        with Image.open(ppm) as actual:
            diff = compare(expected, actual.convert("RGB"))
        print(
            f"{stem} frame={count} different_pixels={diff}/{expected.width * expected.height}"
        )
        failures += diff != 0
    return int(failures != 0)


if __name__ == "__main__":
    raise SystemExit(main())
