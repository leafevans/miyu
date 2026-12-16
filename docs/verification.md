# Verification and formats

[Miyu](../README.md) · [Architecture](architecture.md) · [Roadmap](roadmap.md)

## Tests

Run from the repository root. External suites need local ROMs; image comparison needs a local image decoder. Fixtures are not bundled (paths are placeholders); [tools/README.md](../tools/README.md) indexes scripts and flags.

```sh
zig build test-core && zig build test && zig build test -Doptimize=ReleaseFast
zig build regress -Doptimize=ReleaseFast -- path/to/cinema/gb/acid
zig build bench -Doptimize=ReleaseFast
python tools/test_save.py && python tools/test_battery.py && python tools/test_exchange.py && python tools/test_cli_cheats.py
python tools/test_mp4.py  # optional: needs ffmpeg on PATH or MIYU_ENCODER
python tools/test_webm.py  # optional: needs ffmpeg on PATH or MIYU_ENCODER
python tools/suite.py path/to/cinema/gb/cpu_instrs --output report.json
python tools/stability.py path/to/cinema && python tools/compatibility.py --frames 3600 game.gba
```

**Baseline:** full Debug and ReleaseFast runs pass (`test-core`, main, suite, CLI-option and CLI-cheat artifacts; exact totals come from the latest `zig build test --summary all`, not pinned here). `regress` passes both pinned GB image-regression digests; the GBA suite stays at its known timing-edge baseline; GBA cinema regression passes; `bench` exits 0; the four encoder-free tools and `zig fmt --check` pass; `tools/test_mp4.py` and `tools/test_webm.py` pass when an external encoder is available and skip otherwise. External GB test sets and 3600-frame stability are not re-run every pass. CI runs the four encoder-free tools, both test modes and the benchmark on macOS, Ubuntu and Windows. `tools/test_cli_cheats.py` covers a `--cheats` static GBA patch and a native PC-hit hook (hit/miss). Benchmarks are single-run, shared-host order-of-magnitude anchors; alternate binaries and report medians/ranges for claims.

## Snapshots

`Core.saveState` returns a caller-owned buffer; `Core.loadState` validates a temporary machine before replacing the live one. Snapshots are a private `MIYU` format with a BLAKE3 digest: foreign `.ss*`/PNG states cannot be loaded, other tools cannot read Miyu snapshots, and older versions are rejected. Match model, ROM and firmware; BLAKE3 checks integrity, not authenticity.

**Current version: 37.** v37 persists GB serial bit-level state (`remaining`, next-bit timer, period, shift count, outgoing byte and cable role); the peer pointer is host wiring and is excluded. MBC3 RTC host-clock source/sample are also host-local and excluded. v36 persists the GBA EXWAITCNT low/high words (`exwaitcnt_lo`/`exwaitcnt_hi`; high-word low byte must be zero) and the derived EWRAM wait (`timing.ewram_wait`, 1–15); decode rejects invalid values. v20–v36 added lazy save kind, save settling/GPIO, idle wake, open bus, KEY0, MBC7, PSG noise, GBP keys, Matrix Memory/AGB Print, SOUNDBIAS DAC grid, the model enum, SGB capture, MBC6, HuC3 IR, the deferred audio edge and EXWAITCNT. Do not combine `--state-in` with `--save` or `--import-save`.

## Saves, RTC and exchange

`--save FILE` loads at startup and atomically replaces the file on normal exit. One RTC layout exists: raw battery bytes plus a standard trailer; `Core.saveSize()`/`writeSave(out, now)`/`loadSave(data, now)` use it, while `batterySize()`/`readBattery()`/`writeBattery()` cover raw bytes. Legacy `RTC1` 24 B / `MB1` 20 B trailers are gone.

| Cartridge | Trailer / layout |
| --- | --- |
| GBA SIIRTC | 16 B: BCD time, control, `u64` last latch |
| GB MBC3 RTC | 48 B: live registers, visible (latched) registers and `u64` Unix time |
| GB HuC3 / TAMA5 | 136 B / 40 B packed clock bytes (timestamps unverified) |
| Plain SRAM/Flash/EEPROM | Raw bytes, byte-compatible at standard sizes |

`--rtc-time UNIX` seeds a fresh GBA RTC and the save/load clock; otherwise the CLI uses the host wall clock and `Core.init` leaves 2000-01-01. `Core.setRtcHostClock(?RtcHostClock)` adds optional host wall-clock sampling for GBA and MBC3 RTC carts; `setRtcUtcOffsetMinutes(minutes)` applies to the GBA UTC/offset calendar (−720..+840). Both are host-local and excluded from snapshots. MBC3 host mode stops emulated-cycle ticking and folds elapsed host seconds into the live counter on latch, RTC-register write and save, respecting halt; clearing it resumes deterministic ticking from the current registers. GB MBC3 reads always return the visible register file, updated by a 0-to-1 latch or a register write, while the live counter keeps running; writing 0 re-arms the next latch without exposing live registers. Loading restores the trailer's visible half and resets the host baseline. Loading an RTC save uses `now` to fast-forward; length/RTC errors occur before RAM changes. **Exchange:** SPS/GSV only; XPS is unsupported and `.xps` export names are written as SPS.

**Save detection:** markers select Flash/EEPROM/SRAM; game-code entries cover special cases (8 KiB EEPROM, classic-hybrid `F***`, 128 KiB Flash + RTC with `vbaBugCompat`). Unmarked carts stay `.auto` and promote from bus behaviour (SRAM window → 32 KiB; write to `0x0E005555` → Flash64, upgraded when bank 1 is selected; EEPROM window/DMA → EEPROM; 14-bit access → 8 KiB). `--save-kind` forces a type. CLI `inferred`/`ambiguous` hints: an ambiguous 64 KiB image starts as Flash64; its first save-window store resolves it (0xAA→Flash64, else SRAM64 keeping bytes). Later probes grow/narrow inferred chips; hardware-marker kinds reject mismatches with `InvalidSaveSize`; hints stay out of snapshots. Flash/EEPROM busy timing uses 650 / 30,000 / 115,000-cycle windows with DQ7 data# polling, a DQ6 toggle bit and EEPROM busy reads.

## Cheats, hooks and formats

Sidecars load when the matching flag is absent: same-stem `.ips`/`.ups`/`.bps`, `.sav`/`.srm`, `.cheats`, `.state` and `.sym`/`.elf`; first existing candidate per category wins, explicit flags win, missing files are ignored. `--symbols FILE` attaches a text or ELF symbol map to the GDB debugger.

`--cheats FILE` accepts `.cheats` text, libretro `.cht` and EZ Flash CHT for GBA, GB, GBC and SGB. `CheatFiles.Kind` is `.text`, `.libretro` or `.ezflash`; `CheatFiles` exposes the named `Library` with set toggling and `apply`/`patchRom`/`toCheats`; the CLI merges enabled sets into one `Cheats` (file-level toggling via `!disabled`). Code families: GameShark, Action Replay, CodeBreaker, Game Genie and raw `addr:value` for GBA and GB (GB forms auto-detect in `.cheats`/`.cht`); cipher keys, conditionals, pointers, fills, increment/slide/button, static ROM patches and PARv3 static IO writes (`0xC6`/`0xC7`) are supported; 3-byte `addr:value` is malformed. EZ Flash CHT names convert GBK/CP936 to UTF-8.

**Static patches:** `patchRom` runs before `Core.init` on a caller-owned ROM copy for GBA patches and GB Game Genie-style patches; a platform mismatch or runtime-only set leaves the image untouched. GBA conditional ROM patches statically evaluate ROM-mirror conditions (eq/ne/gt/lt/bits/signed, widths 1/2/4); RAM/IO/keys conditions skip the body. **Runtime-only conditional ROM patches are not supported yet.** Sidecar `.cheats` autoload works.

**Hooks and native PC-hit codes.** `Core.StepHook`/`Core.setStepHook` runs a host-only callback before every GB/GBA step (inspect `Core.pc()`, mutate guest state); it survives reset and is excluded from snapshots. `!hook START[-END]` and `.cht` `cheatN_hook = START[-END]` define inclusive PC ranges; up to eight merged ranges (`hook_pc`/`hook_end` plus `extra_hooks`; overflow `TooManyHooks`); a conflicting hook in one set fails `MultipleHooks`. With a hook installed, `Core.runFrame` bypasses batching/idle skipping; `CheatHook` applies the set only at a matching pre-step PC. Native codes install exact hooks: CodeBreaker type 1 and GameShark `0xF` at `0x08000000 | (a & 0x01ffffff)`, PARv3 `0xC4` at `0x08000000 | (a & 0x01fffffe)`; a duplicate inside an existing range is accepted.

**Media and formats:** CLI outputs P6 PPM, 16-bit stereo WAV, uncompressed 24-bit BGR 60 fps AVI, and optional compressed movies with an audio track through an external encoder (`MIYU_ENCODER` or `ffmpeg` on PATH): `--mp4` records H.264/AAC, `--webm` records VP9/Opus. Both stream top-down RGB24 frames and stereo little-endian s16le PCM at the Core rate (48 kHz CLI default) to temporary raw files beside the output, encode at 60 fps, then remove the temp files. MP4 defaults: `-preset veryfast -crf 18`, AAC 192 kbps; tune with `--mp4-preset NAME`, `--mp4-crf N` (0–51), `--mp4-audio-bitrate KBPS` (8–512). WebM defaults: VP9 `-b:v 0 -crf 32 -deadline good -cpu-used 2 -row-mt 1`, Opus 128 kbps; tune with `--webm-crf N` (0–63), `--webm-cpu-used N` (0–5), `--webm-audio-bitrate KBPS` (8–512). Tuning flags require their container flag; `--mp4`/`--webm` are mutually exclusive with each other and with `--wav`/`--avi`. WAV/AVI remain zero-dependency. No PNG screenshot/state or `.mvl`. Unsupported: foreign savestates, PNG states/extdata, `.mvl`, foreign frontend config, full typed Lua models, XPS, zip/7z/rar, GBX writing, e-Reader PNG decoding. IPS/UPS (reversible)/BPS apply via `--patch` or sidecar. e-Reader: raw cards (`--card` ≤5457 B), `queueEreaderCard`, luminance scanning (`queueEreaderScan`/`EReaderScan`); no PNG decoder. GBX v1.0 footer is read and stripped by the CLI; no writer.

## Config, debugger and Lua

`--config FILE` loads before construction (`Config.parse`, `deinit`, `applyGba`, `applyGb`). GBA `[override.XXXX]` (game code at ROM `0xAC`): `savetype` (SRAM/SRAM512/EEPROM/EEPROM512/FLASH512/FLASH1M/NONE/AUTODETECT map to save kinds), `hardware`, `idleLoop`; case-insensitive names; UTF-8/BOM, CRLF, full-line `#`/`;` comments and last-value-wins. `hardware` (decimal/hex) accepts RTC/RUMBLE/LIGHT_SENSOR/GYRO/TILT/EREADER (replace cartridge flags), 0 clears, `0x8000` suppresses replacement, `0x20` force-attaches GBP and `0x40` enables GBP logo detection; undefined bits fail `UnsupportedHardware`. `idleLoop` overrides the idle address (`0xFFFFFFFF` keeps auto-detect); `--save-kind` overrides savetype.

GB `[gb.override.<8 hex>]` is keyed by CRC32 of ROM `0x100..0x150`. `model` accepts `auto`, `dmg`/`gb`, `cgb`/`gbc`, `sgb`, `sgb2` and revision models `mgb`, `agb`, `scgb`, `dmg0`, `cgb0`, `cgbe`; only `hgb` fails `UnsupportedModel`. `pal[0..11]` take 24-bit RGB packed to BGR555. `mbc` maps numeric ids via `gbMbcFromValue` (standard mappers, RTC/rumble variants and unlicensed ids); unknown ids fail `UnsupportedMbc`. `applyGb` applies palette data only (model/MBC resolve before construction). Precedence: `--mapper` > `mbc` > header/board; positional CLI model > configured model; `--palette` > configured palette. Forced overrides survive `Core.reset`; numeric MBC1M stays detection-only. The CLI has a positional model, **not** a `--model` flag.

`--gdb PORT` (GBA-only) serves GDB RSP on 127.0.0.1, one client, blocking before the first instruction; `Server.initOn` changes bind address (port 0 = ephemeral); the listener survives disconnect. The stub handles framing, registers, memory, binary `X`, `Z0`/`Z1`, `Z2`–`Z4`, `s/c/vCont`, `qSupported`, target XML, memory map, no-ack and Ctrl-C; conditions stay client-side. `Debugger`: 32 conditioned breakpoints, 16 CPU write/read/access watchpoints, 256-entry access log, `next`/`finish`, heuristic `stackTrace` (no DWARF/CFI), ARM/Thumb/SM83 disassembly, ELF32/ELF64 + `.sym` symbols. Watchpoints do not see DMA/PPU/audio/host accesses; no interactive CLI debugger or reverse execution.

`Script` hosts vendored PUC Lua 5.4.8 (`-Dlua=false` stub mirrors the API): `emu` memory/bus/keys/timing/registers/`checksum`/saves/`reset` and buffered state (`saveStateBuffer` defaults `ALL`; `loadStateBuffer` defaults `29` = `ALL & ~SAVEDATA`, preserving battery save kind/RTC when flags are clear), callbacks (`start` → `keysRead` → `rumble` → `savedataUpdated` → `frame`/`on_frame`; `reset`), `storage` buckets and sibling `require`. Limits: no typed model/JIT runtime, `socket`/`image`/`input`/`canvas`, debugger objects, file/slot APIs, screenshots, `C.WATCHPOINT_TYPE`, `script.dir`; no bucket deletion; `saveStateBuffer` cannot strip extdata.

## Compatibility policy and known limitations

| Kind | Formats |
| --- | --- |
| Miyu-native | `MIYU` v37 snapshots, `MSL1` slots, `MYM1` input movies |
| Shared / standard | Raw battery saves; standard 16-byte GBA / 48-byte GB MBC3 RTC trailer; `.cheats` text, libretro `.cht`, EZ Flash CHT; override INI; Lua subset |
| Not supported | Foreign savestates, PNG states and extdata; `.mvl` logs; foreign frontend config; full typed Lua model; XPS; zip/7z/rar; GBX writing; e-Reader PNG decoding |

- **GB/GBC/SGB:** PSG amplitude stays on Miyu's normalised bipolar scale (PCM not bit-exact); sub-M-cycle timing and APU edge details remain; full SPC700/DSP S-APU execution is not implemented (two-voice envelope + SOU_TRN wavetable synth only). Serial shifts SB at each divider-aligned bit edge (512 T normal, 16 T CGB fast, doubled in CGB double speed), applies mid-transfer SB reads/writes, SC restart/abort/external-clock waits, and drives a two-instance local cable from the first internal-clock writer (the peer joins as slave and both SB registers shift on the same edge). EI's delayed IME applies before the following instruction (dispatch still uses the pre-EI value); HALT checks live IF/IE after its fetch and, when an interrupt is pending with IME enabled, leaves PC on HALT so dispatch returns to HALT. There is no CLI or networked link transport. Revision models, 48 presets, SGB border/per-scanline capture, GBX parsing, MBC1/2/5 RAM-enable, MBC6 flash, HuC3 IR/buzzer and GB cheats are implemented; numeric MBC1M stays detection-only.
- **GBA:** idle detection is conservative (register-changing loops and IO other than VCOUNT/KEYINPUT are not skipped; `idleLoop` forces one); HBlank/Misc/SIO timing edges and SOUNDBIAS sweep residual remain approximate; tilt source scaling differs for host integrators (defaults match); no GameCube JoyBus TCP or wireless; RTC defaults to UTC from emulated cycles with opt-in host clock/offset. HALTCNT/POSTFLG and EXWAITCNT are in v36; e-Reader luminance scanning is library-only (no PNG decode).
- **Host/tooling:** no logger; no C ABI, standard frontend adapter or Python bindings; no event callbacks/AV stream, memory-block/register/layer/channel enumeration, PNG screenshots/states, `.mvl` logs or archives; MP4/WebM need an external H.264/AAC or VP9/Opus encoder (no bundled codec), while WAV/AVI stay dependency-free; no interactive CLI debugger, reverse execution or DWARF/CFI; Lua limits above. Benchmarks are on demand, not a maintained anchor document. Sidecar autoload, execution hooks and GB cheat files are implemented. Rewind/slots are library-only; input movies also use CLI `--input`; `--gdb` is GBA-only, `--cheats` covers GBA and GB/GBC/SGB.
