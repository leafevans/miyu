# SPDX-License-Identifier: MPL-2.0
"""Check GBA cheat handling through the actual CLI: static ROM patch and native PC hook."""

import argparse
import struct
import subprocess
from pathlib import Path

from common import MIYU, workspace_tempdir


def first_pixel(path):
    data = path.read_bytes()
    _, pixels = data.split(b"\n255\n", 1)
    return tuple(pixels[:3])


def run(miyu, root, label, rom, cheats=None):
    args = [str(miyu)]
    if cheats is not None:
        args += ["--cheats", str(cheats)]
    out = root / f"{label}.ppm"
    args += ["gba", str(rom), "1", str(out)]
    subprocess.run(args, check=True, timeout=30, capture_output=True)
    return first_pixel(out)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--miyu", type=Path, default=MIYU)
    miyu = parser.parse_args().miyu.resolve()
    with workspace_tempdir("cli-cheats-") as root:
        # Static ROM patch changes the loaded immediate: red 31 -> red 3.
        patch_rom = root / "patch.gba"
        code = [
            0xE3A00301,
            0xE3A03000,
            0xE1C030B0,
            0xE3A01405,
            0xE3A0201F,
            0xE1C120B0,
            0xEAFFFFFE,
        ]
        patch_rom.write_bytes(
            b"".join(struct.pack("<I", word) for word in code)
            + bytes(0x200 - 4 * len(code))
        )
        cheats = root / "codes.cheats"
        cheats.write_text("# recolour backdrop\n08000010:2003\n", encoding="utf-8")
        plain = run(miyu, root, "plain", patch_rom)
        patched = run(miyu, root, "patched", patch_rom, cheats)
        if plain != (255, 0, 0) or patched != (24, 0, 0):
            raise AssertionError(
                f"GBA ROM patch not applied by the CLI: plain={plain} patched={patched}"
            )
        print("GBA static ROM patch via --cheats: OK")

        # Native PC-hit code writes EWRAM at entry; ROM copies it to palette[0].
        hook_rom = root / "hook.gba"
        code = [
            0xE3A00301,
            0xE3A03000,
            0xE1C030B0,
            0xE3A01402,
            0xE5912000,
            0xE3A03405,
            0xE1C320B0,
            0xEAFFFFFE,
        ]
        hook_rom.write_bytes(
            b"".join(struct.pack("<I", word) for word in code)
            + bytes(0x200 - 4 * len(code))
        )
        hit = root / "hit.cheats"
        hit.write_text(
            "# native PC hook at entry, write palette 0 to 0x001F\n10000000 0000\n32000000 001F\n",
            encoding="utf-8",
        )
        hit_pixel = run(miyu, root, "hit", hook_rom, hit)
        if hit_pixel != (255, 0, 0):
            raise AssertionError(f"native PC hook did not apply at entry: {hit_pixel}")
        miss = root / "miss.cheats"
        miss.write_text(
            "# hook after the palette load: the write is too late\n1000001C 0000\n32000000 001F\n",
            encoding="utf-8",
        )
        miss_pixel = run(miyu, root, "miss", hook_rom, miss)
        if miss_pixel != (0, 0, 0):
            raise AssertionError(f"native PC hook applied before its PC: {miss_pixel}")
        print("GBA native PC hook hit/miss via --cheats: OK")


if __name__ == "__main__":
    main()
