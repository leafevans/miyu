# SPDX-License-Identifier: MPL-2.0
"""Exercise battery protocols across independent one-frame CLI processes."""

import argparse
import struct
import subprocess
import tempfile
import time
from pathlib import Path

from common import MIYU


def gba(marker, code, literals):
    rom = bytearray(32768)
    struct.pack_into("<I", rom, 0, 0xEA00003E)  # B $08000100
    rom[0xB2] = 0x96
    rom[0xBD] = (-sum(rom[0xA0:0xBD]) - 0x19) & 255
    rom[0xE0 : 0xE0 + len(marker)] = marker
    for i, word in enumerate([*code, 0xEAFFFFFE]):
        struct.pack_into("<I", rom, 0x100 + i * 4, word)
    for i, word in enumerate(literals):
        struct.pack_into("<I", rom, 0x200 + i * 4, word)
    return rom


def flash(size):
    # Load the unlock addresses and base into r0-r2 from the literal pool.
    code = [0xE59F00F8, 0xE59F10F8, 0xE59F20F8]

    def command(op):
        code.extend(
            [
                0xE3A030AA,
                0xE5C03000,  # $5555 <- AA
                0xE3A03055,
                0xE5C13000,  # $2AAA <- 55
                0xE3A03000 | op,
                0xE5C03000,
            ]
        )

    if size == 131072:
        command(0xB0)
        code.extend([0xE3A03001, 0xE5C23000])  # select bank 1
    code.extend([0xE5D24000, 0xE1A040A4])  # LDRB r4,[r2]; LSR r4,r4,#1
    command(0xA0)
    code.append(0xE5C24000)  # program one more zero bit on every boot
    marker = b"FLASH1M_V103" if size == 131072 else b"FLASH512_V131"
    return gba(marker, code, [0x0E005555, 0x0E002AAA, 0x0E000000])


def eeprom(size):
    # Read the last block, then choose a new payload using its first data bit.
    address = format(size // 8 - 1, "06b" if size == 512 else "014b")
    request = "11" + address + "0"
    packets = [request] + ["10" + address + f"{v:064b}0" for v in PAYLOADS]
    code = [
        0xE59F00F8,  # r0 = DMA3SAD
        0xE59F10F8,  # r1 = EEPROM
        0xE59F20F8,  # r2 = EWRAM
        0xE59F30F8,  # r3 = read packet
        0xE59F40F8,  # r4 = enable | read length
        0xE5803000,
        0xE5801004,
        0xE5804008,  # ROM -> EEPROM
        0xE59F40EC,  # r4 = enable | 68
        0xE5801000,
        0xE5802004,
        0xE5804008,  # EEPROM -> EWRAM
        0xE5D25008,
        0xE3550001,  # skip four dummy halfwords, CMP bit,#1
        0x059F30D8,
        0x159F30D8,  # LDREQ/LDRNE r3, write packet
        0xE59F40D8,  # r4 = enable | write length
        0xE5803000,
        0xE5801004,
        0xE5804008,
    ]
    rom = gba(
        b"EEPROM_V124",
        code,
        [
            0x040000D4,
            0x0D000000,
            0x02000000,
            0x08000300,
            0x80000000 | len(request),
            0x80000044,
            0x08000400,
            0x08000500,
            0x80000000 | len(packets[1]),
        ],
    )
    for i, bits in enumerate(packets):
        struct.pack_into(f"<{len(bits)}H", rom, 0x300 + i * 256, *map(int, bits))
    return rom


PAYLOADS = (0x0123456789ABCDEF, 0xFEDCBA9876543210)


def mbc3():
    rom = bytearray(32768)
    rom[0x100:0x103] = bytes.fromhex("c3 50 01")
    rom[0x147] = 0x10  # MBC3 + timer + RAM + battery
    rom[0x149] = 2
    rom[0x14D] = (-sum(rom[0x134:0x14D]) - 25) & 255
    code = bytes.fromhex(
        "f3 3e 0a ea 00 00 "  # DI; enable RAM and timer
        "21 00 a0 34 "  # INC (HL) in RAM
        "3e 09 ea 00 40 34 "  # select minutes; INC (HL)
        "18 fe"
    )
    rom[0x150 : 0x150 + len(code)] = code
    return rom


def run(cmd):
    subprocess.run(cmd, check=True, timeout=30, stdout=subprocess.DEVNULL)
    return cmd[2].read_bytes()


def reject(cmd, data, error):
    save = cmd[2]
    save.write_bytes(data)
    result = subprocess.run(cmd, capture_output=True, check=False, timeout=30)
    if save.read_bytes() != data:
        raise AssertionError(f"{save.name}: overwritten after {error}")
    if not result.returncode or error not in result.stderr:
        raise AssertionError(f"{save.name}: expected {error}, got {result.stderr!r}")


def check_clock(cmd):
    first = run(cmd)
    # Standard RTC trailer: 5 live u32, 5 latched u32 and a u64 Unix
    # timestamp (48 bytes) after the 8 KiB battery image.
    if len(first) != 8192 + 48 or struct.unpack_from("<5I", first, 8192) != (
        0,
        1,
        0,
        0,
        0,
    ):
        raise AssertionError(f"bad initial MBC3 clock: {first[8192:]!r}")
    # Move the timestamp forward instead of changing the host clock.
    future = first[:-8] + struct.pack("<q", int(time.time()) + 86400)
    cmd[2].write_bytes(future)
    second = run(cmd)
    expected = bytearray(first[:8212])  # battery image + five live clock u32s
    expected[0] = (expected[0] + 1) & 255
    expected[8192 + 4] = 2  # minutes low byte after the extra frame
    if second[:8212] != expected:
        raise AssertionError("MBC3 RAM or clock lost on host clock rollback")
    bad = bytearray(second)
    struct.pack_into("<I", bad, 8192 + 8, 24)  # live hours out of range
    reject(cmd, bytes(bad), b"InvalidClock")
    return second


def check(miyu, root, kind, size, image):
    model = "gb" if kind == "mbc3" else "gba"
    rom = root / f"{kind}{size}.{model}"
    rom.write_bytes(image)
    cmd = [miyu, "--save", rom.with_suffix(".sav"), model, rom, "1"]
    if kind == "mbc3":
        data = check_clock(cmd)
    else:
        expected = bytearray(b"\xff" * size)
        data = b""
        for boot in range(2):
            data = run(cmd)
            if kind == "flash":
                expected[size - 65536] >>= 1
            else:
                expected[-8:] = PAYLOADS[boot].to_bytes(8, "big")
            if data != expected:
                raise AssertionError(
                    f"{rom.name} boot {boot + 1}: {len(data)} bytes, "
                    f"bank starts {data[::65536].hex()}, tail {data[-8:].hex()}"
                )
    for invalid in (data[:-1], data + b"!"):
        reject(cmd, invalid, b"InvalidSaveSize")
    if kind == "eeprom":
        # A DMA probe must not silently resize a valid save for another chip.
        reject(cmd, bytes([0x55]) * (8192 if size == 512 else 512), b"InvalidSaveSize")
    print(f"{kind} {size}: restart and save protection OK")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--miyu", type=Path, default=MIYU)
    miyu = parser.parse_args().miyu.resolve()
    with tempfile.TemporaryDirectory() as tmp:
        for size in (65536, 131072):
            check(miyu, Path(tmp), "flash", size, flash(size))
        for size in (512, 8192):
            check(miyu, Path(tmp), "eeprom", size, eeprom(size))
        check(miyu, Path(tmp), "mbc3", 8192, mbc3())


if __name__ == "__main__":
    main()
