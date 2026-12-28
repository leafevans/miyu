# Tools

[Miyu](../README.md) · [Architecture](../docs/architecture.md) · [Verification and formats](../docs/verification.md)

Python scripts for battery-format checks, CLI cheat checks, optional MP4/WebM checks, ROM-suite runs, deterministic replay, stability and image regression. Nothing here is needed to build or use the emulator. CI runs the syntax, formatting/lint and encoder-free tool checks listed in [docs/verification.md](../docs/verification.md) and [CONTRIBUTING.md](../CONTRIBUTING.md).

## Prerequisites

- Python 3.11 or newer; `compatibility.py` uses `hashlib.file_digest`. Only `cinema.py` needs an optional PNG image-decoding package for baseline frames.
- A ReleaseFast build: `zig build -Doptimize=ReleaseFast` installs `zig-out/bin/miyu`, the default executable used by the scripts.
- Local test ROMs and PNG baselines for external-ROM tools; they are not bundled. The external-ROM scripts (`cinema.py`, `suite.py`, `stability.py`, `compatibility.py`) take a ROM or fixture root as an argument; the `test_*.py` scripts use synthetic fixtures. `path/to/cinema` is only a placeholder.
- `test_mp4.py`/`test_webm.py` and `--mp4`/`--webm` need an ffmpeg-compatible external encoder (`MIYU_ENCODER` or PATH); the scripts skip when none is available. WAV/AVI need no external tool.
- `suite.py` and `stability.py` build their runners via `zig build suite` / `zig build stability`; the runner sources live in `src/cli/`.

Run scripts from the repository root as `python tools/<script>.py`. Paths in `tools/common.py` resolve from the root, and scripts import `common` from their own directory. `python -m compileall -q tools` is the CI syntax check.

## Script index

| Script | Purpose | Notes / example |
| --- | --- | --- |
| `format_c.py` | Check or apply `clang-format` to tracked C/C++/header files (`vendor/` and build output excluded); `--check` prints a unified diff and fails when unformatted; optional explicit files. | Finds `clang-format` on `PATH` or uses `CLANG_FORMAT`; project style rules and the CI pin are in [CONTRIBUTING.md](../CONTRIBUTING.md). |
| `common.py` | Shared `ROOT`, `BIN`, `MIYU`, `executable(name)` paths, `encoder_command(value)`, synthetic ROM helpers (`gba_red_rom`, `gb_loop_rom`), `parse_ppm(data)`, `find_zig_out(names, label)` and `workspace_tempdir(prefix)`; not runnable. | `workspace_tempdir` keeps synthetic fixtures under `.cache/` and cleans them up, avoiding restricted OS temp dirs. |
| `benchmark.py` | Paired CPU-time benchmark of one or two installed C ABI libraries on a ROM: warmup, alternating order, per-run `ms cpu/frame` and median B/A ratio. | Built shared `miyu` (`zig build`); `--a PATH`, optional `--b PATH`, `--rom PATH`, `--frames`/`--warmup`/`--repeats`, `--model`/`--save-kind`; standard library only; manual only, not in CI (host-noise sensitive; use paired runs and record anchors in `docs/verification.md`). `zig build bench` is the separate synthetic CI benchmark. |
| `perf_compare.py` | Paired libretro CPU-time comparison of two cores on one ROM (default A: installed Miyu libretro core), using the `test_libretro.py` ABI shims with callbacks that copy no pixels or samples during timing; `--verify` compares frame/audio digests instead of timing. `--metric time` (default) uses `time.process_time()` (Windows quantisation ~15.625 ms per reading; use `--frames` large enough or prefer `cycles`); `--metric cycles` uses `QueryProcessCycleTime` on Windows (high resolution, falls back to `time` with a warning elsewhere); `--metric wall` uses `perf_counter`. Paired timing interleaves `--chunk` frames per core inside each round (default 30; `time` uses whole-round sessions), `--priority` defaults to `high`, and `--json PATH` writes raw samples/statistics/paired ratios. Same-path A/A uses sequential sessions because libretro globals are singletons. | Built libretro core (`zig build`); `--a`/`--b` core paths, `--rom`, `--frames`/`--warmup`/`--repeats`, `--cpu` pin, `--priority`, `--chunk`, `--model` (default `gba`), `--option KEY=VALUE`, `--metric`, `--json`; the reference core and ROMs are local, not bundled or CI-run. Example: `python tools/perf_compare.py --a reference.dll --b zig-out/bin/miyu_libretro.dll --rom game.gba --cpu 14 --metric cycles --json .cache/perf/game.json`. |
| `perf_suite.py` | Runs the fixed GBA/GB workload manifest through `perf_compare.py --metric cycles`, alternates core order inside each round, and reports each workload's paired B/A median/min/max from the rounds, cross-workload spread, optional A/A calibration (private candidate DLL copy), and JSON; supports `--baseline-json`, `--max-ratio` and `--max-spread` gates. | Built libretro core; `--a` reference core, `--b` candidate core (default `zig-out/bin/miyu_libretro.dll`), `--group {gba,gb,all}`, `--only NAME`, `--repeats`/`--warmup`/`--frames`, `--cpu` pin, `--metric`, `--aa`, `--json`; requires the local ROM manifest paths under `.cache/` / `.zig-cache/`; manual only, not CI-run. Example: `python tools/perf_suite.py --a .zig-cache/reference/mgba_libretro.dll --cpu 14 --aa`. |
| `test_save.py` | Raw battery saves across one-frame CLI runs: GB/GBC MBC1 SRAM, GBA 32 KiB SRAM, import/persist, ambiguous 64 KiB and inferred-width cases. | Built `miyu`; `--miyu PATH`; synthetic, no ROMs. |
| `test_battery.py` | GBA Flash 64/128 KiB, EEPROM 512 B/8 KiB and GB MBC3 RTC battery protocols; restart, protection and invalid-size rejection. | Built `miyu`; `--miyu PATH`; synthetic. |
| `test_exchange.py` | Round-trips six GBA save kinds through SPS, GSV and the `.xps` alias (encoded as SPS); checks the raw save is untouched. | Built `miyu`; no arguments; synthetic. |
| `test_cli_cheats.py` | Process-level GBA cheat cases: a static `--cheats` ROM patch changes the backdrop; a native PC-hit code applies at the hooked PC only. | Built `miyu`; `--miyu PATH`; synthetic; workspace-local temp dir. |
| `test_c_abi.py` | Loads the installed shared `miyu` library with `ctypes` and exercises ABI/version, handle lifecycle, GB ROM load, frame size/RGB24-vs-BGR555, keys, sample rate, reset, last-error, failed-reload preservation, target battery/save images, snapshot round trip, BIOS boot, GBA RTC controls (MBC3 RTC coverage is in `test_battery.py`), e-Reader card/PNG queue, host device inputs and logging callbacks. | Built `miyu` + C ABI libraries (`zig build`); standard library only; finds `zig-out/**/miyu.dll`/`libmiyu.so`/`libmiyu.dylib` or `--library PATH`; CI. |
| `test_libretro.py` | Loads the installed libretro core with `ctypes` and a minimal headless fake frontend: lifecycle/system info/AV info, legacy core options, GB and GBA loading (path/logo auto model), XRGB8888 and RGB565 output, audio batch/sample callbacks, pad polling, SAVE_RAM/RTC memory (including the 0x108000-byte MBC6 image), MIYU v3 serialize/unserialize and damaged-state rejection (v1/v2 compatibility is covered by `src/snapshot.zig` unit tests), SGB geometry and error messages. | Built `miyu_libretro` (`zig build`); standard library only; finds `zig-out/**/miyu_libretro.*` or `--library PATH`; CI. |
| `test_cli_flags.py` | Process-level CLI flags: standalone `--version`; `--log-level`/`--debug` filtering and errors; `--frameskip` warmup via Lua `on_frame`/`frameCounter` deltas, debug log and invalid value; `MIYU_CONFIG_DIR`/`MIYU_HOME` `miyu.ini` auto-discovery with `[miyu]` defaults and CLI override precedence; `--state-out`/`--state-in` snapshot format v3 round trip and unsupported-version rejection, explicit-save-source vs ROM-sidecar exclusivity, and GBA `--input` AVI frame-count preservation. | Built `miyu`; `--miyu PATH`; synthetic; standard library only; CI. |
| `test_png.py` | Process-level PNG checks: `.png` CLI screenshots match PPM losslessly for GBA/GB; e-Reader `--card-out` raw→PNG→scan round trip plus `--card-scale`/`--card-margin`; Lua `image` constructors, pixel edits, copy/crop, raw/PNG round trips, `savePng`, `emu:screenshot()` and error paths; verifies PNGs with stdlib zlib. | Built `miyu`; `--miyu PATH`; synthetic; standard library only; CI. |
| `test_mp4.py` | Process-level optional MP4 check: H.264 video, AAC stereo audio at 48 kHz, tuning flags, red-frame round trip, GB/GBC/SGB frame sizes, missing-encoder error and temp cleanup. | Built `miyu`; an ffmpeg-compatible encoder (`--encoder PATH`, `MIYU_ENCODER`, or PATH); skips when absent; not part of CI. |
| `test_webm.py` | Process-level optional WebM check: VP9 video, Opus stereo audio at 48 kHz, tuning flags, red-frame round trip, missing-encoder error and temp cleanup. | Built `miyu`; an ffmpeg-compatible encoder (`--encoder PATH`, `MIYU_ENCODER`, or PATH); skips when absent; not part of CI. |
| `cinema.py` | Compares GBA cases against `baseline_*.png` frames and `config.ini` metadata, one CLI frame at a time. | Optional PNG decoder; ROMs + baselines; `--miyu`, `--bgr555`; example: `python tools/cinema.py path/to/cinema/gba --bgr555`. |
| `suite.py` | Runs `.gb`/`.gbc`/`.gba` ROMs through the suite runner and reports `pass`/`fail`/`timeout`/`unsupported` as JSON. | Standard library; external ROMs. Flags: paths, `--suite`, `--model gb\|gbc\|gbc_auto\|sgb\|gba`, `--frames`, `--timeout`, `--runner`, `--output`. |
| `stability.py` | Compares six 600-frame video/audio digests and the final snapshot for a continuous 3600-frame run versus two split runs. | Standard library; external ROMs under a cinema root. Example: `python tools/stability.py path/to/cinema`. |
| `compatibility.py` | Deterministic replay smoke test: continuous, checkpoint and resumed runs compared for changed pixels, replay pixels, state and digests. | Python 3.11+; built `miyu`; local ROMs. Flags: ROMs, `--cli`, `--model`, `--frames`, `--split`, `--timeout`. |

## Typical runs

After `zig build -Doptimize=ReleaseFast`:

```sh
python tools/test_save.py
python tools/test_battery.py
python tools/test_exchange.py
python tools/test_cli_cheats.py
python tools/test_png.py
python tools/test_cli_flags.py
python tools/test_c_abi.py
python tools/test_libretro.py
python tools/test_mp4.py  # optional: needs an external encoder
python tools/test_webm.py  # optional: needs an external encoder
python tools/cinema.py path/to/cinema/gba --bgr555
python tools/suite.py path/to/gb-suite/cpu_instrs --output report.json
python tools/stability.py path/to/cinema
python tools/compatibility.py --frames 600 game.gb game.gba > report.json
python tools/benchmark.py --a old.dll --b zig-out/bin/miyu.dll --rom path/to/game.gba
```

Test status and fixture notes live in [docs/verification.md](../docs/verification.md). The scripts use no network access and never modify ROMs; exchange/import tools write only to temporary directories.
