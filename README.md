# Miyu

English · [简体中文](README.zh-CN.md)

A headless Game Boy, Game Boy Color and Game Boy Advance emulator written in Zig 0.17.1.

## Quick start

```sh
zig build test
zig build run -Doptimize=ReleaseFast -- gbc game.gbc 30 frame.ppm
```

Tests need no external ROM. The second command exports frame 30. By default Miyu runs one frame and skips BIOS startup.

`miyu [options] gb|gbc|gbc_auto|sgb|gba ROM [frames] [output.ppm]`

`gb` selects DMG hardware, `gbc` forces CGB mode even on a DMG-only header, `gbc_auto` selects CGB or DMG compatibility from the cartridge header, `sgb` is DMG hardware with the Super Game Boy ICD2 (SGB palettes/attributes/border and 256×224 frames), `sgb2` selects the Super Game Boy 2 variant with its boot registers, and `gba` selects Game Boy Advance.

| Option | Purpose |
| --- | --- |
| `--bios FILE` | Boot local firmware before counting frames. |
| `--patch FILE` | Apply IPS, UPS or BPS in memory. |
| `--save FILE` | Load battery data and replace it atomically on normal exit. |
| `--state-out FILE` / `--state-in FILE` | Save or resume a trusted v19 machine snapshot. |
| `--rtc-time UNIX` | Set the host wall clock used for GBA RTC initialisation and battery fast-forward. |
| `--tilt X,Y` | Feed raw GBA tilt-sensor readings (12-bit, centred around `0x3a0`). |
| `--gyro RATE` | Feed the GBA gyro angular-velocity count. |
| `--solar LEVEL` | Feed the GBA solar level: `0` brightest to `255` darkest. |
| `--palette NAME` | Tint DMG output: `Grayscale`, `DMG Green`, `GB Pocket` or `GB Light`. |
| `--wav FILE` | Record the emulated 48 kHz stereo PCM to a 16-bit WAV file. |
| `--avi FILE` | Record completed frames as uncompressed 24-bit BGR AVI at 60 fps. |
| `--script FILE` | Run a Lua 5.4 script; its global `on_frame` is called after every completed frame. |

Use a separate save per cartridge. A snapshot requires the same ROM, firmware and model. Do not combine `--state-in` with `--save`.

## Embedding

Choose one package module: `miyu-core` for emulation and snapshots, or `miyu` for the same API plus sessions, rewind, debugging and link play.

- `Core.init(model, rom)` borrows the ROM for the lifetime of the core. Prefer heap allocation for `Core`.
- `step()` advances one instruction or wait step. `runFrame()` advances to the next nominal frame boundary.
- `Frame.pixels` borrows BGR555 pixels (red in bits 0–4) until the next step. `rgb24(out)` writes three bytes per pixel. GB/GBC frames are 160×144, GBA frames are 240×160 and `.sgb` frames are 256×224 with the 160×144 Game Boy window centered at (48, 40) inside the border.
- `setKeys(mask)` uses active-high bits from low to high: A, B, Select, Start, Right, Left, Up, Down, R, L.
- `drainAudio(out)` returns stereo `i16` frames at the configured rate (48 kHz by default). Drain every frame. The CLI does not play audio, but `--wav FILE` records it through `WavRecorder`. `setAudioSampleRate(hz)` accepts 8,000–192,000 Hz and `audioSampleRate()` reports the current value; changing the rate drops queued frames. `WavRecorder.initWithSampleRate(allocator, hz)` writes a matching WAV header.
- `WavRecorder.init(allocator)`, `append(frames)`, `encode(allocator)` produce a canonical 16-bit stereo 48 kHz WAV. The recorder owns its samples; the encoded bytes are caller-owned.
- `AviRecorder.init(allocator)`, `append(frame)`, `encode(allocator)` produce a video-only uncompressed 24-bit BGR AVI at 60 fps; frames must keep a fixed size.
- `setTilt(x, y)`, `setGyro(rate)` and `setSolar(level)` feed live GBA cartridge sensors; `rumble()` returns the current motor level for GBA or GB. `setRtcTime(unix)` loads the GBA RTC; pass the host clock to `writeSave(out, now)` and `loadSave(data, now)` to persist and fast-forward it while the game is closed.
- `attachBattleChipGate(flavor)` / `detachBattleChipGate()` attach a GBA multi-mode Battle Chip Gate variant; `BattleChip.Flavor` selects battlechip, progress, beast_link or beast_link_us. `attachGameBoyPlayer()` / `detachGameBoyPlayer()` attach the normal-32 Game Boy Player device and expose its rumble through `Core.rumble()`.
- `setDmgPalette([4]u16)` selects the four BGR555 DMG shades; `dmgPaletteByName` resolves the presets above. The tint is host presentation state and is not stored in snapshots.
- The `miyu` module's `Search` finds byte, halfword or word values in raw console RAM without touching MMIO or save devices, and refines candidates by changed/increased/decreased relationships.
- `Symbols.load(allocator, elf)` reads ELF32 symbol names for `Debugger.setSymbols`; trace snapshots then include the symbol covering the next PC.
- `Gdb.GdbStub` handles GBA ARM GDB RSP payloads (`qSupported`, target XML, registers, memory, breakpoints, step and polled continue); `Gdb.decodeFrame`/`encodeFrame` provide the `$...#xx` framing.
- Build with `-Dlua=false` to omit the vendored Lua runtime; `Script.init` then returns `error.ScriptingDisabled`.
- `Script.init(core)` opens the vendored Lua 5.4.8 runtime; `load(source, name)` executes a chunk, `frame()` calls global `on_frame` if present, `lastError()` returns captured Lua errors and `deinit()` closes the state. A Lua `callbacks` manager supports mGBA-style `callbacks:add("frame", fn)`, `oneshot` and `remove`; `frame()` dispatches the `frame` event before calling global `on_frame`. The `emu` table offers `read8/read16/read32`, `readRange`, `write8/write16/write32`, `pc`, `cycles`, `setKeys`, `addKeys`, `clearKeys`, `addKey`, `clearKey`, `getKey`, `getKeys`, `runFrame` and `step`; `busRead8/16/32` and `busWrite8/16/32` alias the memory calls. Metadata is available as `platform`, `frameCounter`, `frameCycles`, `frequency`, `romSize`, `getGameTitle`, `getGameCode` and `checksum(type)` (0 CRC32 big-endian bytes, 1 MD5, 2 SHA1). `emu:saveStateBuffer()` / `emu:loadStateBuffer(data)` round-trip snapshots; `emu:getSaveData([timestamp])` / `emu:setSaveData(data[, timestamp])` exchange raw battery data; `emu:readRegister(name)` / `emu:writeRegister(name, value)` access named CPU registers. `emu:reset([timestamp])` resets CPU/peripheral state while preserving battery data and accessories; `Script.reset(now)` additionally dispatches the `reset` callback event, and `Script.dispatch(event)` lets the host fire other callback events. Both `emu.read8(addr)` and `emu:read8(addr)` work. `emu.memory` exposes raw memory domains with `read8/16/32`, `readRange`, `write8/16/32`, `base`, `bound`, `size` and `name`: GBA has `mem`, `bios`, `wram`, `iwram`, `io`, `palette`, `vram`, `oam`, `cart0/1/2`, and save-specific `sram`/`flash`/`eeprom`; GB has `mem`, `cart0`, `vram`, `sram`, `wram`, `oam`, `io` and `hram`. Lua scripting is not mGBA's LuaJIT engine or full object model: GUI/canvas, sockets and debugger scripting objects are not implemented yet.

## Compatibility

| System | Implemented | Still missing |
| --- | --- | --- |
| GB / GBC / SGB | SM83, MBC1/2/3/5/30, MBC1M, MMM01, MBC6, M161, HuC1, HuC3, TAMA5, MBC7, Game Boy Camera, selected unlicensed boards, mGBA-compatible header-CRC mapper overrides (forced MBC3 RTC, M161, PKJD, NT boards, Li Cheng), VFame bootleg SRAM remapping and out-of-ROM pattern reads, 64 MiB bootleg multicart banks, CGB double speed, DMG compatibility on CGB hardware, pixel FIFO, OAM/HDMA, VBlank STAT edges, MBC3 RTC, selectable DMG tints and mGBA per-title GB colorization tables; Super Game Boy ICD2 (JOYP packet protocol, MLT_REQ, PAL/ATTR/MASK, CHR/PCT/ATTR transfers, 256×224 default border, SOUND/SOU_TRN command state) | SNES S-APU playback (SOUND/SOU_TRN state and envelope are tracked but not mixed into PCM); a few bus-contention and LCD/APU timing edges |
| GBA | ARM7TDMI/Thumb, WAITCNT timing, DMA with DMA3 video capture and takeover open-bus reads, timers, IRQ, HLE BIOS (including SoftReset) and real BIOS boot, PSG and Direct Sound audio aligned with mGBA (unipolar mix, FIFO rings, SOUNDBIAS), 32/64 KiB SRAM and EEPROM 512 B/8 KiB size discovery, modes 0–5, regular and affine sprites, windows, mosaic, blending, brightness, GREENSWAP, title overrides, tilt/rumble/solar/gyro devices with host APIs Battle Chip Gate / Progress / Beast Link via `Core.attachBattleChipGate`, and Game Boy Player normal-32 serial device with rumble and mGBA screen-logo auto-detection | mid-line raster effects, some HBlank-flag/SIO/Misc timing edges, fixed 48 kHz / SOUNDBIAS transition approximation, wireless and Dolphin transport |

[Architecture and code conventions](docs/architecture.md) · [Verification and format notes](docs/verification.md) · [Performance anchors](docs/performance.md) · [Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md)

No ROMs or firmware are bundled. [MPL-2.0](LICENSE) · [Notices](THIRD_PARTY_NOTICES.md)
