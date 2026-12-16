# SPDX-License-Identifier: MPL-2.0
"""Compare six 600-frame video/audio digests and final snapshots across restarts."""

import argparse
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ROMS = {
    "gb": "gb/acid/dmg-acid2/test.gb",
    "gbc": "gb/acid/cgb-acid2/test.gbc",
    "gba": "gba/irq/keyirq/test.gba",
}


def play(runner, model, rom, start: int, count: int, path: Path) -> list[str]:
    result = subprocess.run(
        [runner, model, rom, str(start), str(count), path],
        capture_output=True,
        text=True,
        timeout=180,
        check=True,
    )
    return result.stderr.splitlines()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "cinema",
        type=Path,
        help="fixture root containing the gb/ and gba/ trees",
    )
    args = parser.parse_args()
    runner = subprocess.check_output(
        ["zig", "build", "stability", "-Doptimize=ReleaseFast", "--", "--path"],
        cwd=ROOT,
        text=True,
    ).strip()
    with tempfile.TemporaryDirectory() as folder:
        for model, name in ROMS.items():
            rom = args.cinema / name
            baseline = Path(folder) / "continuous.state"
            restored = Path(folder) / "split.state"

            full = play(runner, model, rom, 0, 3600, baseline)
            split = play(runner, model, rom, 0, 1800, restored) + play(
                runner, model, rom, 1800, 1800, restored
            )
            if (
                len(full) != 6
                or full != split
                or baseline.read_bytes() != restored.read_bytes()
            ):
                raise RuntimeError(f"{model} replay diverged: {full} vs {split}")
            print(
                model,
                "3600 frames OK; audio frames:",
                sum(int(x.split()[1]) for x in full),
            )


if __name__ == "__main__":
    main()
