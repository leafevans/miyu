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
| `--mapper TYPE` | Force a GB unlicensed-board mapper kind (one of the `MapperKind` names in `src/cartridge/unlicensed.zig`). |
| `--import-save FILE` | Import GBA battery bytes from an SPS or GSV file (no RTC or CPU state). |
| `--export-save FILE` | Export GBA battery bytes as SPS (`.sps`) or GSV (`.gsv`); an `.xps` filename is encoded as SPS — there is no XPS codec. |
| `--input FRAME:KEYS,...` | Apply scripted key changes: comma-separated `frame:hexmask` events using the `setKeys` bit order; keys hold until the next event. |
| `--save FILE` | Load battery data and replace it atomically on normal exit. |
| `--save-kind TYPE` | Override the GBA save type: `none`, `sram`, `sram64`, `flash64`, `flash128`, `eeprom512` or `eeprom8k`. |
| `--state-out FILE` / `--state-in FILE` | Save or resume a trusted v19 machine snapshot. |
| `--rtc-time UNIX` | Seed a fresh GBA RTC from Unix seconds and use it as the save/load host clock; without it a fresh RTC starts from the host wall clock. |
| `--tilt X,Y` | Feed raw GBA tilt-sensor readings (12-bit, centred around `0x3a0`). |
| `--gyro RATE` | Feed the GBA gyro angular-velocity count. |
| `--solar LEVEL` | Feed the GBA solar level: `0` brightest to `255` darkest. |
| `--palette NAME` | Tint DMG output: `Grayscale`, `DMG Green`, `GB Pocket` or `GB Light` (GB/GBC/SGB only). |
| `--wav FILE` | Record the emulated 48 kHz stereo PCM to a 16-bit WAV file. |
| `--avi FILE` | Record completed frames as uncompressed 24-bit BGR AVI at 60 fps. |
| `--script FILE` | Run a Lua 5.4 script; its global `on_frame` is called after every completed frame. |

Use a separate save per cartridge. A snapshot requires the same ROM, firmware and model. `--state-in`, `--save` and `--import-save` are mutually exclusive save sources, and no output path may reuse an input path or another output. `--tilt`, `--gyro`, `--solar`, `--rtc-time`, `--card`, `--import-save`, `--export-save` and `--save-kind` are GBA-only; `--palette` is rejected on GBA.

## Embedding

Choose one package module: `miyu-core` for emulation and snapshots, or `miyu` for the same API plus sessions, rewind, debugging and link play.

- `Core.init(model, rom)` borrows the ROM for the lifetime of the core. Prefer heap allocation for `Core`.
- `step()` advances one instruction or wait step. `runFrame()` advances to the next nominal frame boundary.
- `Frame.pixels` borrows BGR555 pixels (red in bits 0–4) until the next step. `rgb24(out)` writes three bytes per pixel. GB/GBC frames are 160×144, GBA frames are 240×160 and `.sgb` frames are 256×224 with the 160×144 Game Boy window centered at (48, 40) inside the border.
- `setKeys(mask)` uses active-high bits from low to high: A, B, Select, Start, Right, Left, Up, Down, R, L.
- `drainAudio(out)` returns stereo `i16` frames at the configured rate (48 kHz by default). Drain every frame. The CLI does not play audio, but `--wav FILE` records it through `WavRecorder`. `setAudioSampleRate(hz)` accepts 8,000–192,000 Hz and `audioSampleRate()` reports the current value; changing the rate drops queued frames. `WavRecorder.initWithSampleRate(allocator, hz)` writes a matching WAV header.
- `WavRecorder.init(allocator)`, `append(frames)`, `encode(allocator)` produce a canonical 16-bit stereo 48 kHz WAV. The recorder owns its samples; the encoded bytes are caller-owned.
- `AviRecorder.init(allocator)`, `append(frame)`, `encode(allocator)` produce a video-only uncompressed 24-bit BGR AVI at 60 fps; frames must keep a fixed size.
- `setTilt(x, y)`, `setGyro(rate)` and `setSolar(level)` feed live GBA cartridge sensors and are no-ops on GB; `rumble()` returns the current motor level for GBA or GB. `setRtcTime(unix)` loads the GBA RTC; the CLI seeds a fresh RTC from the host wall clock unless `--rtc-time` is given, while `Core.init` alone leaves it at 2000-01-01. Pass the host clock to `writeSave(out, now)` and `loadSave(data, now)` to persist and fast-forward it while the game is closed.
- `attachBattleChipGate(flavor)` / `detachBattleChipGate()` attach a GBA multi-mode Battle Chip Gate variant; `BattleChip.Flavor` selects battlechip, progress, beast_link or beast_link_us. `attachGameBoyPlayer()` / `detachGameBoyPlayer()` attach the normal-32 Game Boy Player device and expose its rumble through `Core.rumble()`.
- `setDmgPalette([4]u16)` selects the four BGR555 DMG shades; `dmgPaletteByName` resolves the presets above. The tint is host presentation state and is not stored in snapshots.
- The `miyu` module's `Search` finds byte, halfword or word values and refines candidates by changed/increased/decreased relationships. GBA scans read raw RAM/palette/VRAM/OAM/ROM arrays and avoid MMIO and save windows; GB scans cover the CPU address map, including cartridge RAM, and read through the bus, so they can trigger mapper/RTC side effects. Search is library-only.
- `Symbols.load(allocator, elf)` reads ELF32 symbol names for `Debugger.setSymbols`; trace snapshots then include the symbol covering the next PC.
- `Gdb.GdbStub` is a GBA ARM GDB RSP packet codec (`qSupported`, target XML, registers, memory, `Z0`/`Z1` breakpoints, step and polled continue); `Gdb.decodeFrame`/`encodeFrame` provide the `$...#xx` framing. It has no TCP listener, watchpoints, memory-map XML, binary writes, no-ack mode or interrupt-while-running; it is not a complete GDB server.
- Build with `-Dlua=false` to omit the vendored Lua runtime; `Script.init` then returns `error.ScriptingDisabled`.
- `Script.init(core)` opens the vendored Lua 5.4.8 runtime; `load(source, name)` executes a chunk, `frame()` dispatches the `frame` callback event and then calls global `on_frame`, `lastError()` returns captured Lua errors and `deinit()` closes the state. `emu` offers memory reads/writes (with `busRead*`/`busWrite*` aliases), `readRange`, `pc`, `cycles`/`currentCycle`, `frameCounter`/`currentFrame`, key get/set/add/clear, `runFrame`, `step`, metadata (`platform`, `frameCycles`, `frequency`, `romSize`, `getGameTitle`, `getGameCode`), `checksum(type)` (0 CRC32 big-endian bytes, 1 MD5, 2 SHA1), `saveStateBuffer`/`loadStateBuffer`, `getSaveData`/`setSaveData`, `readRegister`/`writeRegister` and `reset([timestamp])`. `emu.memory` exposes raw domains with `read8/16/32`, `readRange`, `write8/16/32`, `base`, `bound`, `size` and `name`: GBA `mem`, `bios`, `wram`, `iwram`, `io`, `palette`, `vram`, `oam`, `cart0/1/2`, `sram` (mGBA's name for SRAM and Flash saves; `flash` is a Miyu alias for Flash carts) and `eeprom`; GB `mem`, `cart0`, `vram`, `sram`, `wram`, `oam`, `io` and `hram`. The Lua prelude adds `C` constants, `system` metadata, `util` bitmask/rectangle helpers and a small `console` shim (`log`, `warn`, `error`, `createBuffer`); a `callbacks` manager supports `add`, `oneshot`, `remove` and `dispatch`, with `frame` dispatched by `frame()` and `reset` by `emu:reset()`/`Script.reset()`. This is a Miyu Lua subset, not mGBA's typed object model or LuaJIT: `storage`, `socket`, `image`, `input`, `canvas` and debugger scripting objects, save-state flags, file/slot state APIs, `loadFile`/`autoloadSave`, callback arguments and most callback events are not implemented. See [verification](docs/verification.md#lua-scripting) and [parity](docs/parity.md#lua-scripting).

## Compatibility

Miyu is an emulator with a Zig API and CLI, not a drop-in mGBA replacement. The tables below summarise coverage and the main gaps; the evidenced, per-domain detail (severity, impact and source pointers) is in [docs/parity.md](docs/parity.md).

| System | Implemented | Still missing |
| --- | --- | --- |
| GB / GBC / SGB | SM83, MBC1/2/3/5/30, MBC1M, MMM01, MBC6, M161, HuC1, HuC3, TAMA5, MBC7, Game Boy Camera, GB Printer, selected unlicensed boards, mGBA-compatible header-CRC mapper overrides (forced MBC3 RTC, M161, PKJD, NT boards, Li Cheng), CGB double speed, DMG compatibility on CGB hardware, per-dot pixel FIFO, OAM/HDMA, VBlank STAT edges, MBC3 RTC, selectable DMG tints and mGBA per-title GB colorization tables; Super Game Boy ICD2 (JOYP packet protocol, MLT_REQ, PAL/ATTR/MASK, CHR/PCT/ATTR transfers, 256×224 default border, SOUND/SOU_TRN command state); camera/MBC7/printer device models | SNES S-APU playback (SOUND/SOU_TRN state and envelope are tracked but not mixed; mGBA also lacks it); auto-SGB model selection and MGB/AGB/SCGB/DMG0/CGB0/CGBE models; public `Core` APIs for Camera/MBC7 tilt/Printer (only `core.gb.bus.*` fields; `setTilt` is a no-op on GB); cartridge-bus open-bus decay; runtime per-title model/MBC/palette overrides, 44 non-DMG named presets and SGB border toggle; PSG noise/high-pass mixer; DMG STAT-write IRQ quirk and sub-M-cycle bus timing; SGB per-scanline transfer capture; MBC1M/MBC2/MBC7/RTC model details |
| GBA | ARM7TDMI/Thumb, WAITCNT timing, DMA with DMA3 video capture and takeover open-bus reads, timers, IRQ, HLE BIOS (including SoftReset) and real BIOS boot, PSG and Direct Sound audio aligned with mGBA (unipolar mix, FIFO rings, SOUNDBIAS; output rate runtime-configurable 8,000–192,000 Hz, default 48 kHz), 32/64 KiB SRAM and EEPROM 512 B/8 KiB size discovery, with 8 KiB EEPROM override entries and Classic NES/Pokémon-hack fallbacks, modes 0–5, regular and affine sprites, windows, mosaic, blending, brightness, GREENSWAP, title overrides, tilt/rumble/solar/gyro devices with host APIs, Battle Chip Gate / Progress / Beast Link via `Core.attachBattleChipGate`, Game Boy Player normal-32 serial device with rumble and mGBA screen-logo auto-detection, VFame bootleg cartridges, 64 MiB bootleg multicarts, e-Reader decoded cards | lazy bus-driven save autodetection, `vbaBugCompat`, runtime per-title overrides and idle-loop skip; Matrix Memory mapper; AGB Print, mGBA debug registers, SWI 0x2A/0xD4; GBP keypad input; opposing-direction filter; e-Reader photo scanner; HBlank-flag/SIO/Misc timing edges; BG map/tile address wrap; GPIO readback/direction semantics; Flash/EEPROM busy timing; SOUNDBIAS resolution/timing approximation and sweep residual; no Dolphin transport (wireless is absent from mGBA too) |

| Host feature / format | Status and limits |
| --- | --- |
| Lua scripting | Lua 5.4.8 subset with an `emu` table, memory domains and a `callbacks` shim. Not mGBA's typed object model or LuaJIT; `storage`, `socket`, `image`, `input`, `canvas` and debugger scripting objects, save-state flags, file/slot state APIs and most callback events are absent. See [docs/parity.md](docs/parity.md) and the embedding note below. |
| Debugger / GDB | In-process breakpoints/change watchpoints/tracing with partial disassembly and ELF32 symbols; GDB is a transport-agnostic RSP codec without a listener, watchpoints, memory map, binary writes or interrupts. No CLI debugger or stack traces. |
| Cheats | In-memory GameShark/Game Genie/CodeBreaker/Action Replay engine with conditionals, pointers, fills and PARv3 static IO writes. No mGBA `.cheats`/libretro `.cht`/EZ Flash CHT files, autoload, named toggleable sets, autodetect, execution hooks, or CLI/Lua exposure. |
| Memory search, rewind, slots, input movies | Library modules only (not in the CLI). Search lacks strings/guess/alignment/blocks; rewind is at parity; slots are 10 in-memory entries with custom `MSL1`; input movies are in-memory with a CLI `--input` key schedule. |
| Logging / config / overrides | No logger, no config or override files; table overrides are compile-time only; no runtime per-title model/MBC/save-type/palette selection. CLI is 19 fixed flags with no `--cheats`, `--debug`, `--gdb`, `--log-level`, `--frameskip`, `--config` or `--version`. |
| Screenshots / recording | CLI writes P6 PPM frames, 16-bit WAV and uncompressed AVI. No PNG screenshots or PNG states, no Lua image API, no `.mvl` video-log capture/replay. |
| Archives / autoload | Plain file paths only; no zip/7z/rar ROMs and no sidecar autoload of patches/saves/cheats/symbols/states. |
| Link / transport | Local 2-player GB/GBC and 2–4-player GBA play, UART/JoyBus hooks, Battle Chip Gate and Game Boy Player. No Dolphin TCP transport; GB link is instruction-granular; ports are fixed; e-Reader has no photo scanner. |
| Integration API | Zig modules + CLI only: no C ABI/libmgba, libretro core or Python bindings, no event callbacks/AV stream and no public memory-block, register-metadata, layer or audio-channel enumeration. |

### Format and interoperability boundaries

| Data | Compatibility with mGBA |
| --- | --- |
| Save states | Miyu v19 is a private `MIYU` format: it cannot load mGBA `.ss*` or PNG states, mGBA cannot load Miyu snapshots, and v19 cannot load older Miyu snapshots. |
| Battery saves | Plain raw SRAM/Flash/EEPROM saves are byte-compatible at the standard sizes. **RTC-bearing saves are not:** GBA SIIRTC saves append a 24-byte Miyu `RTC1` trailer (mGBA: 16 bytes) and GB MBC3 RTC saves append a 20-byte `MB1` trailer (mGBA: 48 bytes). HuC3/TAMA5 suffixes match in size/packing but are unverified. |
| Save exchange | SPS and GSV only (GBA battery bytes, no RTC/CPU state). **XPS is not supported**; an `.xps` export name is written as SPS. |
| ROM patches | IPS, UPS (reversible) and BPS, applied with explicit `--patch`; no sidecar autoload. |
| Archives | No zip/7z/rar ROM loading. |
| Cheat files | No mGBA `.cheats`, libretro `.cht` or EZ Flash CHT import. |
| Screenshots / states / video | No PNG screenshots or PNG states and no mGBA `.mvl` video logs; CLI outputs PPM, WAV and AVI only. |
| e-Reader | Raw pre-decoded card dumps only (eight sizes, `--card`); no PNG/photo scanning. |
| GBX | No GBX container metadata; GB/GBC headers and the built-in tables only. |

**Not parity gaps:** wireless/RFU adapter emulation is absent from mGBA HEAD too (Dolphin is the real transport gap). Mid-line raster effects are not implemented by mGBA either: both render a scanline at HBlank, so this is a shared hardware approximation, not a Miyu shortfall. SNES S-APU PCM output, Game Pak DRQ, PARv3 slowdown/disable codes and input-movie recording are likewise absent from mGBA or not a parity gap; input movies, BPS patches, WAV/AVI recording, HuC1 IR, SWI 0x19 `SoundBias` and broader SGB command coverage are Miyu extras. See [docs/parity.md](docs/parity.md).

[Architecture and code conventions](docs/architecture.md) · [Verification and format notes](docs/verification.md) · [Parity audit against mGBA](docs/parity.md) · [Performance anchors](docs/performance.md) · [Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md)

No ROMs or firmware are bundled. [MPL-2.0](LICENSE) · [Notices](THIRD_PARTY_NOTICES.md)
