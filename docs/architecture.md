# Architecture and code conventions

Miyu is layered: hardware models sit at the bottom, host-facing features and tooling above. Dependencies point upward; hardware code never imports a feature or the CLI. Style, checks and review rules live in [CONTRIBUTING.md](../CONTRIBUTING.md); formats, tests and limits live in [verification.md](verification.md).

## Directory map

| Path | Responsibility |
| --- | --- |
| `src/core.zig`, `src/model.zig`, `src/root.zig` | `miyu-core` machine union and lifecycle; model/firmware identity (known BIOS digests and checksums, header detection); public re-export surface. |
| `src/snapshot.zig` | Versioned machine snapshot wire format (v3; v1/v2 readable), validation and restore; RTC trailer layouts live beside their hardware (`gba/rtc.zig`, `gb/rtc.zig`). |
| `src/gb.zig`, `src/gb/` | GB/GBC bus facade; PPU, timer, serial, DMA, RTC and SGB blocks; 48 built-in colour presets. |
| `src/gba.zig`, `src/gba/` | GBA bus facade; BIOS HLE, DMA, timers, SIO, saves, audio, RTC, idle policy and video. `register_map.zig` holds MMIO offsets and scanline geometry; `ereader/` and `video/` are submodules. |
| `src/gba/cartridge/`, `src/cartridge/` | GBA cartridges (VFame, multicart, Matrix Memory, AGB Print); shared mappers and cartridge devices (camera, GPIO sensors, MBC7, printer). |
| `src/cpu/` | CPU interpreters: `arm7tdmi.zig` (GBA) and `sm83.zig` (GB/GBC). |
| `src/audio.zig` | Shared PSG clocked at half-dot resolution, GBA FIFO, SOUNDBIAS DAC grid and PCM ring. |
| `src/debugger/` | Debugger facade/state, disassembly, conditions, stack/registers/memory, symbols, execution hooks, transport-agnostic `gdb_stub.zig` and `gdb_tcp.zig`. |
| `src/host/` | Host-only utilities: `config.zig` plus `config/{ini,gba,gb,tests}.zig`, `log.zig`, `paths.zig`. |
| `src/features/` | Stateful host features on `Core`: `cheats/`, `session/` (slots, rewind, input), `link/`, `search.zig`. |
| `src/format/`, `src/media/` | Patches, SharkPort exchange, GBX footer and PNG codec; WAV/AVI recorders and optional external-encoder MP4/WebM capture. |
| `src/script/` | Optional Lua 5.4 host: `host.zig` facade, `api/` modules, `image.zig`, `memory.zig`, embedded preludes and C shim; linked only by `miyu`. |
| `src/frontend/` | Headless libretro core adapter over the C ABI: lifecycle/load/run, AV/environment/input callbacks, battery/RTC memory, snapshots and core options. |
| `include/miyu.h`, `src/c_api.zig`, `tests/` | Versioned C ABI v1: handles, ROM/BIOS, frames, keys, PCM, saves/RTC, snapshots, e-Reader/host devices and log callbacks; installed shared `miyu` and static `miyu_static`; C smoke consumer. C ABI libraries build as `ReleaseSafe` when the rest of the build is Debug; explicit Release modes win. |
| `src/cli/` | Headless argument parsing, cheat preparation, persistence helpers and benchmark/regression/suite runners. |
| `src/tests/` | Cross-module regression tests that use the public package entry. |
| `vendor/lua/` | Unmodified Lua 5.4.8 sources, linked only by `miyu`, never by `miyu-core`. |
| `desktop/` | Standalone Rust/**CPUI 0.4** desktop frontend over the C ABI (Windows-only, x86_64): dynamic `miyu.dll` bridge, CPU-rendered immediate-mode UI, full-window nearest-neighbour RGBA blit, emulation/audio/input worker thread, WinMM audio + 0.25×–12× windowed-sinc resampling, settings/library, ten-language i18n, embedded HarmonyOS Sans SC + Maple Mono + Instrument Serif fonts, native file dialogs, responsive views. No GPUI/D3D dependency; not part of `zig build`; no Zig module imports it; README carries the screenshots. |

## Ownership and dependency direction

1. `core.zig` owns the runtime machine union and lifecycle; it must not import `features/`, `host/`, `debugger/`, `media/`, `script/` or `cli/`. `model.zig` is pure identity/firmware data and imports no hardware.
2. `gb.zig` and `gba.zig` own mutable hardware state; pure helpers live beside them, and snapshot field names and wire order are explicit in `snapshot.zig`. Transient host-only fields stay out of the wire and are rebuilt on restore.
3. Features borrow a `*Core` and never hide a second copy of machine state; a feature with persistent state owns it in its own struct and documents reset behaviour.
4. `media/` consumes public output (`Frame`, `drainAudio`) and has no CLI or Lua dependency. `debugger/` reads machine state through `Core`/`Debugger`.
5. `script/host.zig` is the `Script` facade; Lua-aware code lives under `script/` and must never be imported by `miyu-core`. `callbacks.lua`/`stdlib.lua`/`storage.lua` hold the embedded preludes.
6. `root.zig` is the only public re-export surface. CLI code may import `miyu`; library code imports sibling files directly.
7. Host config, logging and path code belongs under `host/`; hardware modules must not import it except where a feature applies host input at the API boundary.
8. `desktop/` is a separate Cargo crate that talks to the emulator only through the C ABI (runtime-loaded `miyu.dll`). It must not import Zig internals, and Zig modules must not depend on it.

## Zig API contracts

- `Core.init(model, rom)` borrows the ROM. `step()` advances one instruction/wait step and `runFrame()` runs to the next frame boundary. `Frame.pixels` borrows BGR555 (`rgb24(out)` expands it) and is valid until the next step; frames are 160×144 (GB/GBC), 240×160 (GBA) or 256×224 (SGB, with the Game Boy window at 48, 40).
- `Core.reset(allocator, now)` keeps ROM, battery/RTC, accessories and host-provided GB device state.
- `Core.setKeys(mask)` is active-high with bits 0..9 = A, B, Select, Start, Right, Left, Up, Down, R, L (the `MIYU_KEY_*` values in `include/miyu.h`); `--input FRAME:hexmask` uses the same order.
- `Core.drainAudio(out)` returns interleaved stereo `i16` at the configured rate (48 kHz default; `setAudioSampleRate` accepts 8,000–192,000 Hz). GBA PSG/FIFO mixing uses a SOUNDBIAS-dependent DAC grid and resamples to the host rate.
- `Core.saveSize()`/`writeSave(out, now)`/`loadSave(data, now)` use raw battery bytes plus the standard RTC trailer; `batterySize()`/`readBattery()`/`writeBattery()` cover raw bytes; `setSaveKind` selects the chip. Snapshot, save and RTC details are in [verification.md](verification.md).

## Adding a feature

1. Put pure hardware behaviour under the matching machine directory and add a regression test beside it (or in `src/tests/` if it spans machines).
2. Add host-facing APIs to `root.zig` only after the hardware layer is independent; export one clear name.
3. Bump `src/snapshot.zig` when a persistent field changes the wire layout, with a round-trip test and explicit old-version handling. The snapshot format version is independent of `MIYU_ABI_VERSION` and is currently v3: v2 writes in-flight GBA DMA internal state (`Channel.intern`, `glitch`, shared `rom_addr`/`rom_used`), and v3 appends the GB MBC6 external flash payload (one presence byte, then 1 MiB when a caller-owned flash buffer is attached). Decode still accepts v1 (old reconstructed DMA approximation) and v2; a v3 flash payload requires an attached flash buffer and leaves it untouched on v1/v2 or no-flash states. Host-local hints and configuration (`Save.inferred`/`ambiguous`, `Rtc.host_clock`, DMG tints, pipeline cache and affine latch) stay out of the wire.
4. Update the docs affected by the change: [README.md](../README.md)/[README.zh-CN.md](../README.zh-CN.md) for the user-facing surface, [CHANGELOG.md](../CHANGELOG.md) under Unreleased, [verification.md](verification.md) for formats, coverage or limits, and [tools/README.md](../tools/README.md) for tools, and [desktop/README.md](../desktop/README.md) for the desktop UI.
5. Keep third-party code under `vendor/` unchanged and update [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md).
