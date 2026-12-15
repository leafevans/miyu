# Architecture and code conventions

Miyu is split into a hardware layer, host-facing features, and thin command-line tools. Dependencies point upward; hardware code never imports a feature or the CLI.

## Directory map

| Path | Responsibility |
| --- | --- |
| `src/core.zig`, `src/root.zig` | `miyu-core` machine union/snapshot facade; `miyu` package re-exports the optional features. |
| `src/gb.zig`, `src/gb/` | GB/GBC bus facade and PPU, timer, serial, DMA, RTC, SGB blocks. |
| `src/gba.zig`, `src/gba/` | GBA bus facade and CPU-side peripheral blocks: BIOS HLE, DMA, timers, SIO, save hardware, video. |
| `src/gba/cartridge/` | GBA-specific unlicensed cartridges: VFame and 64 MiB multicart. |
| `src/cartridge/` | Cartridge mappers and devices shared by GB/GBA (camera, RTC/clock mappers, MBC7, printer, GPIO sensors). |
| `src/cpu/` | SM83 and ARM7TDMI interpreters. |
| `src/audio.zig` | Shared PSG/Direct Sound mixing and the stereo PCM ring (runtime-configurable 8,000–192,000 Hz, default 48 kHz). |
| `src/debugger/` | Register/step debugger, ELF symbols, GDB RSP stub (`gdb.zig`) and loopback TCP server (`gdb_server.zig`). |
| `src/media/` | WAV audio and uncompressed AVI video recorders. |
| `src/script/` | Optional Lua 5.4 host (`host.zig`), raw memory domains (`memory.zig`), embedded Lua preludes (`callbacks.lua`, `stdlib.lua`), and the translated C-header shim (`lua_c.h`). |
| `src/features/` | Stateful host features built on `Core`: sessions, slots, rewind, cheats and cheat-file parsers (`cheat_files.zig`), input, link/multiplayer, search. |
| `src/format/`, `src/state.zig` | File formats (patches, save exchange), the versioned snapshot wire format, and RTC battery trailer layouts in `gba/rtc.zig`/`gb/rtc.zig`. |
| `src/cli/` | Headless argument parsing, persistence helpers, regression/benchmark runners. |
| `src/tests/` | Cross-module regression tests that need the public package entry. |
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
- Types are PascalCase, functions/methods are camelCase, fields and locals are snake_case. Avoid abbreviations when a domain word is clearer (`state`, `tableKey`, `saveInfo`).
- Every module opens with a `//!` summary: what it models, ownership, key invariants, and approximations that affect observable behavior.
- Public declarations have `///` comments in complete sentences. Explain units, side effects, valid ranges, ownership, and error conditions.
- Inline comments explain why, hardware quirks, and upstream references; do not repeat what the next line obviously does.
- Keep provenance in module/CHANGELOG docs where it helps verification. Comments should describe current behavior rather than promise parity with another implementation.
- Tests use behavior sentences (`"Lua memory domains expose GBA raw ranges and metadata"`), not implementation or bug numbers.

## Adding a feature

1. Put pure hardware behavior under the matching machine directory and add a regression test beside it (or in `src/tests/` if it spans machines).
2. Add host-facing APIs to `root.zig` only after the hardware layer is independent.
3. Bump the explicit snapshot version in `src/state.zig` when a persistent field changes the wire layout; add a round-trip test and keep old-version rejection explicit.
4. Document user-visible behavior in `README.md`/`README.zh-CN.md`, `CHANGELOG.md`, and `docs/verification*.md` when verification counts or coverage change.
5. Keep third-party code under `vendor/` unchanged and update `THIRD_PARTY_NOTICES.md`.
