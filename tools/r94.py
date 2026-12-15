# SPDX-License-Identifier: MPL-2.0
"""Run the scored GBA Suite menus using the libretro VRAM map."""

import argparse
import ctypes as C
import hashlib
import struct
from pathlib import Path

from common import libretro_default
from mgba_compare import Info, capture


class Descriptor(C.Structure):
    _fields_ = [
        ("flags", C.c_uint64),
        ("ptr", C.c_void_p),
        ("offset", C.c_size_t),
        ("start", C.c_size_t),
        ("select", C.c_size_t),
        ("disconnect", C.c_size_t),
        ("length", C.c_size_t),
        ("space", C.c_char_p),
    ]


class Maps(C.Structure):
    _fields_ = [("items", C.POINTER(Descriptor)), ("count", C.c_uint)]


class Menu:
    def __init__(self):
        self.vram = 0
        self.key = -1

    def memory(self, data):
        maps = C.cast(data, C.POINTER(Maps))[0]
        for item in maps.items[: maps.count]:
            if item.start == 0x06000000 and item.ptr and item.length >= 0x1000:
                self.vram = item.ptr + item.offset
        return bool(self.vram)

    def row(self, y):
        raw = C.string_at(self.vram + 0x800 + y * 64, 64)
        return "".join(chr((v & 1023) + 32) for v in struct.unpack("<32H", raw))

    def run(self, core, limit):
        previous = name = ""
        results = {}
        for _ in range(limit):
            core.retro_run()
            if not self.vram:
                raise RuntimeError("No GBA VRAM descriptor")
            if self.key != -1:
                self.key = -1
                continue
            if not self.row(0).startswith("  Game Boy Advance Test Suite"):
                continue
            header = self.row(1)
            if header != previous:
                previous = header
                continue
            if not name and header.startswith("Select suite"):
                index = len(results)
                if index and self.row(index + 2).startswith(">"):
                    self.key = 5  # Down
                    continue
                choice = self.row(index + 3)
                if not choice.startswith(">"):
                    continue
                if choice.strip() == ">Video tests":
                    # SIO cases can be skipped, so the denominator varies by core.
                    if len(results) != 13:
                        raise RuntimeError("Unexpected r94 totals")
                    print(
                        "Total",
                        sum(n for n, _ in results.values()),
                        "/",
                        sum(t for _, t in results.values()),
                    )
                    return
                name = choice[1:22]
                self.key = 8  # A
            elif (
                name
                and header[:21] == name
                and header[25] == "/"
                and self.row(3).startswith(">")
            ):
                n, t = int(header[21:25]), int(header[26:30])
                if not 0 <= n <= t or t == 0 or name in results:
                    raise ValueError(header)
                results[name] = (n, t)
                print(name, n, t)
                name = ""
                self.key = 0  # B
        raise TimeoutError(f"Last header: {previous!r}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("rom", type=Path)
    parser.add_argument("--core", type=Path, default=libretro_default())
    args = parser.parse_args()
    core = C.CDLL(str(args.core.resolve()))
    core.retro_load_game.restype = C.c_bool
    info = Info()
    core.retro_get_system_info(C.byref(info))
    print(info.version.decode(), hashlib.sha256(args.rom.read_bytes()).hexdigest())
    capture(core, args.rom.resolve(), 3600, b"Game Boy Advance", menu=Menu())


if __name__ == "__main__":
    main()
