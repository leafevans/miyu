# Architecture and code conventions

Miyu is split into a hardware layer, host-facing features and thin command-line tools. Dependencies point upward; hardware code never imports a feature or the CLI.

## Directory map

| Path | Responsibility |
| --- | --- |
| `src/core.zig`, `src/root.zig` | `miyu-core` machine union and snapshot facade; `miyu` package re-exports the optional features. |
| `src/gb.zig`, `src/gb/` | GB/GBC bus facade; PPU, timer, serial, DMA, RTC, SGB blocks; 48 built-in colour presets. |
| `src/gba.zig`, `src/gba/` | GBA bus facade; BIOS HLE, DMA, timers, SIO, saves, audio, RTC, idle policy, e-Reader, video; `register_map.zig` holds MMIO offsets and scanline geometry. |
| `src/gba/cartridge/`, `src/cartridge/` | GBA cartridges (VFame, multicart, Matrix Memory, AGB Print); shared mappers and cartridge devices (camera, GPIO sensors, MBC7, printer). |
| `src/cpu/`, `src/audio.zig` | SM83 and ARM7TDMI interpreters; shared PSG plus GBA FIFO, SOUNDBIAS DAC grid and PCM ring (8,000–192,000 Hz, default 48 kHz). |
| `src/debugger/`, `src/media/`, `src/script/` | Debugger, ELF symbols, GDB RSP and loopback server; WAV/AVI recorders and optional external-encoder MP4/WebM capture; optional Lua 5.4 host, memory domains, preludes, image userdata and C shim. |
| `src/features/` | Stateful host features on `Core`: config, sessions/slots/rewind, cheats and cheat files, cipher tables, input, link/multiplayer, search. |
| `src/format/`, `src/state.zig` | Patches, save exchange, GBX v1.0 footer, zero-dependency PNG codec; versioned snapshot wire format; RTC battery trailer layouts in `gba/rtc.zig`/`gb/rtc.zig`. |
| `src/paths.zig` | Portable/user config, data and cache directory resolver (`MIYU_HOME`, `MIYU_*_DIR`, platform defaults); no core dependency. |
| `src/log.zig` | Categorized, level-filtered host logger with optional callback sink; used by the CLI and available to embedders, no core dependency. |
| `include/miyu.h`, `src/c_api.zig`, `tests/` | Versioned C ABI v1 (handles, ROM/BIOS, frames, keys, PCM, errors, save kinds/battery images, snapshots, RTC, e-Reader queue, host device inputs and log callbacks); installed shared `miyu` and static `miyu_static` libraries; C smoke consumer. |
| `src/frontend/` | Headless libretro core adapter over the C ABI: lifecycle/load/run, AV/environment/input callbacks, battery/RTC memory, serialize snapshots and core options; pure pad-map/pixel-conversion helpers. |
| `src/cli/` | Headless argument parsing, cheat preparation, persistence helpers, benchmark/regression/suite runners. |
| `src/tests/` | Cross-module regression tests that use the public package entry (integration, GBA probes, devices, video, replay). |
| `vendor/lua/` | Unmodified Lua 5.4.8 sources, linked only by `miyu`, never by `miyu-core`. |

## Ownership and dependency direction

1. `core.zig` owns the runtime machine union and state transitions; it must not import `features/`, `debugger/`, `media/`, `script/` or `cli/`.
2. `gb.zig` and `gba.zig` own mutable hardware state; pure hardware helpers live beside them, and snapshot field names are explicit in `state.zig`.
3. Features borrow a `*Core` and never hide a second copy of machine state; a feature with persistent state owns it in its own struct and documents reset behaviour.
4. `media/` consumes public output (`Frame`, `drainAudio`) and has no CLI or Lua dependency. `debugger/` reads machine state via `Core`/`Debugger`.
5. `script/host.zig` is the only Lua-aware Zig module; it reads/writes through `script/memory.zig` and `debugger/debug.zig`. `callbacks.lua`/`stdlib.lua` hold embedded preludes.
6. `root.zig` is the only public re-export surface. CLI code may import `miyu`; library code imports sibling files directly.

## Naming and comments

- Files use lower_snake; types PascalCase; functions camelCase; fields/locals snake_case; prefer domain words over abbreviations.
- Use `register_map.zig` names (`iflag`, `vcount`, `capture_latch_line`) instead of raw MMIO offsets or scanline numbers in hot bus code; import modules through top-level aliases rather than inline `@import` in field/signature types.
- Every module opens with a `//!` summary: what it models, ownership, key invariants and observable approximations. Public declarations have `///` comments in complete sentences covering units, side effects, ranges, ownership and errors.
- Inline comments explain why or which hardware quirk applies, not what the next line does; keep them in English and describe current behaviour. Mention hardware references only when they aid verification.
- Tests use behaviour sentences, not implementation or bug numbers. Module-level tests live beside their source (`audio.zig`, `gba/tests.zig`, `gb/tests.zig`); cross-module tests live under `src/tests/`.
- Modern Zig is used deliberately: `comptime` dispatch for CPU modes and register maps, `@branchHint(.unlikely)` only on measured cold paths, explicit-width snapshot fields, and no unmeasured `@prefetch`/SIMD/`inline` changes. Benchmark commands and current notes live in [verification.md](verification.md); record new A/B results there.

## Adding a feature

1. Put pure hardware behaviour under the matching machine directory and add a regression test beside it (or in `src/tests/` if it spans machines).
2. Add host-facing APIs to `root.zig` only after the hardware layer is independent.
3. Bump `src/state.zig` when a persistent field changes the wire layout; add a round-trip test and explicit old-version rejection. The snapshot format version is independent of `MIYU_ABI_VERSION`; it is currently v1 (reset when the C ABI exposed snapshots; earlier files are rejected, no migration). Host-local hints/configuration (`Save.inferred`/`ambiguous`, `Rtc.host_clock`, DMG tints) stay out of the wire and are documented as such.
4. Update [README.md](../README.md)/[README.zh-CN.md](../README.zh-CN.md), [CHANGELOG.md](../CHANGELOG.md) and [verification.md](verification.md) when user-visible behaviour, formats or coverage change; keep [roadmap.md](roadmap.md) current.
5. Keep third-party code under `vendor/` unchanged and update [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md).
