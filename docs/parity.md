# Miyu vs mGBA parity audit

[Miyu](../README.md) · [简体中文](parity.zh-CN.md) · [Verification and formats](verification.md)

Audit date: 2026-12-15. Miyu: working tree after `abfbd50` plus the corrections listed under [Recently corrected](#recently-corrected). mGBA baseline: HEAD `bd00240` (2026-12-13) in `.zig-cache/reference/mgba-src`.

This page answers one question: **apart from the frontend, what is Miyu still missing compared with mGBA?** It covers the emulation cores, host-facing feature modules, file formats, the CLI and the embedding API. Frontend-only behaviour (windows, menus, shaders, FFmpeg encoding, Qt tooling) is out of scope; see [Frontend-only scope](#frontend-only-scope).

## Short answer

Miyu's emulation cores are unusually close to mGBA for a project of this size. The ARM7TDMI/Thumb and SM83 cores, GBA bus/DMA/timer/IRQ/HLE BIOS, the GBA PPU feature set, the GB/GBC/SGB mapper families and most PPU/APU/timer/DMA behaviour, and the audio models were checked and found broadly aligned. What is missing is concentrated in the **host platform**: scripting object model, debugger and GDB server, cheat-file ecosystem, logging/configuration/overrides, state/screenshot tooling, archives, and the C ABI/libretro/Python integration that lets existing mGBA hosts adopt it. A second, smaller group is **format interoperability** (states, RTC battery trailers, PNG, `.mvl`, cheat files). The rest is a list of specific GBA/GB accuracy and peripheral-access differences, most of them edge cases.

| # | Domain | What is still missing | Severity | Practical impact |
| ---: | --- | --- | --- | --- |
| 1 | Integration / API | C ABI/libmgba, libretro core, Python bindings; event callbacks and AV stream; public memory-block, register-metadata, layer and audio-channel APIs; game-info and dynamic ROM/save lifecycle APIs | **High** for adoption | Existing mGBA, libretro and Python hosts need a new binding or port; generic debugger/monitor tooling cannot enumerate machine state. Not a hardware-emulation gap. |
| 2 | Lua scripting | mGBA's typed object model and LuaJIT compatibility; `storage`, `socket`, `image`, `input`, `canvas`; save-state flags, file/slot state APIs, `loadFile`/`autoloadSave`; most callback events and their arguments; `require` limited to the script directory | **High** | Only scripts limited to basic memory/key/frame operations port with small changes; most non-trivial mGBA Lua tooling fails or silently differs. |
| 3 | Debugger / GDB | No CLI debugger, stack traces, conditional/read/write watchpoints, full ARM/Thumb/SM83 disassembly or `.sym` symbols; the GDB stub has no listener, watchpoints, memory-map XML, binary writes or interrupt-while-running | **High** | No interactive debugging out of the box; a host can build a toy bridge around the codec but not match mGBA's GDB/debugger experience. |
| 4 | Cheats | No `.cheats`/libretro `.cht`/EZ Flash CHT parser, autoload, named toggleable sets, autodetect, execution hooks or host/CLI/Lua wiring; one flat in-memory set | **High** | Users cannot import or manage mGBA cheat libraries; hook-based codes silently do nothing; the shipped CLI has no cheat feature at all. |
| 5 | Config, logging, overrides, CLI | No logger, config/override files, runtime per-title overrides; fixed 19-flag CLI without `--cheats`, `--debug`, `--gdb`, `--log-level`, `--frameskip`, `--config` or `--version` | **High** | Failures are opaque (no core warnings); save type/hardware/idle-loop behaviour is fixed at build time; mGBA-style headless automation cannot be reproduced. |
| 6 | Formats / interoperability | Save states are Miyu v19 only; RTC-bearing battery saves use Miyu trailers; no zip/7z archives, PNG screenshots/states, mGBA `.mvl`, or mGBA cheat files | **Medium-High** | States, RTC saves, zipped ROMs, PNG state inspection and cheat files cannot be exchanged with mGBA tools. Plain raw battery saves and IPS/UPS/BPS patches are fine. |
| 7 | States, slots, screenshots, video logs | 10 in-memory slots with custom `MSL1`; no state flags/extdata/screenshots/files; no PNG image API; no video logger (CLI writes PPM, WAV, AVI only) | **Medium-High** | No persisted previews, PNG state inspection or deterministic video-log capture/replay. |
| 8 | GBA hardware edge cases | Lazy bus-driven save autodetection, `vbaBugCompat`, per-title config overrides, Matrix Memory mapper, AGB Print/debug registers/SWI 0x2A/0xD4, GBP key callback, PPU map/tile wrap, GPIO readback/direction semantics, flash/EEPROM busy timing | **Medium** | Unmarked save carts and some hacks get the wrong save type/RTC; specific titles/homebrew and edge-case rendering differ. |
| 9 | GB/GBC/SGB hardware edge cases | GB camera/MBC7/printer only via internal fields; no auto-SGB or MGB/AGB variants; cart-bus open bus absent; PSG noise/high-pass mixer; DMG STAT-write quirk and M-cycle bus batching; SGB transfer capture granularity; device/mapper details | **Medium** | Camera/tilt/printer are inert through the public API unless the host reaches into `core.gb.bus`, SGB-flagged games run as DMG unless `--model sgb` is given, and timing-sensitive software can differ. |
| 10 | Link / transport | No Dolphin JoyBus transport; GB link is instruction-granular; fixed port membership; UART/JoyBus/printer hooks are not on the `Core` facade | **Medium** | GBA↔GameCube/Dolphin connectivity is unavailable and bit-timed GB link software is a risk; bridging a real serial peer needs custom host code. |

Not on this list, because they are **not** Miyu-vs-mGBA gaps: wireless/RFU adapter emulation (absent from mGBA HEAD too), mid-line raster effects (mGBA also renders a scanline at HBlank), SNES S-APU PCM output (absent from mGBA too), Game Pak DRQ (unimplemented in both), PARv3 slowdown/disable codes (unimplemented in both), and input-movie recording (mGBA HEAD has no input-movie feature; Miyu's is an extra). See [Not parity gaps](#5-not-parity-gaps-aligned-both-absent-or-miyu-ahead).

## How this audit was produced

The evidence comes from a read-only static source comparison, recorded in four working artifacts under `.zig-cache/parity-audit/` (not tracked source):

| Artifact | Covers |
| --- | --- |
| `.zig-cache/parity-audit/gba.md` | GBA hardware/core: save types, RTC, SoftReset, PPU, GPIO, CPU/bus/DMA/timers/IRQ/BIOS, audio, SIO/accessories |
| `.zig-cache/parity-audit/gb.md` | GB/GBC/SGB: peripherals, models/SGB detection, open bus, overrides, APU, PPU/timing, mappers/saves/RTC, serial/link, SGB |
| `.zig-cache/parity-audit/host.md` | Host-facing features: scripting, debugger/GDB, cheats/search, logging/config, states/slots/screenshots, link, archives, CLI, API surface |
| `.zig-cache/parity-audit/format.md` | Save states, battery-save trailers, SPS/GSV exchange, cheats, movies, patches, archives, e-Reader, PNG, overrides |

Each artifact cites both sides' source files. Findings marked "source-verified" are direct code-vs-code comparisons; runtime impact is inferred unless a differential probe is explicitly mentioned (the 45-case GBA audio probe and the suite results are the main measured items). No ROM probes were run for this audit itself. Line numbers can move; use the file names as the durable pointers. The mGBA reference is checked out under `.zig-cache/reference/mgba-src` at `bd00240`.

## Recently corrected

These items were open findings in the audits and are **current behaviour** in this tree (verified in source before publishing this page). They are therefore no longer listed as gaps; adjacent limitations that remain are called out.

- **GBA HLE `SoftReset` (SWI 0x00)** now installs the System stack `SP=0x03007F00` and `LR=target` in addition to the IRQ/Supervisor stacks, clears r0–r12/flags and resumes in System mode; the wrapper applies it. Evidence: `src/cpu/arm.zig` (`softReset`) and `src/gba.zig`. mGBA reference: `src/gba/hle-bios.s`, `src/gba/bios.c`.
- **GBA EEPROM overrides now force the 8 KiB part.** The 104-entry override table emits `eeprom8k` (not the provisional 512-byte kind), so titles mGBA marks as `GBA_SAVEDATA_EEPROM` get an 8 KiB battery even if they never touch a high block. Fallbacks were also added for Classic NES Series game codes beginning with `F` (8 KiB EEPROM) and unknown Gen III Pokémon hack titles / `AXVE` (128 KiB Flash + RTC). Evidence: `src/gba/overrides.zig`, `src/gba.zig` init. Still missing: lazy bus-driven autodetection, `vbaBugCompat`, idle-loop and per-title config overrides (see [GBA gaps](#1-emulation-core--gba-hardware)).
- **CLI seeds a fresh GBA RTC from the host wall clock** unless `--rtc-time` is given or a loaded battery save / `--state-in` supplies a persisted calendar. Evidence: `src/cli/main.zig` (`host_now`, RTC seeding). Still true: `Core.init` on its own leaves the calendar at 2000-01-01, and there is no host RTC provider callback; embedders call `Core.setRtcTime` themselves. The RTC battery trailer remains Miyu-specific (see [formats](#4-file-formats-and-interoperability)).
- **GDB stub no longer advertises `QStartNoAckMode+`**; `QStartNoAckMode` is answered with an empty reply and framing stays acknowledged. Evidence: `src/debugger/gdb.zig`. The other GDB limitations below remain.
- **`Core.reset` keeps host-provided GB cartridge peripherals**: the camera image, printer attachment and MBC7 tilt readings survive a reset. Evidence: `src/core.zig` reset path. They are still only reachable through internal `core.gb.bus.*` fields (no `Core` API).
- **Lua additions** are listed in [Lua scripting](#lua-scripting); the larger object-model gap remains.

## 1. Emulation core — GBA hardware

Baseline: `.zig-cache/parity-audit/gba.md`. The CPU instruction set, bus timing (WAITCNT, prefetch, open bus), DMA, timers, IRQ/HALT/STOP, the HLE BIOS call set, the PPU feature set and the PSG/Direct Sound model were checked and found equivalent or close; the remaining differences are below.

| Gap | Severity | Impact | Evidence (Miyu / mGBA) |
| --- | --- | --- | --- |
| **Lazy bus-driven save-type autodetection.** Miyu scans the whole ROM once for `FLASH1M_V`/`FLASH512_V`/`FLASH_V`/`EEPROM_V` markers and defaults to 32 KiB SRAM; it does not promote a provisional SRAM/EEPROM on first SRAM, EEPROM-window or Flash-unlock access. The static 104-entry table and the new `F***` / Pokémon-hack fallbacks cover known titles. | **Medium-High** | Unmarked Flash/EEPROM cartridges (homebrew, some commercial or hacked titles) are treated as SRAM and saves silently fail. `--save-kind` is the only workaround. | `src/gba/save.zig` (`detect`), `src/gba.zig` init; mGBA `src/gba/memory.c` (SRAM/EEPROM/Flash promotion), `dma.c`, `overrides.c`; format audit A4 |
| **No per-title runtime overrides or `vbaBugCompat`.** mGBA reads `[override.XXXX]` config (`savetype`, `hardware`, `idleLoop`), applies `vbaBugCompat` (LZ77 overrun tolerance, GPIO latch) for Ruby/Emerald hacks and can save overrides back. Miyu has the static table, `--save-kind`, and no `idleLoop` or `vbaBugCompat`. | Medium-Low | Users cannot override a misdetected title/save type/RTC/sensor without a rebuild; some Pokémon hacks that rely on VBA bug compatibility behave differently; idle loops are not skipped. | `src/gba/overrides.zig`, `src/gba.zig`; mGBA `src/gba/overrides.c`, `bios.c`, `gpio.c`; GBA audit §2.1 |
| **Matrix Memory 64 MiB mapper absent.** mGBA resets and services the 64 MiB Matrix flashcart mapping registers at `0x00800100..0x0080013C` and snapshots the mapping table; Miyu's ROM views only know normal ROM, multicart and VFame. | Medium | 64 MiB Matrix-mapped titles/homebrew load but remapping commands are ignored. | `src/gba.zig` ROM views; mGBA `src/gba/cart/matrix.c`, `memory.c`, `serialize.c`; GBA audit §2.4 |
| **AGB Print, mGBA debug registers, SWI 0x2A jump list and SWI 0xD4 workaround missing.** AGB Print (SWI 0xFA + ROM-tail protocol), debug console registers at `0x04FFF780/0x04FFF7xx`, the 64-byte SoundDriver jump list and the SWI 0xD4 bug-jump are not implemented. | Low-Medium | Homebrew/test ROMs using AGB Print or the mGBA debug console produce no output; a title using the SWI 0x2A or 0xD4 conventions fails. | `src/gba/bios.zig`, `src/gba.zig`; mGBA `src/gba/memory.c`, `io.c`, `hle-bios.s`, `bios.c`; GBA audit §2.7 |
| **Game Boy Player key callback / `inputsPosted` absent.** Explicit GBP attach, normal-32 replies, rumble and the screen-logo auto-detect exist, but keypad reads are never replaced and per-frame `inputsPosted` is not tracked. | Low | Games polling GameCube buttons through the GBP keypad, and the logo-frame timing associated with it, differ. | `src/gba/gameboyplayer.zig`, `src/gba.zig`; mGBA `src/gba/sio/gbp.c`; GBA audit §2.9 |
| **Opposing-direction filtering absent.** `L+R` and `U+D` pairs reach the game; mGBA masks them by default. | Low | Simultaneous opposing directions are visible to games. | `src/gba/keypad`/core key handling; mGBA `src/gba/io.c`; GBA audit §2.9 |
| **e-Reader camera-image scanner absent.** The eight pre-decoded raw card sizes, register protocol, queue, flash save, calibration and LED IRQ exist; mGBA's anchors → blocks → dot-code scan from an image does not. | Low (host feature) | Users must obtain a decoded card dump; no PNG/photo scanning. | `src/gba/dotcode.zig`, `src/gba/ereader.zig`; mGBA `src/gba/cart/ereader.c`; GBA audit §2.9, format audit A4 |
| **Idle-loop detection/skip absent.** HALT wait exists; no loop detection or `idleOptimization` setting. | Low (performance only) | CPU spins in polling loops burn host time; no state difference is expected. | `src/gba*`; mGBA `src/gba/memory.c`, `core.c`, `overrides.c`; GBA audit §2.10 |
| **PPU map/tile address wrapping differs.** Text/affine BG maps and tile data wrap at 64 KiB / 32 screen blocks; mGBA and NanoBoyAdvance address them linearly and treat tile data at/above `0x10000` as transparent. | Low | 64×32/64×64 text or 1024×1024 affine BGs placed near the end of VRAM, and char-base+index beyond 64 KiB, render differently. | `src/gba/video/background.zig`; mGBA `src/gba/renderers/software-mode0.c`, `software-bg.c`; GBA audit §2.5 |
| **GPIO readback/direction-write semantics differ.** With readback disabled, reads fall through to cartridge ROM bytes instead of 0; direction writes do not recompute pin state or run sensor edge logic until a DATA write; combined RTC+solar logic can miss RTC SIO on pin 1. | Low | GPIO-poking software and combined RTC+solar carts (e.g. Boktai) can observe different values. | `src/gba.zig`, `src/cartridge/devices.zig`, `src/gba/rtc.zig`; mGBA `src/gba/cart/gpio.c`; GBA audit §2.6 |
| **Flash/EEPROM busy timing and status polling omitted.** Writes store immediately; EEPROM read immediately after a write can return stale 1s; Q7/Q6 polling is not modelled. | Medium (documented approximation) | Games that poll Flash DQ7/Q6 or EEPROM busy instead of using fixed delays can save too early or mis-detect completion. | `src/gba/save.zig`; mGBA `src/gba/savedata.c`; GBA audit §2.13 |
| **e-Reader flash register details simplified; tilt defaults and host scaling differ.** e-Reader `reg.unknown` upper bits are ignored; tilt reads 0x3A0 before the first latch (mGBA 0xFFF) and `setTilt` takes raw 12-bit values while mGBA normalises host sources. | Low | Homebrew poking undocumented e-Reader bits, or hosts porting mGBA lux/tilt scaling, see small differences. | `src/gba/ereader.zig`, `src/cartridge/devices.zig`; mGBA `src/gba/cart/ereader.c`, `gpio.c`; GBA audit §2.14–2.15 |
| **RTC clock source and embedder default.** The CLI now seeds a fresh RTC from host wall clock, but `Core.init` alone starts at 2000-01-01 and there is no host RTC provider: Miyu ticks the calendar from emulated cycles and fast-forwards only at save/load, whereas mGBA reads `mRTCSource`/host `time(0)` on each RTC read. | Low-Medium | Embedders that do not call `Core.setRtcTime` see January 2000; time advances with emulation rather than wall time, and guest writes to DATETIME/TIME are honoured (more hardware-faithful, but different from mGBA). | `src/gba/rtc.zig`, `src/core.zig` (`setRtcTime`), `src/cli/main.zig`; mGBA `src/gba/cart/gpio.c`; GBA audit §2.2 |

**Aligned / verified equivalent (not gaps):** ARM7TDMI and Thumb instruction classes, exception/bank/PC quirks; WAITCNT, prefetch, open bus and DMA-takeover bus value; all four DMA channels and trigger modes (Game Pak DRQ is unimplemented in both); timers including cascade; IRQ/HALT/STOP; HLE SWIs (with `SoundBias` **ahead** of mGBA, which stubs it); PPU modes 0–5, sprites, windows, mosaic, blending/brightness, GREENSWAP, forced blank and the scanline enable pipeline; PSG/Direct Sound FIFO rings, DMA request threshold, SOUNDBIAS clamp and steady-state values (45-case differential probe); SRAM 32/64 KiB, Flash 64/128 KiB, EEPROM 512 B/8 KiB command/ID/bank/erase protocols and EEPROM DMA-width addressing; e-Reader decoded-card path; the 104 game-code override rows; VFame and the 64 MiB bootleg multicart.

## 2. Emulation core — GB / GBC / SGB hardware

Baseline: `.zig-cache/parity-audit/gb.md`. All mGBA GB mapper families, the 26 header-CRC mapper overrides and the 144/46 colour tables, the SGB ICD2 command state machine (which implements more commands than mGBA's own core), the APU's DMG/CGB quirks, OAM/HDMA state machines and DIV/TIMA edge handling are present. Remaining differences:

| Gap | Severity | Impact | Evidence (Miyu / mGBA) |
| --- | --- | --- | --- |
| **GB camera frames, MBC7 tilt and the GB Printer are not reachable through the `Core` API.** The implementations exist and are tested at bus level, but the only attachment points are internal fields (`core.gb.bus.camera.image`, `bus.printer.enabled`, `bus.mbc7.tilt_x/y`); `Core.setTilt`/`setGyro`/`setSolar` are no-ops on `.gb`; no camera/printer attach function exists. `Core.reset` now preserves these host-provided values. | **High** (for those devices) | From the public API the Camera captures nothing, MBC7 is a frozen mid-scale sensor and the Printer stays disconnected. Embedders must touch internals; the CLI has no camera/tilt/printer options for GB. | `src/core.zig`, `src/cartridge/camera.zig`, `src/cartridge/devices.zig`, `src/gb/serial.zig`; mGBA `src/gb/core.c` (`_GBCoreSetPeripheral`), `src/gb/mbc/pocket-cam.c`, `src/gb/mbc/mbc.c`, `src/gb/sio/printer.c`; GB audit §1 |
| **No automatic SGB hardware selection; missing MGB/AGB/SCGB/DMG0/CGB0/CGBE models.** `gbc_auto` hard-codes `.sgb = false` and `.gb` always means DMG; SGB requires explicit `--model sgb`/`sgb2`. mGBA's `GBDetectModel` selects SGB from the header and has additional hardware models; AGB (GBA running GB carts) is not available. | **Medium-High** | SGB-enhanced DMG titles launched through the normal `gbc_auto` path silently lose SGB border/palette/MLT_REQ unless the user picks `sgb`. Pocket/GB Player model variants and their audio/bus differences are unavailable. | `src/core.zig` (`Model`, `gbc_auto`), `src/cli/options.zig`; mGBA `src/gb/gb.c` (`GBDetectModel`, `GBValidModels`), `include/mgba/gb/interface.h`; GB audit §2 |
| **Cartridge-bus open-bus/decay not modelled; out-of-range reads differ.** Disabled cartridge RAM returns `0xFF`; reads beyond `rom.len` wrap modulo the ROM size for every mapper (an intentional bootleg convention), whereas mGBA latches the last cartridge-bus value with a decay counter and returns `0xFF` beyond the ROM. | Medium | Software/test ROMs that probe open bus or read past an oversized/mirrored dump observe different values. | `src/gb.zig`; mGBA `src/gb/memory.c`, `mbc.c`; GB audit §3 |
| **No runtime config/override layer for GB; 44 named colour presets, SGB border toggle and opposing-direction filter absent.** Overrides are compile-time only (26 mapper CRCs, 144/46 colour CRCs); only the 4 DMG presets exist; SGB frames are always 256×224; `L+R`/`U+D` are not filtered. `--mapper` can force an unlicensed board kind only, and `Core.setDmgColors` gives custom 12-colour control. | Medium | Users cannot fix a misdetected/misheadered cart or choose model/MBC/palette per title the way mGBA config allows; the 12 GBC and 32 SGB named palettes are absent; the SGB border cannot be hidden. | `src/gb/overrides.zig`, `src/gb/color_overrides.zig`, `src/gb/video.zig`, `src/core.zig`; mGBA `src/gb/overrides.c`, `core.c`, `io.c`; GB audit §4 |
| **GB PSG noise channel and high-pass are not mGBA-equivalent.** Miyu mixes at the host-rate sample boundary from instantaneous channel state; noise uses only the last settled LFSR state; the high-pass runs at the output rate. mGBA renders in 32-sample batches, averages noise steps across the window and applies a fixed filter on its internal stream. | Medium (audio nuance) | High-rate noise (small NR43 divisor / narrow LFSR) aliases and changes timbre/level versus mGBA; filter transients/DC behaviour differ. | `src/audio.zig`; mGBA `src/gb/audio.c`; GB audit §5 |
| **DMG STAT-write IRQ quirk missing; CPU bus timing still M-cycle-batched.** Writing STAT on DMG does not select all STAT IRQ sources for a cycle; CPU memory accesses are charged at M-cycle boundaries, so timer/PPU/DMA events cannot land mid-M-cycle. | Medium | Some DMG software using the STAT-write trick behaves differently; sub-M-cycle register-write timing (STAT/LYC/TIMA edges) can differ from mGBA by a few T-cycles. | `src/gb/video.zig`, `src/gb.zig`; mGBA `src/gb/video.c`, `src/sm83/*`; GB audit §6 |
| **SGB VRAM-transfer capture is frame-end only.** The whole 160×144 screen-index buffer is packed into 4 KiB once at frame end; mGBA captures CHR/PCT/ATTR/PAL per scanline while the transfer frame renders. | Low-Medium | Mid-frame VRAM/SCX/SCY/palette changes during `CHR_TRN`/`PCT_TRN`/`ATTR_TRN`/`PAL_TRN`/`SOU_TRN` capture are not reflected correctly. | `src/gb/sgb.zig`; mGBA `src/gb/renderers/software.c`; GB audit §7 |
| **Mapper/device model differences.** MBC1M detection checks only a 4-byte prefix (mGBA validates full headers); MBC2 saves are 512 B with one nibble per byte (mGBA 256 B packed) and `headerRamSize(1)` differs; MBC7 latch requires exact `0x55`/`0xAA` (mGBA masks) and tilt is latched (mGBA live); Camera forces 128 KiB RAM and captures after storing the register write (mGBA before); MBC3 RTC ticks from emulated cycles (mGBA host time), uses a 0→1 latch edge and a 20-byte trailer (mGBA 48); TAMA5 page distinctions are coarser; HuC3 buzzer/alarm callbacks are ignored; GBX metadata is not read. | Low-Medium | Mostly save interoperability and edge-case board behaviour: MBC2 save files differ in size/layout, MBC1M misdetection is possible on corrupted dumps, and RTC carts keep different time semantics. No mapper family is missing. | `src/cartridge/mappers.zig`, `src/cartridge/devices.zig`, `src/cartridge/camera.zig`, `src/cartridge/clock_mapper.zig`, `src/gb/rtc.zig`, `src/gb.zig`; mGBA `src/gb/mbc/*.c`, `src/gb/mbc.c`; GB audit §7 |
| **Serial/link timing and wiring.** GB link exchange completes at instruction granularity and requires the peer's external clock to be armed; mGBA's lockstep advances in 512-cycle increments and handles per-bit serial state and simultaneous masters. Ports are fixed at init (no hot attach/detach); the Printer buffers the whole packet (mGBA processes bytes as they arrive); UART/JoyBus/printer hooks are struct-level, not `Core` methods. | Medium | Timing-sensitive GB link software can diverge; bridging a real UART/TCP peer or attaching a printer needs custom host code. Local 2-player GB link and 2–4-player GBA play work. | `src/features/link.zig`, `src/gb/serial.zig`, `src/gba/sio.zig`, `src/cartridge/devices.zig`; mGBA `src/gb/sio/lockstep.c`, `printer.c`, `src/gba/sio/*`; GB audit §8, host audit Gap 6 |

**Aligned / verified equivalent (not gaps):** all mapper families from mGBA's `GBMemoryBankControllerType` (none, MBC1/1M/2/3/5/6/7, MMM01, HuC1, HuC3, Pocket Camera, TAMA5, M161, MBC3 RTC, MBC5 rumble and the ten unlicensed boards); exact 26/144/46 override-table CRCs; SGB ICD2 receiver and decoded command set; PSG sweep, envelope zombie/dead states, wave-RAM windows, DMG trigger corruption, frame sequencer, DIV-edge clocking and PCM12/PCM34 readback; timer/DIV/TIMA/TAC edges; OAM DMA and HDMA state; RTC latch/day-carry; boot-ROM mapping and post-boot I/O/DIV/HRAM; HuC1 IR registers (ahead of mGBA); the per-dot pixel FIFO and CGB early OAM-STAT edge (both more detailed than mGBA).

## 3. Host-facing features

Baseline: `.zig-cache/parity-audit/host.md`. Miyu is a capable headless emulator with standalone Zig modules for cheats, memory search, rewind, slots, input movies, link/multiplayer, e-Reader, a GDB codec, a Lua subset and WAV/AVI recording. It is not close to mGBA as a host platform: many of those modules are library-only and not reachable from the shipped CLI, and the host ecosystem (scripting object model, debugger, cheat files, logging/config, integration API) is largely absent.

### Lua scripting

Current state: `miyu.Script` embeds PUC Lua 5.4.8 (not LuaJIT). The `emu` table exposes memory/bus reads and writes, ranges, `pc`, `cycles`/`currentCycle`, `frameCounter`/`currentFrame`, `frameCycles`, `frequency`, `romSize`, `platform`, title/code, key-state manipulation, `runFrame`/`step`, `checksum`, buffered state save/load, raw battery get/set, named register access and `reset([timestamp])`; `emu.memory` exposes raw domains (`sram` is mGBA's name for SRAM and Flash; `flash` is a Miyu alias). A prelude adds `C` constants (`PLATFORM`, `CHECKSUM`, `SAVESTATE`, `GBA_KEY`, `GB_KEY`), `system`, `util` (`makeBitmask`, `expandBitmask`, `newRectangle`, `newSize`) and a small `console` shim (`log`/`warn`/`error`/`createBuffer`). `callbacks` supports add/oneshot/remove/dispatch; `frame` is dispatched by `Script.frame` and `reset` by `emu:reset`/`Script.reset`. This narrows, but does not close, the scripting gap:

| Gap | mGBA | Miyu | Severity |
| --- | --- | --- | --- |
| Object model / engine | Typed `mScriptContext`/`mScriptEngine`, core+adapter methods, LuaJIT or system Lua; reflective objects | Plain global `emu` table over PUC Lua 5.4.8. Scripts using LuaJIT/Lua 5.1 idioms (`unpack`, `bit`, `loadstring`) fail, and integer/bitwise semantics differ. | High |
| Modules | Headless host attaches `image` (PNG), `console` (logger), `socket` (TCP) and `storage` (JSON buckets); Qt adds `canvas`/`input` | `console` exists only as the stdout/stderr/TextBuffer shim above; **no `storage`, `socket`, `image`, `input` or `canvas`** | High |
| State / file / slot APIs | `loadFile`, `autoloadSave`, `loadSaveFile`; `saveStateSlot`/`saveStateFile`/`loadStateSlot`/`loadStateFile` with flags (`SAVESTATE_*`) and screenshots; rotation/solar callbacks | Buffer-only state and save APIs. **No flags** (loading a state always restores battery data too), no file/slot state methods, no screenshots, no `loadFile`/autoload. | High |
| Callbacks | Events `alarm`, `crashed`, `frame`, `keysRead`, `reset`, `rumble`, `savedataUpdated`, `sleep`, `shutdown`, `start`, `stop`, `memoryBlocksChanged` are wired from real core callbacks with payloads | The `callbacks` manager exists, but only `frame` (by `Script.frame`) and `reset` (by `emu:reset`/`Script.reset`) are dispatched automatically; other events need host `Script.dispatch`; **callback arguments are dropped**, so `rumble` bool/alarm payloads cannot be delivered. | High |
| Debugger scripting | `setBreakpoint`, `setWatchpoint`, `setRangeWatchpoint`, `clearBreakpoint` | None | Medium |
| Stdlib metadata | `C.WATCHPOINT_TYPE`, real `system.*` metadata, `script.dir`/`script.path`, `require` restricted to the script directory | `C` lacks `WATCHPOINT_TYPE`; `system.version` is the placeholder `0.0.0`; no `script.dir`/`script.path`; `require` uses the process `package.path`/CWD; `load(source, name)` ignores `name`. | Medium |
| Memory metadata | Blocks sized from the actual ROM/SRAM; reads/writes follow block rules | Hand-coded domains: GB `cart0` always reports `0x800000` (8 MiB) and `sram` `0x8000` regardless of actual sizes; GBA `cart0` reports the loaded ROM length rather than mGBA's 32 MiB window; wrapping is Miyu-defined. | Medium |
| Save-state flags | `loadStateBuffer` defaults to all except savedata; flags select screenshot/savedata/cheats/RTC/metadata | No flags; the full snapshot is always restored. | Medium |
| API spelling | `emu:currentFrame()`/`emu:currentCycle()`; no global `on_frame` | Both spellings now alias `frameCounter`/`cycles`; the global `on_frame` remains a Miyu-specific convenience. | Low / not a gap |

Closed since the audit: the `callbacks` add/oneshot/remove signatures, `C.PLATFORM`/`CHECKSUM`/`SAVESTATE`/`GBA_KEY`/`GB_KEY`, the four `util` helpers, `console` shim, `currentFrame`/`currentCycle`, `emu:reset` dispatching `reset` after success, the `sram`-as-Flash naming and `flash` alias are now present. The larger object-model, module, file/slot and callback-event gaps above remain.

### Debugger and GDB

| Area | mGBA | Miyu / remaining gap | Severity |
| --- | --- | --- | --- |
| Interactive debugger | CLI REPL with expressions, break/read/write/range watchpoints, stack frames, `finish`/`next`, access logger, event log, source listing | **No CLI debugger at all**; `src/debugger/debug.zig` is an in-process helper only. | High |
| Breakpoints / watchpoints | Address + condition + ID + enable/disable/temporary; READ/WRITE/RW/CHANGE watchpoints and range forms | 32 plain address breakpoints; 16 change-only watchpoints over 1–32 bytes sampled at instruction boundaries (not read/write, no conditions, no transient changes). | High |
| Stack traces / stepping | `stack-trace.c`, `finish`, `next`, `continue`-until-return, stack-frame inspection | No stack tracking, backtrace, finish or next. | High |
| Disassembly | Full ARM, Thumb and SM83 decoders with symbol-resolved labels | Partial hand decoder: common SM83 loads/ALU/CB and a subset of Thumb/ARM; other words print `.db`/`.hword`/`.word`. | Medium |
| Symbols | ELF and ARM IPS `.sym`, GB `.sym`; load/add/remove/reverse lookup; used for breakpoint names, disassembly and stacks | ELF32 little-endian `SHT_SYMTAB` only; names only annotate the next PC in traces. | Medium |
| GDB server | Socket listener/accept loop, update loop, Z0–Z4 break/watchpoints, `qXfer:memory-map`, binary `X` writes, vCont, interrupt/Ctrl-C while running, `T` stop packets with watchpoint addresses | `Gdb.GdbStub` is a transport-agnostic codec: handles `?`, `g/G`, `p/P`, `m/M`, `Z0/Z1` only, `c`, `s`, `qSupported`, target XML, `qAttached`, `qC`; no listener or `--gdb` switch; no watchpoints, memory map, binary writes or interrupt while running; stop replies are always `S05`. No-ack mode is not implemented (and is no longer advertised). | High |

### Cheats and memory search

| Area | mGBA | Miyu / remaining gap | Severity |
| --- | --- | --- | --- |
| Cheat file formats | `.cheats` sets/directives, libretro `.cht`, EZ Flash CHT; autodetect, autoload, autosave | Only in-memory `Cheats.load(Format, text)`; no file parser/writer, no autoload; the CLI has no `--cheats` flag and never imports `Cheats`; Lua has no cheat API. | High |
| Sets / toggles | Named sets with per-set/per-code enable/disable | One flat set; all loaded codes are live; `load` replaces everything. | High |
| Engine coverage | GameShark, PARv3, CodeBreaker, Game Genie, VBA (GBA), GB equivalents; conditions/pointers/fills/slides; execution hooks via breakpoints; ROM patch lists; autodetect | 9 formats plus key handling, GSA/CB/PARv3 TEA/cipher, conditionals, pointers, fills, increment/slide/button ops, static ROM patches, PARv3 static IO writes (`0xC6`/`0xC7`). Missing: execution hooks (`GSA_HOOK`/PARv3 hooks), auto-detect, GBA VBA `addr:value` codes, conditional ROM patches, set/disabled state. | Medium |
| Cheat search / memory search | Core `mCoreMemorySearch`: INT/STRING/GUESS, equality/ordering/any/delta, alignment, memory-block flags | `Search` scans byte/halfword/word little-endian integers in hard-coded ranges with condition + refine operators; no strings, guess, alignment, block selection, signed/unsigned or `any`; no CLI/Lua exposure. GBA scans are raw and exclude MMIO/save windows; GB scans include the cartridge RAM window and read through the bus, so they are not guaranteed side-effect-free. | Medium |

### Config, logging, overrides and CLI

| Area | mGBA | Miyu / remaining gap | Severity |
| --- | --- | --- | --- |
| Logging | `mLog`/`mLogger`/`mLogFilter`, categories, levels, per-thread loggers, standard logger, Lua `print`/`warn` routed through it | No logger, category, level filter or message callback; core code cannot report `GAME_ERROR`/`STUB`/`DEBUG`; only `std.debug.print` in CLI/test helpers. | High |
| Configuration | `mCoreConfig`/`mCoreOptions`, INI defaults/custom/overrides, portable mode, save/state/screenshot/cheat directories, frameskip, idle optimisation, log level | None; a few programmatic setters and explicit CLI flags only. No `-C key=value`, config file or output directories. | High |
| Overrides | Runtime `override.XXXX` (`savetype`, `hardware`, `idleLoop`) and `gb.override.<CRC>` (`model`, `mbc`, `pal[]`); write-back | Compile-time tables only (now with corrected EEPROM and `F***`/Pokémon-hack fallbacks); `--save-kind`/`--mapper` partly compensate. | Medium |
| CLI | Shared `mArguments` with BIOS, cheats, config, frameskip, debug CLI, GDB, log level, savestate, patch, help/version; headless adds repeatable `--script`, `-S SWI`, `-R REGISTER` | Fixed loop over 19 flags plus positional `model ROM [frames] [output.ppm]`; no `--cheats`, `--debug`, `--gdb`, `--log-level`, `--frameskip`, `--config` or `--version`; one `--script` only; no autoload of patches/saves/symbols/slots/links. Miyu-only flags (sensors, recording, `--card`, `--mapper`, save exchange, `--input`) are useful extras. | Medium-High |
| Overlay / OSD | Qt/SDL overlays are frontend; mGBA core exposes layers, channels and callbacks for them | Miyu has no host-visible overlay/OSD, layer or channel control; renderers always draw all enabled hardware layers. (Frontend UI itself is out of scope.) | Medium |

### States, slots, screenshots, recording, archives

| Area | mGBA | Miyu / remaining gap | Severity |
| --- | --- | --- | --- |
| Save states | Fixed struct + extdata trailer (`SAVESTATE_SCREENSHOT`, `SAVEDATA`, `CHEATS`, `RTC`, `METADATA`); optional PNG state; older-version tolerance via named states | `MIYU` v19 private layout, always all fields, exact model/ROM/firmware/version match; no flags, extdata, screenshot, cheats or RTC side channel; cannot load mGBA states or older Miyu states. | Medium-High |
| Save slots | Core slots read/write `base.ssN` files, flags/screenshots, frontend previews | 10 in-memory slots (slot 0 autosave) with quarter-scale preview, custom `MSL1` export/import; previews never persist; CLI exposes only `--state-in`/`--state-out`. | Medium |
| Screenshots | `mCoreTakeScreenshot`/`mCoreTakeScreenshotVF` (PNG via libpng), auto-naming, screenshot in state extdata, Lua image API | No PNG/BMP/image encoder at all; CLI writes a P6 PPM only when positional `output.ppm` is given; Lua has no screenshot/image API. | Medium-High |
| Video logs / recording | Core video-log capture/replay (`.mvl`, compressed rendering events + initial state); Qt FFmpeg A/V encoding is frontend | No video logger and no `.mvl` support. Miyu adds WAV (16-bit stereo) and uncompressed 24-bit BGR AVI at 60 fps recorders, which have no core-level mGBA counterpart. | Medium (video log); recorders are Miyu extras |
| Archives / autoload | `VDirOpenArchive` zip/7z/LZMA, archive ROM discovery, sidecar autoload of patches/saves/cheats/symbols/states | Single plain-file read (64 MiB + 1 limit); no zip/7z/rar, no autoload, no platform auto-detection (model is a required positional) and no archive patching. | Medium |

### Link, multiplayer and accessories

| Area | mGBA | Miyu / remaining gap | Severity |
| --- | --- | --- | --- |
| GBA link / transport | Local 2–4 lockstep with attach/detach; Dolphin JoyBus TCP transport; GBP, Battle Chip and GB Printer SIO drivers | Local 2–4 GBA play, GBP and Battle Chip Gate devices, UART/JoyBus decoding and two-core GB/GBC link are present; **no Dolphin transport** (no socket/framing/scheduler; only a `joyCommand` packet hook), fixed port membership, hooks not on `Core`. | Medium |
| GB link | Bit-timed 512-cycle lockstep, simultaneous masters | Instruction-granular exchange; timing/edge cases can differ. | Medium |
| e-Reader | Register/device/flash/cards + image scan pipeline | Decoded card queue only (eight raw sizes, 16 cards, `--card`); no photo/PNG scan. | Low-Medium |

### Integration and API surface

| Area | mGBA | Miyu / remaining gap | Severity |
| --- | --- | --- | --- |
| Language / ABI | C library (`include/mgba`), libretro core, Python bindings, C example | Zig 0.17.1 package modules `miyu-core`/`miyu` + one installed CLI; no static/shared library target, C headers, exported C ABI, bindings or libretro core. Existing hosts need a new binding or port. | **High** for adoption |
| Event callbacks / AV stream | `mCoreCallbacks` (`videoFrameStarted/Ended`, `crashed`, `sleep`, `shutdown`, `keysRead`, `savedataUpdated`, `alarm`, `memoryBlocksChanged`) and `mAVStream` (`videoDimensionsChanged`, `audioRateChanged`, `postVideoFrame`, `postAudioFrame`, `postAudioBuffer`) | None; hosts poll `runFrame`/`drainAudio`/`rumble`. This is also why most Lua callback events cannot be delivered. | High |
| Machine introspection | `listMemoryBlocks`/`rawRead`/`rawWrite`, register metadata list, `listVideoLayers`/`enableVideoLayer`/`adjustVideoLayer`, `listAudioChannels`/`enableAudioChannel`, `mCoreGetGameInfo` | None on `Core`: memory domains are Lua-private, register names are hard-coded in the debugger and Lua, layers/channels cannot be enumerated or toggled, game info is not exposed natively. | High |
| ROM / save lifecycle | `loadFile`/`unloadROM`, autoload save, temporary saves, `mCoreFind`/`mCoreIsCompatibleVF`, state slots, threads/sync | `Core` borrows one ROM slice for its lifetime; save exchange is `writeSave`/`loadSave`; synchronous, single-threaded by design (a host architecture difference rather than a missing emulator feature). | High for adoption |
| External providers | `mCoreSetRTC` with `mRTCSource`; rotation/image/rumble peripherals via `_setPeripheral` | `setRtcTime` is a one-shot seed; GB camera/MBC7/printer have no `Core` provider API; no framerate-ratio utility. | Medium |

## 4. File formats and interoperability

Baseline: `.zig-cache/parity-audit/format.md`. This is the practical answer to "can I move my data between Miyu and mGBA?":

| Format | mGBA | Miyu | Interoperable? |
| --- | --- | --- | --- |
| Save states | Native fixed struct + extdata trailer; optional PNG state; GBA `0x61000` bytes, GB `0x11800` bytes | Custom `MIYU` v19 (BLAKE3 over ROM/firmware, exact model/version) | **No, either direction.** Miyu v19 also rejects older Miyu snapshots. |
| Plain battery saves (no RTC) | Raw RAM at the start of the file; standard sizes 32/64 KiB SRAM, 64/128 KiB Flash, 512 B/8 KiB EEPROM, GB 8/32 KiB | Raw RAM, same standard sizes | **Yes, for standard sizes.** |
| GBA RTC battery trailer | 16 bytes: BCD `time[7]`, control, `u64 lastLatch`, at `size & ~0xFF` | 24 bytes appended: `RTC1` magic, status, binary date fields, `u32` fraction, `i64` Unix time | **No, either direction.** An mGBA RTC save fails Miyu's exact-length load; a Miyu RTC save gives mGBA the wrong trailer. |
| GB MBC3 RTC battery trailer | 48 bytes: five live `u32`, five latched `u32`, `u64` Unix time | 20 bytes: `MB1`, five regs, `u32` cycles, `i64` now | **No, either direction.** |
| GB HuC3 / TAMA5 clock suffix | 136 B / 40 B packed nibbles + timestamp | 136 B / 40 B same packing and lengths | Sizes and packing match; **likely** interoperable. Timestamp meaning differs (HuC3 stores `now - accumulated`; TAMA5 stamps `now`), so treat as unverified. |
| Save exchange containers | SharkPort (`.sps`) and GSV (`.gsv`); **no XPS code in mGBA core** | `.sps` and `.gsv` only; SPS identity/checksum validation, GSV title/sentinel and zero checksum, EEPROM byte-swap; `--export-save` also accepts an `.xps` extension but encodes the SPS container (there is no XPS codec) | **SPS/GSV supported; XPS is not supported by either.** Not a parity gap; docs previously over-claimed XPS. |
| ROM patches | IPS and UPS in core (BPS probe exists in autoload but the core loader is IPS/UPS); autoload `.bps/.ups/.ips` | IPS, UPS (reversible) and BPS; validates patch and source/target CRC; explicit `--patch` only; 32 MiB patch cap | **Compatible formats; Miyu ahead on BPS.** No sidecar autoload. |
| e-Reader cards | Same eight accepted sizes 1308/1344/1872/2076/2112/2912/3520/5456 B, plus PNG/photo image scanning; 16 cards | Exactly the same eight raw sizes; 16-card queue; CLI `--card` limited to 5457 B; no image scanning | Raw dumps compatible; **no photo/PNG scan**. |
| Cheat files | `.cheats` sets/directives, libretro `.cht`, EZ Flash CHT; autosave; state extdata | No file parser; in-memory formats only; no CLI flag | **No.** |
| Input movies | mGBA HEAD has **no** input-movie feature; `.mvl` is a video log, not input | In-memory keys-only `Input.Movie`; CLI `--input FRAME:KEYS,...` text schedule; no file format | No shared format; **not a gap** (Miyu extra). `.mvl` unsupported. |
| Video logs | `.mvl` (`mVL\0`, compressed dirty-rectangle video + initial state) | None | **No.** |
| Screenshots / states as images | PNG screenshots and PNG-wrapped states (when PNG support is built) | PPM frame export only (CLI positional); no PNG/BMP | **No.** |
| Archives | zip/7z/LZMA ROM opening | Plain files only | **No.** |
| Miyu slots | mGBA has `base.ssN` named files with state flags | Custom `MSL1` in-memory export/import; not mGBA-compatible | **No.** |

## 5. Not parity gaps: aligned, both absent, or Miyu ahead

**Verified aligned (do not treat as missing):**

- **Mappers:** every GB/GBC mapper family in mGBA's enum is present (none, MBC1, MBC1M, MBC2, MBC3, MBC3 RTC, MBC5, MBC5 rumble, MBC6, MBC7, MMM01, HuC1, HuC3, TAMA5, M161, Pocket Camera and the ten unlicensed boards) plus GBA SRAM/Flash/EEPROM, VFame and the 64 MiB bootleg multicart. mGBA's only other unlicensed GBA mapper is Matrix Memory (missing, listed above).
- **Override tables:** the 104 GBA game-code rows, 26 unique GB header-CRC mapper overrides, 144 GBC-compatibility and 46 SGB-preference colour entries match mGBA's tables exactly (GB CRC sets have empty set difference).
- **e-Reader:** the eight accepted raw card sizes are exactly mGBA's; decoded card queue, register window, serial, LED IRQ and calibration behaviour match. Only the image scanner is absent.
- **Patches:** IPS and UPS are supported by both; Miyu adds BPS and reverse UPS. This is not a shortfall.
- **Raw saves:** plain SRAM/Flash/EEPROM saves are byte-compatible for standard sizes.
- **CPU cores:** no missing ARM/Thumb instruction class or SM83 behaviour was found; exception/bank/PC and BCD/flag quirks are covered by tests.
- **Bus/DMA/timers/IRQ:** GBA WAITCNT/prefetch/open bus/DMA overlap/timers/IRQ and GB timer/DIV/TIMA/OAM DMA/HDMA match in feature set; only documented timing edges remain approximate.
- **PPU feature set:** GBA modes 0–5, windows, mosaic, blending, brightness, GREENSWAP and GB pixel FIFO/OAM/HDMA/STAT edges are present; only the specific GBA address-wrap and GB DMG-STAT/granularity items above differ.
- **Audio steady state:** the 45-case GBA differential probe against mGBA libretro matches all steady-state values; GB PSG sweep/envelope/wave/frame-sequencer behaviour mirrors mGBA with tests. Only the GBA SOUNDBIAS/sweep-residual approximations and the GB noise/high-pass mixer differ.
- **SGB:** Miyu's ICD2 implements more commands than mGBA's core (mGBA covers PAL/ATTR, CHR/PCT/ATTR/PAL transfers, MASK_EN, MLT_REQ). SGB2 boot registers are modelled.
- **Rewind:** both use in-memory diff-based rewind and include savedata/RTC; at parity (Miyu's is synchronous and not CLI-wired).
- **Save exchange:** SPS/GSV at parity; Miyu adds GSV export and extra identity/checksum checks. Neither supports XPS.
- **Miyu advantages:** HuC1 IR registers, GBA SWI 0x19 `SoundBias` (mGBA stubs it), the GB per-dot pixel FIFO, the CGB early OAM-STAT edge and broader SGB command coverage are ahead of mGBA. (The smaller named-palette count is a gap, listed above.)

**Both absent — not Miyu-vs-mGBA parity gaps:**

| Topic | Status |
| --- | --- |
| Wireless / RFU adapter emulation | Absent from mGBA HEAD `bd00240` as well (no wireless/RFU code in its `src/` or `include/`; SIO drivers are lockstep, Dolphin, GBP, Battle Chip for GBA and lockstep/printer for GB). Dolphin is the real transport gap. |
| Mid-line raster effects | mGBA's video renderer also composes each scanline at HBlank (`drawScanline`), so a mid-line register write does not split the current line there either. Miyu's HBlank composition is its own documented hardware limitation, not a parity deficit. |
| SNES S-APU PCM output | mGBA does not implement SGB audio either (SOUND/SOU_TRN fall through as unimplemented); Miyu tracks envelope/program state but does not mix it. Absolute hardware gap, not a parity gap. |
| Game Pak DRQ | Unimplemented in mGBA (`dma.c` logs STUB) as well. |
| PARv3 slowdown/disable codes | mGBA itself logs them unimplemented; Miyu's unsupported list matches mGBA here. (Miyu implements GameShark button gating, which mGBA marks unimplemented — a Miyu plus.) |
| Multiboot / overclock | mGBA has only a MultiBoot HLE stub and no overclock code; neither is a gap against this mGBA revision. |
| GDB reverse execution | mGBA has none either; rewind is the closest feature. |
| HuC3 infrared | Not modelled by mGBA either (it fires an alarm callback for the buzzer, which Miyu lacks). |
| MBC6 flash programming | Both model read-only MBC6 Flash. |
| Input-movie recording | mGBA HEAD has no input-movie recorder. Miyu's keys-only in-memory movie and `--input` are extras. (mGBA's `.mvl` is a video log, not a movie format.) |
| Archive formats, BPS patches, WAV/AVI recorders | Not mGBA parity items: mGBA's frontends own FFmpeg A/V encoding; Miyu's BPS support and WAV/AVI are extras. |

## 6. Frontend-only scope

The audit excludes presentation/UI code, as does the question: Qt/SDL windows, menus, dialogs, shader/filter selection, video backends, scaling/fullscreen, input-binding configuration UI, Qt cheat/state-slot/search/debugger views, on-screen overlays, Qt scripting `canvas`/`input` and console REPL, FFmpeg-based A/V encoding (MP4/WebM/GIF/APNG/WebP), Qt save-converter GUI and camera-capture dialogs, Discord RPC, the updater and the OpenGL renderer/shader cache. Core-level PNG screenshots and the video logger are counted as gaps above; FFmpeg encoders are not. mGBA's headless host attaches the `image`, `console`, `socket` and `storage` Lua modules, which is why those are counted as scripting gaps.

## 7. Remaining-work priorities

If the goal is to reduce the gap in user-visible order:

1. **Host platform:** a small logger with categories/levels, a config/override file layered over the static tables, `--cheats`/`--debug`/`--gdb`/`--log-level`/`--version`, and autoload of sidecar patches/saves/symbols/states. This unblocks several other gaps at once.
2. **Cheats:** a `.cheats`/libretro/EZ Flash file loader with named toggleable sets, autodetect, autoload and CLI/Lua exposure; execution hooks are a larger engine change.
3. **Debugger:** read/write watchpoints and stack traces, then a real GDB listener with watchpoints, memory map, binary writes and interrupt; otherwise document the codec as "GDB packet helper, not a server" (already done here and in the README).
4. **Scripting:** a compatibility layer for mGBA names/semantics (`currentFrame`/`currentCycle`, save-state flags, `reset`/`rumble`/`savedata` callbacks, `storage`, `console`, `image`, `socket`, script-directory `require`), or state clearly that this is a Miyu Lua API, not an mGBA-compatible one.
5. **GBA/GB hardware:** lazy bus-driven save autodetection + `vbaBugCompat` + per-title config; GB peripheral `Core` APIs (camera/tilt/printer) and auto-SGB detection; then the PPU/audio/timing edge items.
6. **Formats/interoperability:** RTC-trailer conversion or detection/warning for mGBA saves, PNG screenshots/states, archive opening, `mGBA .cheats` import; add C ABI/libretro only if ecosystem reuse is a goal (large architectural step).

## 8. Provenance and open uncertainties

- **Static-only evidence:** the four audit artifacts are source comparisons, not runtime differential runs, except where they cite the 45-case GBA audio probe or suite scores. Runtime impact of the PPU/GB timing/mixer/link items is inferred, not measured. Treat severity as an estimate of user impact.
- **mGBA baseline:** HEAD `bd00240` (2026-12-13). mGBA HEAD has no input-movie or wireless feature at this revision; re-check if the baseline moves.
- **Miyu baseline:** `abfbd50` plus the concurrent fixes described under [Recently corrected](#recently-corrected). Source line references in the audit artifacts were taken before those fixes; file names remain valid.
- **Test counts** are recorded in [verification.md](verification.md): `test-core` 243/243 and the ReleaseFast aggregate 367/367 (361 main + 2 suite + 4 CLI options). The GBA Suite r94 score is 6,990/6,998 (Misc 5/12); earlier 6,985/6,986 figures are historical.
- **Performance anchors** in [performance.md](performance.md) are historical and not re-measured; do not read them as current snapshot sizes.
- **Not verified:** hardware interop of SPS/GSV, HuC3/TAMA5 clock suffixes, GB link timing vs mGBA at bit level, exact mixer output, MBC2/MBC7 save-file interchange, and photo e-Reader scanning (absent).

*Audit artifacts are under `.zig-cache/parity-audit/`; this page and the verification/README updates are documentation only and change no behaviour.*
