#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Paired CPU-time benchmark for headless libretro cores.

Compare Miyu and another libretro core using identical frontend callbacks.

Build cores in ReleaseFast mode before benchmarking.
Use --a alone for a single core, or --a and --b for paired comparisons:

python tools/perf_compare.py --rom game.gba
python tools/perf_compare.py --a miyu.dll --b other.dll --rom game.gba
python tools/perf_compare.py --a miyu.dll --b other.dll --rom game.gba --verify
"""

from __future__ import annotations

import argparse
import ctypes
import hashlib
import json
import os
import statistics
import struct
import sys
import time
from pathlib import Path
from typing import Any, Literal, TypeAlias, overload

from test_libretro import FakeFrontend, configure, find_library

Digest: TypeAlias = tuple[str, int, int]


class MetricSpec:
    """CPU timing source used by the benchmark loop.

    time uses process CPU time (coarse on Windows: about 15.625 ms per
    reading), cycles uses the Windows process cycle counter when available
    (high resolution, comparable only with the same metric), and wall uses
    the high-resolution wall clock (sensitive to preemption; use a pinned CPU).
    """

    def __init__(self, name: str, unit: str, reader: Any, factor: float) -> None:
        self.name = name
        self.unit = unit
        self.reader = reader
        self.factor = factor

    def read(self) -> float:
        return float(self.reader())

    def per_frame(self, delta: float, frames: int) -> float:
        return delta * self.factor / frames


_process_cycle_time: Any = None
_process_cycle_checked = False


def _read_process_cycles() -> int | None:
    """Return total CPU cycles consumed by this process, or None if unsupported."""

    global _process_cycle_time, _process_cycle_checked
    if os.name != "nt":
        return None
    if not _process_cycle_checked:
        _process_cycle_checked = True
        try:
            kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
            kernel32.GetCurrentProcess.restype = ctypes.c_void_p
            fn = kernel32.QueryProcessCycleTime
            fn.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint64)]
            fn.restype = ctypes.c_int
            _process_cycle_time = fn
        except (AttributeError, OSError):
            _process_cycle_time = None
    if _process_cycle_time is None:
        return None
    cycles = ctypes.c_uint64(0)
    if not _process_cycle_time(ctypes.c_void_p(-1), ctypes.byref(cycles)):
        return None
    return int(cycles.value)


def resolve_metric(name: str) -> MetricSpec:
    """Build the requested metric, falling back to process time with a warning."""

    if name == "wall":
        return MetricSpec("wall", "ms wall/frame", time.perf_counter, 1000.0)
    if name == "cycles":
        probe = _read_process_cycles()
        if probe is not None:
            return MetricSpec("cycles", "cycles/frame", _read_process_cycles, 1.0)
        print(
            "warning: QueryProcessCycleTime is unavailable; "
            "falling back to --metric time",
            file=sys.stderr,
        )
    return MetricSpec("time", "ms CPU/frame", time.process_time, 1000.0)


class PerfFrontend(FakeFrontend):
    """Count frontend callbacks without copying data unless verifying."""

    def __init__(self, lib: Any, verify: bool) -> None:
        self._hash = hashlib.sha256() if verify else None
        super().__init__(lib)

    def _video(self, data, width, height, pitch) -> None:
        self.video["calls"] += 1
        self.video["width"] = int(width)
        self.video["height"] = int(height)
        self.video["pitch"] = int(pitch)

        if self._hash is None:
            return

        width, height, pitch = int(width), int(height), int(pitch)
        self._hash.update(b"V")
        self._hash.update(struct.pack("<III", width, height, pitch))

        if data:
            size = pitch * height
            if size < 0:
                raise RuntimeError("invalid video buffer size")
            if size:
                self._hash.update(hashlib.sha256(ctypes.string_at(data, size)).digest())
        else:
            self._hash.update(b"-")

    def _audio_sample(self, left, right) -> None:
        self.audio["sample_calls"] += 1
        self.audio["sample_frames"] += 1

        if self._hash is not None:
            self._hash.update(b"S" + struct.pack("<hh", left, right))

    def _audio_batch(self, data, frames) -> int:
        n = int(frames)
        if n < 0:
            raise RuntimeError("invalid audio frame count")

        self.audio["batch_calls"] += 1
        self.audio["batch_frames"] += n

        if self._hash is not None and n:
            if not data:
                raise RuntimeError("null audio buffer")
            self._hash.update(b"B" + ctypes.string_at(data, n * 4))

        return n

    def _input_state(
        self,
        port: int,
        device: int,
        index: int,
        identifier: int,
    ) -> Literal[0, 1]:
        return 0

    def digest(self) -> Digest:
        """Return the output digest and callback statistics."""

        if self._hash is None:
            raise RuntimeError("digest() requires verify=True")

        audio = self.audio["batch_frames"] + self.audio["sample_frames"]
        return self._hash.hexdigest(), int(self.video["calls"]), int(audio)


class Session:
    """One loaded libretro core instance for repeated timed chunks."""

    def __init__(self, lib: Any, rom: bytes, options: dict[str, str]) -> None:
        self.lib = lib
        self.front = PerfFrontend(lib, False)
        self.loaded = False
        lib.retro_init()
        try:
            if not self.front.load(rom, options):
                raise RuntimeError("retro_load_game failed")
            self.loaded = True
        except BaseException:
            lib.retro_deinit()
            raise

    def run(self, frames: int) -> None:
        for _ in range(frames):
            self.lib.retro_run()

    def close(self) -> None:
        try:
            if self.loaded:
                self.lib.retro_unload_game()
        finally:
            self.lib.retro_deinit()


def apply_priority(level: str) -> None:
    """Raise this benchmark thread's scheduling priority when requested."""

    if level == "normal":
        return
    if os.name == "nt":
        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel32.GetCurrentThread.restype = ctypes.c_void_p
        kernel32.SetThreadPriority.argtypes = [ctypes.c_void_p, ctypes.c_int]
        kernel32.SetThreadPriority.restype = ctypes.c_int
        kernel32.SetPriorityClass.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
        kernel32.SetPriorityClass.restype = ctypes.c_int
        # HIGH_PRIORITY_CLASS | THREAD_PRIORITY_HIGHEST (2) / TIME_CRITICAL (15)
        kernel32.SetPriorityClass(ctypes.c_void_p(-1), 0x80)
        priority = 15 if level == "time-critical" else 2
        if not kernel32.SetThreadPriority(kernel32.GetCurrentThread(), priority):
            print(
                f"warning: SetThreadPriority failed: {ctypes.get_last_error()}",
                file=sys.stderr,
            )
    else:
        try:
            os.nice(-5 if level == "high" else -10)
        except (AttributeError, OSError) as exc:
            print(f"warning: cannot raise priority: {exc}", file=sys.stderr)


def pin_cpu(cpu: int | None) -> None:
    """Restrict the current benchmark thread to one logical CPU."""

    if cpu is None:
        return
    if cpu < 0:
        raise SystemExit("CPU index must be non-negative")

    if os.name == "nt":
        bits = ctypes.sizeof(ctypes.c_size_t) * 8
        if cpu >= bits:
            raise SystemExit(f"CPU index must be less than {bits}")

        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel32.GetCurrentProcess.restype = ctypes.c_void_p
        kernel32.GetCurrentThread.restype = ctypes.c_void_p

        kernel32.GetProcessAffinityMask.argtypes = [
            ctypes.c_void_p,
            ctypes.POINTER(ctypes.c_size_t),
            ctypes.POINTER(ctypes.c_size_t),
        ]
        kernel32.GetProcessAffinityMask.restype = ctypes.c_int
        kernel32.SetThreadAffinityMask.argtypes = [
            ctypes.c_void_p,
            ctypes.c_size_t,
        ]
        kernel32.SetThreadAffinityMask.restype = ctypes.c_size_t

        process_mask = ctypes.c_size_t()
        system_mask = ctypes.c_size_t()

        if not kernel32.GetProcessAffinityMask(
            kernel32.GetCurrentProcess(),
            ctypes.byref(process_mask),
            ctypes.byref(system_mask),
        ):
            raise SystemExit(
                f"GetProcessAffinityMask failed: {ctypes.get_last_error()}"
            )

        mask = 1 << cpu
        if not process_mask.value & mask:
            raise SystemExit(f"CPU {cpu} is unavailable to this process")

        if not kernel32.SetThreadAffinityMask(kernel32.GetCurrentThread(), mask):
            raise SystemExit(f"SetThreadAffinityMask failed: {ctypes.get_last_error()}")

    elif sys.platform.startswith("linux"):
        try:
            available = os.sched_getaffinity(0)
            if cpu not in available:
                raise SystemExit(
                    f"CPU {cpu} is unavailable; available: {sorted(available)}"
                )
            os.sched_setaffinity(0, {cpu})
        except (AttributeError, OSError) as exc:
            raise SystemExit(f"cannot pin to CPU {cpu}: {exc}") from exc
    else:
        raise SystemExit(f"CPU affinity is unsupported on {sys.platform}")


def load_core(path: str) -> Any:
    """Load a shared library and configure its libretro ABI."""

    core_path = Path(path).resolve()
    if not core_path.is_file():
        raise SystemExit(f"core library not found: {core_path}")

    try:
        lib = ctypes.CDLL(str(core_path))
    except OSError as exc:
        raise SystemExit(f"cannot load core {core_path}: {exc}") from exc

    configure(lib)
    version = lib.retro_api_version()
    if version != 1:
        raise SystemExit(f"unsupported libretro API version {version}: {core_path}")

    return lib


@overload
def run_once(
    lib: Any,
    rom: bytes,
    options: dict[str, str],
    args: argparse.Namespace,
    verify: Literal[True],
) -> tuple[float, Digest]: ...


@overload
def run_once(
    lib: Any,
    rom: bytes,
    options: dict[str, str],
    args: argparse.Namespace,
    verify: Literal[False],
) -> tuple[float, None]: ...


def run_once(
    lib: Any,
    rom: bytes,
    options: dict[str, str],
    args: argparse.Namespace,
    verify: bool,
) -> tuple[float, Digest | None]:
    """Run one core session, returning CPU time per frame or a digest."""

    front = PerfFrontend(lib, verify)
    lib.retro_init()
    loaded = False

    try:
        if not front.load(rom, options):
            raise RuntimeError("retro_load_game failed")
        loaded = True

        for _ in range(args.warmup):
            lib.retro_run()

        if verify:
            for _ in range(args.frames):
                lib.retro_run()
            return 0.0, front.digest()

        metric: MetricSpec = getattr(args, "metric_spec", None) or resolve_metric(
            "time"
        )
        start = metric.read()
        for _ in range(args.frames):
            lib.retro_run()

        elapsed = metric.read() - start
        return metric.per_frame(elapsed, args.frames), None

    finally:
        try:
            if loaded:
                lib.retro_unload_game()
        finally:
            lib.retro_deinit()


def _run_chunked_round(
    libs: dict[str, Any],
    rom: bytes,
    options: dict[str, str],
    args: argparse.Namespace,
    metric: MetricSpec,
    chunk: int,
    start_index: int,
) -> dict[str, float]:
    """Run one paired round with A/B chunks interleaved inside the round."""

    sessions: dict[str, Session] = {}
    try:
        for key, lib in libs.items():
            session = Session(lib, rom, options)
            sessions[key] = session
            session.run(args.warmup)
        raw = {key: 0.0 for key in sessions}
        done = 0
        block_index = start_index
        while done < args.frames:
            frames = min(chunk, args.frames - done)
            order = ("B", "A") if "B" in sessions and block_index % 2 else ("A", "B")
            for key in order:
                if key not in sessions:
                    continue
                start = metric.read()
                sessions[key].run(frames)
                raw[key] += (metric.read() - start) * metric.factor
            done += frames
            block_index += 1
        return {key: raw[key] / args.frames for key in sessions}
    finally:
        for session in sessions.values():
            session.close()


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("--a", default=None, help="baseline core path")
    parser.add_argument("--b", default=None, help="candidate core path")
    parser.add_argument("--rom", required=True, help="ROM path")
    parser.add_argument("--frames", type=int, default=1800)
    parser.add_argument("--warmup", type=int, default=120)
    parser.add_argument("--repeats", type=int, default=9)
    parser.add_argument("--cpu", type=int, default=None, help="pin to CPU")
    parser.add_argument(
        "--priority",
        choices=("normal", "high", "time-critical"),
        default="high",
        help="scheduling priority (default: high; time-critical for quiet hosts only)",
    )
    parser.add_argument(
        "--chunk",
        type=int,
        default=30,
        help="frames per interleaved A/B chunk in paired mode (default: 30; --metric time uses whole-frame chunks)",
    )
    parser.add_argument("--model", default="gba", help="Miyu model option")
    parser.add_argument(
        "--metric",
        choices=("time", "cycles", "wall"),
        default="time",
        help="CPU timing source (default: time; cycles is high-resolution on Windows)",
    )
    parser.add_argument(
        "--json",
        default=None,
        metavar="PATH",
        help="write samples, statistics and paired ratios as JSON",
    )
    parser.add_argument(
        "--option",
        action="append",
        default=[],
        metavar="KEY=VALUE",
        help="extra core option; can be specified multiple times",
    )
    parser.add_argument(
        "--verify",
        action="store_true",
        help="compare callback digests instead of timing",
    )
    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()

    if args.frames < 1 or args.warmup < 0 or args.repeats < 1:
        parser.error("frames/repeats must be positive and warmup non-negative")
    if args.verify and not args.b:
        parser.error("--verify requires --b")

    options: dict[str, str] = {"miyu_model": args.model}
    for item in args.option:
        key, sep, value = item.partition("=")
        if not sep or not key.strip():
            parser.error(f"invalid option {item!r}; expected KEY=VALUE")
        options[key.strip()] = value

    pin_cpu(args.cpu)
    apply_priority(args.priority)

    rom_path = Path(args.rom)
    if not rom_path.is_file():
        parser.error(f"ROM not found: {rom_path}")

    try:
        rom = rom_path.read_bytes()
    except OSError as exc:
        parser.error(f"cannot read ROM: {exc}")
    if not rom:
        parser.error("ROM is empty")

    libs: dict[str, Any] = {
        "A": load_core(args.a or str(find_library(None))),
    }
    if args.b:
        libs["B"] = load_core(args.b)

    if args.verify:
        if "B" not in libs:
            raise RuntimeError("core B is required for verification")

        da = run_once(libs["A"], rom, options, args, True)[1]
        db = run_once(libs["B"], rom, options, args, True)[1]

        same = da == db
        print(f"A digest sha256={da[0]} video_calls={da[1]} audio_frames={da[2]}")
        print(f"B digest sha256={db[0]} video_calls={db[1]} audio_frames={db[2]}")
        print("VERIFY PASS" if same else "VERIFY FAIL")
        return 0 if same else 1

    metric = resolve_metric(args.metric)
    args.metric_spec = metric
    unit = metric.unit

    same_core = (
        "B" in libs
        and args.a is not None
        and args.b is not None
        and Path(args.a).resolve() == Path(args.b).resolve()
    )
    interleave = "B" in libs and not same_core
    if same_core:
        print(
            "note: A and B are the same core file; using sequential sessions "
            "(libretro core globals cannot be shared by two live instances)"
        )
    values: dict[str, list[float]] = {key: [] for key in libs}
    chunk = (
        args.frames
        if metric.name == "time" or not interleave
        else max(1, min(args.chunk, args.frames))
    )

    if interleave:
        # Interleave A/B chunks inside each round so frequency and host-load
        # drift cancel within the pair instead of biasing whole sessions.
        for i in range(args.repeats):
            round_values = _run_chunked_round(
                libs, rom, options, args, metric, chunk, i
            )
            for key in libs:
                value = round_values[key]
                values[key].append(value)
                shown = (
                    f"{value:.0f} cycles/frame"
                    if unit == "cycles/frame"
                    else f"{value:.4f} {unit}"
                )
                print(f"{i + 1:02d} {key} {shown}", flush=True)
    else:
        # Warm every core before collecting samples.
        for key, lib in libs.items():
            run_once(lib, rom, options, args, False)
            print(f"{key} warmup complete")
        for i in range(args.repeats):
            order = ("B", "A") if "B" in libs and i % 2 else ("A", "B")
            for key in order:
                if key not in libs:
                    continue
                value, _ = run_once(libs[key], rom, options, args, False)
                values[key].append(value)
                shown = (
                    f"{value:.0f} cycles/frame"
                    if unit == "cycles/frame"
                    else f"{value:.4f} {unit}"
                )
                print(f"{i + 1:02d} {key} {shown}", flush=True)

    medians: dict[str, float] = {}
    stats: dict[str, dict[str, float]] = {}

    print("\nBENCHMARK RESULTS")
    print("-" * 40)

    for key, samples in values.items():
        median = statistics.median(samples)
        medians[key] = median
        stats[key] = {
            "median": median,
            "mean": statistics.mean(samples),
            "stdev": statistics.stdev(samples) if len(samples) > 1 else 0.0,
            "min": min(samples),
            "max": max(samples),
        }

        if unit == "cycles/frame":
            print(f"{key} median: {median:.0f} cycles/frame")
            print(f"{key} mean:   {statistics.mean(samples):.0f} cycles/frame")
        else:
            print(f"{key} median: {median:.4f} {unit}")
            print(f"{key} mean:   {statistics.mean(samples):.4f} {unit}")
        if len(samples) > 1:
            if unit == "cycles/frame":
                print(f"{key} stdev:  {statistics.stdev(samples):.0f} cycles/frame")
            else:
                print(f"{key} stdev:  {statistics.stdev(samples):.4f} ms")

    pair_ratios: list[float] = []
    if "B" in libs:
        a_median = medians["A"]
        b_median = medians["B"]
        pair_ratios = [b / a for a, b in zip(values["A"], values["B"]) if a > 0]

        if a_median > 0:
            ratio = b_median / a_median
            print(f"\nB/A {ratio:.3f} ({(ratio - 1) * 100:+.1f}%)")
        if pair_ratios:
            geometric = statistics.geometric_mean(pair_ratios)
            print(
                f"Paired B/A median: {statistics.median(pair_ratios):.4f} "
                f"min: {min(pair_ratios):.4f} max: {max(pair_ratios):.4f} "
                f"geomean: {geometric:.4f}"
            )

    if args.json:
        core_paths = {"A": args.a or str(find_library(None))}
        if args.b:
            core_paths["B"] = args.b
        payload: dict[str, Any] = {
            "tool": "perf_compare",
            "metric": metric.name,
            "unit": unit,
            "frames": args.frames,
            "warmup": args.warmup,
            "repeats": args.repeats,
            "chunk": chunk,
            "priority": args.priority,
            "interleaved": interleave,
            "rom": str(rom_path.resolve()),
            "model": args.model,
            "cores": {key: str(Path(core_paths[key]).resolve()) for key in libs},
            "samples": values,
            "stats": stats,
        }
        if pair_ratios:
            payload["paired_ratios"] = {
                "median": statistics.median(pair_ratios),
                "min": min(pair_ratios),
                "max": max(pair_ratios),
                "geometric_mean": statistics.geometric_mean(pair_ratios),
                "samples": pair_ratios,
            }
        json_path = Path(args.json)
        json_path.parent.mkdir(parents=True, exist_ok=True)
        json_path.write_text(
            json.dumps(payload, indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )
        print(f"JSON written: {json_path}")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
