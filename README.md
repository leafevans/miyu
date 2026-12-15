# Miyu

English · [简体中文](README.zh-CN.md)

A headless Game Boy, Game Boy Color and Game Boy Advance emulator written in Zig 0.17.1.

## Quick start

```sh
zig build test
zig build run -Doptimize=ReleaseFast -- gbc game.gbc 30 frame.ppm
```

Tests need no external ROM. The second command exports frame 30. By default Miyu runs one frame and skips BIOS startup.

`miyu [options] gb|gbc|gbc_auto|sgb|sgb2|gba ROM [frames] [output.ppm]`

`gb` selects DMG hardware, `gbc` forces CGB mode even on a DMG-only header, `gbc_auto` selects CGB or DMG compatibility from the cartridge header, `sgb` is DMG hardware with the Super Game Boy ICD2 (SGB palettes/attributes/border and 256×224 frames), `sgb2` selects the Super Game Boy 2 variant with its boot registers, and `gba` selects Game Boy Advance. `gbc_auto` never selects SGB from the header; pass `sgb`/`sgb2` explicitly for SGB games.

| Option | Purpose |
| --- | --- |
| `--bios FILE` | Boot local firmware before counting frames. |
| `--patch FILE` | Apply IPS, UPS or BPS in memory. |
| `--card FILE` | Queue a raw pre-decoded e-Reader card dump (GBA e-Reader only; up to 5457 bytes). |
| `--mapper TYPE` | Force a GB unlicensed-board mapper kind (a `MapperKind` name in `src/cartridge/unlicensed.zig`). |
| `--import-save FILE` | Import GBA battery bytes from an SPS or GSV file (no RTC or CPU state). |
| `--export-save FILE` | Export GBA battery bytes as SPS (`.sps`) or GSV (`.gsv`); an `.xps` filename is encoded as SPS — there is no XPS codec. |
| `--input FRAME:KEYS,...` | Apply scripted key changes: comma-separated `frame:hexmask` events using the `setKeys` bit order; keys hold until the next event. |
| `--save FILE` | Load battery data and replace it atomically on normal exit. |
| `--save-format mgba|miyu` | Trailer layout written for RTC saves: mGBA-compatible (default) or legacy Miyu. Loading auto-detects either. |
| `--save-kind TYPE` | Override the GBA save type: `none`, `sram`, `sram64`, `flash64`, `flash128`, `eeprom512`, `eeprom8k` (or `auto` for lazy detection). |
| `--state-out FILE` / `--state-in FILE` | Save or resume a trusted v20 machine snapshot. |
| `--rtc-time UNIX` | Seed a fresh GBA RTC from Unix seconds and use it as the save/load host clock; without it a fresh RTC starts from the host wall clock. |
| `--tilt X,Y` | Feed raw GBA tilt-sensor readings (12-bit, centred around `0x3a0`). |
| `--gyro RATE` | Feed the GBA gyro angular-velocity count. |
| `--solar LEVEL` | Feed the GBA solar level: `0` brightest to `255` darkest. |
| `--palette NAME` | Tint DMG output: `Grayscale`, `DMG Green`, `GB Pocket` or `GB Light` (GB/GBC/SGB only). |
| `--wav FILE` | Record the emulated 48 kHz stereo PCM to a 16-bit WAV file. |
| `--avi FILE` | Record completed frames as uncompressed 24-bit BGR AVI at 60 fps. |
| `--script FILE` | Run a Lua 5.4 script; its global `on_frame` is called after every completed frame. |
| `--cheats FILE` | Load an mGBA `.cheats`, libretro `.cht` or EZ Flash CHT file; enabled sets are merged for the run (GBA only). |
| `--gdb PORT` | Serve GDB RSP on `127.0.0.1:PORT` and wait for one client before running (GBA only). |
| `--config FILE` | Apply mGBA-style `[override.XXXX]` overrides (`savetype`, `hardware`; `idleLoop` parsed, not applied) before saves/RTC load; `--save-kind` wins (GBA only). |

Use a separate save per cartridge. A snapshot requires the same ROM, firmware and model. `--state-in`, `--save` and `--import-save` are mutually exclusive save sources, and no output path may reuse an input path or another output. `--card`, `--import-save`, `--export-save`, `--save-kind`, `--rtc-time`, `--tilt`, `--gyro`, `--solar`, `--gdb`, `--cheats` and `--config` are GBA-only; `--mapper` overrides a GB board kind and `--palette` is rejected on GBA. `--save-format` affects RTC trailer writes only and defaults to `mgba`.

## Embedding

Choose `miyu-core` for emulation and snapshots, or `miyu` for the same API plus sessions, cheats, debugging and link play.

- `Core.init(model, rom)` borrows the ROM for the core's lifetime; prefer heap allocation. `step()` advances one instruction/wait step, `runFrame()` to the next nominal frame boundary. `Frame.pixels` borrows BGR555 until the next step; `rgb24(out)` expands. GB/GBC frames are 160×144, GBA 240×160, `.sgb` 256×224 with the Game Boy window at (48, 40). `setKeys(mask)` is active-high A, B, Select, Start, Right, Left, Up, Down, R, L.
- `drainAudio(out)` returns stereo `i16` at the configured rate (48 kHz default; `setAudioSampleRate` accepts 8,000–192,000 Hz and drops queued frames). `WavRecorder`/`AviRecorder` write 16-bit stereo WAV (`initWithSampleRate` matches a non-default rate) and uncompressed 24-bit BGR 60 fps AVI; CLI `--wav`/`--avi` drive them.
- `setTilt(x, y)`, `setGyro(rate)`, `setSolar(level)` feed GBA sensors (no-ops on GB); `rumble()` reports the motor. `setRtcTime(unix)` loads the GBA RTC; the CLI seeds a fresh RTC from the host wall clock unless `--rtc-time` is given, while `Core.init` leaves 2000-01-01. `RtcSaveFormat`/`saveSizeFor`/`writeSaveFormat` choose mGBA (default 16/48-byte) or legacy Miyu (24/20-byte) trailers; `loadSave` auto-detects both. `setSaveKind` and `Core.reset(allocator, now)` (keeps ROM, battery/RTC, accessories and host-provided GB camera/printer/MBC7 values) round out the API.
- `attachBattleChipGate(flavor)`/`detachBattleChipGate()` and `attachGameBoyPlayer()`/`detachGameBoyPlayer()` attach GBA serial devices (Gate state is snapshotted; GBP adds rumble and screen-logo auto-detection). GB camera/MBC7/printer are reachable only via `core.gb.bus.camera.image` (128×112 grayscale), `bus.printer.enabled` and `bus.mbc7.tilt_x/y`; the CLI has no GB camera/tilt/printer options.
- `setDmgPalette([4]u16)` / `setDmgColors([12]u16)` select DMG tints; `dmgPaletteByName` resolves `Grayscale`, `DMG Green`, `GB Pocket` and `GB Light`. The tint is host state and not stored in snapshots. mGBA's 144 GBC-compat and 46 SGB colour tables are ported; only four named presets exist.
- `Cheats` is the in-memory engine; `CheatFiles` parses mGBA `.cheats`, libretro `.cht` and EZ Flash CHT into a named `Library` (toggle via `setEnabled`, `setEnabledByName`, `enableAll`; `apply`, `patchRom`, `toCheats`). CLI `--cheats FILE` merges enabled sets. Execution hooks, GB cheat files and EZ Flash GBK name conversion are not implemented.
- `Config.parse(allocator, text)` / `applyGba(core)` (CLI `--config FILE`) applies mGBA-style `[override.XXXX]` GBA overrides: `savetype`, `hardware` (RTC/RUMBLE/LIGHT_SENSOR/GYRO/TILT/EREADER; 0 clears, 0x8000 skips, GB_PLAYER/DETECTION error) and `idleLoop` (validated, ignored). `--save-kind` overrides config; GB runtime overrides remain absent.
- `Debugger` offers breakpoints, change watchpoints, tracing, partial disassembly and ELF32 symbols (`Symbols.load`). `Gdb.GdbStub` is the RSP codec; `Gdb.Server` adds loopback TCP (`--gdb PORT`) with target XML, memory, binary `X` writes, `Z0`/`Z1`, `vCont`, memory map, no-ack and Ctrl-C. `Z2`–`Z4` watchpoints, stack traces, full disassembly, `.sym` and an interactive CLI debugger are absent; see [verification](docs/verification.md#gdb-and-debugger).
- `Search` finds byte/halfword/word values and refines by change/increase/decrease. GBA scans read raw RAM/palette/VRAM/OAM/ROM (no MMIO/save windows); GB scans cover the CPU map including cartridge RAM through the bus (mapper/RTC side effects possible). Library-only.
- `Script.init(core)` / `initWithScriptPath(core, path)` host vendored PUC Lua 5.4.8 (`-Dlua=false` stub mirrors the API). `frame()` dispatches `start` (first frame) → `keysRead` → `rumble` (integer 0/1 on change) → `savedataUpdated` (raw battery change) → `frame` + `on_frame`; `emu` covers memory/bus access, keys, timing, metadata, registers, `checksum`, save get/set, `reset` and buffered state: `saveStateBuffer([flags])` defaults to `ALL`; `loadStateBuffer(buffer[, flags[, timestamp]])` defaults to `29` (`ALL & ~SAVEDATA`), preserving current battery bytes/save kind and/or RTC when those flags are clear, restoring all with `ALL`. `storage:getBucket(name)` persists JSON-ish values under `<script dir>/miyu-storage/`; script-directory `require` loads siblings. Not mGBA's typed/LuaJIT environment: `socket`, `image`, `input`, `canvas`, debugger objects, file/slot APIs and screenshots are missing; storage is JSON-ish (no bucket deletion) and `saveStateBuffer` cannot strip extdata. Full API list: [verification](docs/verification.md#host-apis-and-peripherals).

## Compatibility

Miyu is an emulator with a Zig API and CLI, not a drop-in mGBA host. Tables summarise coverage; the gap report with impact and evidence is [docs/parity.md](docs/parity.md).

| System | Implemented | Still missing |
| --- | --- | --- |
| GB / GBC / SGB | SM83, MBC1/2/3/5/30, MBC1M, MMM01, MBC6, M161, HuC1, HuC3, TAMA5, MBC7, Game Boy Camera, GB Printer, selected unlicensed boards, mGBA header-CRC mapper overrides (forced MBC3 RTC, M161, PKJD, NT boards, Li Cheng), CGB double speed, DMG compatibility on CGB, per-dot pixel FIFO, OAM/HDMA, VBlank STAT edges, MBC3 RTC (mGBA 48-byte trailer by default), selectable DMG tints and mGBA per-title colorization tables; Super Game Boy ICD2 (JOYP packet protocol, MLT_REQ, PAL/ATTR/MASK, CHR/PCT/ATTR transfers, 256×224 default border, SOUND/SOU_TRN state); camera/MBC7/printer device models | S-APU playback (state/envelope tracked, not mixed; mGBA also lacks it); auto-SGB and MGB/AGB/SCGB/DMG0/CGB0/CGBE models; public `Core` APIs for Camera/MBC7 tilt/Printer (only `core.gb.bus.*`); cartridge-bus open-bus decay; runtime per-title model/MBC/palette overrides, 44 non-DMG presets and SGB border toggle; PSG noise/high-pass mixer; DMG STAT-write IRQ quirk and sub-M-cycle bus timing; SGB per-scanline transfer capture; MBC1M/MBC2/MBC7/RTC details; GB cheat files |
| GBA | ARM7TDMI/Thumb, WAITCNT timing, DMA with DMA3 capture and takeover open-bus, timers, IRQ, HLE BIOS (including SoftReset) and real BIOS boot, mGBA-aligned PSG/Direct Sound (8,000–192,000 Hz output, default 48 kHz), SRAM 32/64 KiB, EEPROM 512 B/8 KiB with 8 KiB overrides and Classic NES/Pokémon-hack fallbacks, lazy unmarked-save detection, `vbaBugCompat`, modes 0–5, sprites/windows/mosaic/blending/brightness/GREENSWAP, title overrides, tilt/rumble/solar/gyro, Battle Chip Gate variants, Game Boy Player (rumble, logo auto-detect), VFame, 64 MiB multicarts, e-Reader decoded cards | Idle-loop skip; Matrix Memory mapper; AGB Print, debug registers, SWI 0x2A/0xD4; GBP keypad input; opposing-direction filter; e-Reader photo scanner; HBlank/SIO/Misc timing edges; BG map/tile address wrap; GPIO readback/direction; Flash/EEPROM busy timing; SOUNDBIAS resolution and sweep residual; no Dolphin transport (wireless is absent from mGBA too) |

| Host feature / format | Status and limits |
| --- | --- |
| Lua scripting | Lua 5.4.8 subset with `emu` memory/state/save APIs, state flags, callback payloads/events, `storage` JSON buckets, sibling `require`, and `C`/`system`/`util`/`console`. Not mGBA's typed object model/LuaJIT; `socket`, `image`, `input`, `canvas`, debugger objects, file/slot APIs and screenshots are absent. |
| Debugger / GDB | TCP GDB server (`--gdb PORT`) with no-ack, `vCont`, memory map, binary `X` writes and Ctrl-C; breakpoints, change watchpoints and tracing in-process. No `Z2`–`Z4` watchpoints, stack traces, full disassembly, `.sym` symbols or interactive CLI debugger. |
| Cheats | mGBA `.cheats`, libretro `.cht` and EZ Flash CHT import with named sets; `--cheats`; GBA VBA codes; GameShark/CodeBreaker/Action Replay/PARv3/Game Genie engine with conditionals, pointers, fills and PARv3 static IO writes. No execution hooks, conditional ROM patches, GB cheat files or autoload. |
| Memory search, rewind, slots, input movies | Library modules only (not in the CLI). Search lacks strings/guess/alignment/blocks; rewind at parity; slots are 10 in-memory entries with custom `MSL1`; input movies in-memory with CLI `--input`. |
| Logging / config / overrides | No logger; GBA INI overrides cover `savetype`/`hardware` (`idleLoop` parsed, not applied); no runtime GB model/MBC/palette overrides. CLI has no `--debug`, `--log-level`, `--frameskip` or `--version`. |
| Screenshots / recording | CLI writes P6 PPM, 16-bit WAV and uncompressed AVI. No PNG screenshots/PNG states, Lua image API, or `.mvl` video-log capture/replay. |
| Archives / autoload | Plain file paths only; no zip/7z/rar ROMs and no sidecar autoload of patches/saves/cheats/symbols/states. |
| Link / transport | Local 2-player GB/GBC and 2–4-player GBA, UART/JoyBus hooks, Battle Chip Gate and Game Boy Player. No Dolphin TCP transport; GB link is instruction-granular; fixed ports; no e-Reader photo scanner. |
| Integration API | Zig modules + CLI only: no C ABI/libmgba/libretro/Python, no event callbacks/AV stream, no public memory-block/register-metadata/layer/audio-channel enumeration. |

### Format and interoperability boundaries

| Data | Compatibility with mGBA |
| --- | --- |
| Save states | Miyu **v20** is a private `MIYU` format: it cannot load mGBA `.ss*`/PNG states, mGBA cannot load Miyu snapshots, and v20 rejects older Miyu snapshots. |
| Battery saves | Plain raw SRAM/Flash/EEPROM saves are byte-compatible. **RTC saves interoperate:** writes default to mGBA trailers (GBA SIIRTC 16 B; GB MBC3 48 B); legacy Miyu 24 B `RTC1` / 20 B `MB1` still load and are writable via `--save-format miyu`. HuC3/TAMA5 136/40-byte layouts unchanged (timestamp semantics unverified). |
| Save exchange | SPS and GSV only (GBA battery bytes, no RTC/CPU state). **XPS is not supported**; an `.xps` export name is written as SPS. |
| Cheat files | GBA mGBA `.cheats`, libretro `.cht` and EZ Flash CHT import via `--cheats`/`CheatFiles`. No GB cheat files, execution hooks or GBK name conversion. |
| ROM patches | IPS, UPS (reversible) and BPS, explicit `--patch` only; no sidecar autoload. |
| Archives | No zip/7z/rar ROM loading. |
| Screenshots / states / video | No PNG screenshots or PNG states and no `.mvl` video logs; CLI outputs PPM, WAV and AVI only. |
| e-Reader | Raw pre-decoded card dumps only (eight sizes, `--card`); no PNG/photo scanning. |
| GBX | No GBX container metadata; GB/GBC headers and the built-in tables only. |

**Not parity gaps:** wireless/RFU is absent from mGBA HEAD too (Dolphin is the real gap) and mid-line raster is shared with mGBA. S-APU PCM, Game Pak DRQ, PARv3 slowdown/disable and input movies are absent from mGBA or not parity gaps; BPS patches, WAV/AVI, HuC1 IR, SWI 0x19 `SoundBias`, the GB per-dot FIFO and broader SGB coverage are Miyu extras.

[Architecture](docs/architecture.md) · [Verification and formats](docs/verification.md) · [Parity audit](docs/parity.md) · [Performance](docs/performance.md) · [Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md)

No ROMs or firmware are bundled. [MPL-2.0](LICENSE) · [Notices](THIRD_PARTY_NOTICES.md)
