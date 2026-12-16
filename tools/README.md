# Tools

[Miyu](../README.md) · [Verification and formats](../docs/verification.md) · [Performance anchors](../docs/performance.md)

Python scripts for battery-format checks, ROM-suite runs, deterministic-replay smoke tests and image regression runs. Nothing here is needed to build or use the emulator. CI runs the syntax check and the save, battery and exchange checks.

These tools exercise Miyu itself. The former reference-emulator comparison and benchmark scripts were removed in the Phase 1 cleanup; their history remains in the changelog.

## Prerequisites

- Python 3.11 or newer (`tools/compatibility.py` uses `hashlib.file_digest`). Only `cinema.py` needs a third-party package: Pillow (`pip install Pillow`).
- A ReleaseFast build: `zig build -Doptimize=ReleaseFast` installs `zig-out/bin/miyu`, the default executable used by the scripts.
- Local test ROMs and PNG baselines for the external-ROM tools. They are not bundled; scripts take a ROM or fixture root as a positional argument. Examples use `path/to/cinema` as a placeholder; pass any local directory with the expected fixtures.
- `suite.py` and `stability.py` build their runners themselves via `zig build suite` / `zig build stability`; the runner source lives in `src/cli/suite.zig`.

Paths in `tools/common.py` are resolved from the repository root, and scripts import `common` from their own directory, so run them as `python tools/<script>.py` from the root. `python -m compileall -q tools` is the CI syntax check.

## Script index

| Script | Purpose | Dependencies / notes | Example |
| --- | --- | --- | --- |
| `common.py` | Shared paths and executable names for the other scripts: `ROOT`, `BIN`, `MIYU` (`zig-out/bin/miyu`) and `executable(name)`. Not a runnable script and has no flags. | Standard library only. Imported by the battery/save/exchange, cinema and compatibility scripts; `suite.py` and `stability.py` resolve their own paths. | `from common import MIYU` |
| `test_save.py` | Checks raw battery saves across independent one-frame CLI runs: GB/GBC MBC1 8 KiB SRAM and GBA 32 KiB SRAM counter increments, external raw image import and a persisted non-default last byte. Also covers an ambiguous 64 KiB unmarked image that resolves to SRAM64 on its first store and an inferred 512-byte EEPROM image widened by a later 14-bit DMA probe (both must survive the exit write). | Built `miyu`; `--miyu PATH` overrides the executable. No ROMs needed (synthetic fixtures; imports `test_battery.py` for the EEPROM fixture). | `python tools/test_save.py` |
| `test_battery.py` | Exercises GBA Flash (64 and 128 KiB), EEPROM (512 B and 8 KiB) and GB MBC3 RTC battery protocols across independent one-frame CLI processes, including restart, save protection and invalid-size rejection. The MBC3 check expects the standard 48-byte RTC trailer after the 8 KiB battery image. | Built `miyu`; `--miyu PATH` overrides. Synthetic fixtures; no ROMs needed. | `python tools/test_battery.py` |
| `test_exchange.py` | Round-trips battery containers for six GBA save kinds through separate CLI processes: SPS, GSV and the CLI's `.xps` filename alias (encoded as SPS); checks the raw save is untouched. | Built `miyu`; no arguments. Synthetic fixture. Note: there is no XPS container codec; see [verification](../docs/verification.md). | `python tools/test_exchange.py` |
| `cinema.py` | Compares GBA test ROM cases against their `baseline_*.png` frames and `config.ini` skip/frames/input metadata, driving the Miyu CLI one frame at a time. Prints `PASS`/`FAIL` per ROM and a total; exits nonzero on any failure. | Pillow; built `miyu`; ROMs and PNG baselines. Flags: positional root (`*.gba` file or directory), `--miyu PATH`, `--bgr555` (compare 5 bits per channel instead of RGB24). | `python tools/cinema.py path/to/cinema/gba --bgr555` |
| `suite.py` | Discovers `.gb`/`.gbc`/`.gba` ROMs recursively and runs each through the suite runner, classifying `pass`, `fail`, `timeout` or `unsupported`; prints a JSON report and exits 0 only when every ROM passed. `.gba` ROMs select the GBA suite mode automatically; GB ROMs are routed to Blargg, Mooneye or the manual/unsupported set from their path and header. | Python standard library; builds the suite runner itself with `zig build suite -Doptimize=ReleaseFast -- --path` (or pass `--runner PATH`). External ROMs required. Flags: positional paths, `--suite` (mode names in `--help`), `--model gb|gbc|gbc_auto|sgb|gba`, `--frames` (default 3600), `--timeout` (seconds, default 30), `--runner PATH`, `--output FILE`. Pass ROM paths explicitly; fixtures are not bundled and no default path is assumed. | `python tools/suite.py path/to/cinema/gb/blargg/cpu_instrs --output report.json` · `python tools/suite.py --suite mooneye --model gb path/to/mooneye` · `python tools/suite.py --model sgb path/to/sgb-roms` |
| `stability.py` | Compares six 600-frame video/audio digest lines and the final snapshot across a continuous 3600-frame run versus two split 1800-frame runs for GB, GBC and GBA fixtures; fails on any divergence. | Python standard library; builds the stability runner with `zig build stability -Doptimize=ReleaseFast -- --path`. External ROMs under the required positional cinema root. | `python tools/stability.py path/to/cinema` |
| `compatibility.py` | Smoke-tests local ROMs for deterministic replay only (not correctness or playability): runs a continuous run, a checkpoint run and a resumed run, then reports changed pixels, differing replay pixels, final-state equality and SHA-256 digests as JSON; exits nonzero on any mismatch/timeout/error. | Python 3.11+ for `hashlib.file_digest`; built `miyu`; local ROMs. Flags: positional ROMs, `--cli PATH`, `--model gb|gbc|sgb|gba`, `--frames` (default 600), `--split` (default half), `--timeout` (seconds per run, default 180). | `python tools/compatibility.py --frames 600 game.gb game.gba > report.json` |

## Typical runs

After `zig build -Doptimize=ReleaseFast`:

```sh
python tools/test_save.py
python tools/test_battery.py
python tools/test_exchange.py
python tools/compatibility.py --frames 600 game.gb game.gba > report.json
python tools/suite.py path/to/cinema/gb/blargg/cpu_instrs --output report.json
python tools/stability.py path/to/cinema
python tools/cinema.py path/to/cinema/gba --bgr555
```

Expected results for the current tree are recorded in [docs/verification.md](../docs/verification.md). The scripts use no network access and never modify ROMs; exchange/import tools write only to temporary directories.
