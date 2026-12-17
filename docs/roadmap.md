# Roadmap

[Miyu](../README.md) · [Verification and formats](verification.md) · [Architecture](architecture.md)

**Focus:** the GBA hardware-test accuracy pass over the local external ROM corpus is current work; the desktop app (M4) follows. The GBA suites are diagnostic, not a full-pass target. **Baseline also lacks / not compared** marks items that are not capability gaps.

## Milestones

| # | Milestone | Scope | State |
| --- | --- | --- | --- |
| M1 | Accuracy polish | GBA hardware-test pass; full SPC700/DSP S-APU; optional hook/surface work | In progress |
| M4 | Desktop app | Native app on the C ABI; not compared | Planned |
| M5 | Developer workflow | Interactive CLI debugger, richer conditions | In progress |
| M6 | Ecosystem | Lua, cheats/search, formats, Python bindings, GameCube JoyBus | Backlog |

## M1 — accuracy queue (current work)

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

### Other remaining work
1. Full SPC700/DSP-level S-APU execution — current PCM is an envelope + wavetable synth. **Baseline also lacks an SGB sound CPU (not compared).**
2. Optional hook-active performance work beyond the local-dispatch micro-optimisation. **Engineering item, not compared.**
3. Optional surface work: hook lists beyond eight ranges (**Miyu limit, not compared**); archives (**real gap: zip**); frontends (**not compared**).

**GBA suites:** `mgba-suite` is diagnostic only; remaining scored failures are known timer count-up and DMA/HBlank edges. The external corpus above is the active queue and has no CI pass gate until its reference-validated baseline is improved.

## M4 — desktop app

Native UI on the C ABI owning video/audio/pacing/input/menus/states/rewind; not compared. Follows the GBA accuracy pass.

## Python bindings / host backlog (real gaps)

Thin `ctypes` layer; event callbacks/AV stream; public memory-block, register-metadata, layer and audio-channel enumeration; asynchronous stepping.

## M5 — developer workflow (debugger)

Interactive CLI debugger (**real gap**), access-log export, more condition operators/GDB-side conditions, targeted DMA/PPU watchpoints, optional desktop panels. Reverse execution and DWARF/CFI are baseline-absent.

## M6 — ecosystem and other queues

- **Lua (M6):** file/slot state, `C.WATCHPOINT_TYPE`, `script.dir`/`script.path`, `load` name, lifecycle events; typed model/LuaJIT, `socket`/`input`/`canvas`, debugger objects; memory metadata; extdata-preserving state buffers (**real gaps**); JSON-ish storage limits are not compared.
- **Cheats/search (M6):** runtime-only conditional ROM patches via the hook path (**real gap**); strings/guess/alignment/block search plus CLI/Lua.
- **Config/logging:** broader INI key coverage beyond the currently documented keys.
- **Formats/tooling (M6):** optional native video/replay log, archives (zip is a real gap), GBX writer, PNG state output, CI reports and more fixtures, headless frontend smoke harness.
- **Link (M6):** GameCube JoyBus TCP transport (**real gap**); configurable ports; UART/JoyBus/printer hooks on `Core`; GBA link remains instruction-interleaved.

## Gates and boundaries

Keep `test-core`; full Debug/ReleaseFast runs (totals from the latest run); `zig build regress` (both GB image-regression digests); the GBA suite baseline; GBA cinema regression; GB timing/audio/CGB sets at recorded baselines; 3600-frame stability; `zig fmt --check`; link/name checks; CI on macOS, Ubuntu and Windows; differential probes. `tools/test_cli_cheats.py` covers CLI patching/hooks.

**Boundaries:** mid-line raster and wireless/RFU are not modelled (baseline likewise); foreign savestates/PNG state/extdata/`.mvl`/frontend config, XPS, archives and full typed Lua models are out of scope; one RTC layout.
