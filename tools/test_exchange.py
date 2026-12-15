# SPDX-License-Identifier: MPL-2.0
"""Exercise third-party battery import/export in separate CLI processes."""

import subprocess
import tempfile
from pathlib import Path

from common import MIYU


def main():
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder)
        rom = root / "fixture.gba"
        image = bytearray(256)
        image[:4] = bytes.fromhex("fe ff ff ea")
        image[160:176] = b"SNAPSHOTTESTABCD"
        rom.write_bytes(image)
        raw = root / "raw.sav"
        expected = root / "expected.state"
        restored = root / "restored.state"
        for kind, size in (
            ("sram", 32768),
            ("sram64", 65536),
            ("flash64", 65536),
            ("flash128", 131072),
            ("eeprom512", 512),
            ("eeprom8k", 8192),
        ):
            original = bytes(range(256)) * (size // 256)
            raw.write_bytes(original)
            for ext in ("sps", "xps", "gsv"):
                export = root / f"battery.{ext}"
                cli = [MIYU, "--save-kind", kind]
                subprocess.run(
                    [
                        *cli,
                        "--save",
                        raw,
                        "--export-save",
                        export,
                        "--state-out",
                        expected,
                        "gba",
                        rom,
                        "0",
                    ],
                    check=True,
                    capture_output=True,
                    timeout=30,
                )
                subprocess.run(
                    [
                        *cli,
                        "--import-save",
                        export,
                        "--state-out",
                        restored,
                        "gba",
                        rom,
                        "0",
                    ],
                    check=True,
                    capture_output=True,
                    timeout=30,
                )
                if (
                    expected.read_bytes() != restored.read_bytes()
                    or raw.read_bytes() != original
                ):
                    raise AssertionError(f"{kind}: {ext} did not preserve the battery")
            print(f"{kind}: SPS, XPS and GSV round trips OK")


if __name__ == "__main__":
    main()
