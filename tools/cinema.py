# SPDX-License-Identifier: MPL-2.0
"""Compare external mGBA Cinema GBA ROM tests against their PNG baselines."""

import argparse
import configparser
import os
import subprocess
import tempfile
from pathlib import Path

from PIL import Image

BIN = Path(__file__).resolve().parents[1] / "zig-out" / "bin"
MIYU = BIN / ("miyu.exe" if os.name == "nt" else "miyu")


def compare(rom, miyu, tmp, bgr555):
    config = configparser.ConfigParser(interpolation=None)
    config.read(rom.with_name("config.ini"), encoding="utf-8")
    skip = config.getint("testinfo", "skip", fallback=0)
    frames = config.getint("testinfo", "frames", fallback=0)
    if not frames:
        frames = len(list(rom.parent.glob("baseline_*.png")))
    if skip < 0 or frames < 1:
        raise ValueError("invalid skip/frames or missing baselines")
    scripted = config.get("testinfo", "input", fallback="")
    options = []
    if scripted:
        events = [event.split(":") for event in scripted.split(",")]
        options = [
            "--input",
            ",".join(f"{skip + int(at)}:{keys}" for at, keys in events),
        ]

    for index in range(frames):
        # Cinema runs one frame after skipping before capturing baseline 0000.
        count = skip + index + 1
        png = rom.with_name(f"baseline_{index:04d}.png")
        ppm = tmp / "frame.ppm"
        with Image.open(png) as image:
            expected = image.convert("RGB")
        subprocess.run(
            [miyu, *options, "gba", rom, str(count), ppm],
            check=True,
            capture_output=True,
            timeout=30,
        )
        with Image.open(ppm) as image:
            actual = image.convert("RGB")
        ppm.unlink()
        if bgr555:
            lut = [value >> 3 for value in range(256)] * 3
            expected = expected.point(lut)
            actual = actual.point(lut)
        if expected.size != actual.size:
            raise ValueError(f"{png.name}: expected {expected.size}, got {actual.size}")
        if expected == actual:
            continue
        first = None
        differences = 0
        for y in range(expected.height):
            for x in range(expected.width):
                if expected.getpixel((x, y)) != actual.getpixel((x, y)):
                    first = first or (x, y)
                    differences += 1
        if first is not None:
            print(
                f"FAIL {rom}: frame={count} ({png.name}) xy={first} "
                f"expected={expected.getpixel(first)} actual={actual.getpixel(first)} "
                f"different_pixels={differences}"
            )
            return False
    print(f"PASS {rom}: {frames} frame(s)")
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path, help="Cinema directory or one .gba file")
    parser.add_argument("--miyu", type=Path, default=MIYU)
    parser.add_argument(
        "--bgr555",
        action="store_true",
        help="Compare five bits per channel instead of RGB24",
    )
    args = parser.parse_args()
    roms = [args.root] if args.root.is_file() else sorted(args.root.rglob("*.gba"))
    if not roms or any(rom.suffix.lower() != ".gba" for rom in roms):
        parser.error("expected a .gba ROM or directory containing GBA ROMs")
    passed = 0
    for rom in roms:
        try:
            with tempfile.TemporaryDirectory() as tmp:
                passed += compare(rom, args.miyu.resolve(), Path(tmp), args.bgr555)
        except subprocess.CalledProcessError as exc:
            print(f"ERROR {rom}: {exc}: {exc.stderr.decode(errors='replace').strip()}")
        except (
            OSError,
            ValueError,
            configparser.Error,
            subprocess.TimeoutExpired,
        ) as exc:
            print(f"ERROR {rom}: {exc}")
    print(f"{passed}/{len(roms)} passed")
    return int(passed != len(roms))


if __name__ == "__main__":
    raise SystemExit(main())
