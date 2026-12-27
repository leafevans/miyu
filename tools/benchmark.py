#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Paired CPU-time benchmark for installed Miyu C ABI libraries.

Loads one or two shared libraries (`miyu.dll` / `libmiyu.so` / `libmiyu.dylib`)
through the public C ABI, runs a ROM frame-by-frame with 48 kHz audio drained
after every frame, and reports CPU milliseconds per frame. Use `--a` for a
single measurement or `--a` plus `--b` for an alternating paired A/B run;
host noise makes unpaired comparisons unreliable.
"""

from __future__ import annotations

import argparse
import ctypes as C
import statistics
import time
from pathlib import Path


def load_library(path: str):
    lib = C.CDLL(str(Path(path).resolve()))
    lib.miyu_create.restype = C.c_void_p
    lib.miyu_destroy.argtypes = [C.c_void_p]
    lib.miyu_load_rom.argtypes = [
        C.c_void_p,
        C.POINTER(C.c_uint8),
        C.c_size_t,
        C.c_int,
        C.c_int,
    ]
    lib.miyu_load_rom.restype = C.c_int
    lib.miyu_run_frame.argtypes = [C.c_void_p]
    lib.miyu_run_frame.restype = C.c_int
    lib.miyu_drain_audio.argtypes = [C.c_void_p, C.POINTER(C.c_int16), C.c_size_t]
    lib.miyu_drain_audio.restype = C.c_size_t
    lib.miyu_set_save_kind.argtypes = [C.c_void_p, C.c_int]
    lib.miyu_set_save_kind.restype = C.c_int
    return lib


def measure(lib, rom_buf, rom_len: int, audio_buf, args) -> float:
    core = lib.miyu_create()
    if not core:
        raise RuntimeError("miyu_create returned null")
    try:
        rc = lib.miyu_load_rom(core, rom_buf, rom_len, args.model, 0)
        if rc != 0:
            raise RuntimeError(f"miyu_load_rom failed (rc={rc})")
        if args.save_kind != 0:
            rc = lib.miyu_set_save_kind(core, args.save_kind)
            if rc != 0:
                raise RuntimeError(f"miyu_set_save_kind failed (rc={rc})")
        for _ in range(args.warmup):
            lib.miyu_run_frame(core)
            lib.miyu_drain_audio(core, audio_buf, 4096)
        start = time.process_time()
        for _ in range(args.frames):
            lib.miyu_run_frame(core)
            lib.miyu_drain_audio(core, audio_buf, 4096)
        elapsed = time.process_time() - start
    finally:
        lib.miyu_destroy(core)
    return elapsed * 1000.0 / args.frames


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--a", required=True, help="baseline shared library path")
    parser.add_argument(
        "--b", help="candidate shared library path (optional paired A/B)"
    )
    parser.add_argument("--rom", required=True, help="GBA ROM path")
    parser.add_argument(
        "--frames",
        type=int,
        default=1500,
        help="measured frames per run (default 1500)",
    )
    parser.add_argument(
        "--warmup",
        type=int,
        default=120,
        help="warmup frames before each run (default 120)",
    )
    parser.add_argument(
        "--repeats", type=int, default=8, help="paired repetitions (default 8)"
    )
    parser.add_argument(
        "--model",
        type=int,
        default=6,
        help="Miyu model id passed to miyu_load_rom (default 6 = GBA)",
    )
    parser.add_argument(
        "--save-kind",
        type=int,
        default=0,
        help="Miyu save-kind id forced after load via miyu_set_save_kind (default 0 = automatic)",
    )
    args = parser.parse_args()
    if args.frames < 1 or args.warmup < 0 or args.repeats < 1:
        parser.error("frames/repeats must be positive and warmup non-negative")

    rom = Path(args.rom).read_bytes()
    rom_buf = (C.c_uint8 * len(rom)).from_buffer_copy(rom)
    audio_buf = (C.c_int16 * (4096 * 2))()
    libs: dict[str, C.CDLL | None] = {"a": load_library(args.a)}
    libs["b"] = load_library(args.b) if args.b else None

    def run(key: str) -> float:
        return measure(libs[key], rom_buf, len(rom), audio_buf, args)

    if libs["b"] is None:
        vals = [run("a") for _ in range(args.repeats)]
        print(
            f"A {args.a}: ms cpu/frame={[round(v, 3) for v in vals]} median={statistics.median(vals):.3f}"
        )
        return 0

    # Warm both libraries once, then alternate order each repetition so host-load
    # drift does not favour one side consistently.
    run("a")
    run("b")
    values = {"a": [], "b": []}
    for i in range(args.repeats):
        order = ("a", "b") if i % 2 == 0 else ("b", "a")
        for key in order:
            value = run(key)
            values[key].append(value)
            print(f"{i} {key} {value:.3f} ms cpu/frame", flush=True)
    ma = statistics.median(values["a"])
    mb = statistics.median(values["b"])
    print(
        f"A median {ma:.3f}  B median {mb:.3f}  B/A {mb / ma:.3f} ({(mb / ma - 1) * 100:+.1f}%)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
