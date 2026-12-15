# Roadmap

[Miyu](../README.md) · [Verification and formats](verification.md) · [Architecture](architecture.md)

This page records what Miyu has built and what remains, ordered as a sequence of milestones. **The current focus is the frontend path: a stable C ABI, a libretro core for early validation in a mature frontend, and then a native GPUI frontend.** Existing tests, the CLI and the Python validation tools remain the correctness authority throughout. Nothing here is a dated release promise, and gaps are not framed against other emulators; the implemented surface is summarised in the [README](../README.md), and formats and verification details live in [verification.md](verification.md).

## Milestones at a glance

| # | Milestone | Scope | State |
| --- | --- | --- | --- |
| M0 | Core, accuracy and tooling foundations | GB/GBC/SGB/GBA core, save/RTC, GB auto-model/MBC/device APIs, GBA idle-loop, Debugger P1, performance pass | **Done** |
| M1 | Embedding ABI | Versioned C ABI (opaque handles, lifecycle, ROM/BIOS, frames, audio, input, saves/RTC, snapshots, error/log callbacks) | **Now** |
| M2 | libretro validation | Thin libretro core over the C ABI; RetroArch validation and a headless libretro smoke harness | Next |
| M3 | GPUI frontend MVP | Rust GPUI app on the C ABI: video/audio/input, menus, save states/rewind, settings; libretro remains an adapter | Planned |
| M4 | Developer workflow | Logger and missing CLI flags, interactive CLI debugger, reverse execution, stack unwinding, richer conditions | Planned |
| M5 | Workflows and ecosystem | Lua completion, cheats/search, formats/tooling, Python bindings, Dolphin JoyBus, extra GB models, targeted accuracy/performance follow-ups | Backlog |

**Why this order:** libretro/RetroArch is the fastest way to exercise the core under a mature frontend (video, audio, gamepad, rewind, runahead, save states, shaders) without building UI first. The C ABI is the stable layer shared by libretro, Python and GPUI, so lifecycle, save/RTC and snapshot semantics are implemented once. GPUI is the long-term native frontend; libretro remains a released validation and compatibility adapter. Libretro does not cover link, Camera, Printer, e-Reader or debugger workflows, so those stay library/CLI-tested and can be exposed natively in GPUI.

## Frontends and embedding (M1–M3)

**Implemented now:** Zig modules (`miyu-core` and `miyu`), CLI, in-process `Debugger` and GDB server, and local GB/GBC/GBA link. Embedding is Zig-only; there is no C ABI, libretro core, GPUI frontend, Python binding, event callback or AV stream yet.

**M1 — C ABI (now).** Ship a versioned C header plus shared/static library with opaque handles and stable semantics: create/destroy, model and mapper selection, ROM/BIOS loading, reset, `runFrame`, BGR555 framebuffer pointer and dimensions, PCM drain/sample rate, key input, battery/RTC read/write, snapshot size/save/load, error codes and an optional log callback. Document buffer ownership, single-threaded stepping contract and ABI versioning. Acceptance: a plain C consumer and a Python `ctypes` smoke compile/run in CI against the same ROM fixtures as `Core`; no behavior or snapshot-format change.

**M2 — libretro core (next, for testing).** Implement the standard libretro callbacks over the same core/C ABI: `retro_init`/`deinit`, `load_game`, `run`, system/AV info, environment, video/audio/input, memory data, serialize/unserialize and controller setup. Cover GB/GBC/SGB/GBA via auto-model selection; convert BGR555 to XRGB8888/RGB565; map RetroPad A/B/Select/Start/DPad/R/L; report variable geometry (GB 160×144, GBA 240×160, SGB 256×224); expose 48 kHz stereo audio; map battery/RTC memory and core options (model, BIOS, save kind, palette/SGB border, idle option). Validate both ways: manual RetroArch runs on representative games (input, video, audio, battery persistence, save states, rewind, runahead) and a headless libretro host in CI that checks frame digests and state round trips against the CLI/core. Exit: RetroArch loads and plays the fixture matrix; CI smoke is green; existing unit/ROM/image/stability gates are unchanged.

**M3 — GPUI frontend MVP (after libretro).** Build the Rust GPUI app directly on the C ABI, because GPUI is a UI framework, not an emulator frontend: the app still owns GPU texture upload, audio output, frame pacing, keyboard/gamepad input, menus, save slots and rewind. Start with load/run, video, audio, input, settings, save-state slots and rewind; then add Miyu-native panels (sensors/camera, cheats, debugger) that libretro cannot express. Keep an optional libretro backend later if the app should also host other cores. Acceptance: representative GB/GBC/GBA content runs with audio/video/input; save/RTC persistence and state/rewind round trips; no core behavior differences from the C ABI path.

**Python bindings (after C ABI, parallel with M2/M3).** A thin `ctypes` module over the C ABI for scripts, automation, replay/regression harnesses and data collection (`Core`, frame buffers, audio, input, states, saves). No separate emulator logic in the binding.

**Host integration backlog:** event callbacks and AV stream; public memory-block, register-metadata, layer and audio-channel enumeration; a design that can leave the synchronous single-threaded model where needed. These build on the C ABI and are scheduled after the first GPUI MVP.

## Performance optimization

**Status:** the first pass is complete, not the current focus. GBA auto-idle now skips register-stable VCOUNT/KEYINPUT polling waits (multiple loops per routine, scanline/keypad wake, bounded volatile retries, direct-mapped failed-target cache, 16-candidate failure budget); a sequential-branch fast path avoids probe bookkeeping; idle state sits at the end of the GBA bus; GB HALT batching ignores a stale IE STAT bit when STAT enables no source. Latest A/B: GBA blend ~21× faster, keyirq ~15% faster, 2d-wrap ~16% faster, GB/GBC acid2 ~3× faster; r94 startup is ~4% slower than the pre-pass baseline. 2D-wrap and audio fixtures already lead internal comparisons and are not scheduled. Gates: full Debug/ReleaseFast tests, GBA suite 6,990/6,998, cinema 3/3, GB suites unchanged, 3600-frame stability.

**Follow-ups (resume only with measured targets):**
1. Reduce the remaining r94 probe/CPU overhead and profile ordinary clear/copy loops; remove the ~4% gap before touching the instruction core.
2. Profile GB/GBC beyond HALT waits: PPU pixel/scanline work, FIFO/sample paths and CPU/bus stepping remain; keep DMG/CGB modes and all accuracy suites unchanged.
3. Re-scope GBA PPU blending: the visible blend fixture was polling-dominated, not draw-dominated; re-measure uncached draw cost before changing blend/window loops.
4. Every optimization uses alternating A/B rounds with medians/ranges and keeps the correctness gate above; snapshot layout stays stable unless a change truly requires it.

## GBA core accuracy

**Implemented now:** ARM7TDMI/Thumb, WAITCNT timing, DMA with DMA3 capture and takeover open-bus, timers, IRQ, HLE BIOS (including SoftReset) and real BIOS boot, PSG/Direct Sound (8,000–192,000 Hz output, 48 kHz default), SRAM 32/64 KiB, EEPROM 512 B/8 KiB with overrides and fallbacks, lazy unmarked-save detection, `vbaBugCompat`, modes 0–5, sprites/windows/mosaic/blending/brightness/GREENSWAP, title overrides, sensors, Battle Chip Gate, Game Boy Player, VFame, 64 MiB multicarts and raw e-Reader cards, and automatic/configured idle-loop skipping. RTC saves use the standard 16-byte trailer.

**Priority:** targeted backlog (P2), worked from concrete repros and suite failures after the frontend milestones; no broad accuracy sweep.

**Next, in order:**
1. **Save and RTC correctness.** RTC enable remains marker/override driven. An ambiguous 64 KiB image defaults to Flash64 (use `--save-kind sram64`), and a later DMA probe can contradict the inferred chip, failing the exit write with `InvalidSaveSize`. Model Flash/EEPROM busy timing and DQ7/Q6 polling, and tighten tilt/e-Reader register details.
2. **CPU, PPU and bus edges.** Opposing-direction filter; PPU BG map/tile address wrap; GPIO readback/direction; HBlank/SIO/Misc timing edges; SOUNDBIAS resolution and sweep residual; AGB Print, debug registers and SWI 0x2A/0xD4; Matrix Memory mapper.
3. **Peripherals and conveniences.** Game Boy Player keypad input and the e-Reader photo scanner.

## GB / GBC / SGB core accuracy

**Implemented now:** SM83, the MBC1/2/3/5/30, MBC1M, MMM01, MBC6, M161, HuC1, HuC3, TAMA5 and MBC7 families, selected unlicensed boards, 26-entry header-CRC mapper overrides (detection-only for MBC1M), CGB double speed, DMG compatibility on CGB, per-dot pixel FIFO, OAM/HDMA, VBlank STAT edges, selectable DMG tints with 144 GBC-compatibility and 46 SGB-preference colour tables, Game Boy Camera, GB Printer and Super Game Boy ICD2; public `Core` APIs for camera images, MBC7 tilt and printer pages; automatic model selection (`auto`: CGB/SGB/DMG from the cartridge header or known BIOS) and per-title model/palette/MBC overrides (reference numeric ids; explicit `--mapper` wins; forced overrides survive reset). MBC3 RTC saves use the standard 48-byte trailer; HuC3/TAMA5 keep 136/40-byte images.

**Priority:** targeted backlog (P2), after the frontend milestones; work from concrete repros and suite failures.

**Next, in order:**
1. **Models, overrides and boards.** Additional MGB/AGB/SCGB/DMG0/CGB0/CGBE models; the 44 non-DMG presets and an SGB border toggle; GBX metadata.
2. **Timing and audio accuracy.** S-APU PCM mixing (envelope/state are tracked); PSG noise/high-pass mixer; DMG STAT-write IRQ quirk and sub-M-cycle bus timing; cartridge-bus open-bus decay; SGB per-scanline transfer capture; remaining MBC1M/MBC2/MBC7/RTC details; opposing-direction filter.
3. **Companion files.** GB cheat files (see Cheats and search).

## Debugger

**Implemented now:** Debugger P1 — 32 address breakpoints with optional conditions, 16 write/read/access watchpoints (1–32 bytes; register/`value`/`address` conditions), a 256-entry access log, `next`/`finish`, heuristic stack traces, SM83/Thumb-1/common ARM disassembly, ELF32/ELF64 and `.sym` symbols, tracing, and a loopback TCP GDB server (`--gdb PORT`) with target XML, `g`/`G`/`p`/`P`, `m`/`M`, binary `X` writes, `Z0`–`Z4`, `watch`/`rwatch`/`awatch` stops, `vCont`, memory map, no-ack mode and Ctrl-C.

**Next, in order (M4):**
1. An interactive CLI debugger and reverse execution.
2. Replace the heuristic stack scan with DWARF/CFI unwinding where useful; extend watchpoints to DMA/PPU reads only where a concrete need appears; access-log export.
3. More condition operators (arithmetic, memory dereference) and GDB-side condition/agent-expression support.
4. Optional native GPUI debugger panels after the GPUI MVP, using the same `Debugger` API where possible.

## Lua scripting

**Implemented now (P0 complete):** vendored PUC Lua 5.4.8 with `emu` memory/bus access, keys, timing, metadata, registers, `checksum`, save get/set, reset and buffered state. `saveStateBuffer([flags])` defaults to `ALL`; `loadStateBuffer(buffer[, flags[, timestamp]])` defaults to `29` (`ALL & ~SAVEDATA`), preserving current battery bytes/save kind and/or RTC when those flags are clear. Callback payloads and ordered `start` → `keysRead` → `rumble` → `savedataUpdated` → `frame`/`on_frame` dispatch are in place; `reset` fires on reset. `storage:getBucket(name)` persists JSON-ish values under `<script dir>/miyu-storage/`; script-directory `require` loads siblings; `C`/`system`/`util`/`console` are preloaded.

**Next, in order (M5, after the GPUI MVP):**
1. File/slot state APIs, screenshot/image APIs, `C.WATCHPOINT_TYPE`, `script.dir`/`script.path`, and honoring `name` in `load`; lifecycle events needed by tooling.
2. A typed object model and LuaJIT environment; `socket`, `image`, `input` and `canvas`; debugger objects (long-term; not a prerequisite for the frontend milestones).
3. Metadata and storage depth: replace hand-coded memory metadata; JSON-ish storage limitations (JSON null becomes an absent key, empty tables become `{}`, sparse numeric keys become string keys, no bucket deletion); `saveStateBuffer` cannot strip extdata or screenshots.

## Cheats and search

**Implemented now:** a GBA cheat engine with GS/AR/CodeBreaker/PARv3/Game Genie and GBA VBA code formats, conditionals, pointers, fills, increment/slide/button ops, static ROM patches and PARv3 static IO writes. `CheatFiles` imports `.cheats` text, `.cht` and EZ Flash CHT into named, toggleable sets (`.text`, `.libretro`, `.ezflash`); `--cheats FILE` merges enabled sets. `Search` scans bytes/halfwords/words and refines by changed/increased/decreased values.

**Next, in order (M5):**
1. Execution hooks for GSA/AR-style breakpoint codes, conditional ROM patches and per-set runtime toggling in the CLI.
2. GB cheat files and EZ Flash GBK→UTF-8 name conversion; sidecar autoload.
3. Search: strings, guess, alignment and block selection, plus CLI and Lua exposure.

## Config, logging and overrides

**Implemented now:** override INI via `miyu.Config` / `--config FILE` for GBA `[override.XXXX]` (`savetype`, `hardware`, `idleLoop`; `--save-kind` wins) and GB `[gb.override.CRC32]` (`model` resolved before construction, `pal[0..11]` applied to the DMG palette, `mbc` mapped and applied before construction via `Core.initWithMbc`/`initIntoWithMbc`/`bootIntoWithMbc`; explicit `--mapper` wins, unknown ids fail `UnsupportedMbc`, forced overrides survive `Core.reset`, `MBC1M` stays detection-only). Explicit CLI `--model` wins over a configured model; `--palette` wins over configured palette. A logger does not exist. The CLI has no `--debug`, `--log-level`, `--frameskip` or `--version`.

**Next, in order:**
1. A logger with categories, levels and callbacks, and the missing CLI flags (`--log-level`, `--debug`, `--frameskip`, `--version`). This is small and useful during M1–M3 and can land in parallel with the libretro/GPUI work.
2. Extend the override INI where hardware support allows; portable directories and sidecar autoload.

## Formats and tooling

**Implemented now — Miyu-native formats:** MIYU v20 snapshots, MSL1 save slots (10 in-memory entries), and the MYM1 input movie (library; CLI `--input`). **Shared/standard formats:** raw battery saves, the standard 16-byte GBA / 48-byte GB MBC3 RTC trailer, `.cheats` text / `.cht` / EZ Flash CHT, the override INI, and the Lua subset. CLI outputs are P6 PPM, 16-bit WAV and uncompressed 24-bit BGR AVI; patches are IPS/UPS (reversible)/BPS; battery exchange is SPS/GSV only. `tools/` covers save/battery/exchange checks, the ROM suite, cinema image regression, stability and replay smoke tests.

**Explicitly not supported:** foreign savestates, foreign PNG state/extdata, foreign `.mvl` logs, foreign frontend configuration files, a full typed Lua object model; XPS containers; zip/7z/rar ROM archives; GBX metadata; e-Reader PNG/photo scanning.

**Next, in order (M5):**
1. PNG screenshots and a Lua image API; a Miyu-native video/replay log if needed; snapshot/format documentation kept in step with the wire format.
2. Archives (zip/7z/rar), GBX metadata, e-Reader image scanning, and sidecar autoload of patches/saves/cheats/symbols/states.
3. Tooling: keep scripts Miyu-internal and make JSON reports easy to consume from CI; deterministic replay and image regression for more fixtures; a headless libretro smoke harness for M2.

## Link and connectivity

**Implemented now:** local 2-player GB/GBC and 2–4-player GBA link, UART/JoyBus hooks, Battle Chip Gate and Game Boy Player; embedding and frontend clients are covered by [Frontends and embedding](#frontends-and-embedding-m1m3).

**Next, in order (M5):**
1. A Dolphin JoyBus TCP transport for GameCube connectivity; configurable port membership; instruction-granular GB link timing; UART/JoyBus/printer hooks on `Core`.
2. Host-event/AV-stream and memory/register/layer/channel enumeration APIs, continuing the host integration backlog above. Python bindings follow the C ABI milestone.

## Verification gates

Every milestone keeps: `test-core`; Debug and ReleaseFast full tests; GBA suite 6,990/6,998; GBA cinema 3/3; Mooneye 99 pass / 14 unsupported; Blargg 40 pass / 1 known fail; SameSuite 12 pass / 62 fail / 5 unsupported; 3600-frame stability; `zig fmt --check`; documentation links and brand checks; CI on macOS, Ubuntu and Windows. Adapter-specific gates: a C consumer and Python `ctypes` smoke for M1; a headless libretro host plus a manual RetroArch game matrix for M2; GPUI audio/video/input and state/rewind round trips for M3. A faster or prettier frontend never overrides the existing correctness authority.

## Deliberate boundaries

- Mid-line raster effects are not modelled; layers compose at HBlank.
- Wireless/RFU has no transport in Miyu; the Dolphin JoyBus path is the connectivity item.
- Foreign savestate/PNG state/extdata formats, foreign `.mvl` logs and foreign frontend configuration are out of scope; any Miyu-native screenshot/state/video format is documented as such. PNG screenshots are planned; foreign PNG state formats are not.
- A full typed Lua object model/LuaJIT environment and `socket`/`image`/`input`/`canvas`/debugger objects are long-term Lua work, not prerequisites for the frontend milestones.
- Legacy Miyu RTC trailers (`RTC1` 24 B, `MB1` 20 B) are no longer read or written; there is one RTC save layout.
