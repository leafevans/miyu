# Roadmap

[Miyu](../README.md) · [Verification and formats](verification.md) · [Architecture](architecture.md)

**Focus:** C ABI phase 1 and phase 2 are complete; the libretro frontend adapter is complete after headless CI and RetroArch 1.22.2 (Windows, GBA content) validation. Next is a focused GBA hardware-test accuracy pass over the local external ROM corpus, followed by the desktop app (M4). Core accuracy is otherwise in maintenance and the GBA suite is diagnostic, not a full-pass target. **Baseline also lacks / not compared** marks items that are not capability gaps.

## Milestones

| # | Milestone | Scope | State |
| --- | --- | --- | --- |
| M0 | Foundations | Core, saves/RTC, debugger, CLI, audio, tooling | Done |
| M1 | Accuracy polish | Save/GPIO/open-bus/DMA/PSG/SOUNDBIAS/snapshots (format v1); HALTCNT/POSTFLG, EXWAITCNT, MBC1/2/5 RAM-enable; hooks/cheats; bit-level GB serial/link and deeper GB timing | In progress (GBA hardware-test pass next) |
| M2 | C ABI | Versioned embedding ABI: handles, frames, audio, saves/RTC, snapshots, callbacks | Done |
| M3 | Frontend adapter | Standard frontend core over the C ABI; headless/manual validation | Done (headless CI + RetroArch 1.22.2 Windows, GBA content) |
| M4 | Desktop app | Native app on the C ABI; not compared | Planned |
| M5 | Developer workflow | Logger/CLI flags done; interactive CLI debugger, richer conditions | In progress |
| M6 | Ecosystem | Lua, cheats/search, formats, Python bindings, GameCube JoyBus | Backlog |

## M1 — accuracy queue (current work)

**Done:** core accuracy work for save/GPIO/open-bus/DMA/PSG/SOUNDBIAS/e-Reader/RTC; **HALTCNT/POSTFLG, EXWAITCNT, MBC1/2/5 RAM-enable**; bit-level GB serial, mid-transfer SB/SC semantics and deterministic two-instance clock ownership; revision models; SGB capture; two-voice/wavetable S-APU PCM; native PC-hit hooks, CLI GBA patches and CLI cheat fixtures; **GBA Thumb-prefetch/DMA overlap bound** (`d69e654`).

### GBA external hardware-test pass (next; local corpus, not committed)

Local corpus in ignored `.cache/gba-tests/` (official BIOS, 600 frames, four emulators): mode-4 text collections `jsmolka` (13), `alyosha` (136), `png183` (60); hardware probes `nba-hw` (25), `hades` (10); AGBEEG Aging `v0.0.2` (1); GBA RTC `r2` (2). `mgba-suite` r94 stays the separate scored baseline. Exact versions, harnesses, per-ROM JSON and screenshots are in the local report `.cache/gba-tests/REPORT.md` and `.cache/gba-tests/result-*.json`.

**Measured baseline:** mode-4 OCR-decodable, non-save tests, `All tests passed` count: Alyosha Miyu 35/116 vs references 113/56/23; png183 Miyu 10/45 vs 42/18/5; jsmlka Miyu 5 vs 4/4/4 on six decodable cases. Other highlights: `nba-hw/dma/start-delay` Miyu 18 (expected 20) while two references pass; `dma/latch` BUS LATCH Miyu `0x0` (expected `0x46c046c0`); `haltcnt` Miyu 1/6; `irq-delay` Miyu 0/3; AGBEEG Miyu and the libretro reference both fail, the other two pass; GBA RTC Miyu fails 7/17 state-machine cases, both configured references pass.

**Priorities (reference the cached implementations under `.zig-cache`; implement independently, do not copy code):**
1. Unambiguous Miyu-only failures first: `nes/nes.gba` test 001 (VRAM execution/pipeline; all three references pass), `prefetcher_branch_thumb_arm_3.gba` test 078 (all three pass), `ppu/start_up.gba` test 067 (two references pass, one fails later); inspect ARM tests that end blank/partial (`arm/arm`, `arm/data_swap`, `arm/halfword_transfer`, `arm/multiply`, `arm/Coprocessor_14`, `arm_branches/*`, `thumb/blx`) without treating undefined-encoding tests as hard gates.
2. Prefetch / DMA / IRQ / internal-cycle timing family: prefetcher group 18/18 reference pass vs Miyu 4/18; Interactions 16 vs 1; IRQ 14 vs 4; DMA 9 vs 3. Include `nba-hw/dma/start-delay`, `dma/latch`, `dma/burst-into-tears`, `haltcnt`, `irq-delay`, `archive/ppu/basic-timing`; Hades `dma-latch`, `dma-start-delay`, `timer-basic`; Alyosha `DMA_pause_timing*`, `Internal_Cycle_DMA_IRQ*`, `prefetcher_*`, `irq/halt_pc*`. Reference the hardware-focused cached emulators first; the libretro reference fails many of these too.
3. PPU HBlank/DMA per-pixel fetch timing: `nba-hw/archive/ppu/mode2|mode3|mode4`, `ppu/bgx`, `ppu/greenswap`, `ppu/bgpd`, `ppu/dispcnt-latch`, `ppu/sprite-hmosaic`; Miyu often matches the libretro reference while the other two agree. These remain stable at 1200/2400 frames, so they are not capture-time artifacts.
4. GBA RTC GPIO state machine: seven failing cases on both RTC ROMs — `CS Low Abort Cmd`, `SIO Old Data Used`, `SIO Not SCK Edge`, `Low CS = High SCK`, `Status Part Write`, `Stat Read Corrupt`, `Invalid Cmd Magic`.
5. AGBEEG Aging `v0.0.2`: Miyu fails cartridge/CPU/DMA with different codes from the libretro reference; investigate after RTC/cartridge-device quirks.
6. Harness follow-ups before trusting marginal deltas: the `nba_bench` path is SRAM-only and has no RTC; save tests need mapper/save-kind validation; cheat tests were not injected and `unsafe`/undefined-encoding tests are not targets; do not tune to failures the libretro reference itself exhibits (e.g. `thumb/thumb.gba`, `dma/force-nseq-access`, `timer/reload` are already Miyu passes where that reference fails).

**Remaining:**
1. Full SPC700/DSP-level S-APU execution — current PCM is an envelope + wavetable synth. **Baseline also lacks an SGB sound CPU (not compared).**
2. Optional hook-active performance work beyond the local-dispatch micro-optimisation. **Engineering item, not compared.**
3. Optional surface work: hook lists beyond eight ranges (**Miyu limit, not compared**); archives (**real gap: zip**); frontends (**not compared**). Logger/CLI flags are implemented.

**GBA suites:** `mgba-suite` is diagnostic only; remaining scored failures are known timer count-up and DMA/HBlank edges. The external corpus above is the active queue and has no CI pass gate until its reference-validated baseline is improved.

## Frontends and embedding (M2–M4)

Embedding is Zig + C ABI v1 complete (handles, ROM/BIOS, frames, input, PCM, errors, saves, snapshots, RTC, e-Reader/device inputs, log callbacks) plus a libretro core adapter validated by the headless CI frontend and in RetroArch 1.22.2 on Windows with GBA content; the desktop app, Python binding, event callback and AV stream are still pending. Except the desktop app (not compared), these are real gaps where the baseline has equivalents.

- **M2 — C ABI:** phase 1 is implemented: `include/miyu.h`, `src/c_api.zig`, shared `miyu` + static `miyu_static` libraries/header install, opaque handles for lifecycle, ROM/model/mapper, reset, `runFrame`, frames (BGR555 borrowed + RGB24), PCM, keys, status/error strings and ABI/version queries; ownership/threading/ABI rules documented in the header. Acceptance is met by `tests/c_abi_smoke.c` (built/run in `zig build test`) and `tools/test_c_abi.py` (`ctypes` against the shared library, CI). Phase 2 persistence/clock group is implemented: BIOS boot (`miyu_boot_rom`), save kinds/battery/full save images, MIYU v1 snapshots (snapshot format version independent of the ABI) and GBA/MBC3 RTC controls including host-clock callbacks. e-Reader queue and host device inputs are implemented (`miyu_queue_ereader_card`/`miyu_queue_ereader_png`, tilt/gyro/solar/rumble/SGB-border/DMG-palette), and logging callbacks (`miyu_set_log_callback`/`miyu_set_log_level`, Logger-compatible levels/categories) complete phase 2. M2 is complete; after the GBA accuracy pass above, M4 is next.
- **M3 — frontend adapter:** complete. The libretro core (`src/frontend/libretro.zig`) implements init/deinit/load/run/reset, AV and environment callbacks, pad mapping, rumble, battery/RTC memory, `MIYU` v1 serialize snapshots, auto models (GB header rules + GBA path/logo), BGR555 → XRGB8888/RGB565, variable geometry (`160x144`/`256x224`/`240x160`, max `256x224`), 48 kHz stereo audio and core options (model, GBA save kind, RTC host clock/UTC offset, pixel format, SGB border). `zig build test-libretro` covers helpers and `tools/test_libretro.py` validates the installed core with a headless ABI-compatible frontend in CI. **Mature-host validation (RetroArch 1.22.2 on Windows, GBA content):** the `.info` metadata exposes `.gba` files in the file browser; a 32 MiB localized ROM hack loads, renders its title/menu/naming screens, accepts input and updates its RTC save. The real-ROM display failure was traced to a core Thumb-prefetch/DMA overlap bug rather than the adapter; after the fix, CLI and headless-libretro frames match. GB/GBC content and other mature hosts were not separately exercised in RetroArch; they remain covered by the headless frontend. [frontend.md](frontend.md) documents the supported subset and limits.
- **M4 — desktop app:** native UI on the C ABI owning video/audio/pacing/input/menus/states/rewind; not compared. Follows the GBA accuracy pass.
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
