# Architecture and code conventions

Miyu is split into a hardware layer, host-facing features and thin command-line tools. Dependencies point upward; hardware code never imports a feature or the CLI.

## Directory map

| Path | Responsibility |
| --- | --- |
| `src/core.zig`, `src/model.zig`, `src/root.zig` | `miyu-core` machine union/lifecycle, model and firmware identity (`Model`, known BIOS digests/checksums, header detection), and the `miyu` public re-export surface. |
| `src/snapshot.zig` | Versioned machine snapshot wire format (v1), validation and restore; RTC battery trailer layouts live in `gba/rtc.zig`/`gb/rtc.zig`. |
| `src/gb.zig`, `src/gb/` | GB/GBC bus facade; PPU, timer, serial, DMA, RTC, SGB blocks; 48 built-in colour presets. |
| `src/gba.zig`, `src/gba/` | GBA bus facade; BIOS HLE, DMA, timers, SIO, saves, audio, RTC, idle policy, video; `register_map.zig` holds MMIO offsets and scanline geometry; `ereader/` holds the device, scanner and dot-code modules; `video/` holds background, cache, effects, object and per-pixel capture. |
| `src/gba/cartridge/`, `src/cartridge/` | GBA cartridges (VFame, multicart, Matrix Memory, AGB Print); shared mappers and cartridge devices (camera, GPIO sensors, MBC7, printer). |
| `src/cpu/` | CPU interpreters: `arm7tdmi.zig` (GBA) and `sm83.zig` (GB/GBC). |
| `src/audio.zig` | Shared PSG clocked at half-dot resolution plus GBA FIFO, SOUNDBIAS DAC grid and PCM ring (8,000–192,000 Hz, default 48 kHz). |
| `src/debugger/` | `debugger.zig` facade/state (breakpoints, watchpoints, step/run), `disasm.zig`, `condition.zig`, `stack.zig`, `registers.zig`, `memory.zig`, `symbols.zig`, `hook.zig`, transport-agnostic `gdb_stub.zig`, and `gdb_tcp.zig` transport. |
| `src/host/` | Host-only utilities: `config.zig` facade plus `config/{ini,gba,gb,tests}.zig` per-title overrides, `log.zig` categorized logger, `paths.zig` portable directory resolver. No emulation dependency except documented config apply hooks. |
| `src/features/` | Stateful host features on `Core`: `cheats/` (set, codec, engine, crypto, files), `session/` (session, slots, rewind, input), `link/` (GB/GBA link, multiplayer), and `search.zig`. |
| `src/format/`, `src/media/` | Patches, SharkPort exchange, GBX v1.0 footer and PNG codec; WAV/AVI recorders and optional external-encoder MP4/WebM capture. |
| `src/script/` | Optional Lua 5.4 host: `host.zig` facade and lifecycle, `api/{ctx,emu,memory,system,state,storage}.zig`, `image.zig`, `memory.zig`, embedded preludes and C shim; only linked by `miyu`. |
| `src/frontend/` | Headless libretro core adapter over the C ABI: lifecycle/load/run, AV/environment/input callbacks, battery/RTC memory, serialize snapshots and core options; pure pad-map/pixel-conversion helpers. |
| `include/miyu.h`, `src/c_api.zig`, `tests/` | Versioned C ABI v1: handles, ROM/BIOS, frames, keys, PCM, errors, save kinds/battery images, snapshots, RTC, e-Reader queue, host device inputs and log callbacks; installed shared `miyu` and static `miyu_static` libraries; C smoke consumer. C ABI libraries use `ReleaseSafe` when the rest of the build is Debug so host runtimes (ctypes/libretro) do not overflow their stacks on large `Core` union checks; explicit Release modes win. |
| `src/cli/` | Headless argument parsing, cheat preparation, persistence helpers, benchmark/regression/suite runners. |
| `src/tests/` | Cross-module regression tests that use the public package entry (integration, GBA probes, devices, video, replay). |
| `vendor/lua/` | Unmodified Lua 5.4.8 sources, linked only by `miyu`, never by `miyu-core`. |

## Ownership and dependency direction

1. `core.zig` owns the runtime machine union and lifecycle; it must not import `features/`, `host/`, `debugger/`, `media/`, `script/` or `cli/`. `model.zig` is pure identity/firmware data and imports no hardware.
2. `gb.zig` and `gba.zig` own mutable hardware state; pure hardware helpers live beside them, and snapshot field names and wire order are explicit in `snapshot.zig`. Transient host-only fields stay out of the wire and are rebuilt on restore.
3. Features borrow a `*Core` and never hide a second copy of machine state; a feature with persistent state owns it in its own struct and documents reset behaviour.
4. `media/` consumes public output (`Frame`, `drainAudio`) and has no CLI or Lua dependency. `debugger/` reads machine state via `Core`/`Debugger`.
5. `script/host.zig` is the `Script` facade; Lua-aware code lives in `script/host.zig`, `script/api/*.zig`, `script/image.zig` and `script/memory.zig`. It reads/writes through `script/memory.zig`/`debugger/` and must never be imported by `miyu-core`. `callbacks.lua`/`stdlib.lua`/`storage.lua` hold embedded preludes.
6. `root.zig` is the only public re-export surface. CLI code may import `miyu`; library code imports sibling files directly.
7. Host configuration/logging/path code belongs under `host/`; hardware modules must not import it except where a feature applies host input at the API boundary.

## Naming and comments

- Files use lower_snake; types PascalCase (`GameBoy`, `GameBoyAdvance`, `Timing`, `Debugger`); functions camelCase; fields/locals snake_case; prefer domain words over abbreviations. Names such as `next_fetch`, `prefetch_credit`, `pipeline_active`, `first_wait`, `seq_wait`, `sram_wait`, `timing_debt`, `game_code` and `header_crc` are intentional.
- Use `register_map.zig` names (`iflag`, `vcount`, `capture_latch_line`) instead of raw MMIO offsets or scanline numbers in hot bus code; import modules through top-level typed aliases rather than inline `@import` in field/signature types.
- Every module opens with a `//!` summary: what it models, ownership, key invariants and observable approximations. Public declarations have `///` comments in complete sentences covering units, side effects, ranges, ownership and errors.
- Inline comments explain why or which hardware quirk applies, not what the next line does; keep them in English and describe current behaviour. Mention hardware references only when they aid verification.
- Keep one blank line between declarations and logical blocks; group related constants and types together; no trailing whitespace or runs of blank lines. `zig fmt` owns code layout; comments should still follow the same rhythm.
- Tests use behaviour sentences, not implementation or bug numbers. Module tests live beside their source (`gba/tests.zig`, `gb/tests.zig`, `debugger/tests.zig`, `script/tests.zig`, `host/config/tests.zig`); cross-module tests live under `src/tests/`.
- Modern Zig is used deliberately: `comptime` dispatch for CPU modes and register maps, typed modules and `@import` aliases, `@branchHint(.unlikely)` only on measured cold paths, explicit-width snapshot fields, and no unmeasured `@prefetch`/SIMD/`inline` changes. Benchmark commands and current notes live in [verification.md](verification.md); record new A/B results there.

## Adding a feature

1. Put pure hardware behaviour under the matching machine directory and add a regression test beside it (or in `src/tests/` if it spans machines).
2. Add host-facing APIs to `root.zig` only after the hardware layer is independent; export one clear name rather than an alias with a historical name.
3. Bump `src/snapshot.zig` when a persistent field changes the wire layout; add a round-trip test and explicit old-version rejection. The snapshot format version is independent of `MIYU_ABI_VERSION`; it is currently v1 (reset when the C ABI exposed snapshots; earlier files are rejected, no migration). Host-local hints/configuration (`Save.inferred`/`ambiguous`, `Rtc.host_clock`, DMG tints, instruction pipeline cache, affine latch and DMA transient tracking) stay out of the wire and are documented as such.
4. Update [README.md](../README.md)/[README.zh-CN.md](../README.zh-CN.md), [CHANGELOG.md](../CHANGELOG.md) and [verification.md](verification.md) when user-visible behaviour, formats or coverage change; keep [roadmap.md](roadmap.md) current.
5. Keep third-party code under `vendor/` unchanged and update [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md).
