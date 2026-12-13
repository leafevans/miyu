# SPDX-License-Identifier: MPL-2.0
"""Smoke-test local ROMs for deterministic replay, not correctness or playability.

Build with zig build -Doptimize=ReleaseFast, then run:
python tools/compatibility.py --frames 600 game.gb game.gba > report.json
"""

import argparse
import hashlib
import json
import math
import os
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / "zig-out/bin" / ("miyu.exe" if os.name == "nt" else "miyu")
SIZES = {"gb": (160, 144), "gbc": (160, 144), "gba": (240, 160)}


def digest(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def rgb(data, width, height):
    r"""Validate the exact P6 format emitted by Miyu, preserving whitespace pixels.

    >>> rgb(b"P6\n1 1\n255\n\n  ", 1, 1)
    b'\n  '
    >>> rgb(b"P6\n1 1\n255\nxx", 1, 1)
    Traceback (most recent call last):
    ...
    ValueError: invalid or truncated PPM
    """
    header = f"P6\n{width} {height}\n255\n".encode()
    if not data.startswith(header) or len(data) != len(header) + width * height * 3:
        raise ValueError("invalid or truncated PPM")
    return data[len(header) :]


def changed(a, b):
    """Count differing pixels, not differing channels.

    >>> changed(b"abcdef", b"abcXYZ")
    1
    >>> changed(b"abcdef", b"abcdef")
    0
    """
    return sum(a[i : i + 3] != b[i : i + 3] for i in range(0, len(a), 3))


def check(rom, args):
    model = args.model or rom.suffix.lower().lstrip(".")
    result = {"rom": str(rom), "model": model, "stage": "input"}
    try:
        if model not in SIZES:
            raise ValueError("unknown ROM extension; specify --model")
        if not rom.is_file():
            raise ValueError("not a regular file")
        result["rom_sha256"] = digest(rom)
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)

            def run(stage, count, resume=None):
                result["stage"] = stage
                frame = root / f"{stage}.ppm"
                state = root / f"{stage}.state"
                cmd = [args.cli, "--state-out", state]
                if resume is not None:
                    cmd.extend(["--state-in", resume])
                cmd.extend([model, rom, str(count), frame])
                subprocess.run(
                    cmd, capture_output=True, timeout=args.timeout, check=True
                )
                if not state.stat().st_size:
                    raise ValueError("empty state")
                return rgb(frame.read_bytes(), *SIZES[model]), state

            full, final = run("continuous", args.frames)
            middle, checkpoint = run("checkpoint", args.split)
            result["checkpoint_to_final_pixels_changed"] = changed(middle, full)
            replay, restored = run("resumed", args.frames - args.split, checkpoint)
            diff = changed(full, replay)
            same = digest(final) == digest(restored)
            result.update(
                stage="comparison",
                replay_pixels_different=diff,
                final_state_equal=same,
                status="match" if not diff and same else "mismatch",
            )
    except subprocess.TimeoutExpired:
        result.update(status="timeout")
    except subprocess.CalledProcessError as exc:
        result.update(
            status="error",
            exit_code=exc.returncode,
            error=exc.stderr.decode(errors="replace").strip()[-1024:],
        )
    except (OSError, ValueError) as exc:
        result.update(status="error", error=str(exc))
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("roms", type=Path, nargs="+", help="local GB/GBC/GBA files")
    parser.add_argument("--cli", type=Path, default=CLI)
    parser.add_argument("--model", choices=SIZES, help="override filename extensions")
    parser.add_argument("--frames", type=int, default=600)
    parser.add_argument(
        "--split", type=int, help="save after this many frames (half by default)"
    )
    parser.add_argument(
        "--timeout", type=float, default=180, help="seconds per CLI run"
    )
    args = parser.parse_args()
    if args.split is None:
        args.split = args.frames // 2
    if not 0 < args.split < args.frames <= 0xFFFFFFFF:
        parser.error("require 0 < split < frames <= 4294967295")
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("timeout must be positive and finite")
    args.cli = args.cli.absolute()
    results = [check(rom, args) for rom in args.roms]
    report = {
        "scope": "No-input replay smoke test only; not a playability assessment",
        "frames": args.frames,
        "split": args.split,
        "timeout_seconds_per_run": args.timeout,
        "results": results,
    }
    print(json.dumps(report, indent=2))
    return int(any(row["status"] != "match" for row in results))


if __name__ == "__main__":
    raise SystemExit(main())
