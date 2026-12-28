#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Run the paired GBA/GB performance suite and summarize consistency."""

from __future__ import annotations

import argparse
import datetime
import json
import os
import subprocess
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
PERF = Path(__file__).resolve().parent / "perf_compare.py"
DEFAULT_CANDIDATE = ROOT / "zig-out" / "bin" / "miyu_libretro.dll"
DEFAULT_JSON = ROOT / ".cache" / "perf" / "perf-suite-latest.json"

WORKLOADS: list[dict[str, Any]] = [
    {
        "name": "FireRed",
        "group": "gba",
        "model": "gba",
        "rom": ".cache/debug-222.gba",
        "frames": 1800,
    },
    {
        "name": "Mercury",
        "group": "gba",
        "model": "gba",
        "rom": ".zig-cache/team/lead/mercury.gba",
        "frames": 1800,
    },
    {
        "name": "Balatro",
        "group": "gba",
        "model": "gba",
        "rom": ".zig-cache/Game/balatro-gba-v0.3.1.gba",
        "frames": 1800,
    },
    {
        "name": "koro",
        "group": "gb",
        "model": "gbc",
        "rom": ".zig-cache/Game/koro.gbc",
        "frames": 3600,
    },
    {
        "name": "cgb-acid2",
        "group": "gb",
        "model": "gbc",
        "rom": ".cache/audit3/gba-sio-ereader-audit3/mgba-master/cinema/gb/acid/"
        "cgb-acid2/test.gbc",
        "frames": 2400,
    },
    {
        "name": "dmg-acid2",
        "group": "gb",
        "model": "gb",
        "rom": ".cache/audit3/gba-sio-ereader-audit3/mgba-master/cinema/gb/acid/"
        "dmg-acid2/test.gb",
        "frames": 2400,
    },
    {
        "name": "cpu-01",
        "group": "gb",
        "model": "gb",
        "rom": ".cache/audit3/gba-sio-ereader-audit3/mgba-master/cinema/gb/blargg/"
        "cpu_instrs/01-special/test.gb",
        "frames": 2400,
    },
]


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument(
        "--a", required=True, help="reference core path (for example mGBA)"
    )
    parser.add_argument(
        "--b",
        default=str(DEFAULT_CANDIDATE),
        help="candidate core path (default: zig-out/bin/miyu_libretro.dll)",
    )
    parser.add_argument(
        "--group",
        choices=("gba", "gb", "all"),
        default="all",
        help="workload group (default: all)",
    )
    parser.add_argument(
        "--only",
        action="append",
        default=[],
        metavar="NAME",
        help="run only this workload name; can be specified multiple times",
    )
    parser.add_argument("--frames", type=int, default=None, help="override frames")
    parser.add_argument("--warmup", type=int, default=120)
    parser.add_argument("--repeats", type=int, default=11, help="pairs per workload")
    parser.add_argument("--cpu", type=int, default=None, help="pin to CPU")
    parser.add_argument(
        "--metric",
        choices=("time", "cycles", "wall"),
        default="cycles",
        help="timing source passed to perf_compare (default: cycles)",
    )
    parser.add_argument(
        "--aa",
        action="store_true",
        help="also run an A/A calibration (candidate core on both sides)",
    )
    parser.add_argument("--json", default=str(DEFAULT_JSON), help="summary JSON path")
    parser.add_argument(
        "--baseline-json",
        default=None,
        help="previous perf_suite JSON for a per-workload regression gate",
    )
    parser.add_argument(
        "--regression-tolerance",
        type=float,
        default=0.01,
        help="allowed ratio increase against --baseline-json (default: 0.01)",
    )
    parser.add_argument(
        "--max-ratio",
        type=float,
        default=None,
        help="fail when any workload's paired B/A median exceeds this value",
    )
    parser.add_argument(
        "--max-spread",
        type=float,
        default=None,
        help="fail when max/min workload ratio exceeds this value",
    )
    return parser


def select_workloads(args: argparse.Namespace) -> list[dict[str, Any]]:
    selected = [w for w in WORKLOADS if args.group == "all" or w["group"] == args.group]
    if args.only:
        wanted = set(args.only)
        known = {w["name"] for w in WORKLOADS}
        unknown = sorted(wanted - known)
        if unknown:
            raise SystemExit(f"unknown workload name(s): {', '.join(unknown)}")
        selected = [w for w in selected if w["name"] in wanted]
    if not selected:
        raise SystemExit("no workloads selected")
    return selected


def run_pair(
    args: argparse.Namespace,
    workload: dict[str, Any],
    core_a: str,
    core_b: str,
    json_path: Path,
) -> dict[str, Any]:
    rom = (ROOT / workload["rom"]).resolve()
    if not rom.is_file():
        raise SystemExit(f"ROM not found for {workload['name']}: {rom}")
    frames = args.frames if args.frames is not None else int(workload["frames"])
    json_path.parent.mkdir(parents=True, exist_ok=True)
    cmd = [
        sys.executable,
        str(PERF),
        "--a",
        str(Path(core_a).resolve()),
        "--b",
        str(Path(core_b).resolve()),
        "--rom",
        str(rom),
        "--model",
        str(workload["model"]),
        "--frames",
        str(frames),
        "--warmup",
        str(args.warmup),
        "--repeats",
        str(args.repeats),
        "--metric",
        args.metric,
        "--json",
        str(json_path),
    ]
    if args.cpu is not None:
        cmd += ["--cpu", str(args.cpu)]
    completed = subprocess.run(cmd, cwd=ROOT, text=True, capture_output=True)
    if completed.returncode != 0:
        raise SystemExit(
            f"perf_compare failed for {workload['name']}:\n"
            f"{completed.stdout}\n{completed.stderr}"
        )
    return json.loads(json_path.read_text(encoding="utf-8"))


def paired_ratio(payload: dict[str, Any]) -> dict[str, Any]:
    ratios = payload.get("paired_ratios")
    if ratios:
        return ratios
    a = payload["stats"]["A"]["median"]
    b = payload["stats"]["B"]["median"]
    value = b / a if a > 0 else float("nan")
    return {
        "median": value,
        "min": value,
        "max": value,
        "geometric_mean": value,
        "samples": [value],
    }


def main() -> int:
    args = build_parser().parse_args()
    if args.frames is not None and args.frames < 1:
        raise SystemExit("--frames must be positive")
    if args.warmup < 0 or args.repeats < 1:
        raise SystemExit("--repeats must be positive and --warmup non-negative")
    reference = str(Path(args.a).resolve())
    candidate = str(Path(args.b).resolve())
    if not Path(args.a).is_file():
        raise SystemExit(f"reference core not found: {reference}")
    if not Path(args.b).is_file():
        raise SystemExit(f"candidate core not found: {candidate}")
    workloads = select_workloads(args)
    if args.cpu is None:
        print(
            "warning: --cpu not set; results include host scheduling noise",
            file=sys.stderr,
        )
    json_path = Path(args.json)
    json_path.parent.mkdir(parents=True, exist_ok=True)
    artifact_dir = json_path.parent

    results: list[dict[str, Any]] = []
    for workload in workloads:
        name = workload["name"]
        payload = run_pair(
            args, workload, reference, candidate, artifact_dir / f"{name}.json"
        )
        ratio = paired_ratio(payload)
        entry: dict[str, Any] = {
            "name": name,
            "group": workload["group"],
            "model": workload["model"],
            "rom": workload["rom"],
            "frames": payload["frames"],
            "metric": payload["metric"],
            "unit": payload["unit"],
            "ratio": ratio["median"],
            "ratio_min": ratio["min"],
            "ratio_max": ratio["max"],
            "ratio_geomean": ratio["geometric_mean"],
            "stats": payload["stats"],
            "core_ratio": (
                payload["stats"]["B"]["median"] / payload["stats"]["A"]["median"]
                if payload["stats"]["A"]["median"] > 0
                else float("nan")
            ),
        }
        if args.aa:
            # libretro cores keep singleton globals; give the A/A comparison a
            # private DLL copy so both live sessions stay independent.
            import shutil

            aa_core = artifact_dir / f"{name}-aa-core-{os.getpid()}.dll"
            try:
                shutil.copyfile(candidate, aa_core)
                aa_payload = run_pair(
                    args,
                    workload,
                    candidate,
                    str(aa_core),
                    artifact_dir / f"{name}-aa.json",
                )
            finally:
                try:
                    aa_core.unlink()
                except OSError:
                    pass
            aa_ratio = paired_ratio(aa_payload)
            entry["aa"] = {
                "ratio": aa_ratio["median"],
                "min": aa_ratio["min"],
                "max": aa_ratio["max"],
                "deviation": abs(aa_ratio["median"] - 1.0),
            }
        results.append(entry)

    ratios = [float(r["ratio"]) for r in results]
    summary: dict[str, Any] = {
        "workloads": len(results),
        "geometric_mean": _geomean(ratios),
        "min_ratio": min(ratios),
        "max_ratio": max(ratios),
        "spread": max(ratios) / min(ratios) if min(ratios) > 0 else float("inf"),
    }
    if args.aa:
        summary["aa_max_deviation"] = max(float(r["aa"]["deviation"]) for r in results)
        summary["aa_median_deviation"] = _median(
            [float(r["aa"]["deviation"]) for r in results]
        )

    print("\nPERF SUITE SUMMARY")
    print("-" * 72)
    print(f"reference: {reference}")
    print(f"candidate: {candidate}")
    print(f"metric: {args.metric}; repeats: {args.repeats}; cpu: {args.cpu}")
    print("| workload | frames | B/A | paired min..max | A/A |")
    print("|---|---:|---:|---:|---:|")
    for r in results:
        aa = f"{r['aa']['ratio']:.4f}" if "aa" in r else "-"
        print(
            f"| {r['name']} | {r['frames']} | {r['ratio']:.4f} | "
            f"{r['ratio_min']:.4f}..{r['ratio_max']:.4f} | {aa} |"
        )
    print(
        f"geomean: {summary['geometric_mean']:.4f}  "
        f"min: {summary['min_ratio']:.4f}  max: {summary['max_ratio']:.4f}  "
        f"spread(max/min): {summary['spread']:.4f}"
    )
    if args.aa:
        print(
            f"A/A median |dev|: {summary['aa_median_deviation']:.4f}  "
            f"max: {summary['aa_max_deviation']:.4f}"
        )

    output = {
        "tool": "perf_suite",
        "timestamp": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "metric": args.metric,
        "repeats": args.repeats,
        "warmup": args.warmup,
        "cpu": args.cpu,
        "reference_core": reference,
        "candidate_core": candidate,
        "results": results,
        "summary": summary,
    }
    json_path.write_text(
        json.dumps(output, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )
    print(f"JSON written: {json_path}")

    failed = False
    if args.baseline_json:
        baseline = json.loads(Path(args.baseline_json).read_text(encoding="utf-8"))
        previous = {r["name"]: float(r["ratio"]) for r in baseline.get("results", [])}
        for r in results:
            old = previous.get(r["name"])
            if old is None:
                print(f"regression gate: no baseline entry for {r['name']}")
                continue
            allowed = old * (1.0 + args.regression_tolerance)
            if float(r["ratio"]) > allowed:
                print(
                    f"REGRESSION {r['name']}: {r['ratio']:.4f} > "
                    f"{allowed:.4f} (baseline {old:.4f})"
                )
                failed = True
    if args.max_ratio is not None:
        for r in results:
            if float(r["ratio"]) > args.max_ratio:
                print(
                    f"MAX-RATIO FAIL {r['name']}: {r['ratio']:.4f} > "
                    f"{args.max_ratio:.4f}"
                )
                failed = True
    if args.max_spread is not None and float(summary["spread"]) > args.max_spread:
        print(f"MAX-SPREAD FAIL: {summary['spread']:.4f} > {args.max_spread:.4f}")
        failed = True
    return 1 if failed else 0


def _median(values: list[float]) -> float:
    ordered = sorted(values)
    n = len(ordered)
    if n == 0:
        return 0.0
    if n % 2:
        return ordered[n // 2]
    return (ordered[n // 2 - 1] + ordered[n // 2]) / 2.0


def _geomean(values: list[float]) -> float:
    import math

    if not values:
        return 0.0
    if any(v <= 0 for v in values):
        return float("nan")
    return math.exp(sum(math.log(v) for v in values) / len(values))


if __name__ == "__main__":
    raise SystemExit(main())
