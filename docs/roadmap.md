# Roadmap

[Miyu](../README.md) · [Verification and formats](verification.md) · [Architecture](architecture.md)

**Focus:** C ABI phase 1 and phase 2 are complete; the libretro frontend adapter is complete after headless CI and RetroArch 1.22.2 (Windows, GBA content) validation. The desktop app (M4) is next. Core accuracy is in maintenance and the GBA suite is diagnostic, not a full-pass target. **Baseline also lacks / not compared** marks items that are not capability gaps.

## Milestones

| # | Milestone | Scope | State |
| --- | --- | --- | --- |
| M0 | Foundations | Core, saves/RTC, debugger, CLI, audio, tooling | Done |
| M1 | Accuracy polish | Save/GPIO/open-bus/DMA/PSG/SOUNDBIAS/snapshots (format v1); HALTCNT/POSTFLG, EXWAITCNT, MBC1/2/5 RAM-enable; hooks/cheats; bit-level GB serial/link and deeper GB timing | Maintenance |
| M2 | C ABI | Versioned embedding ABI: handles, frames, audio, saves/RTC, snapshots, callbacks | Done |
| M3 | Frontend adapter | Standard frontend core over the C ABI; headless/manual validation | Done (headless CI + RetroArch 1.22.2 Windows, GBA content) |
| M4 | Desktop app | Native app on the C ABI; not compared | Planned |
| M5 | Developer workflow | Logger/CLI flags done; interactive CLI debugger, richer conditions | In progress |
| M6 | Ecosystem | Lua, cheats/search, formats, Python bindings, GameCube JoyBus | Backlog |

## M1 — current work

**Done:** core accuracy work for save/GPIO/open-bus/DMA/PSG/SOUNDBIAS/e-Reader/RTC; **HALTCNT/POSTFLG, EXWAITCNT, MBC1/2/5 RAM-enable**; bit-level GB serial, mid-transfer SB/SC semantics and deterministic two-instance clock ownership; revision models; SGB capture; two-voice/wavetable S-APU PCM; native PC-hit hooks, CLI GBA patches and CLI cheat fixtures.

**Remaining:**
1. Full SPC700/DSP-level S-APU execution — current PCM is an envelope + wavetable synth. **Baseline also lacks an SGB sound CPU (not compared).**
2. Optional hook-active performance work beyond the local-dispatch micro-optimisation. **Engineering item, not compared.**
3. Optional surface work: hook lists beyond eight ranges (**Miyu limit, not compared**); archives (**real gap: zip**); frontends (**not compared**). Logger/CLI flags are implemented.

**GBA suite:** diagnostic only; remaining failures are known timer count-up and DMA/HBlank edges.

## Frontends and embedding (M2–M4)

Embedding is Zig + C ABI v1 complete (handles, ROM/BIOS, frames, input, PCM, errors, saves, snapshots, RTC, e-Reader/device inputs, log callbacks) plus a libretro core adapter validated by the headless CI frontend and in RetroArch 1.22.2 on Windows with GBA content; the desktop app, Python binding, event callback and AV stream are still pending. Except the desktop app (not compared), these are real gaps where the baseline has equivalents.

- **M2 — C ABI:** phase 1 is implemented: `include/miyu.h`, `src/c_api.zig`, shared `miyu` + static `miyu_static` libraries/header install, opaque handles for lifecycle, ROM/model/mapper, reset, `runFrame`, frames (BGR555 borrowed + RGB24), PCM, keys, status/error strings and ABI/version queries; ownership/threading/ABI rules documented in the header. Acceptance is met by `tests/c_abi_smoke.c` (built/run in `zig build test`) and `tools/test_c_abi.py` (`ctypes` against the shared library, CI). Phase 2 persistence/clock group is implemented: BIOS boot (`miyu_boot_rom`), save kinds/battery/full save images, MIYU v1 snapshots (snapshot format version independent of the ABI) and GBA/MBC3 RTC controls including host-clock callbacks. e-Reader queue and host device inputs are implemented (`miyu_queue_ereader_card`/`miyu_queue_ereader_png`, tilt/gyro/solar/rumble/SGB-border/DMG-palette), and logging callbacks (`miyu_set_log_callback`/`miyu_set_log_level`, Logger-compatible levels/categories) complete phase 2. M2 is complete; M4 is next.
- **M3 — frontend adapter:** complete. The libretro core (`src/frontend/libretro.zig`) implements init/deinit/load/run/reset, AV and environment callbacks, pad mapping, rumble, battery/RTC memory, `MIYU` v1 serialize snapshots, auto models (GB header rules + GBA path/logo), BGR555 → XRGB8888/RGB565, variable geometry (`160x144`/`256x224`/`240x160`, max `256x224`), 48 kHz stereo audio and core options (model, GBA save kind, RTC host clock/UTC offset, pixel format, SGB border). `zig build test-libretro` covers helpers and `tools/test_libretro.py` validates the installed core with a headless ABI-compatible frontend in CI. **Mature-host validation (RetroArch 1.22.2 on Windows, GBA content):** the `.info` metadata exposes `.gba` files in the file browser; a 32 MiB localized ROM hack loads, renders its title/menu/naming screens, accepts input and updates its RTC save. The real-ROM display failure was traced to a core Thumb-prefetch/DMA overlap bug rather than the adapter; after the fix, CLI and headless-libretro frames match. GB/GBC content and other mature hosts were not separately exercised in RetroArch; they remain covered by the headless frontend. [frontend.md](frontend.md) documents the supported subset and limits.
- **M4 — desktop app (next):** native UI on the C ABI owning video/audio/pacing/input/menus/states/rewind; not compared.
- **Python bindings / host backlog (real gaps):** thin `ctypes` layer after M2; event callbacks/AV stream; public memory-block, register-metadata, layer and audio-channel enumeration; asynchronous stepping.

## Other queues

- **Debugger (M5):** interactive CLI debugger (**real gap**), access-log export, more condition operators/GDB-side conditions, targeted DMA/PPU watchpoints, optional desktop panels. Reverse execution and DWARF/CFI are baseline-absent.
- **Lua (M6):** file/slot state, `C.WATCHPOINT_TYPE`, `script.dir`/`script.path`, `load` name, lifecycle events; typed model/LuaJIT, `socket`/`input`/`canvas`, debugger objects; memory metadata; extdata-preserving state buffers (**real gaps**); JSON-ish storage limits are not compared. `image` userdata, `emu:screenshot()`, and final-frame PNG output are implemented.
- **Cheats/search (M6):** runtime-only conditional ROM patches via the hook path (**real gap**); strings/guess/alignment/block search plus CLI/Lua.
- **Config/logging:** `Logger` (categories, levels, callbacks), CLI `--log-level`, `--debug`, `--frameskip`, `--version`, `Paths` portable/user directories (`MIYU_HOME`, `MIYU_*_DIR`), auto-discovered `miyu.ini` and `[miyu]` `log_level`/`frameskip` are implemented; remaining: broader INI key coverage beyond the currently documented keys.
- **Formats/tooling (M6):** optional MP4 (H.264/AAC) and WebM (VP9/Opus) capture with audio is implemented through an external encoder (WAV/AVI remain dependency-free); the `Png` codec (RGBA8 decode, RGB/RGBA encode), rectified e-Reader PNG card scanning (`--card`, `queueEreaderPng`), e-Reader PNG card packaging (`EReaderScan.encodePng`, `--card-out`/`--card-scale`/`--card-margin`), final-frame CLI PNG screenshots (`.png` positional output) and the Lua image API (`image` userdata, `emu:screenshot()`) are implemented; remaining: optional native video/replay log, archives (zip is a real gap), GBX writer, PNG state output, CI reports and more fixtures, headless frontend smoke harness.
- **Link (M6):** GameCube JoyBus TCP transport (**real gap**); configurable ports; UART/JoyBus/printer hooks on `Core`. GB local link is bit-level on the serial clock edge with first-writer clock ownership; GBA link remains instruction-interleaved.

## Gates and boundaries

Keep `test-core`; full Debug/ReleaseFast runs (totals from the latest run); `zig build regress` (both GB image-regression digests); the GBA suite baseline; GBA cinema regression; GB timing/audio/CGB sets at recorded baselines; 3600-frame stability; `zig fmt --check`; link/name checks; CI on macOS, Ubuntu and Windows; differential probes. `tools/test_cli_cheats.py` covers CLI patching/hooks.

**Boundaries:** mid-line raster and wireless/RFU are not modelled (baseline likewise); foreign savestates/PNG state/extdata/`.mvl`/frontend config, XPS, archives and full typed Lua models are out of scope; one RTC layout.
