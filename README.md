# Miyu

English · [简体中文](README.zh-CN.md)

A headless Game Boy, Game Boy Color and Game Boy Advance emulator written in Zig 0.17.1.

## Quick start

```sh
zig build test
zig build run -Doptimize=ReleaseFast -- gbc game.gbc 30 frame.ppm
```

Tests need no external ROM. The second command exports frame 30. By default Miyu runs one frame and skips BIOS startup.

`miyu [options] auto|gb|gbc|gbc_auto|sgb|sgb2|gba ROM [frames] [output.ppm]`

`auto` selects the Game Boy family: CGB hardware when the cartridge CGB flag is set, SGB when the SGB flag and old licensee marker are present, otherwise DMG; a known boot BIOS can select the model instead (GBC/SGB/SGB2/GBA). `gb` selects DMG hardware, `gbc` forces CGB mode even on a DMG-only header, `gbc_auto` picks CGB or DMG compatibility from the cartridge header, `sgb` adds the Super Game Boy ICD2 (palettes/attributes/border, 256×224 frames), `sgb2` is its boot-register variant, and `gba` selects Game Boy Advance. `auto` is Game Boy-family selection (use `gba` explicitly for GBA without a GBA BIOS); `gbc_auto` never selects SGB; pass `sgb`/`sgb2` explicitly or use `auto`.

| Option | Purpose |
| --- | --- |
| `--bios FILE` | Boot local firmware before counting frames. |
| `--patch FILE` | Apply IPS, UPS or BPS in memory. |
| `--card FILE` | Queue a raw pre-decoded e-Reader card dump (GBA only; up to 5457 bytes). |
| `--mapper TYPE` | Force a GB unlicensed-board mapper kind (`MapperKind` in `src/cartridge/unlicensed.zig`). |
| `--import-save FILE` | Import GBA battery bytes from SPS/GSV (no RTC or CPU state). |
| `--export-save FILE` | Export GBA battery bytes as SPS/GSV; an `.xps` name is written as SPS (no XPS codec). |
| `--input FRAME:KEYS,...` | Scripted keys: comma-separated `frame:hexmask` using the `setKeys` bit order; held until the next event. |
| `--save FILE` | Load battery data and replace it atomically on normal exit; RTC saves use the single Miyu layout. |
| `--save-kind TYPE` | Override GBA save type: `none`, `sram`, `sram64`, `flash64`, `flash128`, `eeprom512`, `eeprom8k`, or `auto` for lazy detection. |
| `--state-out FILE` / `--state-in FILE` | Save or resume a trusted v33 machine snapshot. |
| `--rtc-time UNIX` | Seed a fresh GBA RTC from Unix seconds and use it as the save/load host clock; otherwise the host wall clock seeds it. |
| `--tilt X,Y` | Feed raw GBA tilt readings (12-bit, centred around `0x3a0`). |
| `--gyro RATE` | Feed the GBA gyro angular-velocity count. |
| `--solar LEVEL` | Feed the GBA solar level: `0` brightest to `255` darkest. |
| `--palette NAME` | Tint DMG output: `Grayscale`, `DMG Green`, `GB Pocket` or `GB Light` (GB/GBC/SGB only). |
| `--wav FILE` | Record the emulated 48 kHz stereo PCM to a 16-bit WAV file. |
| `--avi FILE` | Record completed frames as uncompressed 24-bit BGR AVI at 60 fps. |
| `--script FILE` | Run a Lua 5.4 script; global `on_frame` runs after every completed frame. |
| `--cheats FILE` | Load `.cheats` text, libretro `.cht` or EZ Flash CHT; enabled sets are merged for the run (GBA only). |
| `--gdb PORT` | Serve GDB RSP on `127.0.0.1:PORT`, waiting for one client before running (GBA only). |
| `--config FILE` | Apply override INI: GBA `[override.XXXX]` (`savetype`, `hardware`, `idleLoop`) and GB `[gb.override.CRC32]` (`model`, `pal[0..11]`, `mbc` mapped by `gbMbcFromValue` and applied before construction; unknown numeric ids error). Parsed before construction; explicit `--mapper` wins over `mbc`, explicit `--model` over GB model, `--save-kind` over savetype, `--palette` over configured palette. |

Use a separate save per cartridge; snapshots require the same ROM, firmware and model. `--state-in`, `--save`, `--import-save` are mutually exclusive save sources; no output path may reuse an input or another output. GBA-only: `--card`, `--import-save`, `--export-save`, `--save-kind`, `--rtc-time`, `--tilt`, `--gyro`, `--solar`, `--gdb`, `--cheats`. `--config` applies to both GBA and GB sections; `--mapper` overrides a GB board kind; `--palette` is rejected on GBA. **22 options**; Phase 1 removed the legacy RTC trailer switch.

## Embedding

Choose `miyu-core` for emulation and snapshots, or `miyu` for that API plus sessions, cheats, debugging and link play.

- `Core.init(model, rom)` borrows the ROM for its lifetime. `step()` advances one instruction/wait step, `runFrame()` to the next nominal frame boundary. `Frame.pixels` borrows BGR555 until the next step; `rgb24(out)` expands. GB/GBC frames are 160×144, GBA 240×160, `.sgb` 256×224 with the Game Boy window at (48, 40). `setKeys(mask)` is active-high A, B, Select, Start, Right, Left, Up, Down, R, L.
- `drainAudio(out)` returns stereo `i16` at the configured rate (48 kHz default; `setAudioSampleRate` accepts 8,000–192,000 Hz and drops queued frames). GBA audio clocks its PSG and FIFO mix on a SOUNDBIAS-dependent internal DAC grid (32.768–262.144 kHz) and resamples that grid to the host rate with an event-driven sample-and-hold path; bias/clamp and PSG gain are unchanged. `WavRecorder`/`AviRecorder` write 16-bit stereo WAV and uncompressed 24-bit BGR 60 fps AVI; CLI `--wav`/`--avi` drive them.
- `setTilt(x, y)` feeds the GBA tilt registers (12-bit, centred at 0x3a0) or GB/MBC7 raw accelerometer counts (16-bit, 0x8000 mid-scale; latched by the game's 0x55/0xaa sequence); `setTiltNormalized(x, y)` takes clamped −1..+1 axes and converts them to the same raw windows; `setGyro(rate)`/`setSolar(level)` remain GBA sensors (no-ops on GB); `rumble()` reports the motor. `setRtcTime(unix)` loads the GBA RTC (and pins it even in host-clock mode); the CLI seeds a fresh RTC from the host wall clock unless `--rtc-time` is given, while `Core.init` leaves 2000-01-01. `setRtcHostClock(?RtcHostClock)` attaches a host UTC-now callback so latches sample wall time independently of emulated speed, and `setRtcUtcOffsetMinutes(minutes)` applies a local offset (−720..+840); both are host-local and leave snapshots/trailers compatible, and `null` restores deterministic emulated ticking. `Core.saveSize()`/`writeSave(out, now)`/`loadSave(data, now)` use the one Miyu RTC layout: raw battery bytes plus the standard 16-byte GBA or 48-byte GB MBC3 trailer. `Core.batterySize()`/`readBattery()`/`writeBattery()` cover raw battery bytes without trailers. `setSaveKind` and `Core.reset(allocator, now)` (keeps ROM, battery/RTC, accessories and host-provided GB device state) round out the API.
- `attachBattleChipGate(flavor)`/`detachBattleChipGate()` and `attachGameBoyPlayer()`/`detachGameBoyPlayer()` attach GBA serial devices (Gate state is snapshotted; GBP adds rumble and screen-logo auto-detection). e-Reader cards are queued through `Core.queueEreaderCard(data)` (raw decoded sizes) or `Core.queueEreaderScan(image, options)` (rectified luminance image → dots); `EReaderScan`/`EReaderImage`/`EReaderScanOptions` are root exports. GB camera, MBC7 tilt and printer have public `Core` APIs: `setCameraImage(?CameraImage)` (112×128 luminance, 0–255; `CameraImage` is exported from the package root), `setTilt(x, y)` for MBC7, and `setPrinterEnabled(bool)`/`printerEnabled()`/`printerPages()`/`printerPixel(x, y)` (null on GBA, out-of-page reads 0); the CLI has no GB camera/tilt/printer options.
- `setDmgPalette([4]u16)`/`setDmgColors([12]u16)` select DMG tints; `dmgPaletteByName` resolves `Grayscale`, `DMG Green`, `GB Pocket`, `GB Light`. The tint is host state, not snapshotted. The 144 GBC-compatibility and 46 SGB-preference colour tables are built in; only four named presets exist.
- `Cheats` is the in-memory engine; `CheatFiles` parses `.cheats` text, libretro `.cht` and EZ Flash CHT into a named `Library` (`CheatFiles.Kind` `.text`/`.libretro`/`.ezflash`; toggle `setEnabled`/`setEnabledByName`/`enableAll`; apply `apply`/`patchRom`/`toCheats`). CLI `--cheats FILE` merges enabled sets. Execution hooks, GB cheat files and EZ Flash GBK name conversion are absent.
- `Config.parse(allocator, text)` / `applyGba(core)` / `applyGb(core)` (CLI `--config FILE`) reads GBA `[override.XXXX]` (`savetype`, `hardware`, `idleLoop`) and GB `[gb.override.CRC32]` (`model` via `gbModelOverride(rom)`, `pal[0..11]` RGB→DMG palette, `mbc` via `gbMbcFromValue` applied before init with `Core.initWithMbc`/`initIntoWithMbc`/`bootIntoWithMbc`). Precedence: explicit `--mapper` > `mbc` > header/board; explicit `--model` > configured model; `--palette` > configured palette. Forced overrides survive `Core.reset`; unknown `mbc` ids fail `UnsupportedMbc`; `MBC1M` stays detection-only. `autoModelForRom`/`firmwareModel`/`Core.bootInto(.auto)` handle auto models; `GbApplyResult` is `{matched, model, palette_applied, mbc}`; `Config.gbMbcOverride(rom)` returns the mapped override. Details: [verification](docs/verification.md).
- `Debugger` offers 32 breakpoints and 16 write/read/access watchpoints (1–32 bytes), optional register/`value`/`address` conditions, a 256-entry access log, `next`/`finish`, heuristic stack traces, ARM/Thumb/SM83 disassembly, and ELF32/ELF64 + `.sym` symbol readers (`Symbols.load`, `loadSym`, `loadAny`). `Gdb.GdbStub` is the RSP codec; `Gdb.Server` adds loopback TCP (`--gdb PORT`) with target XML, memory, binary `X` writes, `Z0`–`Z4`, `watch`/`rwatch`/`awatch` stops, `vCont`, memory map, no-ack and Ctrl-C. Watchpoints observe CPU data accesses (not DMA or PPU reads); stack traces are heuristic (no DWARF/CFI); GDB conditions remain client-side; there is no interactive CLI debugger yet ([verification](docs/verification.md#gdb-and-debugger)).
- `Search` finds byte/halfword/word values and refines by change/increase/decrease (library-only; GBA scans raw memory, GB scans go through the bus with possible mapper/RTC side effects).
- `Script.init(core)` / `initWithScriptPath(core, path)` host vendored PUC Lua 5.4.8 (`-Dlua=false` stub mirrors the API). `frame()` dispatches `start` → `keysRead` → `rumble` (0/1 on change) → `savedataUpdated` (raw battery change) → `frame` + `on_frame`. `emu` covers memory/bus, keys, timing, registers, `checksum`, saves, `reset` and buffered state: `saveStateBuffer([flags])` defaults to `ALL`; `loadStateBuffer(buffer[, flags[, timestamp]])` defaults to `29` (`ALL & ~SAVEDATA`), preserving current battery bytes/save kind and/or RTC when those flags are clear, restoring all with `ALL`. `storage` persists JSON-ish buckets under `<script dir>/miyu-storage/`; sibling `require` works. Not a full typed object model/LuaJIT environment: `socket`, `image`, `input`, `canvas`, debugger objects, file/slot APIs and screenshots are missing; storage is JSON-ish (no bucket deletion) and `saveStateBuffer` cannot strip extdata. Full API: [verification](docs/verification.md#host-apis-and-peripherals).

## Compatibility

Miyu is an emulator with a Zig API and CLI; tables summarise coverage and the prioritised gap report is [docs/roadmap.md](docs/roadmap.md).

| System | Implemented | Still missing |
| --- | --- | --- |
| GB / GBC / SGB | SM83, MBC1/2/3/5/30, MBC1M (full-header detection), MMM01, MBC6, M161, HuC1, HuC3, TAMA5, MBC7 (masked tilt latch, live tilt reads, exact access latches, 256-byte EEPROM), Game Boy Camera (header-sized RAM with 8 KiB minimum), MBC2 256-byte packed saves, GB Printer, selected unlicensed boards, header-CRC mapper overrides (forced MBC3 RTC, M161, PKJD, NT boards, Li Cheng), CGB double speed, DMG compatibility on CGB (BIOS KEY0/FF50 switch with palette conversion; KEY0 write-only), per-dot pixel FIFO, cartridge-bus open-bus latch and PC-distance decay, PSG noise sub-sample averaging and sample-rate-equivalent high-pass with always-on DAC-off filtering, OAM/HDMA with per-bus-class OAM-DMA blocking, VBlank STAT edges, DMG STAT-write LCDSTAT pulse, MBC3 RTC (standard 48-byte trailer), DMG tints and per-title colorization tables; Super Game Boy ICD2 (JOYP packets, MLT_REQ, PAL/ATTR/MASK, CHR/PCT/ATTR transfers, 256×224 border with host toggle, SOUND/SOU_TRN); 48 built-in GB color presets (4 uniform DMG + 44 GBC/SGB 12-shade sets); GBX v1.0 footer metadata (mapper, flags, RAM size); hardware revision selection (`mgb`, `agb`, `scgb`, `dmg0`, `cgb0`, `cgbe` plus DMG/SGB/SGB2/CGB variants, with revision CPU/post-boot state persisted in snapshots); automatic model selection (`auto`) and per-title model/palette/MBC overrides (forced overrides survive reset; MBC1M config override detection-only; explicit GBX MB1M mapper supported) | S-APU playback (state/envelope tracked, not mixed); bit-exact PSG mixer amplitude (normalised bipolar volume kept); sub-M-cycle timing; SGB per-scanline capture; RTC details; GB cheat files |
| GBA | ARM7TDMI/Thumb, WAITCNT timing, DMA with DMA3 capture/takeover open-bus, timers, IRQ, HLE BIOS (with SoftReset and a callable SWI 0x2A jump list) and real BIOS boot, PSG/Direct Sound (8,000–192,000 Hz output, 48 kHz default) on a SOUNDBIAS-resolved internal DAC grid, SRAM 32/64 KiB, EEPROM 512 B/8 KiB with overrides and Classic NES/Pokémon-hack fallbacks, lazy unmarked-save detection (ambiguous 64 KiB images resolve to SRAM64 on a non-flash first store; inferred save widths follow later probes), `vbaBugCompat`, GPIO direction/latch and shared pin state (RTC SIO drives the same pins as solar/gyro/rumble), Flash/EEPROM busy timing (650/30,000/115,000-cycle windows) with DQ7 data# polling, a DQ6 toggle bit and EEPROM busy reads, modes 0–5, sprites/windows/mosaic/blending/brightness/GREENSWAP, title overrides, tilt/rumble/solar/gyro, Battle Chip Gate variants, Game Boy Player (rumble, opt-in logo auto-detect via hardware=0x40, forced attach via 0x20), VFame, 64 MiB multicarts, Matrix Memory remapping (64 MiB 'M' cartridges), e-Reader decoded cards and rectified luminance photo scanning, AGB Print ROM-tail buffer/context with SWI 0xFA flushing through the debug sink; standard 16-byte RTC trailer, host wall-clock RTC source with local UTC offset, polling-aware automatic and configured idle-loop skip; debug console registers (0x04FFF600/700/780 with a host sink); dummy-partner completion for unconnected normal and multi serial transfers; Game Boy Player 3-frame key pattern (0xF0 every third matching frame, host keys restored on a non-matching frame) | SOUNDBIAS sweep/transition modulation edges; HBlank/Misc and SIO timing edges; no Dolphin transport; no wireless |

| Host feature / format | Status and limits |
| --- | --- |
| Lua scripting | P0-complete Lua 5.4.8 subset: `emu` memory/state/save APIs, state flags, callbacks with payloads, `storage` JSON buckets, sibling `require`, `C`/`system`/`util`/`console`. Not a full typed object model/LuaJIT; `socket`, `image`, `input`, `canvas`, debugger objects, file/slot APIs and screenshots absent. |
| Debugger / GDB | TCP GDB server (`--gdb PORT`): no-ack, `vCont`, memory map, binary `X` writes, `Z0`–`Z4`, `watch`/`rwatch`/`awatch`, Ctrl-C; in-process conditional breakpoints, write/read/access watchpoints with conditions, access log, `next`/`finish`, heuristic stack traces, ARM/Thumb/SM83 disassembly, ELF32/ELF64/.sym symbols. Watchpoints cover CPU data accesses only; no interactive CLI debugger or reverse execution. |
| Cheats | `.cheats` text, libretro `.cht`, EZ Flash CHT import with named sets (`Kind` `.text`/`.libretro`/`.ezflash`); `--cheats`; GBA VBA; GameShark/CodeBreaker/Action Replay/PARv3/Game Genie with conditionals, pointers, fills and PARv3 static IO writes. No execution hooks, conditional ROM patches, GB cheat files or autoload. |
| Memory search, rewind, slots, input movies | Library-only (not in the CLI). Search lacks strings/guess/alignment/blocks; rewind is included; 10 in-memory `MSL1` slots; in-memory input movies plus CLI `--input`. |
| Logging / config / overrides | No logger; override INI covers GBA `savetype`/`hardware`/`idleLoop` and GB `model`/`pal[0..11]`/`mbc` (applied before init; `MBC1M` detection-only); no extra console models. CLI lacks `--debug`, `--log-level`, `--frameskip`, `--version`. |
| Screenshots / recording | CLI writes P6 PPM, 16-bit WAV and uncompressed AVI. No PNG screenshots/states, Lua image API or `.mvl` video logs. |
| Archives / autoload | Plain file paths only; no zip/7z/rar ROMs and no sidecar autoload of patches/saves/cheats/symbols/states. |
| Link / transport | Local 2-player GB/GBC and 2–4-player GBA, UART/JoyBus hooks, Battle Chip Gate and Game Boy Player. No Dolphin TCP transport; instruction-granular GB link; fixed ports; no e-Reader photo scanner. |
| Integration API | Zig modules + CLI only: no C ABI/libretro/Python bindings, no event callbacks/AV stream, no public memory-block/register/layer/audio-channel enumeration. |

### Format and interoperability boundaries

| Data | Interoperability |
| --- | --- |
| Save states | Miyu **v33** is a private `MIYU` format: it cannot load foreign `.ss*`/PNG states, other tools cannot load Miyu snapshots, and v33 rejects older Miyu snapshots. |
| Battery saves | Raw SRAM/Flash/EEPROM saves are byte-compatible at standard sizes. **RTC saves use one Miyu layout:** raw battery bytes + standard trailer (GBA 16 B; GB MBC3 48 B). Saves using that trailer interoperate; legacy Miyu 24 B `RTC1` / 20 B `MB1` trailers are no longer read or written. HuC3/TAMA5 136/40 B layouts unchanged (timestamp semantics unverified). |
| Save exchange | SPS and GSV only (GBA battery bytes, no RTC/CPU state). **XPS is not supported**; `.xps` export names are written as SPS. |
| Cheat files | `.cheats` text, libretro `.cht`, EZ Flash CHT via `--cheats`/`CheatFiles`. No GB cheat files, execution hooks or GBK name conversion. |
| ROM patches | IPS, UPS (reversible) and BPS, explicit `--patch` only; no sidecar autoload. |
| Archives | No zip/7z/rar ROM loading. |
| Screenshots / states / video | No PNG screenshots/states or `.mvl` video logs; CLI outputs PPM, WAV, AVI. |
| e-Reader | Raw pre-decoded card dumps (eight sizes, `--card`) plus `Core.queueEreaderCard` and rectified luminance-image photo scanning (`Core.queueEreaderScan`/`EReaderScan`); no PNG decoder. |
| GBX | GBX v1.0 metadata footer reader: maps the four-byte mapper id (ROM/MBC1/2/3/5/7, MB1M, MMM1, CAMR, HUC1/3, TAM5), battery/rumble/timer flags, big-endian ROM/RAM sizes and mapper variables; the CLI strips the footer and applies mapper/width overrides when no explicit `--mapper`/config override wins. No GBX writer; unknown mapper ids fall back to header detection. |

**Compatibility policy:** Miyu-native: `MIYU` v33 snapshots, `MSL1` slots, `MYM1` input movies. Shared/standard: raw battery saves, standard 16/48-byte RTC trailer, `.cheats`/`.cht`/EZ Flash CHT, override INI, Lua subset. Not supported: foreign savestates/PNG states/extdata, `.mvl` logs, foreign frontend/Qt config, full typed object model. Mid-line raster is not modelled (HBlank composition); wireless/RFU has no transport.

[Architecture](docs/architecture.md) · [Verification and formats](docs/verification.md) · [Roadmap](docs/roadmap.md) · [Performance](docs/performance.md) · [Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md)

No ROMs or firmware are bundled. [MPL-2.0](LICENSE) · [Notices](THIRD_PARTY_NOTICES.md)
