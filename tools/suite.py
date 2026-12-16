# SPDX-License-Identifier: MPL-2.0
"""Run hardware test ROMs recursively. Exit 0 only when every ROM passed.

python tools/suite.py path/to/cinema/gb/blargg --output report.json
python tools/suite.py --suite mooneye --model gb path/to/individual.gb
python tools/suite.py path/to/suite.gba --frames 3600 --timeout 120
"""

import argparse
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
STATES = ("pass", "fail", "timeout", "unsupported")
BLARGG = {
    "cpu_instrs",
    "instr_timing",
    "mem_timing",
    "mem_timing-2",
    "halt_bug",
    "interrupt_time",
    "dmg_sound",
    "cgb_sound",
    "oam_bug",
}


def discover(paths):
    roms = set()
    for root in paths:
        if not root.exists():
            raise FileNotFoundError(root)
        for path in [root] if root.is_file() else root.rglob("*"):
            if path.suffix.lower() in (".gb", ".gbc", ".gba") and path.is_file():
                roms.add(path.resolve())
    return sorted(roms)


def classify(rom, forced, model):
    parts = set(rom.with_suffix("").as_posix().lower().split("/"))
    name = rom.parent.name if rom.stem.lower() == "test" else rom.stem
    suite = forced
    if rom.suffix.lower() == ".gba":
        return suite or "mgba", model or "gba"
    if not suite:
        if any(p.startswith(("mooneye", "samesuite")) for p in parts):
            suite = "mooneye"
        elif parts & BLARGG or any(p.startswith("blargg") for p in parts):
            suite = "blargg"
    # Mooneye's `madness` ROMs are visual fixtures without a pass/fail protocol.
    if (
        not suite
        or "manual-only" in parts
        or ("sgb" in parts and model != "sgb")
        or (suite == "mooneye" and "madness" in parts)
    ):
        return None, model
    suffix = name.rsplit("-", 1)[-1]
    if (
        suite == "mooneye"
        and suffix
        in {
            "S",
            "A",
            "sgb",
            "sgb2",
            "mgb",
            "dmg0",
            "cgb0",
        }
        and not (model == "sgb" and suffix in {"S", "sgb"})
    ):
        return None, model
    samesuite = any(p.startswith("samesuite") for p in parts)
    # A CGB boot ROM only enables CGB mode when the cartridge requests it in
    # bit 7 of 0x143.  Mooneye's -C/-cgb tests run on CGB *hardware*, but ship
    # DMG-only headers so the hardware stays in DMG compatibility mode; route
    # those to gbc_auto.  SameSuite ships CGB-only and DMG-only ROMs side by
    # side and its DMG tests must not be forced into CGB mode.
    with rom.open("rb") as source:
        source.seek(0x143)
        flag = source.read(1)
    color_flag = bool(flag and flag[0] & 0x80)
    if samesuite:
        color = color_flag
    else:
        color = (
            rom.suffix.lower() == ".gbc"
            or "cgb_sound" in parts
            or suffix == "C"
            or suffix.startswith("cgb")
            # interrupt_time requires CGB hardware to exercise its fast-CPU path.
            or "interrupt_time" in parts
        )
    if color and suite == "mooneye" and not color_flag:
        return suite, model or "gbc_auto"
    return suite, model or ("gbc" if color else "gb")


def run(rom, runner, args):
    suite, model = classify(rom, args.suite, args.model)
    case = {"rom": str(rom), "suite": suite, "model": model, "status": "unsupported"}
    if suite is None:
        return dict(
            case, reason="unknown protocol, manual test or unsupported hardware"
        )
    if (suite == "mgba") != (rom.suffix.lower() == ".gba"):
        return dict(case, reason="suite and ROM type mismatch")
    try:
        proc = subprocess.run(
            [runner, suite, rom, str(args.frames), model],
            capture_output=True,
            timeout=args.timeout,
            check=True,
        )
        result = json.loads(proc.stdout)
        if (
            not isinstance(result, dict)
            or result.get("status") not in STATES
            or result.get("model") != model
            or not result.get("reason")
        ):
            raise ValueError("invalid runner response")
        case.update(result)
    except subprocess.TimeoutExpired:
        case.update(status="timeout", reason="wall clock limit")
    except subprocess.CalledProcessError as exc:
        case.update(
            status="fail",
            reason=f"runner exited {exc.returncode}",
            stderr=exc.stderr.decode(errors="replace")[-1024:],
        )
    except (OSError, ValueError) as exc:
        case.update(reason=str(exc))
    return case


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument(
        "paths",
        nargs="+",
        type=Path,
        help="ROM file or fixture root (fixtures are not bundled)",
    )
    parser.add_argument("--suite", choices=("blargg", "mooneye", "mgba"))
    parser.add_argument(
        "--model",
        choices=("gb", "gbc", "gbc_auto", "sgb", "gba"),
        help="force a model; use sgb for SGB-only ROMs",
    )
    parser.add_argument("--frames", type=int, default=3600)
    parser.add_argument("--timeout", type=int, default=30, help="seconds per ROM")
    parser.add_argument(
        "--runner", type=Path, help="use existing executable instead of zig build"
    )
    parser.add_argument("--output", type=Path, help="write JSON here instead of stdout")
    args = parser.parse_args()
    if not 0 < args.frames <= 0xFFFFFFFF or args.timeout <= 0:
        parser.error("expected positive u32 frames and positive timeout")
    try:
        roms = discover(args.paths)
        if not roms:
            parser.error("no .gb, .gbc or .gba ROMs found")
        if args.output and args.output.resolve() in roms:
            parser.error("output would replace a ROM")
        runner = args.runner
        if not runner:
            path = subprocess.check_output(
                ["zig", "build", "suite", "-Doptimize=ReleaseFast", "--", "--path"],
                cwd=ROOT,
            )
            runner = ROOT / path.decode().strip()
        runner = runner.resolve(strict=True)
        results = [run(rom, runner, args) for rom in roms]
        counts = {s: sum(r["status"] == s for r in results) for s in STATES}
        report = json.dumps({"summary": counts, "results": results}, indent=2)
        if args.output:
            args.output.write_text(report + "\n", encoding="utf-8")
            print(json.dumps(counts), file=sys.stderr)
        else:
            print(report)
        return int(counts["pass"] != len(results))
    except (OSError, subprocess.CalledProcessError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    raise SystemExit(main())
