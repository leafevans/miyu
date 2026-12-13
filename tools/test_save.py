# SPDX-License-Identifier: MPL-2.0
"""Check raw battery saves across independent one-frame CLI runs."""

import argparse
import os
import struct
import subprocess
import tempfile
from pathlib import Path

BIN = Path(__file__).resolve().parents[1] / "zig-out" / "bin"
MIYU = BIN / ("miyu.exe" if os.name == "nt" else "miyu")


def gb_rom(color):
    rom = bytearray(32768)
    rom[0x100:0x103] = bytes.fromhex("c3 50 01")  # JP $0150
    rom[0x143] = 0x80 if color else 0
    rom[0x147] = 3  # MBC1 + RAM + battery
    rom[0x149] = 2  # 8 KiB RAM
    rom[0x14D] = (-sum(rom[0x134:0x14D]) - 25) & 0xFF
    code = bytes.fromhex(
        "f3 3e 0a ea 00 00 "  # DI; enable RAM
        "21 00 a0 34 "        # LD HL,$a000; INC (HL)
        "18 fe"               # JR self
    )
    rom[0x150:0x150 + len(code)] = code
    return rom


def gba_rom():
    # No save marker: the first byte access should select 32 KiB SRAM.
    rom = bytearray(32768)
    struct.pack_into("<I", rom, 0, 0xEA00002E)  # B $080000c0
    rom[0xB2] = 0x96
    rom[0xBD] = (-sum(rom[0xA0:0xBD]) - 0x19) & 0xFF
    struct.pack_into(
        "<5I", rom, 0xC0,
        0xE3A0040E,  # MOV r0, #0x0e000000
        0xE5D01000,  # LDRB r1, [r0]
        0xE2811001,  # ADD r1, r1, #1
        0xE5C01000,  # STRB r1, [r0]
        0xEAFFFFFE,  # B self
    )
    return rom


def check(miyu, root, model):
    rom = root / f"counter.{model}"
    save = root / f"{model} battery.sav"
    rom.write_bytes(gba_rom() if model == "gba" else gb_rom(model == "gbc"))
    size = 32768 if model == "gba" else 8192
    cmd = [miyu, "--save", save, model, rom, "1"]
    subprocess.run(cmd, check=True, timeout=30)
    first = save.read_bytes()
    if len(first) != size:
        raise AssertionError(f"{model}: expected {size} bytes, got {len(first)}")
    subprocess.run(cmd, check=True, timeout=30)
    if save.read_bytes() != bytes([(first[0] + 1) & 0xFF]) + first[1:]:
        raise AssertionError(f"{model}: counter did not persist or other bytes changed")

    # Import an external raw image, including a non-default last byte.
    raw = bytearray(size)
    raw[0], raw[-1] = 41, 0xA5
    save.write_bytes(raw)
    subprocess.run(cmd, check=True, timeout=30)
    raw[0] = 42
    if save.read_bytes() != raw:
        raise AssertionError(f"{model}: raw SRAM round trip failed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--miyu", type=Path, default=MIYU)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        for model in ("gb", "gbc", "gba"):
            check(args.miyu.resolve(), Path(tmp), model)
            print(f"{model}: save OK")


if __name__ == "__main__":
    main()
