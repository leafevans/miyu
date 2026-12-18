# Roadmap

[Miyu](../README.md) · [Verification and formats](verification.md) · [Architecture](architecture.md) · [Performance roadmap](performance-roadmap.md)

**Focus:** Accuracy work is paused as of 2026-12-17 with the GBA and GB baselines below recorded. The next workstream is structural GBA performance (Thumb table-driven handler prototype and moving fetch/timing bookkeeping toward event boundaries) per the [performance roadmap](performance-roadmap.md); the GB test suite and GB performance follow, then the desktop app (M4). The external suites are diagnostic, not a full-pass target. **Baseline also lacks / not compared** marks items that are not capability gaps.

## Milestones

| # | Milestone | Scope | State |
| --- | --- | --- | --- |
| M1 | Accuracy polish | GBA/GB hardware-test passes; full SPC700/DSP S-APU; optional hook/surface work | Paused (2026-12-17) |
| M4 | Desktop app | Native app on the C ABI; not compared | Planned |
| M5 | Developer workflow | Interactive CLI debugger, richer conditions | In progress |
| M6 | Ecosystem | Lua, cheats/search, formats, Python bindings, GameCube JoyBus | Backlog |

## M1 — accuracy queue (paused 2026-12-17)

Accuracy work is paused here by request. The recorded baselines and remaining queues below are the handoff point for a future round; no further accuracy work is scheduled before M4.

### GBA external hardware-test pass (paused 2026-12-17; local corpus, not committed)

Local corpus in ignored `.cache/gba-tests/` (official BIOS, 600 frames, four emulators): mode-4 text collections `jsmolka` (13), `alyosha` (136), `png183` (60); hardware probes `nba-hw` (25), `hades` (10); AGBEEG Aging `v0.0.2` (1); GBA RTC `r2` (2). `mgba-suite` r94 stays the separate scored baseline. Exact versions, harnesses, per-ROM JSON and screenshots are in the local report `.cache/gba-tests/REPORT.md` and `.cache/gba-tests/result-*.json`.

**Measured baseline (before pass 1):** mode-4 OCR-decodable, non-save tests, `All tests passed` count: Alyosha Miyu 35/116 vs references 113/56/23; png183 Miyu 10/45 vs 42/18/5; jsmlka Miyu 5 vs 4/4/4 on six decodable cases. Other highlights: `nba-hw/dma/start-delay` Miyu 18 (expected 20) while two references pass; `dma/latch` BUS LATCH Miyu `0x0` (expected `0x46c046c0`); `haltcnt` Miyu 1/6; `irq-delay` Miyu 0/3; AGBEEG Miyu and the libretro reference both fail, the other two pass; GBA RTC Miyu fails 7/17 state-machine cases, both configured references pass.

**After pass 1 (2026-12-17):** same-runner OCR `All tests passed` totals: jsmolka 6→8, alyosha 38→45, png183 9→17 (the two extra png183 save cases were baseline harness errors; real code fixes there are six). Newly passing: `nes/nes.gba` 001 (all three repos, two-slot instruction pipeline), `arm/arm` (all three repos), png183 `arm/data_swap`/`halfword_transfer`/`multiply`, alyosha `arm/Coprocessor_14` and `thumb/blx`, `prefetcher_branch_thumb_arm_3` 078 (prefetch reuse across branches/refill), `ppu/start_up` 067 (idle VCOUNT wake phase), `DMA/DMA_ROM_Fixed` (ROM boundary non-sequential glitch), and both RTC ROMs 17/17 (GPIO edge/status state machine). AGBEEG CPU row now passes (000); Cartridge and DMA rows remain. PPU HBlank per-pixel capture improved `nba-hw`: mode3/mode4 differ from NBA by 291 pixels (previously 14561), greenswap 9222→477, bgpd row-luma diff ~10.5→0.9, bgx now matches GBAHawk's column; `mode2` remains wrong and sprite-hmosaic/dispcnt-latch are unchanged. All snapshot v1 wire layouts stayed unchanged (new transient state excluded from serialization).

**After pass 2 (2026-12-17):** same-runner OCR `All tests passed` totals: jsmolka 8/13, alyosha 45→**63/136**, png183 17→**26/60** (+27 ROMs, no passing OCR ROM lost). Newly passing: all eight alyosha/png183 `LDM/*` (LDM^/STM^ user-bank read glitch), seven alyosha `Serial/serial_time*`/start-bit ROMs (Serial now 9/9), alyosha `Bus/Unused_location_update_bus`, and `prefetcher_branch_thumb_2`/`_5` (prefetch group 5→7/18). ARM PSR semantics (System SPSR mirrors CPSR, MSR forces mode bit 0x10) moved `psr/psr.gba` failure from 001 to 227; the remaining check is interrupt-disable timing. `DMA/dma/latch` now matches NBA pixel-for-pixel; `dma/burst-into-tears` vs NBA 2062→791; PPU greenswap vs NBA 477→0 and mode3/4 291→264; vs the pre-pass-1 baseline bgpd 37680→12480, mode2 20361→12274. All new state is transient and snapshot v1 wire layout stayed unchanged. AGBEEG/RTC were not re-run in pass 2. Remaining: prefetch buffer full/boundary/DMA overlap (7/18), DMA HBlank pause phase (`DMA_pause_timing_end_1..4` 009, `ROM_to_IWRAM` 117; `start-delay` 18 vs 20), IRQ/HALT (`start_up_vbl_irq/_halt` 046, `IRQ_sub_2_slow` blank, Interactions ~1/16, `haltcnt`/`irq-delay`), PPU `mode2`/`sprite-hmosaic`/`dispcnt-latch`/`Sprite_Last_VRAM_Access` (141 vs 142), and undefined ARM branch quirks (`arm_branches/*` blank).

**After pass 3 (2026-12-17):** OCR totals jsmolka 8/13, alyosha 63→**66/136**, png183 26→**29/60** (+6, no losses). Newly passing in both: `irq/IE`, `irq/IF`, `irq/IF_Timer` via a transient timer-IF gather latch, in-flight IRQ latch across later IE/IF/IME clears, and same-phase timer-disable suppression; writes before the latch still restart propagation. `nba-hw/archive/irq/cancel-irq-ime` now matches NBA exactly (492→0 px; `-ie`/`-if` already 0). POSTFLG is write-once and HLE CpuSet/DMA writes run in BIOS context: `haltcnt` 1→2/6 (DIRECT, POSTFLG pass; NBA diff 4296→2592), but CPUSET 4189 vs 4155, CPUSET DMA 174 vs 4154, TIME IWRAM 123 vs 125 and TIME ROM 247 vs 249 remain. Still open: `BL_IRQ` 246, `halt_pc` 001, `halt_pc_3` 238/`_4` 242, `IRQ_sub_2` 218, `irq/IRQ_sub_2_slow` blank, `ppu/start_up_vbl_irq` 046, `nba-hw/irq/irq-delay` 0/3 with region-dependent external entry/refill shortfall (IWRAM −1, EWRAM −11, ROM −15). Snapshot v1 wire is unchanged; all new latch fields are transient and reset on load.

**Remaining priorities (reference the cached implementations under `.zig-cache`; implement independently, do not copy code):**
1. Prefetch / DMA / IRQ / internal-cycle timing family (largest gap): prefetcher group is 7/18 after pass 2 (was 5/18) vs GBAHawk 18/18; the credit model still lacks “buffer full pauses until empty, then restarts non-sequentially”, the 0x20000 stop state, and exact in-flight-branch/DMA-overlap accounting (also explains AGBEEG TOGGLE PREFETCHER and CPU RUNS IDLES DURING DMA). The DMA master now stalls the CPU and shares the Game Pak address latch, fixing `dma/latch` (exact vs NBA) and `Bus/Unused_location_update_bus`; `DMA_pause_timing_end_1..4` still fail 009 (HBlank→DMA arbitration/CPU pause phase; `mid_1/2` stay passing), `DMA_pause_timing_ROM_to_IWRAM` remains 117, and `nba-hw/dma/start-delay` is still 18 vs 20. IRQ/HALT remains: `irq/start_up_vbl_irq(*)/halt` fail 046; external-entry 12 cycles fixed the poll case but regressed DMA/Interactions/Serial, so it was reverted; needs a faithful IRQ pipeline and BIOS Halt-return path. `IRQ_sub_2_slow` renders blank under natural idle phase. Other targets: Interactions 16 vs 1, IRQ 14 vs 4, DMA ~9 vs 3; `haltcnt`, `irq-delay`, `archive/ppu/basic-timing`; Hades `dma-start-delay`, `timer-basic`.
2. PPU HBlank/DMA residual: `nba-hw/archive/ppu/mode3|mode4` residual 264 px; `mode2` needs HBlank-DMA re-trigger timing (every other line currently; 12274 px vs NBA); `sprite-hmosaic`, `dispcnt-latch`, `bgpd` sub-pixel residuals (greenswap now exact vs NBA); `ppu/Sprite_Last_VRAM_Access` 141 vs GBAHawk 142 needs PPU VRAM/OAM/PRAM access-conflict stalls.
3. AGBEEG Aging `v0.0.2`: CPU row passes; remaining CARTRIDGE (TOGGLE PREFETCHER) and DMA (CPU RUNS IDLES DURING DMA) are prefetch-buffer/overlap scheduler work, not save/cartridge quirks.
4. Undefined/predictable ARM quirks left blank, not hard gates: `arm_branches/*` and png183 `arm/branches.gba` (undocumented BX bits/LDM variants); the LDM^/STM^ user-bank read glitch is now modelled and all LDM/* ROMs pass. `psr/psr.gba` reaches failure 227 (interrupt-disable timing) after System SPSR/mode-bit fixes; `psr2` remains blank.
5. Harness follow-ups before trusting marginal deltas: the `nba_bench` path is SRAM-only and has no RTC; save tests need mapper/save-kind validation (png183 `save/flash64|128` now report real Failed 002 instead of runner errors); cheat tests were not injected and `unsafe`/undefined-encoding tests are not targets; do not tune to failures the libretro reference itself exhibits (e.g. `thumb/thumb.gba`, `dma/force-nseq-access`, `timer/reload` are already Miyu passes where that reference fails).

### GB external hardware-test baseline (paused 2026-12-17)

Local corpus in ignored `.cache/cinema/gb/` (3600 frames, per-ROM `config.ini` model routing): blargg 41/41 (cpu_instrs 11, dmg_sound 12, cgb_sound 12, instr_timing 1, interrupt_time 1, mem_timing 3, halt_bug 1), mooneye-gb 99 pass (acceptance 66, emulator-only 28, misc 5; 12 unsupported are SGB, boot-ROM model-revision/manual fixtures without a suite protocol), SameSuite non-APU 6/6 (dma 4, interrupt 1, ppu 1), SameSuite APU 7/70 pass (61 fail, 2 unused model variants), plus the two acid2 image regressions (`zig build regress`, RGB-exact). Overall suite status after the last pass: **153 pass, 61 fail, 22 unsupported** of 236; every remaining fail is in `samesuite/apu` advanced cycle-alignment cases (channel 1/2/4 trigger delay/duty/align/sweep, wave channel fetch/glitch timing, NRx2 zombie volume and DIV-trigger volume). `blargg/dmg_sound/10-wave trigger while on` was the last non-SameSuite failure and now passes after aligning the DMG wave-RAM retrigger glitch with the reference's pre-fetch window, post-fetch source offset and majority-block corruption. The SameSuite APU tests are the next frontier if accuracy is resumed; no GBA/GB accuracy work is active now.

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
