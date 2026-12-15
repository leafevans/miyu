# SPDX-License-Identifier: MPL-2.0
"""Compare Cinema workloads on Windows x64 (CPython + Pillow).

Pass --miyu the ReleaseFast measure executable, not the Zig build driver.
Use --mgba-only for a reference run. Reports go to stdout as JSON.
"""

import argparse
import ctypes as C
import hashlib
import json
import math
import subprocess
import sys
from array import array
from pathlib import Path
from time import perf_counter_ns

from common import MEASURE, libretro_default
from mgba_compare import CACHE, CASES, ROOT, Game, Info

WORKLOADS = {mode: (path, mode, model) for path, mode, _, model in CASES}
WORKLOADS["dmg_sound"] = ("gb/blargg/dmg_sound/03-trigger/test.gb", "gb", b"Game Boy")


class AVInfo(C.Structure):
    _fields_ = [
        ("geometry", C.c_uint * 4),
        ("aspect", C.c_float),
        ("fps", C.c_double),
        ("rate", C.c_double),
    ]


def measure(core_path, rom, model, warmup, frames):
    core = C.CDLL(str(core_path.resolve()))
    for name in (
        "init",
        "deinit",
        "get_system_info",
        "get_system_av_info",
        "run",
        "unload_game",
    ):
        getattr(core, "retro_" + name).restype = None
    core.retro_load_game.restype = C.c_bool
    info = Info()
    core.retro_get_system_info(C.byref(info))
    if info.fullpath:
        raise RuntimeError("expected an in-memory libretro core")

    options = {
        b"mgba_gb_model": model,
        b"mgba_use_bios": b"OFF",
        b"mgba_skip_bios": b"ON",
    }
    pcm = array("h")
    rgb565 = False
    frames_seen: list[tuple[int, int, int, bytes]] = []
    last = False

    def environment(command, data):
        nonlocal rgb565
        if command == 10:  # SET_PIXEL_FORMAT
            rgb565 = C.cast(data, C.POINTER(C.c_int))[0] == 2
            return rgb565
        if command == 15:  # GET_VARIABLE
            pair = C.cast(data, C.POINTER(C.c_char_p))
            pair[1] = options.get(pair[0])
            return pair[1] is not None
        return False

    def video(data, width, height, pitch):
        if last and data and rgb565 and pitch >= width * 2:
            frames_seen[:] = [(width, height, pitch, C.string_at(data, pitch * height))]

    def batch(data, count):
        pcm.frombytes(C.string_at(data, count * 4))
        return count

    u, ptr = C.c_uint, C.c_void_p
    callbacks = {
        "environment": C.CFUNCTYPE(C.c_bool, u, ptr)(environment),
        "video_refresh": C.CFUNCTYPE(None, ptr, u, u, C.c_size_t)(video),
        "audio_sample": C.CFUNCTYPE(None, C.c_short, C.c_short)(
            lambda l, r: pcm.extend((l, r))
        ),
        "audio_sample_batch": C.CFUNCTYPE(C.c_size_t, ptr, C.c_size_t)(batch),
        "input_poll": C.CFUNCTYPE(None)(lambda: None),
        "input_state": C.CFUNCTYPE(C.c_int16, u, u, u, u)(lambda *args: 0),
    }
    for name, callback in callbacks.items():
        setter = getattr(core, "retro_set_" + name)
        setter.restype = None
        setter(callback)

    buf = C.create_string_buffer(rom.read_bytes())
    game = Game(str(rom).encode(), C.addressof(buf), len(buf) - 1, None)
    av = AVInfo()
    elapsed = samples = squares = peak = 0
    core.retro_init()
    try:
        if not core.retro_load_game(C.byref(game)):
            raise RuntimeError(f"mGBA rejected {rom}")
        try:
            core.retro_get_system_av_info(C.byref(av))
            run = core.retro_run
            for i in range(-warmup, frames):
                del pcm[:]
                last = i == frames - 1
                start = perf_counter_ns()
                run()
                duration = perf_counter_ns() - start
                if i >= 0:
                    elapsed += duration
                    samples += len(pcm) // 2
                    squares += sum(x * x for x in pcm)
                    peak = max(peak, max(map(abs, pcm), default=0))
        finally:
            core.retro_unload_game()
    finally:
        core.retro_deinit()

    if not frames_seen or not av.rate or not av.fps:
        raise RuntimeError("missing RGB565 frame or invalid AV timing")
    width, height, pitch, raw = frames_seen[0]
    pixels = memoryview(raw).cast("H")
    rgb = bytearray()
    for y in range(height):
        offset = y * pitch // 2
        for p in pixels[offset : offset + width]:
            rgb.extend((p >> 11, (p >> 6) & 31, p & 31))
    return {
        "version": info.version.decode(),
        "fps": av.fps,
        "rate": av.rate,
        "samples": samples,
        "rms": math.sqrt(squares / (2 * samples)) / 32768 if samples else 0,
        "peak": peak / 32768,
        "ns_per_frame": elapsed / frames,
        "rgb5": hashlib.sha256(rgb).hexdigest(),
    }


class MemoryCounters(C.Structure):
    _fields_ = [
        ("size", C.c_uint),
        ("faults", C.c_uint),
        ("peak_working_set", C.c_size_t),
        ("rest", C.c_size_t * 7),
    ]


def child(command):
    with subprocess.Popen(command, stdout=subprocess.PIPE) as proc:
        kernel = C.WinDLL("kernel32", use_last_error=True)
        kernel.OpenProcess.restype = C.c_void_p
        handle = kernel.OpenProcess(
            0x0410, False, proc.pid
        )  # QUERY_INFORMATION | VM_READ
        if not handle:
            raise C.WinError(C.get_last_error())
        try:
            output, _ = proc.communicate(timeout=120)
        except subprocess.TimeoutExpired:
            proc.kill()
            kernel.CloseHandle(C.c_void_p(handle))
            raise
        if proc.returncode:
            kernel.CloseHandle(C.c_void_p(handle))
            raise subprocess.CalledProcessError(proc.returncode, command, output)
        # The retained Windows process handle keeps peak counters available after exit.
        counters = MemoryCounters()
        try:
            if not C.windll.psapi.GetProcessMemoryInfo(
                C.c_void_p(handle), C.byref(counters), C.sizeof(counters)
            ):
                raise C.WinError()
        finally:
            kernel.CloseHandle(C.c_void_p(handle))
        return dict(
            json.loads(output), peak_working_set_bytes=counters.peak_working_set
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--core", type=Path, default=libretro_default())
    parser.add_argument("--cinema", type=Path, default=ROOT / ".zig-cache/mgba/cinema")
    parser.add_argument("--miyu", type=Path, default=MEASURE)
    parser.add_argument("--warmup", type=int, default=60)
    parser.add_argument("--frames", type=int, default=300)
    parser.add_argument("--mgba-only", action="store_true")
    parser.add_argument("--worker", choices=WORKLOADS, help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.frames <= 0 or args.warmup < 0:
        parser.error("frames must be positive and warmup nonnegative")
    if sys.platform != "win32":
        parser.error("peak working set requires Windows")

    report = {
        "warmup": args.warmup,
        "frames": args.frames,
        "bios": False,
        "input": False,
        "note": "mGBA includes ctypes callbacks in timing and Python in peak working set.",
        "cases": {},
    }
    if not args.worker:
        report["mgba_sha256"] = hashlib.sha256(args.core.read_bytes()).hexdigest()
        if not args.mgba_only:
            report["miyu_sha256"] = hashlib.sha256(args.miyu.read_bytes()).hexdigest()
    for name, (relative, mode, model) in WORKLOADS.items():
        rom = (args.cinema / relative).resolve()
        # The trigger test emits its audible burst during startup.
        warmup = 0 if name == "dmg_sound" else args.warmup
        if args.worker:
            if args.worker == name:
                print(json.dumps(measure(args.core, rom, model, warmup, args.frames)))
                return
            continue
        mgba = child([sys.executable, "-B", __file__, *sys.argv[1:], "--worker", name])
        case = {
            "mode": mode,
            "rom": relative,
            "warmup": warmup,
            "mgba": mgba,
            "sha256": hashlib.sha256(rom.read_bytes()).hexdigest(),
        }
        report["cases"][name] = case
        mgba["audio_seconds"] = mgba["samples"] / mgba["rate"]
        if not args.mgba_only:
            miyu = child(
                [args.miyu.resolve(), mode, rom, str(warmup), str(args.frames)]
            )
            miyu["audio_seconds"] = miyu["samples"] / miyu["rate"]
            case.update(
                miyu=miyu,
                rgb5_equal=mgba["rgb5"] == miyu["rgb5"],
                miyu_over_mgba_time=miyu["ns_per_frame"] / mgba["ns_per_frame"],
            )
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
