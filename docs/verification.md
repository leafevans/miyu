# Verification and formats

[Miyu](../README.md) · [简体中文](verification.zh-CN.md) · [Parity audit against mGBA](parity.md)

## Regression tests

Run from the repository root. External checks require local ROMs; image comparison also needs Pillow. Tool descriptions, dependencies and optional reference-comparison commands are indexed in [tools/README.md](../tools/README.md).

```sh
zig build test-core
zig build -Doptimize=ReleaseFast
zig build test -Doptimize=ReleaseFast
zig build bench -Doptimize=ReleaseFast
python tools/test_save.py
python tools/suite.py .zig-cache/mgba/cinema/gb/blargg/cpu_instrs --output report.json
python tools/stability.py
python tools/compatibility.py --frames 3600 game.gba
python tools/test_battery.py
python tools/test_exchange.py
python tools/mgba_compare.py --core /path/to/mgba_libretro.dll
zig build regress -Doptimize=ReleaseFast -- .zig-cache/mgba/cinema/gb/acid
python tools/cinema.py .zig-cache/mgba/cinema/gba --bgr555
```

Latest local results (2026-12-15): `test-core` 243/243 and ReleaseFast `test` 367/367 (361 main + 2 suite + 4 CLI options); GBA BGR555 cinema 3/3; battery protocol script (Flash/EEPROM/MBC3) OK. Mooneye 99 passed and 14 unsupported (SGB/MGB/AGB/DMG0/CGB0 hardware variants and visual fixtures); SGB boot ROMs `boot_regs-sgb`, `boot_hwio-S` and `boot_div-S` pass with `--model sgb` (SGB2 boot state is modelled via `--model sgb2`; SGB2 hardware-specific audio/link differences remain untested). acceptance 66 passed and 9 unsupported. Blargg 40 passed, 1 failed (`dmg_sound/10`, also xfail in mGBA) and 0 timeouts. SameSuite 12 passed, 62 failed, 5 unsupported. GBA Suite r94 6,990/6,998 excluding video tests (NanoBoyAdvance 6,915/7,002; Timer count-up 935/936; SIO timing 4/4; Misc 5/12). State v19 cannot load older snapshots; the v19 snapshot bump does not change the battery-save file format (raw saves and the Miyu RTC trailers are unchanged). Performance anchors, audio fast-path A/B and the VRAM halfword A/B result live in [performance.md](performance.md); its anchor table is historical and not re-measured for this tree. The full comparison with mGBA, including format boundaries and the gaps that remain in each core, is in [parity.md](parity.md).

## Cartridge and state formats

`Core.initWithBios(model, rom, firmware)` borrows both images and returns at reset. GB/GBC unmap firmware via FF50; GBA uses firmware SWI and IRQ vectors. `Core.init` still skips boot.

Firmware sizes: GB 256 B, GBC 2304 B, GBA 16 KiB. Allocate the core on the heap and use `initInto` or `bootInto` on constrained stacks.

### Battery saves

`--save` loads at startup and atomically replaces the save on normal exit. Use a separate path per game and back up imports. Omitting it disables file access for saves. GBA selects the save device from library marker strings (`FLASH1M_V` → 128 KiB Flash, `FLASH512_V`/`FLASH_V` → 64 KiB Flash, `EEPROM_V` → provisional 512 B EEPROM, anything else → 32 KiB SRAM), then applies the 104-entry game-code override table. Override entries that mGBA marks as 8 KiB EEPROM now force `eeprom8k`; fallbacks cover Classic NES Series game codes beginning with `F` (8 KiB EEPROM) and unknown Gen III Pokémon hack titles / `AXVE` (128 KiB Flash + RTC). There is no lazy bus-driven autodetection: unmarked cards stay SRAM unless `--save-kind` overrides the choice. `--save-kind` accepts `none`, `sram`, `sram64`, `flash64`, `flash128`, `eeprom512` or `eeprom8k`; `sram64` is the 64 KiB part selected by mGBA's `SRAM512` save type, and a high-block EEPROM access still upgrades a provisional 512 B part to 8 KiB while preserving the low bytes. Per-title config overrides and `vbaBugCompat` are not implemented; the CLI's `--save-kind` is global.

Plain saves contain raw RAM: standard SRAM/Flash/EEPROM sizes are byte-compatible with mGBA. MBC3 RTC and SIIRTC cartridges append a Miyu-specific 20- or 24-byte clock trailer respectively; mGBA uses 48- and 16-byte trailers, so RTC-bearing saves are **not** interchangeable (loading an mGBA RTC save fails Miyu's exact-length check, and vice versa). HuC3 and TAMA5 append 136 and 40 clock bytes with the same packed layout and lengths as mGBA; treat their timestamp semantics as unverified. These trailers are not save states. Use `saveSize`, `loadSave` and `writeSave` with caller-owned buffers and Unix seconds. Flash and EEPROM writes omit busy delays, so polling DQ7/Q6 or busy status is not modelled.

`--import-save FILE` and `--export-save FILE` exchange GBA battery bytes through SPS (SharkPort) or GSV containers only, excluding RTC and CPU state. There is no XPS codec: an `.xps` output filename is encoded as SPS, and an actual XPS file is not recognized. `--import-save` cannot be combined with `--save` or `--state-in`. GSV checksum is left zero and hardware interoperability has not been tested.

### Save states

`Core.saveState` returns a caller-owned buffer. `Core.loadState` validates a temporary machine before replacing the live one. Version 19 stores little-endian fields and queued audio including the host-selected sample rate and derived DMG high-pass coefficient, not ROM or firmware; the GB peripheral state is nested under `timer`, `serial`, `dma` and `rtc`, the GBA Direct Sound FIFO is an 8×32-bit ring with prefetched internal-sample state, the DMA3 video-capture latch, DMA takeover open-bus state and EEPROM command address width, the optional VFame SRAM mode/sequence state and optional bootleg-multicart bank/settle state are stored with the GBA bus, and the model tag distinguishes DMG hardware, CGB hardware in CGB mode, CGB hardware in DMG compatibility mode, SGB (tag 4), SGB2 (tag 5) and GBA. SGB and SGB2 snapshots also carry the ICD2 receiver, palettes/attribute files, CHR/map/system palette RAM, 256×224 frame, screen indices and SOUND/SOU_TRN envelope state. Match the model, ROM, firmware and version. Only load trusted files: BLAKE3 checks integrity, not authenticity. Do not combine `--state-in` with `--save` or `--import-save`.

Miyu snapshots are a private `MIYU` v19 format, not mGBA states: mGBA's `.ss*`/PNG states cannot be loaded, Miyu snapshots cannot be loaded by mGBA, and v19 cannot load older Miyu snapshots. There are no state flags/extdata, embedded screenshots or side-channel savedata; loading a state restores the snapshot's battery bytes as part of the machine state.

### mGBA interoperability at a glance

| Data | Status |
| --- | --- |
| Plain battery saves (no RTC) | Byte-compatible at the standard chip sizes. |
| GBA SIIRTC / GB MBC3 RTC saves | **Not compatible** (Miyu 24/20-byte trailers; mGBA 16/48-byte trailers). |
| HuC3 / TAMA5 clock suffix | Same 136/40-byte size and packing; timestamp semantics unverified. |
| Save states | **Not compatible** in either direction (Miyu v19 private format). |
| SPS / GSV save exchange | Supported for GBA battery bytes; **XPS is not supported** (neither emulator's core has an XPS codec). |
| ROM patches | IPS/UPS shared; Miyu adds BPS. Explicit `--patch` only (no sidecar autoload). |
| Cheat files | No `.cheats`, libretro `.cht` or EZ Flash CHT import. |
| Archives | No zip/7z/rar ROM loading. |
| PNG screenshots/states, `.mvl` video logs | Not supported; CLI writes PPM, WAV and AVI. |
| Raw e-Reader card dumps | Same eight raw sizes; no PNG/photo scanning. |

## Sessions and devices

`Session.init(allocator, core, budget)` borrows a core and sets the rewind budget in bytes (zero disables it). `refresh(keys)` advances one host refresh at 0.25× to 4× speed. Set `paused`, call `step(keys)` for one frame or `back()` to rewind.

### Host APIs and peripherals

Host peripheral APIs on `Core`: `setTilt(x, y)` updates the GBA tilt readings latched by the cartridge register window; `setGyro(rate)` updates the raw gyro count; `setSolar(level)` sets the 0..255 solar threshold; `rumble()` polls the current GBA GPIO or GB MBC5/unlicensed motor level. `setRtcTime(unix_seconds)` loads the GBA SIIRTC calendar from Unix seconds (2000–2099), and `writeSave(out, now)` / `loadSave(data, now)` use the host clock to persist the battery trailer and fast-forward the RTC while the game is closed. Snapshot v19 stores GPIO sensor state and the RTC calendar. `setTilt`, `setGyro` and `setSolar` are GBA-only and are no-ops on a GB core; `Core.setRtcTime` returns `error.RtcUnavailable` when the cartridge has no RTC.

The CLI exposes `--rtc-time`, `--tilt`, `--gyro` and `--solar`. Without `--rtc-time`, a fresh GBA RTC is seeded from the host wall clock; an explicit `--rtc-time` seeds a fresh RTC deterministically and is the `now` passed to battery save/load. A loaded battery save or `--state-in` keeps its persisted calendar instead. Host sensor values override values restored from a snapshot on the same run. Embedders that call `Core.init`/`boot` directly must seed the RTC themselves with `Core.setRtcTime`: the library default is still 2000-01-01, and there is no host RTC provider callback.

`Core.reset(allocator, now)` resets CPU/peripheral state, restarts loaded firmware, keeps ROM, battery/SRAM, RTC state and serial accessories, and preserves host-provided GB camera images, the printer attachment and MBC7 tilt readings. Unlike mGBA's `emu:reset`, it does not invoke callbacks itself; `Script.reset(now)` is the host helper that also dispatches the Lua `reset` event.

GB cartridge peripherals are implemented but not on the public `Core` API: the Game Boy Camera accepts a 128×112 grayscale frame via `core.gb.bus.camera.image` (capture is immediate; no webcam access), printing is enabled with `core.gb.bus.printer.enabled`, and MBC7 tilt is the pair `core.gb.bus.mbc7.tilt_x` / `tilt_y`. There is no camera/printer attach function and no GB tilt method; `Core.reset` keeps the values, but embedders must reach into `core.gb.bus` to set them. The CLI has no GB camera, printer or tilt options. See [parity.md](parity.md) for how mGBA exposes these as host peripherals.

### Palettes and serial accessories

`Core.setDmgPalette(colors)` selects four BGR555 shades for DMG rendering and expands them across BG, OBJ0 and OBJ1; `Core.setDmgColors(colors)` accepts all twelve. mGBA's per-title colorization tables are ported (144 GBC-compatibility entries and 46 SGB-preference entries, keyed by CRC32 of the 80-byte header at 0x100); DMG/CGB-compat init applies the GBC table and SGB mode applies the SGB-preference table. Dynamic SGB palette packets still take precedence. `miyu.dmgPaletteByName` accepts `Grayscale`, `DMG Green`, `GB Pocket` and `GB Light`, also exposed as CLI `--palette`. The tint is host presentation state and is deliberately excluded from snapshots. Only these four named presets exist (mGBA ships 48); per-title model/MBC/palette overrides and a border-hide toggle are not implemented.

GBA Battle Chip Gate families are attached with `Core.attachBattleChipGate(.battlechip | .progress | .beast_link | .beast_link_us)`. The gate answers multi-mode transfers from SIOMLT_SEND using mGBA's sync/resync, unknown, data, ID and end state machine and its baud-indexed one-device transfer cycles. Gate state lives in the SIO state and round-trips through snapshot v19. Local multiplayer and a gate are mutually exclusive; a gate is ignored while `sio.linked` is set.

The Game Boy Player is attached explicitly with `Core.attachGameBoyPlayer()` and detached with `detachGameBoyPlayer()`. It answers normal-32 transfers with mGBA's 13-entry reply table, resets the reply cursor at each frame start, masks SIOCNT like mGBA's `writeSIOCNT`, and interprets late `0x22` start commands as rumble state, which `Core.rumble()` ORs with cartridge rumble. At frame start Miyu also performs mGBA's screen-logo check: the 128 palette bytes must equal the GBP logo palette and MurmurHash3-32 of VRAM[0x4000..0x8000] must equal 0xEEDA6963; a match auto-attaches the GBP unless a local link, gate or explicit GBP is present. GameCube button input through the GBP keypad and the `inputsPosted` timing are not modelled.

### Lua scripting

`Script.init(core)` opens the vendored PUC Lua 5.4.8 runtime (`-Dlua=false` builds the disabled stub, where `Script.init` returns `error.ScriptingDisabled`). `load(source, name)` runs a protected chunk (`name` is currently ignored for chunk diagnostics), `frame()` dispatches the `frame` callbacks-manager event and then calls global `on_frame`, `lastError()` exposes Lua errors, and `deinit()` closes the state. `Script.dispatch(event)` fires another callbacks-manager event; `Script.reset(now)` resets the core and dispatches `reset`; `emu:reset([timestamp])` resets the machine and dispatches `reset` after a successful reset (`Core.reset` itself still does not invoke callbacks).

The `emu` table supports dot and colon calls: `read8/16/32`, `write8/16/32`, `busRead8/16/32`/`busWrite8/16/32` aliases, `readRange`, `pc`, `cycles`/`currentCycle`, `frameCounter`/`currentFrame`, `frameCycles`, `frequency`, `romSize`, `platform`, `getGameTitle`, `getGameCode`, `setKeys`, `addKeys`, `clearKeys`, `addKey`, `clearKey`, `getKey`, `getKeys`, `runFrame`, `step`, `checksum(type)`, `saveStateBuffer`/`loadStateBuffer`, `getSaveData`/`setSaveData`, `readRegister`/`writeRegister` and `reset([timestamp])`. `emu.memory` exposes mGBA-shaped raw domains with `read8/16/32`, `readRange`, `write8/16/32`, `base`, `bound`, `size` and `name`. GBA domains are `mem`, `bios`, `wram`, `iwram`, `io`, `palette`, `vram`, `oam`, `cart0/1/2`, `sram` (mGBA's name for SRAM and Flash saves; 64K/128K Flash reports the `Flash` name, and the 128K part exposes the currently banked 64 KiB window) and `eeprom`; `flash` remains a Miyu alias for Flash carts. GB domains are `mem`, `cart0`, `vram`, `sram`, `wram`, `oam`, `io` and `hram`. Offsets wrap on the mapped window; GBA EWRAM/IWRAM and save bytes are accessed directly while palette/VRAM/OAM/IO go through the bus to keep renderer caches coherent. Metadata sizes are Miyu-defined, not mGBA memory blocks: for example GB `cart0` always reports `0x800000` (8 MiB) and `sram` `0x8000` regardless of the actual ROM/RAM size, and GBA `cart0` reports the loaded ROM length.

The prelude installed by `Script.init` adds mGBA-style helpers: `C` with `PLATFORM`, `CHECKSUM`, `SAVESTATE`, `GBA_KEY` and `GB_KEY` tables; `system` with `version` (`"0.0.0"`), `program`, `branch`, `commit` and `revision`; `util.makeBitmask`, `util.expandBitmask`, `util.newRectangle` and `util.newSize`; and a `console` shim with `log`/`warn`/`error` (stdout/stderr) and an in-memory `createBuffer` text buffer (80×24 default). A Lua `callbacks` manager supports `callbacks:add`, `oneshot`, `remove` and `dispatch`; callback errors are contained. `frame` is dispatched automatically by `Script.frame()` and `reset` by `emu:reset()`/`Script.reset()`; other events are only delivered when the host calls `Script.dispatch(event)`, and callback arguments are not passed through.

Known limits: this is a Miyu Lua subset, not mGBA's typed object model (`mScriptContext`) or LuaJIT. `storage` (JSON buckets), `socket`, `image` (PNG/canvas), `input` and debugger scripting objects are not implemented; `console` is only the shim above, not a logger; `C.WATCHPOINT_TYPE`, `script.dir`/`script.path` metadata, breakpoint/watchpoint APIs, `loadFile`/`autoloadSave`/`loadSaveFile`, file and slot state methods, and screenshots are absent. Save-state buffer flags are ignored: `loadStateBuffer` always restores the full snapshot including battery data. `require` searches the process `package.path`/CWD rather than the script directory. `load`'s `name` argument is ignored. `emu.memory` metadata and wrapping are Miyu-defined and must not be assumed to match mGBA's blocks. CLI `--script FILE` loads one script before running and invokes `on_frame` after each completed frame. The full comparison is in [parity.md](parity.md#lua-scripting).

### GDB, recorders and search

`miyu.Gdb` provides a transport-agnostic GDB RSP codec for GBA ARM targets: `Gdb.decodeFrame`/`encodeFrame` handle the `$payload#xx` framing with checksum validation; `Gdb.GdbStub.handle` accepts payloads without `#` and appends framed replies. It handles `?`, `g/G`, `p/P` registers, `m/M` memory via `Debugger.peek`/`poke`, `Z0`/`Z1` breakpoints, `s` step, `qSupported`, one `target.xml`, `qAttached`/`qC`, and polled `c` continue via `poll`, which advances a running continue until a debugger breakpoint/watchpoint or its step budget. There is no TCP listener, GDB serial transport, CLI `--gdb` switch, watchpoint packets (`Z2`–`Z4`), memory-map XML, binary `X` write, no-ack mode or interrupt-while-running; stop replies are plain `S05`. `QStartNoAckMode+` is not advertised. Treat it as a packet helper, not a complete GDB server.

The `miyu` package exports `WavRecorder` for stereo `i16` PCM: `append` takes `Core.drainAudio` frames and `encode` returns a canonical RIFF/WAVE byte buffer. `WavRecorder.init` writes a 48 kHz header; `WavRecorder.initWithSampleRate(allocator, hz)` matches a different configured rate. CLI `--wav FILE` drains audio after each emulated frame and writes at the 48 kHz default (the CLI has no rate flag). `AviRecorder` writes video-only uncompressed 24-bit BGR RIFF/AVI at 60 fps with bottom-up rows, 4-byte stride padding, `00db` chunks and an `idx1` keyframe index; CLI `--avi FILE` appends each completed frame (step-aligned frame paths stay audio-only) and both recording flags can be combined. There is no video-log (`.mvl`) support.

It also exports `Search`: `find`/`findInRam` scan byte, halfword or word values and `refine` filters previous hits by changed, unchanged, increased or decreased (or equal) values. GBA scans read raw EWRAM/IWRAM/palette/VRAM/OAM and cart ROM arrays and exclude MMIO and save windows; GB scans cover the 16-bit CPU address map, including the cartridge RAM window, and read through the bus, so a GB search is not guaranteed free of mapper or RTC side effects. Search has no CLI or Lua exposure.

### Other `miyu` modules

- Call `Session.deinit()`. Set `mode` to `live`, `record` or `playback`. `Input.Movie` stores inputs only; replay from the same starting state. Use `input.combos` and `turbo_mask` for bindings. CLI `--input FRAME:KEYS,...` applies comma-separated key changes (`frame:hexmask` with the `setKeys` bit order); keys hold until the next event.
- Use slots 1–9 for manual saves. `autosave_interval` writes slot 0 in memory. `Slots` provides previews and export/import; the host persists files. Rewind budgets exclude temporary serialization buffers. Slots/rewind are library-only (the CLI exposes only `--state-in`/`--state-out`).
- `Cheats` supports subsets of GameShark, Game Genie, CodeBreaker and Action Replay. Action Replay/PAR v3 static GBA IO-write opcodes (`0xC6`/`0xC7`) target the 0x04000000-0x040003FF IO page through the normal bus with its readback masks and side effects. Apply Game Genie with `patchRom` on a writable copy before initialization. Cheats are loaded from memory as text; there is no cheat-file parser, autoload, execution hook, enable/disable set or CLI/Lua exposure.
- `Debugger` provides registers, memory inspection, stepping, breakpoints, tracing, partial disassembly, optional ELF32 symbol names (`Symbols.load` + `Debugger.setSymbols`; `trace().symbol` covers the next PC) and up to 16 change watchpoints (`addWatchpoint(address, length)`, 1–32 bytes each). Watchpoints sample at instruction boundaries and report the first modified address in `Stop.watch` with `reason == .watchpoint`; they do not intercept read-only or transient accesses. There is no stack trace, no CLI debugger and no read/write watchpoint. `Link` connects two local systems; `Multiplayer` supports 2–4 local GBA systems.
- `bus.mbc7` handles tilt and EEPROM. Enable `bus.printer.enabled` for GB printing or `bus.gpio.solar` / `gyro` for GBA sensors. Pocket Camera accepts a 128×112 grayscale frame via `bus.camera.image`; capture is immediate. No webcam access, wireless adapter or Dolphin transport.

## Super Game Boy

`Model.sgb` (CLI: `sgb`) runs DMG hardware with the Super Game Boy ICD2. JOYP P14/P15 transitions assemble 128-bit packets; `MLT_REQ` selects one/two/four controllers and reading JOYP with both lines high returns the controller ID ($xF..$xC). Implemented commands: PAL01/PAL23/PAL03/PAL12/PAL_SET, ATTR_TRN/ATTR_SET/ATTR_BLK/ATTR_LIN/ATTR_DIV/ATTR_CHR, CHR_TRN, PCT_TRN, MASK_EN, DATA_SND, DATA_TRN, SOUND, SOU_TRN, MLT_REQ, JUMP and the ATRC_EN/TEST_EN/ICON_EN/PAL_PRI/OBJ_TRN control state. SGB frames are 256×224 BGR555: the 160×144 Game Boy window is centered at (48, 40), SGB palettes/attributes drive its colors, and the default border is rendered from CHR/map RAM; CHR/PCT/ATTR/DATA/PAL/SOU transfers capture the displayed 2-bit screen after the documented two-frame delay. `tools/suite.py --model sgb` runs SGB-only ROMs.

`Model.sgb2` (CLI: `sgb2`) enables the same ICD2 with SGB2 post-boot registers (A=FF, F=00, BC=0014, DE=0000, HL=C060) and its DIV phase; its BIOS MD5 `e0430bca9925fb9882148fd2dc2418c1` is recognized.

Known limits: SGB2 hardware-specific clock/audio/link differences are not separately modelled; `SOUND`/`SOU_TRN` update envelope and S-APU program state but are not mixed into the PCM output (mGBA does not implement S-APU output either); DATA_SND/DATA_TRN/JUMP and SNES control flags are observable state only; VRAM-transfer capture is frame-end rather than per-scanline; the border cannot be hidden. SGB is opt-in: `gbc_auto` and `.gb` do not auto-select SGB from the cartridge header (mGBA's `GBDetectModel` does); pass `--model sgb` or `--model sgb2` explicitly.

## Compatibility limits

| Area | Tested scope | Limits |
| --- | --- | --- |
| GB mappers | Synthetic MBC1M, MMM01, MBC6, M161, HuC3, TAMA5 and selected unlicensed boards. Override with `--mapper` (an unlicensed `MapperKind`). | Read-only MBC6 Flash; no HuC3 infrared or buzzer; no per-title runtime model/MBC/palette overrides; MBC2 save layout and MBC1M detection differ from mGBA (see parity). |
| e-Reader | `--card FILE` for PEAJ, PSAJ and PSAE (raw pre-decoded card dumps up to 5457 bytes). Register, strip and queue tests. | No physical card, firmware or photo verification; no PNG/photo image scanner. |
| Link | Local 2–4 player GBA, UART bytes and JoyBus commands. Restore each core and the scheduler in original port order. | No Dolphin TCP transport; no wireless (absent from mGBA HEAD too); GB link is instruction-granular rather than bit-level; fixed port membership. |
| Exchange | `--import-save FILE` and `--export-save FILE` support SPS and GSV battery bytes (GBA), excluding RTC and CPU state. An `.xps` outcome is an SPS container. | **XPS is not supported**; GSV checksum unknown; no hardware interoperability test; RTC-bearing saves are not mGBA-compatible. |
| Cheats | Conditional blocks, pointers, fills, reseeding, static ROM patches and PAR v3 static GBA IO writes. | No execution hooks, PAR slowdown/disable commands, full master-code support, arbitrary I/O writes outside the IO page, cheat-file formats, autoload, named/enabled sets, autodetect, or CLI/Lua wiring. |
| Formats | Raw saves, SPS/GSV exchange, IPS/UPS/BPS patches, PPM/WAV/AVI output. | No mGBA save states, PNG screenshots or PNG states, `.mvl` video logs, zip/7z archives, mGBA `.cheats`/libretro `.cht`/EZ Flash CHT files, or mGBA-compatible RTC save trailers. |

MBC6 hosts attach a 1 MiB buffer at `bus.flash`; the CLI allocates it automatically. Snapshots omit external Flash. HuC3 and TAMA5 append 136 and 40 clock bytes respectively. Full details and evidence are in [parity.md](parity.md).

## Hardware notes

GBA BIOS emulation supports `Halt`, `IntrWait` and `VBlankIntrWait`. For the latter two, the game’s IRQ handler must record acknowledged interrupts at `0x03007FF8`. Clearing IF alone does not complete the wait.

`Div`, `DivArm` and `Sqrt` provide integer math. `CpuSet` copies or fills halfwords or words. `CpuFastSet` rounds up to groups of eight words. A `step()` can advance one transfer batch; timings are approximate.

HLE includes affine transforms, BitUnPack, LZ77, Huffman, RLE, differential filters, RegisterRamReset, SoundBias and MidiKey2Freq. Synchronous decompression is capped at 256 KiB; timings are approximate. `SoftReset` (SWI 0x00) clears r0–r12 and flags, installs the System stack `SP=0x03007F00`, `LR=target`, the IRQ/Supervisor stacks and returns to the ROM/EWRAM entry point in System mode, matching mGBA's HLE BIOS.

CPU and DMA share WAITCNT. HALT advances to timer or LCD events. DMA startup uses three cycles and IRQ delivery a seven-cycle delay. Pipeline and bus arbitration timing remain approximate.

The GB/GBC APU uses half-dot timestamps and lazily settled channel phases. Its frame sequencer follows DIV falling edges (including DIV resets and CGB speed switching), and models NRx2 zombie writes, sweep restarts, wave-RAM access windows, DMG trigger corruption and the first-sample delay. GBA timers add the one-clock start offset when enabled from stopped; DMA overlaps IWRAM execution with bus-time beats; an MSR that unmasks IRQs waits for the seven-cycle propagation delay. The current GBA Suite r94 result is 6,990/6,998: Timing 2,020/2,020, Timer count-up 935/936, Multiply long 72/72, DMA 1,244/1,244, Misc 5/12, SIO R/W 90/90. Intermediate totals of 6,985/6,998 and 6,986/6,998 from earlier steps are historical; the integrated NanoBoyAdvance reference scores 6,915/7,002 (Timer 936/936, Multiply long 72/72, Timing 2,020/2,020, Misc 5/12).

The GBA HLE BIOS follows mGBA's stub table: unknown, SoundDriver and MusicPlayer calls return safely; RegisterRamReset clears both wave banks; CpuSet/FastSet clobber r3; BitUnPack and Huffman accept mGBA's ranges; and SOUND1-4 read zero while SOUNDCNT_X is disabled. Per-title cartridge overrides derived from mGBA select save type and RTC, solar, gyro, tilt, rumble or e-Reader hardware; tilt uses the SRAM-window register protocol and rumble drives GPIO pin 3. The PPU models STEREOCNT green swap, scroll/BLDY/window readback masks and the scanline BG-enable pipeline. Lines are still composed at HBlank, so a mid-line register write does not split the current scanline from the written dot; mGBA also composes each line at HBlank, so this is a shared hardware limitation rather than a parity gap. On CGB, HDMA mirrors block state in HDMA5 and honours source/destination alignment, VRAM-source rejection, mode-0 immediate blocks and LCD-off single-block transfers; VBlank raises the OAM STAT source once; post-boot I/O, DIV and HRAM follow the CGB boot ROM; and writing zero releases the MBC3 RTC latch.

`Model.gbc_auto` selects CGB hardware and lets the cartridge header's CGB flag choose CGB or DMG compatibility mode; `.gbc` still forces CGB mode and `.gb` stays DMG hardware. It never selects SGB from the header: use `--model sgb` or `--model sgb2`. A DMG-only cartridge on CGB hardware gets the CGB boot ROM's compatibility state (DIV=0x2674, AF=0x1180, BC=0, DE=8, HL=0x7C, palette indices 0x88/0x90, CGB I/O readable) and keeps CGB hardware features such as the early VBlank OAM STAT edge. RAM-capable cartridge types with a zero RAM-size header byte receive the smallest 8 KiB bank so test and homebrew reports are kept.

GBA audio follows mGBA's reference model: PSG channels produce unipolar 0..15 samples, the mixer applies the NR50 gain and SOUNDCNT_H volume shift, and SOUNDBIAS adds and clamps the 10-bit bias before scaling by 48. Direct Sound FIFOs are 8×32-bit word rings with a prefetched internal sample and remaining-byte count; an empty FIFO outputs silence, a full ring wraps and overwrites, DMA requests fire while fewer than four words remain, and byte/halfword FIFO writes compose 32-bit words through the IO latch. A 45-case differential probe against mGBA libretro covers square, wave, noise, envelope, sweep, gain, pan, FIFO full/empty/DMA/byte writes and SOUNDBIAS; all steady-state values match. Known approximations: the output sample rate is runtime-configurable from 8,000 to 192,000 Hz (default 48 kHz) through `Core.setAudioSampleRate`; the host-selected rate and derived DMG high-pass coefficient are stored in snapshot v19. SOUNDBIAS resolution still does not change sample timing or transition precision, and mGBA's residual-sample quirk after a sweep overflow is not copied (Miyu silences inactive channels). The GB PSG noise/high-pass mixer also differs from mGBA's 32-sample batch model (see parity).

DMA3 video capture (timing 3) is latched at VCOUNT 162, triggers after the start of each scanline from VCOUNT 2 through 161, and auto-clears when VCOUNT reaches 162 after one captured frame; each scanline uses the channel's normal source, destination, count and width modes. EEPROM commands derive their 6- or 14-bit address width from the DMA transfer length, and reading or writing a block above the provisional 512-byte range upgrades the part to 8 KiB while preserving the low 512 bytes. Both behaviours follow NanoBoyAdvance's timing model and mGBA's save semantics.

A DMA transfer that takes over during an instruction leaves its last data-bus value on the open bus for an unmapped or undriven read in the immediately following instruction, following mGBA's `dmaPC`/`gba->bus` rule and NanoBoyAdvance's memory latch. This fixes the Misc DMA-prefetch read case (GBA Suite 6,990/6,998; Misc 5/12). HBlank-flag flip timing and SIO timing edges remain approximate.

VFame bootleg GBA cartridges are detected from mGBA's shared initialization-code signature, the Moon/LOTR title bytes, the George Sango title, or the Chinese Digimon Sapphire CRC32. The mode-change handshake on SRAM offsets 0xFFF8-0xFFFE updates the SRAM/ROM mode bytes; SRAM writes then apply the board's 16-bit address and 8-bit value reordering tables, optional XOR 0xAA, and 0x7FFF mirror. Reads outside ROM return the algorithmic 8/16/32-bit pattern. The optional protocol state is restored by snapshot v19.

Bootleg 64 MiB GBA multicarts are recognized by game codes AXVJ01 or BI3P52. Their 64 MiB image is windowed as 32 MiB banks and 512 KiB blocks; SRAM offsets 2-6 select bank, offset, size, SRAM-active and an unknown byte. Bank/offset/size writes arm the 300-cycle settle timer, offset bit 7 locks bank/offset changes, and the active window is reflected in byte, linear fast-path and instruction-batch reads. Multicarts force SRAM, disable GPIO devices, and their state is stored by snapshot v19. GBA images from 4 bytes through 64 MiB are accepted.
