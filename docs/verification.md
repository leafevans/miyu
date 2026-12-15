# Verification and formats

[Miyu](../README.md)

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

Latest local results: `test-core` 238/238 and ReleaseFast `test` 354/354; GBA BGR555 cinema 3/3; battery protocol script (Flash/EEPROM/MBC3) OK. Mooneye 99 passed and 14 unsupported (SGB/MGB/AGB/DMG0/CGB0 hardware variants and visual fixtures); SGB boot ROMs `boot_regs-sgb`, `boot_hwio-S` and `boot_div-S` pass with `--model sgb` (SGB2 boot state is modelled via `--model sgb2`; SGB2 hardware-specific audio/link differences remain untested). acceptance 66 passed and 9 unsupported. Blargg 40 passed, 1 failed (`dmg_sound/10`, also xfail in mGBA) and 0 timeouts. SameSuite 12 passed, 62 failed, 5 unsupported. GBA Suite r94 6,990/6,998 excluding video tests (NanoBoyAdvance 6,915/7,002; Timer count-up 935/936; SIO timing 4/4; Misc 5/12). State v19 cannot load older snapshots; battery saves are unchanged. Performance anchors, audio fast-path A/B and the VRAM halfword A/B result live in [performance.md](performance.md).

## Cartridge and state formats

`Core.initWithBios(model, rom, firmware)` borrows both images and returns at reset. GB/GBC unmap firmware via FF50; GBA uses firmware SWI and IRQ vectors. `Core.init` still skips boot.

Firmware sizes: GB 256 B, GBC 2304 B, GBA 16 KiB. Allocate the core on the heap and use `initInto` or `bootInto` on constrained stacks.

`--save` loads at startup and atomically replaces the save on normal exit. Use a separate path per game and back up imports. Omitting it disables file access for saves. GBA detects Flash and EEPROM and defaults to 32 KiB SRAM. Override with `--save-kind` (`none`, `sram`, `sram64`, `flash64`, `flash128`, `eeprom512`, `eeprom8k`); `sram64` is the 64 KiB part selected by mGBA's `SRAM512` save type.

Plain saves contain raw RAM. MBC3 RTC and SIIRTC cartridges append a Miyu-specific 20- or 24-byte clock trailer respectively. These are not save states. Use `saveSize`, `loadSave` and `writeSave` with caller-owned buffers and Unix seconds. Flash and EEPROM writes omit busy delays.

`Core.saveState` returns a caller-owned buffer. `Core.loadState` validates a temporary machine before replacing the live one. Version 19 stores little-endian fields and queued audio including the host-selected sample rate and derived DMG high-pass coefficient, not ROM or firmware; the GB peripheral state is nested under `timer`, `serial`, `dma` and `rtc`, the GBA Direct Sound FIFO is an 8×32-bit ring with prefetched internal-sample state, the DMA3 video-capture latch, DMA takeover open-bus state and EEPROM command address width, the optional VFame SRAM mode/sequence state and optional bootleg-multicart bank/settle state are stored with the GBA bus, and the model tag distinguishes DMG hardware, CGB hardware in CGB mode, CGB hardware in DMG compatibility mode, SGB (tag 4), SGB2 (tag 5) and GBA. SGB and SGB2 snapshots also carry the ICD2 receiver, palettes/attribute files, CHR/map/system palette RAM, 256×224 frame, screen indices and SOUND/SOU_TRN envelope state. Match the model, ROM, firmware and version. Only load trusted files: BLAKE3 checks integrity, not authenticity. Do not combine `--state-in` with `--save`.

## Sessions and devices

`Session.init(allocator, core, budget)` borrows a core and sets the rewind budget in bytes (zero disables it). `refresh(keys)` advances one host refresh at 0.25× to 4× speed. Set `paused`, call `step(keys)` for one frame or `back()` to rewind.

Host peripheral APIs on `Core`: `setTilt(x, y)` updates the GBA tilt readings latched by the cartridge register window; `setGyro(rate)` updates the raw gyro count; `setSolar(level)` sets the 0..255 solar threshold; `rumble()` polls the current GBA GPIO or GB MBC5/unlicensed motor level. `setRtcTime(unix_seconds)` loads the GBA SIIRTC calendar from Unix seconds (2000–2099), and `writeSave(out, now)` / `loadSave(data, now)` use the host clock to persist the battery trailer and fast-forward the RTC while the game is closed. Snapshot v19 stores GPIO sensor state and the RTC calendar. The CLI exposes `--rtc-time`, `--tilt`, `--gyro` and `--solar`; an explicit `--rtc-time` seeds a fresh RTC and is the `now` passed to battery save/load. Host sensor values override values restored from a snapshot on the same run.

`Core.setDmgPalette(colors)` selects four BGR555 shades for DMG rendering and expands them across BG, OBJ0 and OBJ1; `Core.setDmgColors(colors)` accepts all twelve. mGBA's per-title colorization tables are ported (144 GBC-compatibility entries and 46 SGB-preference entries, keyed by CRC32 of the 80-byte header at 0x100); DMG/CGB-compat init applies the GBC table and SGB mode applies the SGB-preference table. Dynamic SGB palette packets still take precedence.

GBA Battle Chip Gate families are attached with `Core.attachBattleChipGate(.battlechip | .progress | .beast_link | .beast_link_us)`. The gate answers multi-mode transfers from SIOMLT_SEND using mGBA's sync/resync, unknown, data, ID and end state machine and its baud-indexed one-device transfer cycles. Gate state lives in the SIO state and round-trips through snapshot v19. Local multiplayer and a gate are mutually exclusive; a gate is ignored while `sio.linked` is set.

The Game Boy Player is attached explicitly with `Core.attachGameBoyPlayer()` and detached with `detachGameBoyPlayer()`. It answers normal-32 transfers with mGBA's 13-entry reply table, resets the reply cursor at each frame start, masks SIOCNT like mGBA's `writeSIOCNT`, and interprets late `0x22` start commands as rumble state, which `Core.rumble()` ORs with cartridge rumble. At frame start Miyu also performs mGBA's screen-logo check: the 128 palette bytes must equal the GBP logo palette and MurmurHash3-32 of VRAM[0x4000..0x8000] must equal 0xEEDA6963; a match auto-attaches the GBP unless a local link, gate or explicit GBP is present. `miyu.dmgPaletteByName` accepts `Grayscale`, `DMG Green`, `GB Pocket` and `GB Light`, also exposed as CLI `--palette`. CGB palette RAM and SGB palette packets take precedence. The tint is host presentation state and is deliberately excluded from snapshots. `miyu.Script` hosts vendored Lua 5.4.8 (built with `addTranslateC` because Zig 0.17 removed `@cImport`). `Script.load` runs a protected chunk, `Script.frame` dispatches the `frame` event through a Lua `callbacks` manager (`add`/`oneshot`/`remove`) and then calls global `on_frame`, and `lastError()` exposes Lua errors. The `emu` table supports dot and colon calls for byte/halfword/word memory access, range reads, `pc`, `cycles`, `setKeys`, `addKeys`, `clearKeys`, `addKey`, `clearKey`, `getKey`, `getKeys`, `runFrame` and `step`; busRead8/16/32 and busWrite8/16/32 alias the memory calls. Metadata bindings are platform, frameCounter, frameCycles, frequency, romSize, getGameTitle, getGameCode and checksum (CRC32 big-endian/MD5/SHA1), backed by Miyu Core state (Core.keys was added for key readback). saveStateBuffer/loadStateBuffer round-trip Core snapshots; getSaveData/setSaveData exchange raw battery bytes with optional RTC timestamps; readRegister/writeRegister use named CPU registers; Script.dispatch fires arbitrary callbacks-manager events. emu:reset([timestamp]) calls Core.reset(allocator, now), which resets CPU/peripherals from the same modal flags, restarts loaded firmware and restores battery/SRAM, RTC and serial accessories; Script.reset(now) also dispatches reset callbacks. Building with -Dlua=false omits Lua and compiles the disabled Script stub. `emu.memory` exposes mGBA-shaped raw domains with read8/16/32, readRange, write8/16/32, base/bound/size/name. GBA domains are mem, bios, wram, iwram, io, palette, vram, oam, cart0/1/2 and a save-type-specific sram/flash/eeprom; GB domains are mem, cart0, vram, sram, wram, oam, io and hram. Offsets wrap on the mapped window; GBA EWRAM/IWRAM and save bytes are direct, while palette/VRAM/OAM/IO use the bus so renderer caches remain coherent. CLI `--script FILE` loads a script before running and invokes `on_frame` after each completed frame; tests cover memory access, callbacks, errors and frame stepping. mGBA's reflective script object model and LuaJIT compatibility are not implemented. `miyu.Gdb` provides a transport-agnostic GDB RSP stub for GBA ARM targets: frame codec with checksum validation, target XML, `g/G/p/P` registers, `m/M` memory via `Debugger.peek`/`poke`, `Z0/Z1` breakpoints, `s` step and polled `c` continue. `GdbStub.handle` accepts payloads without `# Verification and formats

[Miyu](../README.md)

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

Latest local results: `test-core` 238/238 and ReleaseFast `test` 335/335; GBA BGR555 cinema 3/3; battery protocol script (Flash/EEPROM/MBC3) OK. Mooneye 99 passed and 14 unsupported (SGB/MGB/AGB/DMG0/CGB0 hardware variants and visual fixtures); SGB boot ROMs `boot_regs-sgb`, `boot_hwio-S` and `boot_div-S` pass with `--model sgb` (SGB2 boot state is modelled via `--model sgb2`; SGB2 hardware-specific audio/link differences remain untested). acceptance 66 passed and 9 unsupported. Blargg 40 passed, 1 failed (`dmg_sound/10`, also xfail in mGBA) and 0 timeouts. SameSuite 12 passed, 62 failed, 5 unsupported. GBA Suite r94 6,990/6,998 excluding video tests (NanoBoyAdvance 6,915/7,002; Timer count-up 935/936; SIO timing 4/4; Misc 5/12). State v19 cannot load older snapshots; battery saves are unchanged. Performance anchors, audio fast-path A/B and the VRAM halfword A/B result live in [performance.md](performance.md).

## Cartridge and state formats

`Core.initWithBios(model, rom, firmware)` borrows both images and returns at reset. GB/GBC unmap firmware via FF50; GBA uses firmware SWI and IRQ vectors. `Core.init` still skips boot.

Firmware sizes: GB 256 B, GBC 2304 B, GBA 16 KiB. Allocate the core on the heap and use `initInto` or `bootInto` on constrained stacks.

`--save` loads at startup and atomically replaces the save on normal exit. Use a separate path per game and back up imports. Omitting it disables file access for saves. GBA detects Flash and EEPROM and defaults to 32 KiB SRAM. Override with `--save-kind` (`none`, `sram`, `sram64`, `flash64`, `flash128`, `eeprom512`, `eeprom8k`); `sram64` is the 64 KiB part selected by mGBA's `SRAM512` save type.

Plain saves contain raw RAM. MBC3 RTC and SIIRTC cartridges append a Miyu-specific 20- or 24-byte clock trailer respectively. These are not save states. Use `saveSize`, `loadSave` and `writeSave` with caller-owned buffers and Unix seconds. Flash and EEPROM writes omit busy delays.

`Core.saveState` returns a caller-owned buffer. `Core.loadState` validates a temporary machine before replacing the live one. Version 19 stores little-endian fields and queued audio, not ROM or firmware; the GB peripheral state is nested under `timer`, `serial`, `dma` and `rtc`, the GBA Direct Sound FIFO is an 8×32-bit ring with prefetched internal-sample state, the DMA3 video-capture latch, DMA takeover open-bus state and EEPROM command address width, the optional VFame SRAM mode/sequence state and optional bootleg-multicart bank/settle state are stored with the GBA bus, and the model tag distinguishes DMG hardware, CGB hardware in CGB mode, CGB hardware in DMG compatibility mode, SGB (tag 4), SGB2 (tag 5) and GBA. SGB and SGB2 snapshots also carry the ICD2 receiver, palettes/attribute files, CHR/map/system palette RAM, 256×224 frame, screen indices and SOUND/SOU_TRN envelope state. Match the model, ROM, firmware and version. Only load trusted files: BLAKE3 checks integrity, not authenticity. Do not combine `--state-in` with `--save`.

## Sessions and devices

`Session.init(allocator, core, budget)` borrows a core and sets the rewind budget in bytes (zero disables it). `refresh(keys)` advances one host refresh at 0.25× to 4× speed. Set `paused`, call `step(keys)` for one frame or `back()` to rewind.

Host peripheral APIs on `Core`: `setTilt(x, y)` updates the GBA tilt readings latched by the cartridge register window; `setGyro(rate)` updates the raw gyro count; `setSolar(level)` sets the 0..255 solar threshold; `rumble()` polls the current GBA GPIO or GB MBC5/unlicensed motor level. `setRtcTime(unix_seconds)` loads the GBA SIIRTC calendar from Unix seconds (2000–2099), and `writeSave(out, now)` / `loadSave(data, now)` use the host clock to persist the battery trailer and fast-forward the RTC while the game is closed. Snapshot v19 stores GPIO sensor state and the RTC calendar. The CLI exposes `--rtc-time`, `--tilt`, `--gyro` and `--solar`; an explicit `--rtc-time` seeds a fresh RTC and is the `now` passed to battery save/load. Host sensor values override values restored from a snapshot on the same run.

`Core.setDmgPalette(colors)` selects four BGR555 shades for DMG rendering and expands them across BG, OBJ0 and OBJ1; `Core.setDmgColors(colors)` accepts all twelve. mGBA's per-title colorization tables are ported (144 GBC-compatibility entries and 46 SGB-preference entries, keyed by CRC32 of the 80-byte header at 0x100); DMG/CGB-compat init applies the GBC table and SGB mode applies the SGB-preference table. Dynamic SGB palette packets still take precedence.

GBA Battle Chip Gate families are attached with `Core.attachBattleChipGate(.battlechip | .progress | .beast_link | .beast_link_us)`. The gate answers multi-mode transfers from SIOMLT_SEND using mGBA's sync/resync, unknown, data, ID and end state machine and its baud-indexed one-device transfer cycles. Gate state lives in the SIO state and round-trips through snapshot v19. Local multiplayer and a gate are mutually exclusive; a gate is ignored while `sio.linked` is set.

The Game Boy Player is attached explicitly with `Core.attachGameBoyPlayer()` and detached with `detachGameBoyPlayer()`. It answers normal-32 transfers with mGBA's 13-entry reply table, resets the reply cursor at each frame start, masks SIOCNT like mGBA's `writeSIOCNT`, and interprets late `0x22` start commands as rumble state, which `Core.rumble()` ORs with cartridge rumble. At frame start Miyu also performs mGBA's screen-logo check: the 128 palette bytes must equal the GBP logo palette and MurmurHash3-32 of VRAM[0x4000..0x8000] must equal 0xEEDA6963; a match auto-attaches the GBP unless a local link, gate or explicit GBP is present. `miyu.dmgPaletteByName` accepts `Grayscale`, `DMG Green`, `GB Pocket` and `GB Light`, also exposed as CLI `--palette`. CGB palette RAM and SGB palette packets take precedence. The tint is host presentation state and is deliberately excluded from snapshots. /`#` and appends framed replies; `poll` advances a running continue until a debugger breakpoint/watchpoint or its step budget. No TCP listener or GDB serial transport is included. The `miyu` package exports `WavRecorder` for 48 kHz stereo i16 PCM: `append` takes `Core.drainAudio` frames and `encode` returns a canonical RIFF/WAVE byte buffer. CLI `--wav FILE` drains audio after each emulated frame and writes the result. `AviRecorder` writes video-only uncompressed 24-bit BGR RIFF/AVI at 60 fps with bottom-up rows, 4-byte stride padding, 00db chunks and an idx1 keyframe index; CLI `--avi FILE` appends each completed frame (step-aligned frame paths stay audio-only) and both recording flags can be combined. It also exports `Search`: `find`/`findInRam` scan byte, halfword or word values in raw RAM without touching MMIO, EEPROM or RTC windows, and `refine` filters previous hits by changed, unchanged, increased or decreased values.

GB header overrides from mGBA's `_overrides` table are keyed by CRC32 of the 80-byte header at 0x100. The 26 unique entries force the M161 or MBC3-RTC mapper, or one of the PKJD, NT-old, NT-new and Li Cheng unlicensed boards, before header heuristics. A forced MBC3 RTC variant preserves timer bank access even when the cartridge type byte does not advertise an RTC. Tests build synthetic headers that hash to the Pokemon Spaceworld demo, PKJD and M161 entries.

## Super Game Boy

`Model.sgb` (CLI: `sgb`) runs DMG hardware with the Super Game Boy ICD2. JOYP P14/P15 transitions assemble 128-bit packets; `MLT_REQ` selects one/two/four controllers and reading JOYP with both lines high returns the controller ID ($xF..$xC). Implemented commands: PAL01/PAL23/PAL03/PAL12/PAL_SET, ATTR_TRN/ATTR_SET/ATTR_BLK/ATTR_LIN/ATTR_DIV/ATTR_CHR, CHR_TRN, PCT_TRN, MASK_EN, DATA_SND, DATA_TRN, SOUND, SOU_TRN, MLT_REQ, JUMP and the ATRC_EN/TEST_EN/ICON_EN/PAL_PRI/OBJ_TRN control state. SGB frames are 256×224 BGR555: the 160×144 Game Boy window is centered at (48, 40), SGB palettes/attributes drive its colors, and the default border is rendered from CHR/map RAM; CHR/PCT/ATTR/DATA/PAL/SOU transfers capture the displayed 2-bit screen after the documented two-frame delay. `tools/suite.py --model sgb` runs SGB-only ROMs. `Model.sgb2` (CLI: `sgb2`) enables the same ICD2 with SGB2 post-boot registers (A=FF, F=00, BC=0014, DE=0000, HL=C060) and its DIV phase; its BIOS MD5 `e0430bca9925fb9882148fd2dc2418c1` is recognized. Known limits: SGB2 hardware-specific clock/audio/link differences are not separately modelled; `SOUND`/`SOU_TRN` update envelope and S-APU program state but are not mixed into the PCM output; DATA_SND/DATA_TRN/JUMP and SNES control flags are observable state only.

- Call `Session.deinit()`. Set `mode` to `live`, `record` or `playback`. `Input.Movie` stores inputs only; replay from the same starting state. Use `input.combos` and `turbo_mask` for bindings.
- Use slots 1–9 for manual saves. `autosave_interval` writes slot 0 in memory. `Slots` provides previews and export/import; the host persists files. Rewind budgets exclude temporary serialization buffers.
- `Cheats` supports subsets of GameShark, Game Genie, CodeBreaker and Action Replay. Action Replay/PAR v3 static GBA IO-write opcodes (`0xC6`/`0xC7`) target the 0x04000000-0x040003FF IO page through the normal bus with its readback masks and side effects. Apply Game Genie with `patchRom` on a writable copy before initialization.
- `Debugger` provides registers, memory inspection, stepping, breakpoints, tracing, partial disassembly, optional ELF32 symbol names (`Symbols.load` + `Debugger.setSymbols`; `trace().symbol` covers the next PC) and up to 16 change watchpoints (`addWatchpoint(address, length)`, 1–32 bytes each). Watchpoints sample at instruction boundaries and report the first modified address in `Stop.watch` with `reason == .watchpoint`; they do not intercept read-only or transient accesses. `Link` connects two local systems. `Multiplayer` supports 2–4 local GBA systems.
- `bus.mbc7` handles tilt and EEPROM. Enable `bus.printer.enabled` for GB printing or `bus.gpio.solar` / `gyro` for GBA sensors. Pocket Camera accepts a 128×112 grayscale frame via `bus.camera.image`; capture is immediate. No webcam access or wireless adapter.

## Compatibility limits

| Area | Tested scope | Limits |
| --- | --- | --- |
| GB mappers | Synthetic MBC1M, MMM01, MBC6, M161, HuC3, TAMA5 and selected unlicensed boards. Override with `--mapper`. | Read-only MBC6 Flash; no HuC3 infrared or buzzer. |
| e-Reader | `--card FILE` for PEAJ, PSAJ and PSAE. Register, strip and queue tests. | No physical card, firmware or photo verification. |
| Link | Local 2–4 player GBA, UART bytes and JoyBus commands. Restore each core and the scheduler in original port order. | No Dolphin TCP transport, wireless or bit-level signaling. |
| Exchange | `--import-save FILE` and `--export-save FILE.sps` support SPS/XPS/GSV battery bytes, excluding RTC and CPU state. | GSV checksum unknown; no hardware interoperability test. |
| Cheats | Conditional blocks, pointers, fills, reseeding, static ROM patches and PAR v3 static GBA IO writes. | No execution hooks, PAR slowdown/disable commands, full master-code support or arbitrary I/O writes outside the IO page. |

MBC6 hosts attach a 1 MiB buffer at `bus.flash`; the CLI allocates it automatically. Snapshots omit external Flash. HuC3 and TAMA5 append 136 and 40 clock bytes respectively.

## Hardware notes

GBA BIOS emulation supports `Halt`, `IntrWait` and `VBlankIntrWait`. For the latter two, the game’s IRQ handler must record acknowledged interrupts at `0x03007FF8`. Clearing IF alone does not complete the wait.

`Div`, `DivArm` and `Sqrt` provide integer math. `CpuSet` copies or fills halfwords or words. `CpuFastSet` rounds up to groups of eight words. A `step()` can advance one transfer batch; timings are approximate.

HLE includes affine transforms, BitUnPack, LZ77, Huffman, RLE, differential filters, RegisterRamReset, SoundBias and MidiKey2Freq. Synchronous decompression is capped at 256 KiB; timings are approximate.

CPU and DMA share WAITCNT. HALT advances to timer or LCD events. DMA startup uses three cycles and IRQ delivery a seven-cycle delay. Pipeline and bus arbitration timing remain approximate.

The GB/GBC APU uses half-dot timestamps and lazily settled channel phases. Its frame sequencer follows DIV falling edges (including DIV resets and CGB speed switching), and models NRx2 zombie writes, sweep restarts, wave-RAM access windows, DMG trigger corruption and the first-sample delay. GBA timers add the one-clock start offset when enabled from stopped; DMA overlaps IWRAM execution with bus-time beats; an MSR that unmasks IRQs waits for the seven-cycle propagation delay. These changes bring GBA Suite to 6,985/6,998: Timing 2,020/2,020, Timer count-up 935/936, Multiply long 72/72, DMA 1,244/1,244, Misc 4/12, SIO R/W 90/90. The integrated NanoBoyAdvance reference scores 6,915/7,002 (Timer 936/936, Multiply long 72/72, Timing 2,020/2,020, Misc 5/12).

The GBA HLE BIOS follows mGBA's stub table: unknown, SoundDriver and MusicPlayer calls return safely; RegisterRamReset clears both wave banks; CpuSet/FastSet clobber r3; BitUnPack and Huffman accept mGBA's ranges; and SOUND1-4 read zero while SOUNDCNT_X is disabled. Per-title cartridge overrides derived from mGBA select save type and RTC, solar, gyro, tilt, rumble or e-Reader hardware; tilt uses the SRAM-window register protocol and rumble drives GPIO pin 3. The PPU models STEREOCNT green swap, scroll/BLDY/window readback masks and the scanline BG-enable pipeline. Lines are still composed at HBlank, so a mid-line register write does not split the current scanline from the written dot. On CGB, HDMA mirrors block state in HDMA5 and honours source/destination alignment, VRAM-source rejection, mode-0 immediate blocks and LCD-off single-block transfers; VBlank raises the OAM STAT source once; post-boot I/O, DIV and HRAM follow the CGB boot ROM; and writing zero releases the MBC3 RTC latch.

`Model.gbc_auto` selects CGB hardware and lets the cartridge header's CGB flag choose CGB or DMG compatibility mode; `.gbc` still forces CGB mode and `.gb` stays DMG hardware. A DMG-only cartridge on CGB hardware gets the CGB boot ROM's compatibility state (DIV=0x2674, AF=0x1180, BC=0, DE=8, HL=0x7C, palette indices 0x88/0x90, CGB I/O readable) and keeps CGB hardware features such as the early VBlank OAM STAT edge. RAM-capable cartridge types with a zero RAM-size header byte receive the smallest 8 KiB bank so test and homebrew reports are kept.

GBA audio follows mGBA's reference model: PSG channels produce unipolar 0..15 samples, the mixer applies the NR50 gain and SOUNDCNT_H volume shift, and SOUNDBIAS adds and clamps the 10-bit bias before scaling by 48. Direct Sound FIFOs are 8×32-bit word rings with a prefetched internal sample and remaining-byte count; an empty FIFO outputs silence, a full ring wraps and overwrites, DMA requests fire while fewer than four words remain, and byte/halfword FIFO writes compose 32-bit words through the IO latch. A 45-case differential probe against mGBA libretro covers square, wave, noise, envelope, sweep, gain, pan, FIFO full/empty/DMA/byte writes and SOUNDBIAS; all steady-state values match. Known approximations: output is fixed at 48 kHz, SOUNDBIAS resolution does not change sample timing or transition precision, and mGBA's residual-sample quirk after a sweep overflow is not copied (Miyu silences inactive channels).

DMA3 video capture (timing 3) is latched at VCOUNT 162, triggers after the start of each scanline from VCOUNT 2 through 161, and auto-clears when VCOUNT reaches 162 after one captured frame; each scanline uses the channel's normal source, destination, count and width modes. EEPROM commands derive their 6- or 14-bit address width from the DMA transfer length, and reading or writing a block above the provisional 512-byte range upgrades the part to 8 KiB while preserving the low 512 bytes. Both behaviours follow NanoBoyAdvance's timing model and mGBA's save semantics.

A DMA transfer that takes over during an instruction leaves its last data-bus value on the open bus for an unmapped or undriven read in the immediately following instruction, following mGBA's `dmaPC`/`gba->bus` rule and NanoBoyAdvance's memory latch. This fixes the Misc DMA-prefetch read case (GBA Suite 6,990/6,998; Misc 5/12). HBlank-flag flip timing and SIO timing edges remain approximate.

VFame bootleg GBA cartridges are detected from mGBA's shared initialization-code signature, the Moon/LOTR title bytes, the George Sango title, or the Chinese Digimon Sapphire CRC32. The mode-change handshake on SRAM offsets 0xFFF8-0xFFFE updates the SRAM/ROM mode bytes; SRAM writes then apply the board's 16-bit address and 8-bit value reordering tables, optional XOR 0xAA, and 0x7FFF mirror. Reads outside ROM return the algorithmic 8/16/32-bit pattern. The optional protocol state is restored by snapshot v19.

Bootleg 64 MiB GBA multicarts are recognized by game codes AXVJ01 or BI3P52. Their 64 MiB image is windowed as 32 MiB banks and 512 KiB blocks; SRAM offsets 2-6 select bank, offset, size, SRAM-active and an unknown byte. Bank/offset/size writes arm the 300-cycle settle timer, offset bit 7 locks bank/offset changes, and the active window is reflected in byte, linear fast-path and instruction-batch reads. Multicarts force SRAM, disable GPIO devices, and their state is stored by snapshot v19. GBA images from 4 bytes through 64 MiB are accepted.
