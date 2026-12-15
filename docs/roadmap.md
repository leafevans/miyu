# Roadmap

[Miyu](../README.md) · [Verification and formats](verification.md) · [Architecture](architecture.md)

This page lists work Miyu has not finished yet, ordered by Miyu-first priorities: performance headroom first, then correctness and trust, user-facing workflows, ecosystem and integration. **The current focus is finishing Debugger P1 and developer tooling; performance results and the remaining r94 follow-up are tracked in the Performance section.** It replaces the former parity gap report; the implemented surface is summarised in the [README](../README.md), and formats and verification details live in [verification.md](verification.md). Nothing here is a dated release promise, and gaps are not framed against other emulators.

## Priorities at a glance

| Priority | Focus | Why it comes first |
| --- | --- | --- |
| P0 | **Performance optimization** (GB/GBC core and PPU, GBA PPU blending, GBA CPU/bus), then save/RTC and core accuracy, debugger basics, logging and config | Current focus is measurable runtime headroom; then persistence and failures must be predictable and observable. |
| P1 | Lua completeness, cheats and search, formats and tooling | Turns the core into a usable automation and testing platform. |
| P2 | Link transports and the integration API | Lets other applications and hosts embed Miyu without Zig-specific glue. |

## Performance optimization

**Current focus.** Optimize the measured hot paths first, with the same correctness gate as any core change. Add ROM workload baselines to [performance.md](performance.md) using the built-in `zig build measure -Doptimize=ReleaseFast -- <model> <rom> <warmup> <frames>` harness; keep comparisons internal and product anchors Miyu-only.

**Progress (2026-12-15):** the GBA auto-idle detector now skips register-stable VCOUNT/KEYINPUT polling waits (multiple loops per routine, scanline/keypad wake, bounded volatile retries and a failed-target cache); GB HALT batching no longer refuses a VBlank-only wait merely because IE bit1 is set while STAT enables no source. A/B: GBA blend ~21× faster, `keyirq` ~15% faster and `2d-wrap` ~16% faster; GB/GBC acid2 ~3× faster. Auto-probing quiesces after 16 failed candidates before the first hit (reset/reconfigure restores it), and r94 startup is now ~4% slower — still the next profiling target. The correctness gate is unchanged.

**Next, in order:**

1. **Profile and pin baselines.** Re-measure the representative ROM set (GBA `keyirq`, `2d-wrap`, blend, r94 startup, square/FIFO audio; GB/GBC acid2) with alternating A/B order, several rounds, reported medians and ranges. Do not optimize from one noisy run.
2. **GBA CPU/bus hot loops.** r94 startup remains ~4% slower after the polling-idle pass, direct-mapped failure cache, idle-state field move, probe-failure budget and sequential-branch fast path; reduce remaining probe overhead and profile clear/copy loops before touching the instruction core. Keep the blend/keyirq/2d-wrap wins.
3. **GB/GBC core and PPU beyond HALT waits.** acid2 is now ~3× faster, but PPU pixel/scanline work, FIFO/sample paths and CPU/bus stepping still dominate; profile them next while keeping DMG/CGB modes and all accuracy suites unchanged.
4. **GBA PPU blending, re-scoped.** The visible blend fixture was polling-dominated, not draw-dominated; re-measure uncached draw cost before deciding whether blend/window loops still need work.
5. **Correctness gate for every optimization:** `zig build test-core`, Debug and ReleaseFast full tests, GBA cinema 3/3, GBA suite 6,990/6,998, GB suites (Mooneye 99 pass / 14 unsupported, Blargg 40 pass / 1 known fail, SameSuite 12 pass / 62 fail / 5 unsupported), and the 3600-frame stability run. Keep snapshot/state layout stable unless a change truly requires it.

**Do not optimize blindly:** the 2D-wrap and audio fixtures already lead the internal comparison; leave them alone. Prefer one hotspot per change and keep the speedup visible in the A/B numbers. New features resume after the performance pass.

## GBA core accuracy

**Implemented now:** ARM7TDMI/Thumb, WAITCNT timing, DMA with DMA3 capture and takeover open-bus, timers, IRQ, HLE BIOS (including SoftReset) and real BIOS boot, PSG/Direct Sound (8,000–192,000 Hz output, 48 kHz default), SRAM 32/64 KiB, EEPROM 512 B/8 KiB with overrides and fallbacks, lazy unmarked-save detection, `vbaBugCompat`, modes 0–5, sprites/windows/mosaic/blending/brightness/GREENSWAP, title overrides, sensors, Battle Chip Gate, Game Boy Player, VFame, 64 MiB multicarts and raw e-Reader cards, and automatic/configured idle-loop skipping. RTC saves use the standard 16-byte trailer.

**Priority note:** this is targeted backlog after the performance pass; work from concrete repros rather than a broad accuracy sweep.

**Next, in order:**

1. **Save and RTC correctness.** RTC enable remains marker/override driven. An ambiguous 64 KiB image defaults to Flash64 (use `--save-kind sram64`), and a later DMA probe can contradict the inferred chip, failing the exit write with `InvalidSaveSize`. Model Flash/EEPROM busy timing and DQ7/Q6 polling, and tighten tilt/e-Reader register details.
2. **CPU, PPU and bus edges.** Opposing-direction filter; PPU BG map/tile address wrap; GPIO readback/direction; HBlank/SIO/Misc timing edges; SOUNDBIAS resolution and sweep residual; AGB Print, debug registers and SWI 0x2A/0xD4; Matrix Memory mapper.
3. **Peripherals and conveniences.** Game Boy Player keypad input and the e-Reader photo scanner.

## GB / GBC / SGB core accuracy

**Implemented now:** SM83, the MBC1/2/3/5/30, MBC1M, MMM01, MBC6, M161, HuC1, HuC3, TAMA5 and MBC7 families, selected unlicensed boards, 26-entry header-CRC mapper overrides, CGB double speed, DMG compatibility on CGB, per-dot pixel FIFO, OAM/HDMA, VBlank STAT edges, selectable DMG tints with 144 GBC-compatibility and 46 SGB-preference colour tables, Game Boy Camera, GB Printer and Super Game Boy ICD2; public `Core` APIs for camera images, MBC7 tilt and printer pages; automatic model selection (`auto`: CGB/SGB/DMG from the cartridge header or known BIOS) and per-title model/palette/MBC overrides (reference numeric ids; explicit `--mapper` wins; forced overrides survive reset; MBC1M stays detection-only). MBC3 RTC saves use the standard 48-byte trailer; HuC3/TAMA5 keep 136/40-byte images.

**Priority note:** this is targeted backlog after the performance pass; work from concrete repros rather than a broad accuracy sweep.

**Next, in order:**

1. **Models, overrides and boards.** Additional MGB/AGB/SCGB/DMG0/CGB0/CGBE models; the 44 non-DMG presets and an SGB border toggle; GBX metadata.
2. **Timing and audio accuracy.** S-APU PCM mixing (envelope/state are tracked); PSG noise/high-pass mixer; DMG STAT-write IRQ quirk and sub-M-cycle bus timing; cartridge-bus open-bus decay; SGB per-scanline transfer capture; remaining MBC1M/MBC2/MBC7/RTC details; opposing-direction filter.
3. **Companion files.** GB cheat files (see below).

## Debugger

**Implemented now:** 32 address breakpoints with optional conditions, 16 write/read/access watchpoints (1–32 bytes; register/`value`/`address` conditions), a 256-entry access log, `next`/`finish`, heuristic stack traces, ARM/Thumb/SM83 disassembly, ELF32/ELF64 and `.sym` symbols, tracing, and a loopback TCP GDB server (`--gdb PORT`) with target XML, `g`/`G`/`p`/`P`, `m`/`M`, binary `X` writes, `Z0`–`Z4`, `watch`/`rwatch`/`awatch` stops, `vCont`, memory map, no-ack mode and Ctrl-C.

**Next, in order:**

1. An interactive CLI debugger and reverse execution.
2. Replace the heuristic stack scan with DWARF/CFI unwinding where useful; extend watchpoint coverage to DMA/PPU reads if a concrete need appears.
3. More condition operators (arithmetic, memory dereference) and GDB-side condition/agent-expression support.

## Lua scripting

**Implemented now (P0 complete):** vendored PUC Lua 5.4.8 with `emu` memory/bus access, keys, timing, metadata, registers, `checksum`, save get/set, reset, and buffered state. `saveStateBuffer([flags])` defaults to `ALL`; `loadStateBuffer(buffer[, flags[, timestamp]])` defaults to `29` (`ALL & ~SAVEDATA`), preserving current battery bytes/save kind and/or RTC when those flags are clear. Callback payloads and the ordered `start` → `keysRead` → `rumble` → `savedataUpdated` → `frame`/`on_frame` dispatch are in place; `reset` fires on reset. `storage:getBucket(name)` persists JSON-ish values under `<script dir>/miyu-storage/`, and script-directory `require` loads siblings. `C`/`system`/`util`/`console` are preloaded.

**Next, in order:**

1. A full typed object model and LuaJIT environment; `socket`, `image`, `input` and `canvas`; debugger objects; screenshots.
2. File/slot state APIs, `C.WATCHPOINT_TYPE`, `script.dir`/`script.path`, and honoring `name` in `load`.
3. Metadata and storage depth: replace hand-coded memory metadata; JSON-ish storage limitations (JSON null becomes an absent key, empty tables become `{}`, sparse numeric keys become string keys, no bucket deletion); `saveStateBuffer` cannot strip extdata or screenshots.

## Cheats and search

**Implemented now:** a GBA cheat engine with GS/AR/CodeBreaker/PARv3/Game Genie and GBA VBA code formats, conditionals, pointers, fills, increment/slide/button ops, static ROM patches and PARv3 static IO writes. `CheatFiles` imports `.cheats` text, `.cht` and EZ Flash CHT into named, toggleable sets (`.text`, `.libretro`, `.ezflash`); `--cheats FILE` merges enabled sets. `Search` scans bytes/halfwords/words and refines by changed/increased/decreased values.

**Next, in order:**

1. Execution hooks for GSA/AR-style breakpoint codes, conditional ROM patches and per-set runtime toggling in the CLI.
2. GB cheat files and EZ Flash GBK→UTF-8 name conversion; sidecar autoload.
3. Search: strings, guess, alignment and block selection, plus CLI and Lua exposure.

## Config, logging and overrides

**Implemented now:** override INI via `miyu.Config` / `--config FILE` for GBA `[override.XXXX]` (`savetype`, `hardware`, `idleLoop`; `--save-kind` wins) and GB `[gb.override.CRC32]` (`model` resolved before construction, `pal[0..11]` applied to the DMG palette, `mbc` mapped and applied before construction via `Core.initWithMbc`/`initIntoWithMbc`/`bootIntoWithMbc`; explicit `--mapper` wins, unknown ids fail `UnsupportedMbc`, forced overrides survive `Core.reset`, `MBC1M` stays detection-only). Explicit CLI `--model` wins over a configured model; `--palette` wins over configured palette. A logger does not exist. The CLI has no `--debug`, `--log-level`, `--frameskip` or `--version`.

**Next, in order:**

1. A logger with categories, levels and callbacks, and the missing CLI flags (`--log-level`, `--debug`, `--frameskip`, `--version`).
2. Extend the override INI where hardware support allows; portable directories and sidecar autoload.

## Formats and tooling

**Implemented now — Miyu-native formats:** MIYU v20 snapshots, MSL1 save slots (10 in-memory entries), and the MYM1 input movie (library; CLI `--input`). **Shared/standard formats:** raw battery saves, the standard 16-byte GBA / 48-byte GB MBC3 RTC trailer, `.cheats` text / `.cht` / EZ Flash CHT, the override INI, and the Lua subset. CLI outputs are P6 PPM, 16-bit WAV and uncompressed 24-bit BGR AVI; patches are IPS/UPS (reversible)/BPS; battery exchange is SPS/GSV only. `tools/` covers save/battery/exchange checks, the ROM suite, cinema image regression, stability and replay smoke tests.

**Explicitly not supported:** foreign savestates, PNG states and extdata; `.mvl` video logs; foreign frontend/Qt configuration files; a full typed Lua object model; XPS containers; zip/7z/rar ROM archives; GBX metadata; e-Reader PNG/photo scanning.

**Next, in order:**

1. PNG screenshots/states and a Lua image API; `.mvl`-style video logging; snapshot/format documentation kept in step with the wire format.
2. Archives (zip/7z/rar), GBX metadata, e-Reader image scanning, and sidecar autoload of patches/saves/cheats/symbols/states.
3. Tooling: keep the scripts Miyu-internal and make their JSON reports easy to consume from CI; deterministic replay and image regression for more fixtures.

## Link and integration API

**Implemented now:** local 2-player GB/GBC and 2–4-player GBA link, UART/JoyBus hooks, Battle Chip Gate and Game Boy Player; embedding is through Zig modules (`miyu-core` and `miyu`) plus the CLI.

**Next, in order:**

1. A Dolphin JoyBus TCP transport for GameCube connectivity; configurable port membership; instruction-granular GB link timing; UART/JoyBus/printer hooks on `Core`.
2. Bindings and host events: C ABI, Python bindings, event callbacks and an AV stream; public memory-block, register-metadata, layer and audio-channel enumeration; a design that can leave the synchronous single-threaded model where needed.

## Deliberate boundaries

- Mid-line raster effects are not modelled; layers compose at HBlank.
- Wireless/RFU has no transport in Miyu; the Dolphin JoyBus path is the connectivity item.
- Foreign savestate/PNG state/extdata formats, `.mvl` logs, foreign frontend configuration and a full typed Lua object model are explicitly out of scope; see the compatibility policy in [README](../README.md#compatibility) and [verification.md](verification.md#compatibility-policy).
- Legacy Miyu RTC trailers (`RTC1` 24 B, `MB1` 20 B) are no longer read or written; there is one RTC save layout.
