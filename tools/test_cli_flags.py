# SPDX-License-Identifier: MPL-2.0
"""Check CLI --version, logger flags (--log-level/--debug) and --frameskip."""

import argparse
import struct
import subprocess
from pathlib import Path

from common import MIYU, workspace_tempdir


def gba_red_rom():
    # Clear forced blank and set palette[0] to red, then loop.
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
    return body + bytes(0x200 - len(body))


def run(miyu, args, **kwargs):
    return subprocess.run(
        [miyu, *args],
        capture_output=True,
        text=True,
        timeout=60,
        check=False,
        **kwargs,
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--miyu", type=Path, default=MIYU)
    args = parser.parse_args()
    miyu = str(args.miyu.resolve())
    with workspace_tempdir("cli-flags-") as root:
        rom = root / "red.gba"
        rom.write_bytes(gba_red_rom())
        rom_arg = str(rom)

        # --version is standalone, writes stdout, needs no ROM and creates no log noise.
        version = run(miyu, ["--version"])
        assert version.returncode == 0, version.stderr
        assert version.stdout.startswith("miyu ") and version.stdout.endswith("\n"), repr(version.stdout)
        assert len(version.stdout.strip().split()) == 2, repr(version.stdout)
        assert version.stderr == "", repr(version.stderr)
        extra = run(miyu, ["--version", "gba", rom_arg])
        assert extra.returncode != 0 and "InvalidArguments" in extra.stderr, extra.stderr
        print("CLI --version: OK")

        # Default logger level is info; error/warn suppress info; debug adds diagnostics; trace is accepted.
        default = run(miyu, ["gba", rom_arg, "1"])
        assert default.returncode == 0, default.stderr
        assert "info: cli: gba 240x160 frames=1" in default.stderr, repr(default.stderr)
        for level in ("error", "warn", "err", "warning"):
            quiet = run(miyu, ["--log-level", level, "gba", rom_arg, "1"])
            assert quiet.returncode == 0, quiet.stderr
            assert "frames=" not in quiet.stderr and "info:" not in quiet.stderr, repr(quiet.stderr)
            assert quiet.stderr == "", repr(quiet.stderr)
        debug = run(miyu, ["--debug", "gba", rom_arg, "1"])
        assert debug.returncode == 0, debug.stderr
        assert "debug: cli: run: model=gba" in debug.stderr, repr(debug.stderr)
        assert "info: cli: gba 240x160 frames=1" in debug.stderr, repr(debug.stderr)
        trace = run(miyu, ["--log-level", "trace", "gba", rom_arg, "1"])
        assert trace.returncode == 0 and "debug: cli: run:" in trace.stderr, trace.stderr
        bad_level = run(miyu, ["--log-level", "loud", "gba", rom_arg, "1"])
        assert bad_level.returncode != 0 and "InvalidLogLevel" in bad_level.stderr, bad_level.stderr
        conflict = run(miyu, ["--debug", "--log-level", "info", "gba", rom_arg, "1"])
        assert conflict.returncode != 0 and "ConflictingLogLevels" in conflict.stderr, conflict.stderr
        print("CLI logger levels and --debug: OK")

        # --frameskip advances warmup frames outside input/capture/script callbacks; frameCounter shifts by N.
        script = root / "count.lua"
        script.write_text(
            "local n = 0\n"
            "function on_frame()\n"
            "  n = n + 1\n"
            "  print('FRAME', n, emu:frameCounter())\n"
            "end\n",
            encoding="utf-8",
        )
        def counters(skip, *extra):
            cmd = ["--script", str(script)]
            if skip:
                cmd += ["--frameskip", str(skip)]
            cmd += list(extra) + ["gba", rom_arg, "2"]
            result = run(miyu, cmd)
            assert result.returncode == 0, result.stderr
            frames = []
            for line in result.stdout.splitlines():
                parts = line.split()
                if parts and parts[0] == "FRAME":
                    assert len(parts) == 3, line
                    frames.append((int(parts[1]), int(parts[2])))
            assert [n for n, _ in frames] == [1, 2], result.stdout
            return [counter for _, counter in frames], result

        plain, _ = counters(0)
        skipped, debug_skip = counters(3, "--debug")
        assert [b - a for a, b in zip(plain, skipped)] == [3, 3], (plain, skipped)
        assert skipped[1] - skipped[0] == 1 and plain[1] - plain[0] == 1, (plain, skipped)
        assert "debug: cli: frameskip: advancing 3 warmup frames" in debug_skip.stderr, debug_skip.stderr
        bad_skip = run(miyu, ["--frameskip", "nope", "gba", rom_arg, "1"])
        assert bad_skip.returncode != 0 and "InvalidFrameskip" in bad_skip.stderr, bad_skip.stderr
        print("CLI --frameskip warmup and validation: OK")


if __name__ == "__main__":
    main()
