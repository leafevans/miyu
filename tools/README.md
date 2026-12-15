# Tools

[Miyu](../README.md) · [Verification and formats](../docs/verification.md) · [Performance anchors](../docs/performance.md)

Python scripts for battery-format checks, ROM-suite runs, deterministic-replay smoke tests and optional mGBA reference comparisons. Nothing here is needed to build or use the emulator; CI runs the syntax check and the first three scripts below.

## Prerequisites

- Python 3.11 or newer (`tools/compatibility.py` uses `hashlib.file_digest`). No third-party packages are needed except Pillow for image comparisons.
- A ReleaseFast build: `zig build -Doptimize=ReleaseFast` installs `zig-out/bin/miyu`, the default executable used by the scripts. Tools that compare images also read the Cinema PNG baselines and ROMs under `.zig-cache/mgba/cinema`; those assets are not bundled.
- Pillow only for `cinema.py`, `mgba_compare.py` and `compare_cores.py` (`pip install Pillow`).
- An optional, separately downloaded mGBA libretro core for `mgba_compare.py`, `r94.py` and `compare_cores.py`. Pass `--core` or place `mgba_libretro.dll` (Windows), `.dylib` (macOS) or `.so` (Linux) in `.zig-cache/reference/`; `tools/common.py` uses that path by default. Nightly builds change, so record the core hash printed by the comparison tools.
- `compare_cores.py` uses Windows process APIs for peak working set and only runs on Windows x64. `measure` is not installed by `zig build`; get its path from `zig build measure -Doptimize=ReleaseFast -- --path` and pass it to `--miyu` (or copy it to `zig-out/bin/measure`, the script's default).

Paths in `tools/common.py` are resolved from the repository root, and scripts import `common` from their own directory, so run them as `python tools/<script>.py` from the root. `python -m compileall -q tools` is the CI syntax check.

## Script index

| Script | Purpose | Dependencies / notes | Example |
| --- | --- | --- | --- |
| `common.py` | Shared paths and constants for the other scripts: `ROOT`, `BIN`, `MIYU` (`zig-out/bin/miyu`), `MEASURE` (`zig-out/bin/measure`) and `libretro_default()` (`.zig-cache/reference/mgba_libretro.*`). Not a runnable script and has no flags. | Standard library only. Imported by the battery/save/exchange checks and the image/reference comparison tools; `suite.py` and `stability.py` resolve their own paths. | `from common import MIYU` |
| `test_save.py` | Checks raw battery saves across independent one-frame CLI runs: GB/GBC MBC1 8 KiB SRAM and GBA 32 KiB SRAM counter increments, plus import of an external raw image and a persisted non-default last byte. | Built `miyu`; `--miyu PATH` overrides the executable. No ROMs needed (synthetic fixtures). | `python tools/test_save.py` |
| `test_battery.py` | Exercises GBA Flash (64 and 128 KiB), EEPROM (512 B and 8 KiB) and GB MBC3 RTC battery protocols across independent one-frame CLI processes, including restart, save protection and invalid-size rejection. | Built `miyu`; `--miyu PATH` overrides. Synthetic fixtures; no ROMs needed. | `python tools/test_battery.py` |
| `test_exchange.py` | Round-trips third-party battery containers for six GBA save kinds through separate CLI processes: SPS, GSV and the CLI's `.xps` filename alias (encoded as SPS); checks the raw save is untouched. | Built `miyu`; no arguments. Synthetic fixture. Note: there is no XPS container codec; see [verification](../docs/verification.md#compatibility-limits). | `python tools/test_exchange.py` |
| `cinema.py` | Compares external mGBA Cinema GBA ROM tests against their `baseline_*.png` frames and `config.ini` skip/frames/input metadata, driving the Miyu CLI one frame at a time. Prints `PASS`/`FAIL` per ROM and a total; exits nonzero on any failure. | Pillow; built `miyu`; Cinema ROMs and PNG baselines. Flags: positional root (`*.gba` file or directory), `--miyu PATH`, `--bgr555` (compare 5 bits per channel instead of RGB24). | `python tools/cinema.py .zig-cache/mgba/cinema/gba --bgr555` |
| `mgba_compare.py` | Captures three fixed Cinema cases (GB `dmg-acid2`, GBC `cgb-acid2`, GBA `obj/2d-wrap`) from a live mGBA libretro core and compares them pixel-for-pixel with Miyu's PPM output. Writes `<stem>-mgba.ppm` / `<stem>-miyu.ppm` under `.zig-cache/reference`. | Pillow, ctypes, an mGBA libretro core (`--core`), built `miyu`, Cinema ROMs. Flags: `--core`, `--cinema`, `--miyu`. BIOS is off, no keys, RGB5 comparison. | `python tools/mgba_compare.py --core .zig-cache/reference/mgba_libretro.dll` |
| `r94.py` | Runs the scored Game Boy Advance Test Suite r94 menu through an mGBA libretro core using the libretro VRAM map, prints each group's score and the total, and stops at the Video tests entry. A reference scorer for the r94 totals reported next to Miyu's `suite.py`. | ctypes and an mGBA libretro core (`--core`); the r94 menu ROM path as positional argument. No Pillow. | `python tools/r94.py path/to/suite.gba --core .zig-cache/reference/mgba_libretro.dll` |
| `suite.py` | Discovers `.gb`/`.gbc`/`.gba` ROMs recursively and runs each through the suite runner, classifying `pass`, `fail`, `timeout` or `unsupported`; prints a JSON report and exits 0 only when every ROM passed. Blargg/Mooneye/mGBA suite modes, terminal-line parsing and per-ROM timeouts. | Python standard library; builds the suite runner itself with `zig build suite -Doptimize=ReleaseFast -- --path` (or pass `--runner PATH`). External ROMs required. Flags: positional paths (default `.zig-cache/mgba/cinema`), `--suite blargg|mooneye|mgba`, `--model gb|gbc|gbc_auto|sgb|gba`, `--frames` (default 3600), `--timeout` (seconds, default 30), `--runner PATH`, `--output FILE`. | `python tools/suite.py .zig-cache/mgba/cinema/gb/blargg/cpu_instrs --output report.json` · `python tools/suite.py --suite mooneye --model gb path/to/mooneye` · `python tools/suite.py --model sgb path/to/sgb-roms` |
| `stability.py` | Compares six 600-frame video/audio digest lines and the final snapshot across a continuous 3600-frame run versus two split 1800-frame runs for GB, GBC and GBA fixtures; fails on any divergence. | Python standard library; builds the stability runner with `zig build stability -Doptimize=ReleaseFast -- --path`. External ROMs under `.zig-cache/mgba/cinema` (or the positional cinema root). No flags other than the optional root. | `python tools/stability.py` · `python tools/stability.py path/to/cinema` |
| `compatibility.py` | Smoke-tests local ROMs for deterministic replay only (not correctness or playability): runs a continuous run, a checkpoint run and a resumed run, then reports changed pixels, differing replay pixels, final-state equality and SHA-256 digests as JSON; exits nonzero on any mismatch/timeout/error. | Python 3.11+ for `hashlib.file_digest`; built `miyu`; local ROMs. Flags: positional ROMs, `--cli PATH`, `--model gb|gbc|sgb|gba`, `--frames` (default 600), `--split` (default half), `--timeout` (seconds per run, default 180). | `python tools/compatibility.py --frames 600 game.gb game.gba > report.json` |
| `compare_cores.py` | Benchmarks the same Cinema workloads on Miyu and an mGBA libretro core: per-frame time, audio level/seconds, RGB555 digest, peak working set, Miyu/mGBA time ratio and RGB5 equality, printed as JSON. `--mgba-only` runs just the reference. | Windows x64 only (process memory API), Pillow, an mGBA libretro core and a ReleaseFast `measure` executable passed via `--miyu`. Flags: `--core`, `--cinema`, `--miyu`, `--warmup` (default 60), `--frames` (default 300), `--mgba-only`. mGBA timings include ctypes callbacks and Python in peak working set. | `python tools/compare_cores.py --core .zig-cache/reference/mgba_libretro.dll --miyu C:\path\to\measure.exe` |

## Typical runs

After `zig build -Doptimize=ReleaseFast`:

```sh
python tools/test_save.py
python tools/test_battery.py
python tools/test_exchange.py
python tools/compatibility.py --frames 600 game.gb game.gba > report.json
python tools/suite.py .zig-cache/mgba/cinema/gb/blargg/cpu_instrs --output report.json
python tools/stability.py
python tools/cinema.py .zig-cache/mgba/cinema/gba --bgr555
python tools/mgba_compare.py --core /path/to/mgba_libretro.dll
python tools/r94.py path/to/suite.gba --core /path/to/mgba_libretro.dll
```

Expected results for the current tree are recorded in [docs/verification.md](../docs/verification.md). The scripts use no network access and never modify ROMs; exchange/import tools write only to temporary directories.
