# Verification and formats

[Miyu](../README.md) · [Architecture](architecture.md) · [Roadmap](roadmap.md) · [Performance anchors](performance.md)

## Tests

Run from the repo root. External suites need local ROMs; image comparison also needs Pillow. Tools and example commands are indexed in [tools/README.md](../tools/README.md).

```sh
zig build test-core
zig build test -Doptimize=ReleaseFast
zig build bench -Doptimize=ReleaseFast
python tools/test_save.py && python tools/test_battery.py && python tools/test_exchange.py
python tools/suite.py .zig-cache/cinema/gb/blargg/cpu_instrs --output report.json
python tools/stability.py
python tools/compatibility.py --frames 3600 game.gba
zig build regress -Doptimize=ReleaseFast -- .zig-cache/cinema/gb/acid
python tools/cinema.py .zig-cache/cinema/gba --bgr555
```

`.zig-cache/cinema` is a local fixture cache for ROMs and PNG baselines; pass any ROM/fixture root explicitly (`*.gba` selects the GBA suite mode automatically). No ROMs or baselines are bundled.

Latest (2026-12-15, direct test binaries): `test-core` **265/265**; aggregate **449/449** = 439 main + 2 suite + 8 CLI-option tests, passing in both Debug and ReleaseFast. (The Phase 1 cleanup removed the legacy RTC tests and the removed-option test; the CLI has 22 options.) GBA cinema image regression passed 3/3 with idle-loop skipping enabled. Earlier ROM suites (not rerun after idle-loop skipping): Mooneye 99 passed / 14 unsupported; acceptance 66 / 9; Blargg 40 passed, 1 failed (`dmg_sound/10`), 0 timeouts; SameSuite 12 passed, 62 failed, 5 unsupported; GBA suite **6,990/6,998** excluding video tests (Timer count-up 935/936; SIO timing 4/4; Misc 5/12). Performance anchors are historical ([performance.md](performance.md)).

## Snapshots (v20)

`Core.saveState` returns a caller-owned buffer; `Core.loadState` validates a temporary machine before replacing the live one. **Version 20** adds the GBA `Save.Kind.auto` pending tag and the `vbaBugCompat` flag. It stores little-endian fields, queued audio and optional state for VFame, the 64 MiB multicart, SGB/SGB2, Battle Chip Gate, Game Boy Player and the GBA bus. Model tags distinguish DMG, CGB mode, CGB DMG-compat, SGB (4), SGB2 (5) and GBA.

Snapshots are a private `MIYU` format: foreign `.ss*`/PNG states cannot be loaded, other tools cannot load Miyu snapshots, and v20 rejects older Miyu snapshots. Match model, ROM, firmware and version. Only load trusted files: BLAKE3 checks integrity, not authenticity. Do not combine `--state-in` with `--save` or `--import-save`.

## Battery saves, RTC and save detection

`--save FILE` loads at startup and atomically replaces the file on normal exit; omit it to disable save file access. There is **one Miyu RTC save layout**: raw battery bytes followed by a standard trailer (GBA 16 bytes; GB MBC3 48 bytes). `Core.saveSize()` returns the full image size; `Core.writeSave(out, now)` writes it and `Core.loadSave(data, now)` reads it. Phase 1 removed the RTC format selector and legacy save APIs, along with the legacy `RTC1` 24-byte / `MB1` 20-byte readers and writers; those trailers are no longer accepted.

| Cartridge | Trailer written and read | Load |
| --- | --- | --- |
| GBA SIIRTC | 16 B: BCD `time[7]`, control, `u64` last-latch | By length; the remainder of the image is raw RAM |
| GB MBC3 RTC | 48 B: five live `u32`, five latched `u32`, `u64` Unix time | By length |
| GB HuC3 / TAMA5 | 136 B / 40 B packed clock bytes | Same 136/40 B layout (timestamp semantics unverified) |
| Plain SRAM/Flash/EEPROM | Raw RAM, standard chip sizes | Byte-compatible raw image for standard sizes |

`--rtc-time UNIX` seeds a fresh GBA RTC deterministically and sets the save/load clock; without it a fresh RTC uses the host wall clock, while a loaded save or `--state-in` keeps its calendar. Standard-trailer saves written by other tools load directly, and Miyu output is readable by tools expecting that trailer. Loading an RTC save uses `now` to fast-forward; a length or RTC validation error occurs before RAM changes. HuC3/TAMA5 timestamps remain unverified.

**GBA save type.** Known marker strings select the matching Flash/EEPROM/SRAM kind (`FLASH1M_V`, `FLASH512_V`/`FLASH_V`, `EEPROM_V` → provisional 512 B, `SRAM_V`/`SRAM_F_V`). The 104-row game-code table applies; its 8 KiB EEPROM rows emit `eeprom8k`, with Classic NES `F***` (8 KiB EEPROM) and unknown Gen III Pokémon hacks / `AXVE` (128 KiB Flash + RTC, `vbaBugCompat`) fallbacks. **Unmarked carts stay `.auto` and are promoted lazily from the bus**: an SRAM-window access selects 32 KiB SRAM, a write to `0x0E005555` starts Flash64 (upgraded to 128 KiB when bank 1 is selected), and an EEPROM-window write or DMA selects EEPROM. A high-block/14-bit EEPROM access upgrades the provisional 512 B part to 8 KiB. `--save-kind none|sram|sram64|flash64|flash128|eeprom512|eeprom8k` forces a type. The CLI infers the kind from an existing image's length; an ambiguous 64 KiB image picks Flash64 (use `--save-kind sram64`), and a later contradicting DMA probe can fail the exit write with `InvalidSaveSize`. Flash/EEPROM busy delays and DQ7/Q6 polling are not modelled.

**Exchange:** `--import-save FILE` and `--export-save FILE` exchange GBA battery bytes through SPS or GSV only (no RTC/CPU state). **XPS is not supported**; an `.xps` export name is written as SPS. `--import-save` conflicts with `--save` and `--state-in`.

## Cheats

`--cheats FILE` (GBA-only) auto-detects `.cheats` text, libretro `.cht` and EZ Flash CHT files. `CheatFiles.Kind` is `.text`, `.libretro` or `.ezflash`; `CheatFiles` exposes the parsed `Library` (named sets; `load`, `info`, `find`, `setEnabled`, `setEnabledByName`, `enableAll`, `apply`, `patchRom`, `toCheats`), and the CLI merges enabled sets into one `Cheats` (per-set toggling is file-level via `!disabled`). Code formats: GameShark, GameShark raw, Action Replay, AR raw, CodeBreaker, GBA VBA (`addr:value`); GB GameShark, Game Genie, CodeBreaker, GB VBA. Implemented: TEA/cipher keys, conditionals, pointers, fills, increment/slide/button ops, static ROM patches, PARv3 static GBA IO writes (`0xC6`/`0xC7`); `patchRom` before init for Game Genie. Missing: execution hooks, conditional ROM patches, GB cheat files, EZ Flash GBK→UTF-8 names, autoload; 3-byte VBA values are rejected as malformed. `Search` has no CLI/Lua exposure.

## GDB and debugger

`--gdb PORT` (GBA-only) starts `Gdb.Server` on **127.0.0.1**, one client, blocking before the first instruction; `Server.initOn` changes the bind address (port 0 = ephemeral); the listener survives disconnect (the CLI then resumes). `Gdb.GdbStub` handles `$...#xx` framing, `?`, `g/G`, `p/P`, `m/M`, binary `X` writes (escaped), `Z0/Z1` breakpoints, `s`/`c`/`vCont` (`c/s/t`), `qSupported`, target XML, `qAttached`/`qC`, `qXfer:memory-map`, `QStartNoAckMode` (TCP server only) and Ctrl-C; stop replies are `S05`. Not supported: `Z2`–`Z4` read/write/access watchpoints (not advertised), conditional breakpoints, stack traces, `finish`/`next`, full disassembly, `.sym`/ELF64, or reverse execution. `Debugger` offers 32 address breakpoints, 16 change-only watchpoints (1–32 bytes at instruction boundaries), tracing, ELF32 symbols and partial disassembly.

## Runtime config

`--config FILE` loads both GBA and GB override sections via `miyu.Config` (parsed once before construction) (`parse(allocator, text)`, `deinit`, `applyGba(core)` → `ApplyResult {matched, save_kind, hardware_override, idle_loop_applied}`). Only `[override.XXXX]` sections (4-char game code at ROM 0xAC) apply; names are case-insensitive; UTF-8/BOM, CRLF, full-line `#`/`;` comments (inline not stripped), last-value-wins and unknown keys/sections are accepted. `savetype`: SRAM→sram, SRAM512→sram64, EEPROM→eeprom8k, EEPROM512→eeprom512, FLASH512→flash64, FLASH1M→flash128, NONE→none, AUTODETECT→auto. `hardware` (decimal/`0x`): RTC=1, RUMBLE=2, LIGHT_SENSOR=4, GYRO=8, TILT=16, EREADER=128 replaces all cartridge hardware flags; `0` clears all; `0x8000` suppresses replacement; GB_PLAYER(32), DETECTION(64) and undefined bits fail `UnsupportedHardware`. EREADER attaches/calibrates the reader; absent `savetype` defaults it to flash128; absent keys leave the core untouched. `idleLoop` is applied through `Core.setIdleLoop` as the GBA idle-loop address override (an explicit address disables automatic detection; `0xFFFFFFFF` keeps auto-detect), reported as `idle_loop_applied`; unknown-only sections give `matched=false`. `--save-kind` overrides config savetype; config applies before `loadSave`/RTC seeding.

## Game Boy model selection and overrides

`Model.auto` (CLI positional `auto`) chooses the Game Boy family from the cartridge header: `0x143` bit 7 selects CGB hardware in CGB mode; otherwise the SGB flag `0x146 = 0x03` with old licensee `0x14B = 0x33` selects SGB; everything else is DMG. Short images fall back to DMG. `Core.init`/`initWithMapper`/`initInto(.auto, ...)` use this rule and `autoModelForRom(rom)` exposes it. `firmwareModel(bytes)` maps known GB/SGB/SGB2/GBC/GBA firmware MD5s to models; `knownFirmware(.auto, bytes)` accepts 256/2304/16384 bytes and returns true only for known dumps. `Core.boot`/`bootInto`/`initWithBios(.auto, ...)` prefer known firmware, then the header; custom firmware must match the resolved model's size. CLI precedence: explicit `--model` > GB override `model` > known BIOS model > header auto. `auto` is a Game Boy-family selector; use explicit `gba` or a known GBA BIOS for GBA.

`--config` is parsed once before construction and is accepted for every model. Game Boy override sections are `[gb.override.<8 hex>]`, keyed by CRC32 of ROM `0x100..0x150`. `model` accepts `auto`, `dmg`, `gb`, `cgb`, `gbc`, `sgb`, `sgb2` (case-insensitive); `mgb`, `agb`, `scgb`, `hgb`, `dmg0`, `cgb0`, `cgbe` fail with `UnsupportedModel` and other values with `InvalidConfigValue`. `pal[0..11]` accept decimal or `0x` hex 24-bit RGB (`0xRRGGBB`), packed to BGR555 with `((c & 0xF8) << 7) | ((c & 0xF800) >> 6) | ((c & 0xF80000) >> 19)`; writing slot `i` also sets `i+4` when `i<8` and `i+8` when `i<4`; unset slots keep the default DMG colors and the whole 12-color palette is installed with `Core.setDmgColors`. `mbc` is validated as decimal/`0x` u32 but never applied; `GbApplyResult.mbc_ignored` reports it and the mapper stays header-detected. `Config.gbModelOverride(rom)` returns the declared model; `Config.applyGb(core)` returns `GbApplyResult {matched, model, palette_applied, mbc_ignored}` and applies only palette data (model is informational; an explicit CLI model wins). `--palette` still wins over a configured palette. Palette overrides affect DMG tint output only; CGB palette RAM and dynamic SGB palettes remain authoritative. Limits: runtime GB `mbc` application, MGB/AGB/SCGB/DMG0/CGB0/CGBE models, the 44 non-DMG presets and the SGB border toggle remain absent. Snapshots still record the actual DMG/CGB/SGB/SGB2 model and need no format change.

## GBA idle-loop skipping

The GBA run loop skips register-stable polling loops instead of executing every bus cycle in software. Auto-detection opens a probe at a backward-branch target: one iteration must finish with identical general registers, within 64 instructions and one memory region, with no data write, no SWI side effect and data reads only from EWRAM, IWRAM or Game Pak ROM; IO/palette/VRAM/OAM/BIOS/save reads veto the candidate. A clean iteration arms the loop and the CPU halts at the loop start until an interrupt; after wake it executes one iteration and halts again. A configured `idleLoop` address (override INI or `Core.setIdleLoop(address)`) bypasses detection: the first visit arms the loop and the next visit halts; `null` restores auto-detection and `0xFFFFFFFF` leaves auto-detection on. The configured address survives `Core.reset` and snapshot restores; transient probe and detected-loop state is not part of v20 snapshots. Manual `step`/`stepCpu` and the debugger execute instructions one at a time without idle skipping.

Limits: auto-detection is intentionally conservative. Loops that change registers or read non-constant IO (for example `VCOUNT` or `KEYINPUT`) are not skipped; an explicit `idleLoop` can force one. Halting wakes only on an enabled interrupt, so a loop polling RAM that changes without an interrupt must not be skipped.

## Host APIs and peripherals

`Core.init(model, rom)` borrows the ROM; `Core.initWithBios(model, rom, firmware)` boots firmware (GB 256 B, GBC 2304 B, GBA 16 KiB); allocate `Core` on the heap or use `initInto`/`bootInto`. `step()`/`runFrame()` advance; `Frame.pixels` is borrowed BGR555 (`rgb24(out)` expands). `setKeys(mask)` uses active-high bits A, B, Select, Start, Right, Left, Up, Down, R, L. `drainAudio(out)` returns stereo `i16` at `audioSampleRate()` (8,000–192,000 Hz, default 48 kHz; `setAudioSampleRate` drops queued frames). `setTilt(x, y)`, `setGyro(rate)` and `setSolar(level)` are GBA-only (no-ops on GB); `rumble()` reports the GBA GPIO/GBP or GB motor level. `setRtcTime(unix)` loads the GBA RTC (2000–2099); `Core.init` alone leaves 2000-01-01. `Core.reset(allocator, now)` resets CPU/peripherals, restarts firmware and keeps ROM, battery/SRAM/RTC, serial accessories and host-provided GB camera image, printer attachment and MBC7 tilt; callbacks are not invoked (`Script.reset(now)` dispatches `reset`). `Core.saveSize()`/`writeSave(out, now)`/`loadSave(data, now)` are the single RTC-save API; `batterySize()`/`readBattery()`/`writeBattery()` cover raw battery bytes without trailers.

`setDmgPalette([4]u16)` / `setDmgColors([12]u16)` select DMG tints; the 144 GBC-compatibility and 46 SGB-preference colour tables are built in and dynamic SGB palettes take precedence; only four named DMG presets exist and the tint is not in snapshots. `attachBattleChipGate(flavor)`/`detachBattleChipGate()`, `attachGameBoyPlayer()`/`detachGameBoyPlayer()` cover GBA serial accessories (GBP replies/rumble/screen-logo auto-detect; Gate state in snapshot). GB camera/MBC7 tilt/Printer are reachable only through `core.gb.bus.camera.image` (128×112 grayscale), `bus.printer.enabled` and `bus.mbc7.tilt_x/y` — no `Core` API; the CLI has no GB camera/printer/tilt options. `bus.mbc7` also holds EEPROM, `bus.gpio.solar`/`gyro` hold GBA sensors.

`Script` hosts vendored PUC Lua 5.4.8 (`-Dlua=false` stub mirrors the API). `emu` APIs are listed in [README](../README.md#embedding); state flags are `saveStateBuffer([flags])` (default `ALL`) and `loadStateBuffer(buffer[, flags[, timestamp]])` (default `29` = `ALL & ~SAVEDATA`). Clearing `SAVEDATA` keeps current raw battery bytes and GBA save kind; clearing `RTC` keeps current GBA RTC / GB MBC3 RTC+clock state; both clear keeps both; both set restores all; `timestamp` is accepted but ignored. `C`, `system`, `util`, `console` are preloaded; `Script.dispatchArgs(event, args)` forwards typed payloads. `Script.frame()` order: `start` once → `keysRead` → `rumble` only on change (integer 0/1) → `savedataUpdated` only when raw battery bytes changed → `frame` + `on_frame`. Reset dispatches `reset`, not `start`; `stop`/`shutdown`/`sleep`/`alarm`/`crashed`/`memoryBlocksChanged` are not auto-dispatched. `storage:getBucket(name)` (`[A-Za-z0-9_-]{1,64}`, traversal rejected) supports property/get/set, typed setters and `flush`/`reload`/`enableAutoFlush`; values persist as JSON-ish `<script dir>/miyu-storage/<bucket>.json`; autoflush is on, `Script.deinit` flushes all, plain `Script.init` is memory-only. `Script.initWithScriptPath(core, path)`/`setScriptPath`/`scriptDir()` prepend `<dir>/?.lua` and `<dir>/?/init.lua` to `package.path` for sibling `require` (not sandbox-restricted). Remaining limits are in Known limitations.

Other modules: `WavRecorder` (16-bit stereo; `--wav`), `AviRecorder` (24-bit BGR 60 fps; `--avi`), `Patch` (IPS/UPS reversible/BPS; `--patch`), `Symbols` (ELF32), `Search`, `Session`, `Slots` (`MSL1`, in-memory), `Input.Movie` (`MYM1`, `--input FRAME:HEX,...`), `Link`, `Multiplayer`, `EReader` (`--card`, ≤5457 B); rewind/slots/input are library-only. `--card`, `--import-save`, `--export-save`, `--save-kind`, `--rtc-time`, `--tilt`, `--gyro`, `--solar`, `--gdb` and `--cheats` are GBA-only; `--config` applies to all models; `--mapper` is a GB board override and `--palette` is rejected on GBA; no output path may repeat an input or another output.

## Compatibility policy

| Kind | Formats |
| --- | --- |
| Miyu-native | `MIYU` v20 snapshots, `MSL1` slots, `MYM1` input movies |
| Shared / standard | Raw battery saves; standard 16-byte GBA / 48-byte GB MBC3 RTC trailer; `.cheats` text, `.cht`, EZ Flash CHT; override INI; Lua subset |
| Not supported | Foreign savestates, PNG states and extdata; `.mvl` logs; foreign frontend/Qt config; full typed Lua object model; XPS; zip/7z/rar; GBX; e-Reader PNG/photo scan |

The CLI has 22 options. Implemented coverage and remaining gaps are summarised in the [README](../README.md#compatibility) and prioritised in [roadmap.md](roadmap.md).

## Known limitations

- **GB/GBC/SGB:** MGB/AGB/SCGB/DMG0/CGB0/CGBE models are not implemented; no cart-bus open-bus decay; camera/MBC7/printer lack public APIs; PSG noise/high-pass, DMG STAT-write quirk, sub-M-cycle timing and SGB per-scanline capture differ; HuC3 IR/buzzer and MBC6 Flash writes missing; model/palette overrides exist via INI, but runtime GB `mbc` overrides are not applied, and the 44 non-DMG presets, SGB border toggle and GBX metadata remain absent.
- **GBA:** no Matrix Memory, AGB Print/debug registers/SWI 0x2A/0xD4, GBP keypad input, opposing-direction filter or e-Reader image scan; automatic idle detection is conservative (register-changing loops and loops that read IO are not skipped; use `idleLoop` to force one); PPU map/tile wrap, GPIO readback/direction, Flash/EEPROM busy timing and SOUNDBIAS resolution/sweep residual are approximate; no Dolphin TCP transport or wireless.
- **Host/tooling:** no logger, no runtime GB MBC override, C ABI/libretro/Python bindings, event callbacks/AV stream, memory-block/register/layer/channel APIs, PNG screenshots/states, `.mvl`, archives, autoload or foreign savestates; no CLI debugger, stack traces, read/write watchpoints or GDB `Z2`–`Z4`. Lua lacks the typed model/LuaJIT, `socket`/`image`/`input`/`canvas`/debugger objects, file/slot state, screenshots and `C.WATCHPOINT_TYPE`/`script.dir`; storage is JSON-ish (no bucket deletion) and `saveStateBuffer` cannot strip extdata.
