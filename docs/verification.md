# Verification and formats

[Miyu](../README.md) · [简体中文](verification.zh-CN.md) · [Parity audit against mGBA](parity.md)

## Tests

Run from the repository root. External suites need local ROMs; image comparison also needs Pillow. Tools, dependencies and example commands are indexed in [tools/README.md](../tools/README.md).

```sh
zig build test-core
zig build test -Doptimize=ReleaseFast
zig build bench -Doptimize=ReleaseFast
python tools/test_save.py && python tools/test_battery.py && python tools/test_exchange.py
python tools/suite.py .zig-cache/mgba/cinema/gb/blargg/cpu_instrs --output report.json
python tools/stability.py
python tools/compatibility.py --frames 3600 game.gba
zig build regress -Doptimize=ReleaseFast -- .zig-cache/mgba/cinema/gb/acid
python tools/cinema.py .zig-cache/mgba/cinema/gba --bgr555
python tools/mgba_compare.py --core /path/to/mgba_libretro.dll
```

Latest results (2026-12-15, measured from the latest direct test binaries): `test-core` **263/263**; aggregate **434/434** = 424 main + 2 suite + 8 CLI-option tests, passing in both Debug and ReleaseFast. Mooneye 99 passed / 14 unsupported; acceptance 66 / 9; Blargg 40 passed, 1 failed (`dmg_sound/10`), 0 timeouts; SameSuite 12 passed, 62 failed, 5 unsupported; GBA Suite r94 **6,990/6,998** excluding video tests (NanoBoyAdvance 6,915/7,002; Timer count-up 935/936; SIO timing 4/4; Misc 5/12). Performance anchors are historical ([performance.md](performance.md)).

## Snapshots (v20)

`Core.saveState` returns a caller-owned buffer; `Core.loadState` validates a temporary machine before replacing the live one. **Version 20** adds the GBA `Save.Kind.auto` pending tag and the `vbaBugCompat` flag. It stores little-endian fields, queued audio and optional state for VFame, the 64 MiB multicart, SGB/SGB2, Battle Chip Gate, Game Boy Player and the GBA bus (DMA3 capture latch, DMA takeover open-bus value, EEPROM address width, save detection, GPIO sensors/RTC, Direct Sound FIFO ring). Model tags distinguish DMG, CGB mode, CGB DMG-compat, SGB (4), SGB2 (5) and GBA.

Snapshots are a private `MIYU` format: mGBA `.ss*`/PNG states cannot be loaded, Miyu snapshots cannot be loaded by mGBA, and v20 rejects older Miyu snapshots. Match model, ROM, firmware and version. Only load trusted files: BLAKE3 checks integrity, not authenticity. Do not combine `--state-in` with `--save` or `--import-save`.

## Battery saves, RTC and save detection

`--save FILE` loads at startup and atomically replaces the file on normal exit; omit it to disable save file access. `--save-format mgba|miyu` selects only the **trailer layout written** (default `mgba`); `Core` equivalents are `RtcSaveFormat`, `saveSizeFor(format)`, `writeSaveFormat(out, now, format)` and `writeSave`/`loadSave` (mGBA default). `loadSave` auto-detects the layout from length regardless of the selected write format.

| Cartridge | mGBA-compatible default | Legacy Miyu (`--save-format miyu`) | Load |
| --- | --- | --- | --- |
| GBA SIIRTC | 16 B: BCD `time[7]`, control, `u64` last-latch | 24 B: `RTC1`, status, binary date fields, `u32` fraction, `i64` Unix time | Both, by length; remainder of the image is raw RAM |
| GB MBC3 RTC | 48 B: five live `u32`, five latched `u32`, `u64` Unix time | 20 B: `MB1`, five registers, `u32` cycles, `i64` now | Both, by length |
| GB HuC3 / TAMA5 | 136 B / 40 B packed clock bytes | Same 136/40 B | Same layout in both formats (timestamp semantics unverified) |
| Plain SRAM/Flash/EEPROM | Raw RAM, standard chip sizes | Raw RAM | Byte-compatible with mGBA for standard sizes |

CLI `--rtc-time UNIX` sets a fresh GBA RTC deterministically and the save/load clock; without it a fresh RTC uses the host wall clock, while a loaded save or `--state-in` keeps its persisted calendar. **Existing RTC saves from mGBA now load directly**, and Miyu's mGBA-layout saves load in mGBA; legacy Miyu RTC saves still load. Loading an RTC save uses `now` to fast-forward the clock; a length or RTC validation error occurs before RAM changes. HuC3/TAMA5 timestamps remain unverified.

**GBA save type.** Known marker strings select Flash/EEPROM/SRAM directly (`FLASH1M_V` → 128 KiB Flash, `FLASH512_V`/`FLASH_V` → 64 KiB Flash, `EEPROM_V` → provisional 512 B EEPROM, `SRAM_V`/`SRAM_F_V` → SRAM). The 104-row game-code table then applies; its 8 KiB EEPROM rows emit `eeprom8k`, with fallbacks for Classic NES `F***` codes (8 KiB EEPROM) and unknown Gen III Pokémon hacks / `AXVE` (128 KiB Flash + RTC, `vbaBugCompat`). **Unmarked carts stay `.auto` and are promoted lazily from the bus**: an SRAM-window read/write selects 32 KiB SRAM, a write to `0x0E005555` starts Flash64 (upgraded to 128 KiB when bank 1 is selected), and an EEPROM-window write or DMA selects EEPROM. A high-block/14-bit EEPROM access upgrades the provisional 512 B part to 8 KiB. `--save-kind none|sram|sram64|flash64|flash128|eeprom512|eeprom8k` forces a type before the first step. The CLI infers the kind from an existing image's length for pending carts; an ambiguous 64 KiB image picks Flash64 (use `--save-kind sram64`), and a later DMA probe that contradicts it can fail the exit write with `InvalidSaveSize`. Flash/EEPROM busy delays and DQ7/Q6 polling are not modelled.

**Exchange:** `--import-save FILE` and `--export-save FILE` exchange GBA battery bytes through SPS or GSV only (no RTC/CPU state). **XPS is not supported** (mGBA core has no XPS codec either); an `.xps` export name is written as SPS. `--import-save` conflicts with `--save` and `--state-in`.

## Cheats

`--cheats FILE` (GBA-only) auto-detects mGBA `.cheats`, libretro `.cht` and EZ Flash CHT. `CheatFiles` exposes the parsed `Library` (named sets; `load`, `info`, `find`, `setEnabled`, `setEnabledByName`, `enableAll`, `apply`, `patchRom`, `toCheats`); the CLI merges enabled sets into one `Cheats` at startup (per-set toggling is file-level via `!disabled`). Code formats: GameShark, GameShark raw, Action Replay, AR raw, CodeBreaker, GBA VBA (`addr:value`); GB GameShark, Game Genie, CodeBreaker, GB VBA. Implemented: TEA/cipher keys, conditionals, pointers, fills, increment/slide/button ops, static ROM patches, PARv3 static GBA IO writes (`0xC6`/`0xC7`); `patchRom` before init for Game Genie. Not implemented: execution hooks, conditional ROM patches, GB cheat files, EZ Flash GBK→UTF-8 names, autoload; 3-byte VBA values rejected as in mGBA. `Cheats` is in-memory text input; `Search` has no CLI/Lua exposure.

## GDB and debugger

`--gdb PORT` (GBA-only) starts `Gdb.Server` on **127.0.0.1**, one client, blocking before the first instruction; `Server.initOn` changes the bind address (port 0 = ephemeral), and the listener survives disconnect (the CLI then resumes). `Gdb.GdbStub` handles `$...#xx` framing, `?`, `g/G`, `p/P`, `m/M`, binary `X` writes (escaped), `Z0/Z1` breakpoints, `s`/`c`/`vCont` (`c/s/t`), `qSupported`, target XML, `qAttached`/`qC`, `qXfer:memory-map`, `QStartNoAckMode` when the transport supports it (TCP server yes; bare stub no), and Ctrl-C interrupt; stop replies are `S05`. Not supported: `Z2`–`Z4` read/write/access watchpoints (not advertised), conditional breakpoints, stack traces, `finish`/`next`, full disassembly, `.sym`/ELF64, or reverse execution. `Debugger` offers 32 address breakpoints, 16 change-only watchpoints (1–32 bytes at instruction boundaries), tracing, ELF32 trace symbols and partial disassembly.

## Runtime config

`--config FILE` (GBA-only) loads an mGBA-style INI via `miyu.Config` (`parse(allocator, text)`, `deinit`, `applyGba(core)` → `ApplyResult {matched, save_kind, hardware_override, idle_loop_ignored}`). Only `[override.XXXX]` sections (exact 4-char code at ROM 0xAC) apply; names are case-insensitive, UTF-8/BOM and CRLF accepted, full-line `#`/`;` comments skipped (inline not stripped), last value wins, unknown sections/keys tolerated. `savetype`: SRAM→sram, SRAM512→sram64, EEPROM→eeprom8k, EEPROM512→eeprom512, FLASH512→flash64, FLASH1M→flash128, NONE→none, AUTODETECT→auto. `hardware` (decimal/`0x`): RTC=1, RUMBLE=2, LIGHT_SENSOR=4, GYRO=8, TILT=16, EREADER=128 replaces all cartridge hardware flags; `0` clears all; `0x8000` suppresses replacement; GB_PLAYER(32), DETECTION(64) and undefined bits fail `UnsupportedHardware`. EREADER attaches/calibrates the reader; absent `savetype` defaults it to flash128, explicit savetype wins; absent keys leave the core untouched. `idleLoop` is validated, never applied, reported as `idle_loop_ignored`; unknown-only sections give `matched=false`. `--save-kind` overrides config savetype; config applies before `loadSave`/RTC seeding and counts as a source path.
## Host APIs and peripherals

`Core.init(model, rom)` borrows the ROM; `Core.initWithBios(model, rom, firmware)` boots firmware (GB 256 B, GBC 2304 B, GBA 16 KiB); allocate `Core` on the heap or use `initInto`/`bootInto`. `step()`/`runFrame()` advance; `Frame.pixels` is borrowed BGR555 (`rgb24(out)` expands). `setKeys(mask)` uses active-high bits A, B, Select, Start, Right, Left, Up, Down, R, L. `drainAudio(out)` returns stereo `i16` at `audioSampleRate()` (8,000–192,000 Hz, default 48 kHz; `setAudioSampleRate` drops queued frames). `setTilt(x, y)`, `setGyro(rate)` and `setSolar(level)` are GBA-only (no-ops on GB); `rumble()` reports the GBA GPIO/GBP or GB motor level. `setRtcTime(unix)` loads the GBA RTC (2000–2099); `Core.init` alone leaves 2000-01-01. `Core.reset(allocator, now)` resets CPU/peripherals, restarts firmware and keeps ROM, battery/SRAM/RTC, serial accessories and host-provided GB camera image, printer attachment and MBC7 tilt; it does not invoke callbacks (`Script.reset(now)` dispatches `reset`).

`setDmgPalette([4]u16)` / `setDmgColors([12]u16)` select DMG tints; mGBA's 144 GBC-compat and 46 SGB colour tables are ported and dynamic SGB palettes take precedence; only four named DMG presets exist and the tint is not in snapshots. `attachBattleChipGate(flavor)`/`detachBattleChipGate()`, `attachGameBoyPlayer()`/`detachGameBoyPlayer()` cover GBA serial accessories (GBP replies/rumble/screen-logo auto-detect; Gate state in snapshot). GB camera/MBC7 tilt/Printer are reachable only through `core.gb.bus.camera.image` (128×112 grayscale), `bus.printer.enabled` and `bus.mbc7.tilt_x/y` — no `Core` API; the CLI has no GB camera/printer/tilt options. `bus.mbc7` also holds EEPROM, `bus.gpio.solar`/`gyro` hold GBA sensors.

`Script` hosts vendored PUC Lua 5.4.8 (`-Dlua=false` stub mirrors the API). `emu` APIs are listed in [README](../README.md#embedding); state flags are `saveStateBuffer([flags])` (default `ALL`) and `loadStateBuffer(buffer[, flags[, timestamp]])` (default `29` = `ALL & ~SAVEDATA`). Clearing `SAVEDATA` keeps current raw battery bytes and GBA save kind; clearing `RTC` keeps current GBA RTC / GB MBC3 RTC+clock state; both clear keeps both; both set restores all; `timestamp` is accepted but ignored (preserved RTC copied exactly). `Core.batterySize()`/`readBattery()`/`writeBattery()` handle raw battery bytes without RTC trailers. `C`, `system`, `util`, `console` are preloaded; `Script.dispatchArgs(event, args)` forwards boolean/integer/text payloads (`dispatch` sends none). `Script.frame()` order: `start` once on the first frame → `keysRead` every frame → `rumble` only on change (integer 0/1) → `savedataUpdated` only when raw battery bytes changed → `frame` + global `on_frame`. Rumble/battery latch at init; reset dispatches `reset` and not `start`; `stop`/`shutdown`/`sleep`/`alarm`/`crashed`/`memoryBlocksChanged` are not auto-dispatched. `storage:getBucket(name)` (`[A-Za-z0-9_-]{1,64}`, traversal rejected) supports property/get/set, typed setters, `flush`/`reload`/`enableAutoFlush`; values (nil/bool/number/string/nested tables/lists) persist as JSON-ish `<script dir>/miyu-storage/<bucket>.json`; autoflush is on, `Script.deinit` flushes all, plain `Script.init` is memory-only. `Script.initWithScriptPath(core, path)`/`setScriptPath`/`scriptDir()` prepend `<dir>/?.lua` and `<dir>/?/init.lua` to `package.path` for sibling `require` (not sandbox-restricted; default path remains). Remaining limits are in Known limitations.

Other modules: `WavRecorder` (16-bit stereo; CLI `--wav` 48 kHz), `AviRecorder` (24-bit BGR 60 fps; `--avi`), `Patch` (IPS/UPS reversible/BPS; `--patch`), `Symbols` (ELF32), `Search`, `Session`, `Slots` (`MSL1`, in-memory), `Input.Movie` (`--input FRAME:HEX,...`), `Link`, `Multiplayer`, `EReader` (`--card`, ≤5457 B); `Input`/rewind/slots are library-only. `--card`, `--import-save`, `--export-save`, `--save-kind`, `--rtc-time`, `--tilt`, `--gyro`, `--solar`, `--gdb`, `--cheats` and `--config` are GBA-only; `--mapper` is a GB unlicensed-board override and `--palette` is rejected on GBA; no output path may repeat an input or another output.

## Known limitations

- **GB/GBC/SGB:** no auto-SGB or MGB/AGB/SCGB/DMG0/CGB0/CGBE models; no cart-bus open-bus decay; camera/MBC7/printer lack public APIs; PSG noise/high-pass mixer, DMG STAT-write quirk, sub-M-cycle bus timing and SGB per-scanline capture differ; no HuC3 IR/buzzer; MBC6 Flash read-only; no runtime GB overrides, 44 non-DMG presets, SGB border toggle or GBX metadata.
- **GBA:** no idle-loop skip, Matrix Memory, AGB Print/debug registers/SWI 0x2A/0xD4, GBP keypad input, opposing-direction filter or e-Reader image scan; PPU map/tile wrap, GPIO readback/direction, flash/EEPROM busy timing and SOUNDBIAS resolution/sweep residual remain approximate; no Dolphin TCP transport (wireless is absent from mGBA too).
- **Host/tooling:** no logger, no runtime GB overrides (GBA INI covers `savetype`/`hardware`), C ABI/libmgba/libretro/Python, callbacks/AV stream, memory-block/register/layer/channel APIs, PNG screenshots/states, `.mvl`, archives, autoload or mGBA states; no CLI debugger, stack traces, read/write watchpoints or GDB `Z2`–`Z4`. Lua lacks the typed model/LuaJIT, `socket`/`image`/`input`/`canvas`/debugger objects, file/slot state, screenshots and `C.WATCHPOINT_TYPE`/`script.dir`; storage is JSON-ish (no bucket deletion) and `saveStateBuffer` cannot strip extdata.
