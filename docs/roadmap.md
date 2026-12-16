# Roadmap

[Miyu](../README.md) · [Verification and formats](verification.md) · [Architecture](architecture.md)

This page records what Miyu has built and what remains, ordered as a sequence of milestones. **The current focus is core accuracy polish against the reference implementation and the differentially probed hardware behaviours; the frontend path (C ABI, libretro, GPUI) is deferred until the core pass closes.** Existing tests, the CLI, the differential probe harness and the Python validation tools remain the correctness authority throughout. **The GBA suite is a diagnostic and regression signal, not a full-pass target: the reference emulator itself does not pass every scored case.** Nothing here is a dated release promise, and gaps are not framed as release dates; the implemented surface is summarised in the [README](../README.md), and formats and verification details live in [verification.md](verification.md).

## Milestones at a glance

| # | Milestone | Scope | State |
| --- | --- | --- | --- |
| M0 | Core, accuracy and tooling foundations | GB/GBC/SGB/GBA core, save/RTC, GB auto-model/MBC/device APIs, GBA idle-loop, Debugger P1, performance pass, debug console, SIO dummy completion, BG linear addressing, DMG STAT-write pulse | **Done** |
| M1 | Core accuracy polish | Flash/EEPROM busy timing, GPIO pin-state/latch with shared pins, GB cartridge-bus open-bus decay, OAM-DMA bus-class blocking, MBC2/camera save layout, MBC7 tilt/EEPROM semantics, GB PSG noise/filter edges, HLE SWI 0x2A, Game Boy Player key pattern/gating, Matrix Memory, AGB Print, tilt defaults, host RTC clock/offset, SOUNDBIAS internal DAC grid/resampling, e-Reader luminance photo scan, DMA completion/capture tails, inferred-save width handling, snapshot v23-v30 hardening (done); remaining GB deeper timing/models, differential probes | **Now** |
| M2 | Embedding ABI | Versioned C ABI (opaque handles, lifecycle, ROM/BIOS, frames, audio, input, saves/RTC, snapshots, error/log callbacks) | Next (paused) |
| M3 | libretro validation | Thin libretro core over the C ABI; RetroArch validation and a headless libretro smoke harness | Planned |
| M4 | GPUI frontend MVP | Rust GPUI app on the C ABI: video/audio/input, menus, save states/rewind, settings; libretro remains an adapter | Planned |
| M5 | Developer workflow | Logger and missing CLI flags, interactive CLI debugger, reverse execution, stack unwinding, richer conditions | Planned |
| M6 | Workflows and ecosystem | Lua completion, cheats/search, formats/tooling, Python bindings, Dolphin JoyBus, extra GB models, targeted accuracy/performance follow-ups | Backlog |

**Why this order:** the core is the product; frontends multiply whatever the core does. The 2026-12-16 audits against the reference implementation found differences concentrated in save-device timing, GPIO pin state, GB bus/audio/mapper edges and snapshots; the M1 pass has closed almost all of those concrete items. What remains is the harder tail — GB deeper timing/models — which still needs focused tests and, where possible, differential probes rather than an embedding layer. Once the M1 queue stops yielding measurable core fixes, the frontend path resumes: libretro/RetroArch is the fastest way to exercise the core under a mature frontend, the C ABI is the stable layer shared by libretro, Python and GPUI, and GPUI is the long-term native frontend. Libretro does not cover link, Camera, Printer, e-Reader or debugger workflows, so those stay library/CLI-tested and can be exposed natively in GPUI.

## Core accuracy polish (M1 — now)

**Goal:** close the concrete, reproducible core differences from the reference implementation without changing the public embedding surface and without chasing the GBA suite to 100%. Every change is backed by a unit/integration test and, where possible, a differential probe; full Debug/ReleaseFast tests, `zig build regress`, the GBA suite and the CLI save/battery/exchange checks stay green. Snapshots stay versioned; this pass bumped **v20 → v21** for save-device settling state then **v21 → v22** for the GPIO latch/shared-pin fields, then **v22 → v23** for idle-loop wake state and SIO/e-Reader validation, then **v23 → v24** for the GB cartridge-bus open-bus latch (no format change for the OAM-DMA bus-class fix), then **v24 → v25** for the GB CGB boot KEY0 latch, then **v25 → v26** for the GB MBC7 tilt latch/host flag, then **v26 → v27** for the GB PSG noise coalescing accumulators, then **v27 → v28** for the GBA Game Boy Player key pattern and host-key state, **v28 → v29** for GBA Matrix Memory mappings and AGB Print state, and finally **v29 → v30** for the GBA SOUNDBIAS internal DAC grid phase/held-sample state.

**Completed in the follow-up pass:** unpredictable ARM encodings take undefined exceptions/permissive reference mapping instead of `UnsupportedInstruction` aborts; idle-parked CPU loops wake on DMA completion so DMA-updated RAM flags cannot deadlock auto-idle; `Core.setTiltNormalized` plus normalized tilt conversion helpers; GBA RTC host/local wall-clock source (`Core.setRtcHostClock`, `Core.setRtcUtcOffsetMinutes`; deterministic emulated default preserved, pinned `setRtcTime`, host-local config outside v30 snapshots, 16-byte trailer/`last_latch` unchanged); SOUNDBIAS resolution-dependent internal DAC grid (32.768–262.144 kHz) with event-driven host-rate sample-and-hold resampling, FIFO/PSG evaluation at grid points and register-write resynchronization (snapshot v30 adds DAC phase/held sample/valid, with bounds validation); e-Reader luminance-image photo scanner (`EReaderScan`, `Core.queueEreaderScan`, `Core.queueEreaderCard`, queued-strip and raw-bitmap helpers); GBA DMA final-beat two-cycle completion tail when either endpoint is below the ROM region, video-capture repeat clear on the VCOUNT-161 final beat with non-cancelling VCOUNT-162 tail drain; CLI-inferred save widths that follow later DMA/bank probes (growth keeps erased 0xFF fill, narrowing writes the detected part) and ambiguous 64 KiB images that resolve to SRAM64 on a non-unlock first store while still starting as Flash64.

**Completed in the 2026-12-16 pass:** GBA linear BG map/tile addressing past 32 blocks / 64 KiB (real VRAM instead of wrap; differential probes now match the reference); DMG STAT-write LCDSTAT pulse; SIO dummy-partner completion for unconnected normal and multi transfers; debug console registers with a host sink and suite `FAIL` reporting; GBA GPIO direction/write latch and shared pin state (readback-off zeroing only after the first GPIO write, ROM words visible before it, DIR recomputes pins and reruns device edge logic, RTC SIO and gyro/light outputs share the same pins; every step of the GPIO differential probe now matches the reference); the `dmg-acid2` HALT-batching regression is fixed (`idleFrame` reads the live `video.stat` block); and GBA Flash/EEPROM busy timing is modelled (650-cycle program, 30,000-cycle sector erase and 115,000-cycle EEPROM settle windows; DQ7 data# polling, DQ6 toggle bit and EEPROM 0-while-busy reads, serialized in snapshot v21; differential probe `gba_flash_busy` now matches the reference); snapshot v23 persists armed GBA idle loops and the VCOUNT/KEYINPUT park phase across save/load, validates SIO FIFO lengths and transfer countdowns plus e-Reader queue/scan-window bounds, and keeps a locally configured idle override across restores; GB cartridge-bus open-bus is modelled as well (ROM/cart-RAM reads latch the data byte and CPU PC, disabled/unmapped cart reads return that latch inside the four-byte PC decay window and 0xFF after it, non-cart reads clear it, out-of-image ROM addresses read 0xFF while invalid banks still wrap by the next power-of-two span; three GB differential probes match the reference); GB OAM-DMA conflict blocking now uses the MAIN/VRAM/RAM/CPU bus classes, so ROM/SRAM-sourced CGB transfers leave VRAM and WRAM accessible and WRAM-sourced transfers leave MAIN/VRAM and echo RAM accessible (DMG WRAM joins MAIN; OAM reads block FE00-FEFF while writes block only FE00-FE9F); GB save layout and board detection match the reference too: MBC2 stores 256 packed nibbles (legacy 512-byte Miyu images repack on load), camera RAM follows the header with an 8 KiB minimum, header RAM code 1 selects 8 KiB, and MBC1M requires full Nintendo-logo headers at the expected offsets; CGB BIOS boot now stores write-only KEY0 (FF4C) and, on the first FF50 write, drops to DMG mode when KEY0 is below 0x80 — converting BG palette 0 plus OBJ palettes 0/1 into the DMG shade set, clearing CGB mode/hardware/audio flags and double-speed state — while KEY0 >= 0x80 keeps CGB mode (FF50 latches the first write); GB MBC7 now uses the masked tilt latch (`(value & 0x55) == 0x55`, then `latch |= value & 0xaa`, sample at 0xab), reports live tilt registers with the reference no-sensor fallback (or host readings via `Core.setTilt`, centred at 0x81d0), gates access on exactly `0x0a` plus `0x40`, mirrors 0xB000-0xBFFF through `addr & 0xF0`, and stops EEPROM reads after one 16-bit word; GB PSG noise now averages the LFSR steps inside each output sample window (signed levels per volume, envelope-clock adjustment, fast noise no longer aliases), all GB styles share the sample-rate-equivalent high-pass charge, and the high-pass keeps running with every DAC off (the -bias DC still drifts the capacitors); GBA HLE SWI 0x2A now fills 36 callable bx-lr jump-list pointers (r0 += 144, r1 = 0, r3 = pointer) and the Game Boy Player drives its 3-frame key pattern (0xF0 every third matching logo frame, ignoring host keys) while keeping host keys for restoration after a non-matching frame; GBA Matrix Memory now detects >32 MiB 'M' carts, resets/maps the 16-page visible table through 16/32-bit writes in the ROM-offset 0x800100 window and translates ROM reads without patching the borrowed image, while AGB Print stores its protect word, context and lazy 64 KiB ring on ROM-tail writes and flushes get..put through SWI 0xFA to the debug sink; Game Boy Player logo auto-detection is now opt-in (hardware bit 0x40 or `Core.setGbpDetection`; forced attach via 0x20) and the GBA tilt pre-latch defaults match the reference (0xFFF). Details are in [verification.md](verification.md#core-correctness-pass-2026-12-16).

**Queue, in order:**
1. **GB deeper timing and models.** S-APU PCM mixing; sub-M-cycle bus/event timing (high effort, after the cheaper edges); SGB per-scanline transfer capture; MBC3 RTC clock/latch/unlatched-read semantics; residual MBC1M/MBC2/MBC7 details; HuC3 IR/buzzer and MBC6 flash writes; then extra MGB/AGB/SCGB/DMG0/CGB0/CGBE models and BIOS-checksum detection, 44 non-DMG presets and SGB border toggle, GBX metadata, GB cheat files. GBA HBlank/Misc/SIO timing edges and SOUNDBIAS sweep/transition modulation remain diagnostic-only and are not chased for suite points.

**GBA suite policy:** the local GBA suite fixture is a regression and diagnostic signal. Current score is **6,994/7,002** with SIO R/W 90/90 and SIO timing 8/8; the eight remaining cases are timing-edge probes (Timer count-up `10b, 0x0012`, DMA Prefetch Break, HBlank/Flip 1–5). Do not trade correctness or clarity for suite points, and do not require 100% before moving on.

**Latest gate state (snapshot v30):** full Debug **561/561** (551 main + 2 suite + 8 CLI-option) and `test-core` **330/330**, `zig fmt --check` clean; `tools/test_save.py` and `tools/test_battery.py` pass, including the new inferred 64 KiB SRAM and EEPROM probe-growth cases. The pinned Acid2 regression, ReleaseFast tests, GBA suite score (**6,994/7,002** last recorded) and bench were not rerun in this pass because the external fixture directory/bench targets were not part of it.

## Frontends and embedding (M2–M4)

**Implemented now:** Zig modules (`miyu-core` and `miyu`), CLI, in-process `Debugger` and GDB server, and local GB/GBC/GBA link. Embedding is Zig-only; there is no C ABI, libretro core, GPUI frontend, Python binding, event callback or AV stream yet.

**M2 — C ABI (next, after the core pass).** Ship a versioned C header plus shared/static library with opaque handles and stable semantics: create/destroy, model and mapper selection, ROM/BIOS loading, reset, `runFrame`, BGR555 framebuffer pointer and dimensions, PCM drain/sample rate, key input, battery/RTC read/write, snapshot size/save/load, error codes and an optional log callback. Document buffer ownership, single-threaded stepping contract and ABI versioning. Acceptance: a plain C consumer and a Python `ctypes` smoke compile/run in CI against the same ROM fixtures as `Core`; no behavior or snapshot-format change.

**M3 — libretro core (for testing).** Implement the standard libretro callbacks over the same core/C ABI: `retro_init`/`deinit`, `load_game`, `run`, system/AV info, environment, video/audio/input, memory data, serialize/unserialize and controller setup. Cover GB/GBC/SGB/GBA via auto-model selection; convert BGR555 to XRGB8888/RGB565; map RetroPad A/B/Select/Start/DPad/R/L; report variable geometry (GB 160×144, GBA 240×160, SGB 256×224); expose 48 kHz stereo audio; map battery/RTC memory and core options (model, BIOS, save kind, palette/SGB border, idle option). Validate both ways: manual RetroArch runs on representative games (input, video, audio, battery persistence, save states, rewind, runahead) and a headless libretro host in CI that checks frame digests and state round trips against the CLI/core. Exit: RetroArch loads and plays the fixture matrix; CI smoke is green; existing unit/ROM/image/stability gates are unchanged.

**M4 — GPUI frontend MVP (after libretro).** Build the Rust GPUI app directly on the C ABI, because GPUI is a UI framework, not an emulator frontend: the app still owns GPU texture upload, audio output, frame pacing, keyboard/gamepad input, menus, save slots and rewind. Start with load/run, video, audio, input, settings, save-state slots and rewind; then add Miyu-native panels (sensors/camera, cheats, debugger) that libretro cannot express. Keep an optional libretro backend later if the app should also host other cores. Acceptance: representative GB/GBC/GBA content runs with audio/video/input; save/RTC persistence and state/rewind round trips; no core behavior differences from the C ABI path.

**Python bindings (after C ABI, parallel with M3/M4).** A thin `ctypes` module over the C ABI for scripts, automation, replay/regression harnesses and data collection (`Core`, frame buffers, audio, input, states, saves). No separate emulator logic in the binding.

**Host integration backlog:** event callbacks and AV stream; public memory-block, register-metadata, layer and audio-channel enumeration; a design that can leave the synchronous single-threaded model where needed. These build on the C ABI and are scheduled after the first GPUI MVP.

## Performance optimization

**Status:** the first pass is complete, not the current focus. GBA auto-idle now skips register-stable VCOUNT/KEYINPUT polling waits (multiple loops per routine, scanline/keypad wake, bounded volatile retries, direct-mapped failed-target cache, 16-candidate failure budget); a sequential-branch fast path avoids probe bookkeeping; idle state sits at the end of the GBA bus; GB HALT batching ignores a stale IE STAT bit when STAT enables no source. Latest A/B: GBA blend ~21× faster, keyirq ~15% faster, 2d-wrap ~16% faster, GB/GBC acid2 ~3× faster; r94 startup is ~4% slower than the pre-pass baseline. 2D-wrap and audio fixtures already lead internal comparisons and are not scheduled. Gates: full Debug/ReleaseFast tests, GBA suite 6,990/6,998, cinema 3/3, GB suites unchanged, 3600-frame stability.

**Follow-ups (resume only with measured targets):**
1. Reduce the remaining r94 probe/CPU overhead and profile ordinary clear/copy loops; remove the ~4% gap before touching the instruction core.
2. Profile GB/GBC beyond HALT waits: PPU pixel/scanline work, FIFO/sample paths and CPU/bus stepping remain; keep DMG/CGB modes and all accuracy suites unchanged.
3. Re-scope GBA PPU blending: the visible blend fixture was polling-dominated, not draw-dominated; re-measure uncached draw cost before changing blend/window loops.
4. Every optimization uses alternating A/B rounds with medians/ranges and keeps the correctness gate above; snapshot layout stays stable unless a change truly requires it.

## GBA core accuracy

**Implemented now:** ARM7TDMI/Thumb, WAITCNT timing, DMA with DMA3 capture and takeover open-bus, timers, IRQ, HLE BIOS (including SoftReset) and real BIOS boot, PSG/Direct Sound (8,000–192,000 Hz output, 48 kHz default), SRAM 32/64 KiB, EEPROM 512 B/8 KiB with overrides and fallbacks, lazy unmarked-save detection, `vbaBugCompat`, GPIO direction/write latch and shared RTC/gyro/rumble/solar pin state, modes 0–5, sprites/windows/mosaic/blending/brightness/GREENSWAP, linear BG map/tile addressing, Flash/EEPROM busy timing (650/30,000/115,000-cycle windows, DQ7 data# polling, DQ6 toggle, EEPROM busy reads), title overrides, sensors, Battle Chip Gate, Game Boy Player (reply table/rumble, 3-frame key pattern with host-key restore, opt-in logo auto-detection via hardware 0x40 / `Core.setGbpDetection`, forced attach via 0x20), VFame, 64 MiB multicarts, Matrix Memory remapping for 64 MiB `'M'` carts, raw e-Reader cards, AGB Print ROM-tail buffer/context with SWI 0xFA flushing through the debug sink, HLE SWI 0x2A callable jump lists, live NR50 readback, pre-latch tilt defaults of 0xFFF, automatic/configured idle-loop skipping, the debug console and dummy-partner completion for unconnected normal/multi SIO transfers; unpredictable ARM encodings trap/permissively execute instead of aborting; idle parking wakes on DMA completion; normalized tilt input via `Core.setTiltNormalized`; DMA final-beat completion tails and non-cancelling video-capture tail drain with VCOUNT-161 repeat clear; inferred save-width refinement across DMA/bank probes and ambiguous 64 KiB SRAM64/Flash64 resolution. RTC saves use the standard 16-byte trailer; the default clock follows emulated cycles in UTC, with an opt-in host wall-clock callback and local UTC offset. SOUNDBIAS resolution selects the internal DAC sample grid (sample-and-hold resampled to the configured host rate). e-Reader cards can be queued raw or scanned from rectified luminance images.

**Priority:** M1 now, worked from concrete differential probes and repros (see the M1 queue above); no broad accuracy sweep and no GBA-suite full-pass target.

**GBA queue status (M1):** closed. Remaining SOUNDBIAS sweep/transition modulation edges and HBlank/Misc/SIO timing edges are diagnostic-only; work moves to the GB items below.

## GB / GBC / SGB core accuracy

**Implemented now:** SM83, the MBC1/2/3/5/30, MBC1M, MMM01, MBC6, M161, HuC1, HuC3, TAMA5 and MBC7 families, selected unlicensed boards, 26-entry header-CRC mapper overrides (detection-only for MBC1M), CGB double speed, DMG compatibility on CGB, per-dot pixel FIFO, OAM/HDMA, VBlank STAT edges, the DMG STAT-write LCDSTAT pulse, selectable DMG tints with 144 GBC-compatibility and 46 SGB-preference colour tables, Game Boy Camera, GB Printer and Super Game Boy ICD2; public `Core` APIs for camera images, MBC7 tilt and printer pages; automatic model selection (`auto`: CGB/SGB/DMG from the cartridge header or known BIOS) and per-title model/palette/MBC overrides (reference numeric ids; explicit `--mapper` wins; forced overrides survive reset). MBC3 RTC saves use the standard 48-byte trailer; HuC3/TAMA5 keep 136/40-byte images. Later accuracy work: cartridge-bus open-bus latch and PC-distance decay (snapshot v24), OAM-DMA bus-class blocking, MBC2 256-byte packed saves with legacy 512-byte load repack, camera/header RAM sizing (header code 1 = 8 KiB, camera min 8 KiB), full-header MBC1M detection, CGB BIOS KEY0/FF50 DMG-compat switch with palette conversion (v25), MBC7 masked tilt latch/live tilt/256-byte EEPROM (v26), PSG noise sub-sample averaging/shared sample-rate high-pass/always-on DAC-off filtering (v27). GB mixer keeps a normalised zero-centred bipolar amplitude (not bit-exact to the reference).

**Priority:** M1 queue (see above), worked from concrete differential probes and repros; the deeper sub-M-cycle timing item comes after the cheaper edges.

**Next, in order:**
1. **Models, overrides and boards.** MGB/AGB/SCGB/DMG0/CGB0/CGBE models and BIOS-checksum detection; the 44 non-DMG presets and an SGB border toggle; GBX metadata (MBC1M remains detection-only).
2. **Timing, audio and RTC accuracy.** S-APU PCM mixing (envelope/state are tracked); sub-M-cycle bus timing; SGB per-scanline transfer capture; MBC3 RTC clock/latch/unlatched-read semantics; residual MBC1M/MBC2/MBC7 details; HuC3 IR/buzzer and MBC6 flash writes.
3. **Companion files.** GB cheat files (see Cheats and search).

## Debugger

**Implemented now:** Debugger P1 — 32 address breakpoints with optional conditions, 16 write/read/access watchpoints (1–32 bytes; register/`value`/`address` conditions), a 256-entry access log, `next`/`finish`, heuristic stack traces, SM83/Thumb-1/common ARM disassembly, ELF32/ELF64 and `.sym` symbols, tracing, and a loopback TCP GDB server (`--gdb PORT`) with target XML, `g`/`G`/`p`/`P`, `m`/`M`, binary `X` writes, `Z0`–`Z4`, `watch`/`rwatch`/`awatch` stops, `vCont`, memory map, no-ack mode and Ctrl-C.

**Next, in order (M5):**
1. An interactive CLI debugger and reverse execution.
2. Replace the heuristic stack scan with DWARF/CFI unwinding where useful; extend watchpoints to DMA/PPU reads only where a concrete need appears; access-log export.
3. More condition operators (arithmetic, memory dereference) and GDB-side condition/agent-expression support.
4. Optional native GPUI debugger panels after the GPUI MVP, using the same `Debugger` API where possible.

## Lua scripting

**Implemented now (P0 complete):** vendored PUC Lua 5.4.8 with `emu` memory/bus access, keys, timing, metadata, registers, `checksum`, save get/set, reset and buffered state. `saveStateBuffer([flags])` defaults to `ALL`; `loadStateBuffer(buffer[, flags[, timestamp]])` defaults to `29` (`ALL & ~SAVEDATA`), preserving current battery bytes/save kind and/or RTC when those flags are clear. Callback payloads and ordered `start` → `keysRead` → `rumble` → `savedataUpdated` → `frame`/`on_frame` dispatch are in place; `reset` fires on reset. `storage:getBucket(name)` persists JSON-ish values under `<script dir>/miyu-storage/`; script-directory `require` loads siblings; `C`/`system`/`util`/`console` are preloaded.

**Next, in order (M6, after the GPUI MVP):**
1. File/slot state APIs, screenshot/image APIs, `C.WATCHPOINT_TYPE`, `script.dir`/`script.path`, and honoring `name` in `load`; lifecycle events needed by tooling.
2. A typed object model and LuaJIT environment; `socket`, `image`, `input` and `canvas`; debugger objects (long-term; not a prerequisite for the frontend milestones).
3. Metadata and storage depth: replace hand-coded memory metadata; JSON-ish storage limitations (JSON null becomes an absent key, empty tables become `{}`, sparse numeric keys become string keys, no bucket deletion); `saveStateBuffer` cannot strip extdata or screenshots.

## Cheats and search

**Implemented now:** a GBA cheat engine with GS/AR/CodeBreaker/PARv3/Game Genie and GBA VBA code formats, conditionals, pointers, fills, increment/slide/button ops, static ROM patches and PARv3 static IO writes. `CheatFiles` imports `.cheats` text, `.cht` and EZ Flash CHT into named, toggleable sets (`.text`, `.libretro`, `.ezflash`); `--cheats FILE` merges enabled sets. `Search` scans bytes/halfwords/words and refines by changed/increased/decreased values.

**Next, in order (M6):**
1. Execution hooks for GSA/AR-style breakpoint codes, conditional ROM patches and per-set runtime toggling in the CLI.
2. GB cheat files and EZ Flash GBK→UTF-8 name conversion; sidecar autoload.
3. Search: strings, guess, alignment and block selection, plus CLI and Lua exposure.

## Config, logging and overrides

**Implemented now:** override INI via `miyu.Config` / `--config FILE` for GBA `[override.XXXX]` (`savetype`, `hardware`, `idleLoop`; `--save-kind` wins) and GB `[gb.override.CRC32]` (`model` resolved before construction, `pal[0..11]` applied to the DMG palette, `mbc` mapped and applied before construction via `Core.initWithMbc`/`initIntoWithMbc`/`bootIntoWithMbc`; explicit `--mapper` wins, unknown ids fail `UnsupportedMbc`, forced overrides survive `Core.reset`, `MBC1M` stays detection-only). Explicit CLI `--model` wins over a configured model; `--palette` wins over configured palette. A logger does not exist. The CLI has no `--debug`, `--log-level`, `--frameskip` or `--version`.

**Next, in order:**
1. A logger with categories, levels and callbacks, and the missing CLI flags (`--log-level`, `--debug`, `--frameskip`, `--version`). This is small and useful during M1–M3 and can land in parallel with the libretro/GPUI work.
2. Extend the override INI where hardware support allows; portable directories and sidecar autoload.

## Formats and tooling

**Implemented now — Miyu-native formats:** MIYU v30 snapshots, MSL1 save slots (10 in-memory entries), and the MYM1 input movie (library; CLI `--input`). **Shared/standard formats:** raw battery saves, the standard 16-byte GBA / 48-byte GB MBC3 RTC trailer, `.cheats` text / `.cht` / EZ Flash CHT, the override INI, and the Lua subset. CLI outputs are P6 PPM, 16-bit WAV and uncompressed 24-bit BGR AVI; patches are IPS/UPS (reversible)/BPS; battery exchange is SPS/GSV only. `tools/` covers save/battery/exchange checks, the ROM suite, cinema image regression, stability and replay smoke tests.

**Explicitly not supported:** foreign savestates, foreign PNG state/extdata, foreign `.mvl` logs, foreign frontend configuration files, a full typed Lua object model; XPS containers; zip/7z/rar ROM archives; GBX metadata; e-Reader PNG file decoding.

**Next, in order (M6):**
1. PNG screenshots and a Lua image API; a Miyu-native video/replay log if needed; snapshot/format documentation kept in step with the wire format.
2. Archives (zip/7z/rar), GBX metadata, e-Reader PNG packaging around the luminance scanner, and sidecar autoload of patches/saves/cheats/symbols/states.
3. Tooling: keep scripts Miyu-internal and make JSON reports easy to consume from CI; deterministic replay and image regression for more fixtures; a headless libretro smoke harness for M2.

## Link and connectivity

**Implemented now:** local 2-player GB/GBC and 2–4-player GBA link, UART/JoyBus hooks, Battle Chip Gate and Game Boy Player; embedding and frontend clients are covered by [Frontends and embedding](#frontends-and-embedding-m1m3).

**Next, in order (M6):**
1. A Dolphin JoyBus TCP transport for GameCube connectivity; configurable port membership; instruction-granular GB link timing; UART/JoyBus/printer hooks on `Core`.
2. Host-event/AV-stream and memory/register/layer/channel enumeration APIs, continuing the host integration backlog above. Python bindings follow the C ABI milestone.

## Verification gates

Every milestone keeps: `test-core`; Debug and ReleaseFast full tests; `zig build regress` (both pinned Acid2 digests); GBA suite at least 6,994/7,002 (SIO timing 8/8); GBA cinema 3/3; Mooneye 99 pass / 14 unsupported; Blargg 40 pass / 1 known fail; SameSuite 12 pass / 62 fail / 5 unsupported; 3600-frame stability; `zig fmt --check`; documentation links and brand checks; CI on macOS, Ubuntu and Windows. Adapter-specific gates: M1 keeps full tests, both Acid2 digests and the differential probes (GBA suite diagnostic only); M2 adds a C consumer and Python `ctypes` smoke; M3 adds a headless libretro host plus a manual RetroArch game matrix; M4 adds GPUI audio/video/input and state/rewind round trips. A faster or prettier frontend never overrides the existing correctness authority.

## Deliberate boundaries

- Mid-line raster effects are not modelled; layers compose at HBlank.
- Wireless/RFU has no transport in Miyu; the Dolphin JoyBus path is the connectivity item.
- Foreign savestate/PNG state/extdata formats, foreign `.mvl` logs and foreign frontend configuration are out of scope; any Miyu-native screenshot/state/video format is documented as such. PNG screenshots are planned; foreign PNG state formats are not.
- A full typed Lua object model/LuaJIT environment and `socket`/`image`/`input`/`canvas`/debugger objects are long-term Lua work, not prerequisites for the frontend milestones.
- Legacy Miyu RTC trailers (`RTC1` 24 B, `MB1` 20 B) are no longer read or written; there is one RTC save layout.
