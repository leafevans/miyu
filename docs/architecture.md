# Architecture and code conventions

Miyu is split into a hardware layer, host-facing features, and thin command-line tools. Dependencies point upward; hardware code never imports a feature or the CLI.

## Directory map

| Path | Responsibility |
| --- | --- |
| `src/core.zig`, `src/root.zig` | `miyu-core` machine union/snapshot facade; `miyu` package re-exports the optional features. |
| `src/gb.zig`, `src/gb/` | GB/GBC bus facade and PPU, timer, serial, DMA, RTC, SGB blocks; `gb/color_presets.zig` holds the 48 built-in 12-shade color presets. |
| `src/gba.zig`, `src/gba/` | GBA bus facade and peripheral blocks: BIOS HLE, DMA, timers, SIO, save hardware, audio, RTC, idle-loop policy, e-Reader card/scanner, video and `video/` compositors. `register_map.zig` holds the shared MMIO offsets and scanline geometry constants. |
| `src/gba/cartridge/` | GBA cartridge implementations: VFame, 64 MiB multicart bank window, Matrix Memory remapping and the AGB Print ROM-tail ring. |
| `src/cartridge/` | Mapper tables, header-CRC clock/huC3 helpers and cartridge devices: camera, GPIO sensors, MBC7 and printer. |
| `src/cpu/` | SM83 and ARM7TDMI interpreters. |
| `src/audio.zig` | Shared GB/GBA PSG with GBA FIFO mixing, SOUNDBIAS internal DAC grid/resampling and the stereo PCM ring (runtime-configurable 8,000–192,000 Hz, default 48 kHz); `gba/audio.zig` is the GBA register/FIFO front end. |
| `src/debugger/` | Register/step debugger, ELF symbols, GDB RSP stub (`gdb.zig`) and loopback TCP server (`gdb_server.zig`). |
| `src/media/` | WAV audio and uncompressed AVI video recorders. |
| `src/script/` | Optional Lua 5.4 host (`host.zig`), raw memory domains (`memory.zig`), embedded Lua preludes (`callbacks.lua`, `stdlib.lua`), and the translated C-header shim (`lua_c.h`). |
| `src/features/` | Stateful host features built on `Core`: config, sessions, slots, rewind, cheats/cheat files, cipher tables (`cheat_crypto.zig`), input, link/multiplayer and search. |
| `src/format/`, `src/state.zig` | File formats (patches, save exchange, `gbx.zig` GBX v1.0 metadata footer), the versioned snapshot wire format, and RTC battery trailer layouts in `gba/rtc.zig`/`gb/rtc.zig`. |
| `src/cli/` | Headless argument parsing, persistence helpers, regression/benchmark runners. |
| `src/tests/` | Cross-module regression tests that need the public package entry (`integration.zig`, GBA probes in `gba_checks.zig`, devices, video and replay tests). |
| `vendor/lua/` | Unmodified official Lua 5.4.8 sources used only by the `miyu` module, never by `miyu-core`. |

## Ownership and dependency direction

1. `core.zig` owns the runtime machine union and state transitions. It must not import `features/`, `debugger/`, `media/`, `script/`, or `cli/`.
2. `gb.zig` and `gba.zig` own mutable hardware state. Pure hardware helpers live beside them; snapshot field names are explicit in `state.zig`.
3. Features borrow a `*Core`; they do not hide a second copy of machine state. A feature that needs persistent state owns it in its own struct and documents how it is reset.
4. `media/` consumes public output (`Frame`, `drainAudio` samples) and has no dependency on CLI or Lua. `debugger/` reads machine state via `Core`/`Debugger` and never reaches into unrelated feature modules.
5. `script/host.zig` is the only Lua-aware Zig module. It reads/writes through `script/memory.zig` and `debugger/debug.zig`; `callbacks.lua` and `stdlib.lua` hold the callback manager/frame hook and the `C`/`system`/`util`/`console` prelude, embedded with `@embedFile`.
6. `root.zig` is the only public re-export surface. CLI code may import `miyu` but library code must import sibling files directly.

## Naming and comments

- Files use lower_snake names (`script/host.zig`, `script/memory.zig`); directories name subsystems (`debugger/`, `media/`, `script/`).
- Types are PascalCase, functions/methods are camelCase, fields and locals are snake_case. Avoid abbreviations when a domain word is clearer (`state`, `tableKey`, `saveInfo`). Use `register_map.zig` names (`iflag`, `vcount`, `capture_latch_line`) instead of raw GBA MMIO offsets or scanline numbers in hot bus code; import modules through top-level aliases rather than inline `@import` in field/signature types.
- Every module opens with a `//!` summary: what it models, ownership, key invariants, and approximations that affect observable behavior.
- Public declarations have `///` comments in complete sentences. Explain units, side effects, valid ranges, ownership, and error conditions.
- Inline comments explain why, hardware quirks, and upstream references; do not repeat what the next line obviously does.
- Keep provenance in module/CHANGELOG docs where it helps verification. Comments should describe current behavior rather than restate reference behavior.
- Tests use behavior sentences (`"Lua memory domains expose GBA raw ranges and metadata"`), not implementation or bug numbers. Module-level regression tests live beside their source (`audio.zig`, `gba/tests.zig`, `gb/tests.zig`) or under `src/tests/` when they span public modules; helpers share the subsystem's `tests.zig`.
- Modern Zig features are used deliberately: `comptime` dispatch for CPU/instruction modes and register maps, `@branchHint(.unlikely)` only on strongly biased cold paths (GB OAM-DMA blocking, GBA DMA completion) after measuring, and explicit-width integer packing for snapshot wire fields. Do not add `@prefetch`/SIMD or unmeasured `inline` changes without an A/B performance result; record current anchors in [performance.md](performance.md).

## Adding a feature

1. Put pure hardware behavior under the matching machine directory and add a regression test beside it (or in `src/tests/` if it spans machines).
2. Add host-facing APIs to `root.zig` only after the hardware layer is independent.
3. Bump the explicit snapshot version in `src/state.zig` when a persistent field changes the wire layout; add a round-trip test and keep old-version rejection explicit. Host-local hints/configuration (for example `Save.inferred`/`ambiguous`, `Rtc.host_clock`, DMG tints) stay out of the wire and are documented as such.
4. Document user-visible behavior in `README.md`/`README.zh-CN.md`, `CHANGELOG.md`, and `docs/verification.md` when verification counts or coverage change.
5. Keep third-party code under `vendor/` unchanged and update `THIRD_PARTY_NOTICES.md`.
