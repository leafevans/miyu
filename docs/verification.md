# Verification and formats

[Miyu](../README.md) · [Architecture](architecture.md)

How Miyu is tested, what is currently verified, and the formats and limits users can rely on. Commands run from the repository root; [tools/README.md](../tools/README.md) indexes scripts and flags.

## Tests

```sh
zig fmt --check build.zig build.zig.zon src
python tools/format_c.py --check
ruff check tools && ruff format --check tools
zig build
zig build test-core && zig build test && zig build test -Doptimize=ReleaseFast
zig build test-libretro
python tools/test_save.py && python tools/test_battery.py && python tools/test_exchange.py && python tools/test_cli_cheats.py
python tools/test_png.py && python tools/test_cli_flags.py && python tools/test_c_abi.py && python tools/test_libretro.py
zig build regress -Doptimize=ReleaseFast -- path/to/cinema/gb/acid
zig build bench -Doptimize=ReleaseFast
python tools/suite.py path/to/cinema/gb/cpu_instrs --output report.json
python tools/stability.py path/to/cinema && python tools/compatibility.py --frames 3600 game.gba
python tools/test_mp4.py  # optional: needs ffmpeg on PATH or MIYU_ENCODER
python tools/test_webm.py  # optional: needs ffmpeg on PATH or MIYU_ENCODER
```

CI (`.github/workflows/ci.yml`) runs on Ubuntu, Windows and macOS: `python -m compileall -q tools`, the C-format (`clang-format` 18.1.8) and Ruff (`ruff.toml`, 0.17.7) checks on Ubuntu, `zig fmt --check`, `zig build`, the encoder-free tool scripts (including C ABI ctypes and the headless libretro frontend), `test-core`, `test` in Debug and ReleaseFast, `test-libretro`, and `zig build bench` (the synthetic benchmark; `tools/benchmark.py` is a separate manual paired A/B tool not run in CI). `test_mp4.py` and `test_webm.py` are not part of CI and skip locally when no external encoder is available. External ROM corpora, `regress`, `stability.py`, `compatibility.py` and `cinema.py` are local diagnostics and not CI-gated. The GPUI desktop app in `desktop/` is a separate Rust crate with its own `cargo test --lib` suite; CI only runs `cargo fmt --check` for it on Ubuntu, not the GUI build or tests. Unit and tool tests need no external ROM; fixture paths are placeholders because fixtures are not bundled.

**Benchmarking.** `tools/benchmark.py --a OLD --b NEW --rom ROM` runs paired CPU-time A/B measurements with alternating order and reports medians. Numbers in this file and in commit messages are single-host directional anchors, not guarantees: state workload, host and build mode, and rerun paired measurements before drawing conclusions. Detailed trial history lives in git log.

## Verification status

Latest recorded local runs (2026-12-19; external corpora are not CI-gated):

| Area | Status |
| --- | --- |
| Zig tests | `zig build test-core`: 407/407 in Debug and ReleaseFast. Zig tests in `zig build test`: 1091/1091 in Debug and 1092/1092 in ReleaseFast (659 main + 415 C ABI + 18 CLI helpers), plus the C ABI smoke program. `zig fmt --check`, C formatting and Ruff clean; encoder-free tool scripts pass. |
| GB/GBC/SGB corpus | 236 ROMs at 3600 frames: **205 pass / 9 fail / 22 unsupported** — blargg 41/41, mooneye-gb 99, SameSuite non-APU 6/6, SameSuite APU 59/70; both acid2 image regressions RGB-exact. Four winnable APU failures remain (`sweep`, `sweep_restart`, `sweep_restart_2`, channel 4 `freq_change`); the other five are revision-specific fixtures the CGB-E reference also fails. |
| GBA hardware corpus | OCR `All tests passed`: jsmolka 8/13, alyosha 66/136, png183 29/60. Open timing items include `nba-hw/irq/irq-delay` (0/3), `BL_IRQ` and `halt_pc`; `haltcnt` is 2/6. |
| GBA cinema | Passes. After the HBlank IRQ/affine fix, Balatro title motion is 0.699 (reference 0.708) and frame 720 matches. |
| Performance anchor | Mercury (`宝可梦水银.gba`, 32 MiB, HLE boot, 48 kHz, 1800 frames after 120 warmup, Windows x86_64 ReleaseFast, CPU time): ~1.14 ms/frame at `fdefae0` (Thumb predecoded block cache, −5.2% paired vs `4c871dd`), down from ~1.26 ms/frame at `a16fa63`; reference libretro core ~0.41 ms/frame. Rejected experiments (Thumb dispatch-table variants and the ARM block-cache extension) are recorded in git history. Optimization pass (2026-12-19, clean `4576c1a` baseline vs integrated candidate; 9 alternating pairs pinned to one logical CPU at high priority after one warm-up pair; medians in ns/frame): `gb` synthetic 572,843 → 417,551 (−27.1%, 9/9), `gb HALT batched` 104,248 → 59,933 (−41.9%), `gb APU 4ch` 506,953 → 387,721 (−24.1%); `gba` synthetic 681,860 → 591,806 (−14.0%, 9/9), `gba frame + audio` 664,326 → 596,520 (−11.6%), `gba PSG+FIFO` 1,404,681 → 1,265,953 (−10.3%, 9/9); `gb snapshot save` 382,525 → 234,962 (−36.6%), `gba snapshot save` 394,550 → 326,850 (−20.0%); `gba DMA3` and `gb snapshot load` were flat (p ≥ 0.5), with no consistent regression. Snapshot wire sizes stayed 452,230 B (GB) / 621,526 B (GBA). A/A calibration under concurrent load showed ±14% paired noise; these synthetic anchors are directional and were not run on game ROMs. |
| Mature host | RetroArch 1.22.2 on Windows with GBA content: title, menu and naming screens render, input works and the RTC save updates. GB/GBC content and other hosts are covered by the headless frontend only. |
| Desktop frontend | GPUI app on Windows 11 x86_64 (Rust 1.100.1, GPUI 0.3): 77/77 library unit tests pass, including fast-forward audio resampling, `FastForwardState` latch/Tab-hold isolation and frame budgets, `Theme::lerp` crossfade endpoints/midpoint/clamping, toggle geometry and motion replay tracking; `cargo check`, `cargo fmt --check` and `cargo build --release` succeed. The 2026-12-19 UI refresh adds a clickable fast-forward + 2×/3×/4×/6× selector, animated toggles and segmented pills, a floating language popover, larger typography and the warm-ink/botanical-mint palette. Contrast checks confirm WCAG AA for text and accent pairs in both themes (e.g. `text_faint`/surface 5.21 dark / 5.33 light; accent/surface 11.86 / 5.21), and static HTML/CSS replicas of home (dark/light), library (dark/light) and browser were reviewed; a fresh live GUI capture pass of the refreshed UI was not completed (CUA application approval timed out). The previous manual session verified live GBA/GBC playback at ~59–60 fps, save/load round trips, pause, Tab fast-forward, PNG screenshots, file-browser navigation, key remapping, both themes, language switching and settings persistence; screenshots predate the refresh. The frame loop remains vsync-driven; bundled HarmonyOS Sans SC + Maple Mono NF CN fonts render Latin, Cyrillic, kana and Han without system font installs. Only `cargo fmt --check` runs in CI. |

Local per-ROM reports stay under the ignored `.cache/` directory and are not committed. The corpus runs are diagnostics: passing counts can change only with new evidence, and no previously passing ROM should regress.

## Snapshots

`Core.saveState` returns a caller-owned buffer; `Core.loadState` validates a temporary machine before replacing the live one. Snapshots use the private `MIYU` v1 format with a BLAKE3 digest. Foreign `.ss*`/PNG states cannot be loaded and other tools cannot read Miyu snapshots; older or future versions are rejected. Model, ROM and firmware must match. BLAKE3 checks integrity, not authenticity. `--state-in` cannot be combined with `--save` or `--import-save`.

The wire persists the full machine state, including GB bit-level serial state, GBA EXWAITCNT low/high words and the derived EWRAM wait, lazy save kind, save settling/GPIO, idle wake, open bus, KEY0, MBC7, PSG noise, GBP keys, Matrix Memory/AGB Print, SOUNDBIAS DAC grid, model enum, SGB capture, MBC6, HuC3 IR and the deferred audio edge. Host-local state (MBC3 RTC host-clock source/sample, save inference hints, DMG tints, cache/transient latches) stays out of the wire and is rebuilt or reset on load. The snapshot format version is independent of `MIYU_ABI_VERSION`; it was reset to v1 when the C ABI exposed snapshots, earlier files are rejected with `UnsupportedStateVersion` (no migration), and future wire changes bump the version.

## Saves, RTC and exchange

`--save FILE` loads at startup and atomically replaces the file on normal exit. One RTC layout exists: raw battery bytes plus a standard trailer. `Core.saveSize()`/`writeSave(out, now)`/`loadSave(data, now)` use it, while `batterySize()`/`readBattery()`/`writeBattery()` cover raw bytes. Legacy `RTC1` 24 B / `MB1` 20 B trailers are gone.

| Cartridge | Trailer / layout |
| --- | --- |
| GBA SIIRTC | 16 B: BCD time, control, `u64` last latch |
| GB MBC3 RTC | 48 B: live registers, visible (latched) registers and `u64` Unix time |
| GB HuC3 / TAMA5 | 136 B / 40 B packed clock bytes (timestamps unverified) |
| Plain SRAM/Flash/EEPROM | Raw bytes, byte-compatible at standard sizes |

`--rtc-time UNIX` seeds a fresh GBA RTC and the save/load clock; otherwise the CLI uses the host wall clock while `Core.init` leaves 2000-01-01. `Core.setRtcHostClock(?RtcHostClock)` adds optional host wall-clock sampling for GBA and MBC3 RTC carts; `setRtcUtcOffsetMinutes(minutes)` applies to the GBA UTC/offset calendar (−720..+840). Both are host-local and excluded from snapshots. In MBC3 host mode the emulated-cycle tick stops and elapsed host seconds are folded into the live counter on latch, RTC-register write and save, respecting halt; clearing it resumes deterministic ticking from the current registers. GB MBC3 reads always return the visible register file, updated by a 0-to-1 latch or a register write, while the live counter keeps running; writing 0 re-arms the next latch. Loading restores the trailer's visible half and resets the host baseline; loading an RTC save uses `now` to fast-forward. Length/RTC errors occur before RAM changes.

**Save detection.** Markers select Flash/EEPROM/SRAM; game-code entries cover special cases (8 KiB EEPROM, classic-hybrid `F***`, 128 KiB Flash + RTC with `vbaBugCompat`). Unmarked carts stay `.auto` and promote from bus behaviour: SRAM window → 32 KiB; write to `0x0E005555` → Flash64, upgraded when bank 1 is selected; EEPROM window/DMA → EEPROM; 14-bit access → 8 KiB. `--save-kind` forces a type. CLI `inferred`/`ambiguous` hints: an ambiguous 64 KiB image starts as Flash64 and its first save-window store resolves it (`0xAA` → Flash64, else SRAM64 keeping bytes); later probes grow or narrow inferred chips. Hardware-marker kinds reject mismatches with `InvalidSaveSize`; hints stay out of snapshots. Flash/EEPROM busy timing uses 650 / 30,000 / 115,000-cycle windows with DQ7 data# polling, a DQ6 toggle bit and EEPROM busy reads.

**Exchange.** SPS and GSV only; XPS is unsupported and `.xps` export names are written as SPS.

## Cheats and hooks

Sidecars load when the matching flag is absent: same-stem `.ips`/`.ups`/`.bps`, `.sav`/`.srm`, `.cheats`, `.state` and `.sym`/`.elf`. The first existing candidate per category wins, explicit flags win, and missing files are ignored. `--symbols FILE` attaches a text or ELF symbol map to the GDB debugger.

`--cheats FILE` accepts `.cheats` text, libretro `.cht` and EZ Flash CHT for GBA, GB, GBC and SGB. `CheatFiles` exposes the named `Library` (`.text`, `.libretro`, `.ezflash`) with set toggling, `apply`, `patchRom` and `toCheats`; the CLI merges enabled sets into one `Cheats` (file-level toggling via `!disabled`). Code families: GameShark, Action Replay, CodeBreaker, Game Genie and raw `addr:value` for GBA and GB (GB forms auto-detect in `.cheats`/`.cht`). Cipher keys, conditionals, pointers, fills, increment/slide/button, static ROM patches and PARv3 static IO writes (`0xC6`/`0xC7`) are supported; a 3-byte `addr:value` is malformed. EZ Flash CHT names convert GBK/CP936 to UTF-8.

**Static patches.** `patchRom` runs before `Core.init` on a caller-owned ROM copy for GBA patches and GB Game Genie-style patches; a platform mismatch or runtime-only set leaves the image untouched. GBA conditional ROM patches statically evaluate ROM-mirror conditions (eq/ne/gt/lt/bits/signed, widths 1/2/4); RAM/IO/key conditions skip the body. Runtime-only conditional ROM patches are not supported yet.

**Hooks and native PC-hit codes.** `Core.StepHook`/`Core.setStepHook` runs a host-only callback before every GB/GBA step (inspect `Core.pc()`, mutate guest state); it survives reset and is excluded from snapshots. `!hook START[-END]` and `.cht` `cheatN_hook = START[-END]` define inclusive PC ranges; up to eight are merged (`hook_pc`/`hook_end` plus `extra_hooks`; overflow `TooManyHooks`; a conflicting hook in one set fails `MultipleHooks`). With a hook installed, `Core.runFrame` bypasses batching/idle skipping; `CheatHook` applies the set only at a matching pre-step PC. Native codes install exact hooks: CodeBreaker type 1 and GameShark `0xF` at `0x08000000 | (a & 0x01ffffff)`, PARv3 `0xC4` at `0x08000000 | (a & 0x01fffffe)`; a duplicate inside an existing range is accepted.

## Media and other formats

- **Screenshots and PNG.** CLI positional output ending `.png` writes a lossless RGB PNG; `.ppm` stays P6. `Png` decodes non-interlaced 8-bit grayscale/RGB/palette/grayscale+alpha/RGBA PNGs to RGBA8 (16 Mi pixel cap; CRC, zlib and all five filters checked) and encodes RGB/RGBA with zlib IDAT. PNG states/extdata and image sequences are unsupported. `EReaderScan.encodePng`/`--card-out` render black-on-white e-Reader card PNGs (default 992x40 dots, integer `--card-scale` 1–16, white `--card-margin` 0–4096); rescan a margined image with host `region`.
- **Video and audio.** `--wav` writes 16-bit stereo WAV; `--avi` writes uncompressed 24-bit BGR 60 fps AVI. `--mp4` and `--webm` stream top-down RGB24 frames and little-endian s16le stereo PCM at the Core rate (48 kHz CLI default) to temporary raw files beside the output, encode at 60 fps through `MIYU_ENCODER` or `ffmpeg` on PATH, then remove the temporary files. MP4 defaults: H.264/AAC, `-preset veryfast -crf 18`, 192 kbps. WebM defaults: VP9/Opus, `-b:v 0 -crf 32 -deadline good -cpu-used 2 -row-mt 1`, 128 kbps. Tuning flags are listed under CLI in [README](../README.md); `--mp4`/`--webm` are mutually exclusive with each other and with `--wav`/`--avi`, and require an external encoder (WAV/AVI/PNG need none).
- **ROM patches, GBX and e-Reader.** IPS, UPS (reversible) and BPS apply via `--patch` or sidecar; GBA static patches use `--cheats`. GBX v1.0 footers are read and stripped by the CLI (mapper id, flags, big-endian ROM/RAM sizes, mapper variables; unknown ids fall back to header detection); there is no writer. e-Reader accepts raw cards (`--card`, up to 5457 B), rectified PNG card images (`--card` or `queueEreaderPng`; 992x40 grid or integer upscale, optional host `region`), luminance scanning (`queueEreaderScan`/`EReaderScan`), `queueEreaderCard`, and PNG packaging; there is no automatic perspective/rotation correction.
- **Not supported:** foreign savestates, PNG states/extdata, `.mvl` logs, foreign frontend config, full typed Lua models, XPS, zip/7z/rar archives, GBX writing, e-Reader automatic perspective/rotation, GameCube JoyBus TCP, wireless/RFU transport, and bundled video codecs.

## Configuration, debugger and Lua

**CLI and logging.** `--config FILE` loads before construction (`Config.parse`, `deinit`, `applyGba`, `applyGb`); when absent the CLI auto-loads `<config_dir>/miyu.ini` if it exists (a missing default is ignored). `Paths.resolve` tries `MIYU_CONFIG_DIR`/`MIYU_DATA_DIR`/`MIYU_CACHE_DIR`, then `MIYU_HOME/{config,data,cache}`, then platform defaults (`APPDATA`/`LOCALAPPDATA`, macOS Application Support/Caches, XDG/HOME), then `./.miyu/*`. Global `[miyu]` or top-level `log_level`/`frameskip` supply defaults; explicit CLI flags win. Root `Logger` provides severity (`error`..`trace`), categories, per-category masks and an optional callback; the default sink writes `level: category: message` to stderr. `--log-level` accepts `err`/`warning` aliases and conflicts with `--debug`; `--frameskip N` skips N warmup frames that are not recorded or delivered to scripts (`emu:frameCounter()` still reflects them).

**GBA INI.** `[override.XXXX]` is keyed by game code at ROM `0xAC`; keys `savetype`, `hardware` and `idleLoop` are case-insensitive names with UTF-8/BOM, CRLF, full-line `#`/`;` comments and last-value-wins. `savetype` values SRAM/SRAM512/EEPROM/EEPROM512/FLASH512/FLASH1M/NONE/AUTODETECT map to save kinds. `hardware` (decimal/hex) accepts RTC/RUMBLE/LIGHT_SENSOR/GYRO/TILT/EREADER (replace cartridge flags), `0` clears, `0x8000` suppresses replacement, `0x20` force-attaches GBP and `0x40` enables GBP logo detection; undefined bits fail `UnsupportedHardware`. `idleLoop` overrides the idle address (`0xFFFFFFFF` keeps auto-detect); `--save-kind` overrides `savetype`.

**GB INI.** `[gb.override.<8 hex>]` is keyed by CRC32 of ROM `0x100..0x150`. `model` accepts `auto`, `dmg`/`gb`, `cgb`/`gbc`, `sgb`, `sgb2` and revisions `mgb`, `agb`, `scgb`, `dmg0`, `cgb0`, `cgbe`; only `hgb` fails `UnsupportedModel`. `pal[0..11]` take 24-bit RGB packed to BGR555. `mbc` maps numeric ids via `gbMbcFromValue` (standard mappers, RTC/rumble variants, unlicensed ids); unknown ids fail `UnsupportedMbc`. `applyGb` applies palette data only (model/MBC resolve before construction). Precedence: `--mapper` > `mbc` > header/board; positional CLI model > configured model; `--palette` > configured palette. Forced overrides survive `Core.reset`; numeric MBC1M stays detection-only. The CLI has a positional model, not a `--model` flag.

**Debugger and GDB.** `--gdb PORT` (GBA only) serves GDB RSP on `127.0.0.1`, one client, blocking before the first instruction; `Server.initOn` changes the bind address (port 0 = ephemeral) and the listener survives disconnect. The stub handles framing, registers, memory, binary `X`, `Z0`/`Z1`, `Z2`–`Z4`, `s`/`c`/`vCont`, `qSupported`, target XML, memory map, no-ack and Ctrl-C; conditions stay client-side. `Debugger` provides 32 conditioned breakpoints, 16 CPU write/read/access watchpoints, a 256-entry access log, `next`/`finish`, heuristic `stackTrace` (no DWARF/CFI), ARM/Thumb/SM83 disassembly, and ELF32/ELF64 + `.sym` symbols. Watchpoints do not see DMA/PPU/audio/host accesses; there is no interactive CLI debugger or reverse execution.

**Lua.** `Script` hosts vendored PUC Lua 5.4.8 (`-Dlua=false` builds a stub with the same API). `emu` exposes memory/bus/keys/timing/registers/`checksum`/saves/`reset`/`screenshot()` and buffered state (`saveStateBuffer` defaults to `ALL`; `loadStateBuffer` defaults to `29` = `ALL & ~SAVEDATA`, preserving battery save kind/RTC when flags are clear). Callbacks run in the order `start` → `keysRead` → `rumble` → `savedataUpdated` → `frame`/`on_frame`, and `reset`. `storage` buckets, sibling `require`, and the `image` userdata API (`new`/`fromRgba`/`fromRgb24`/`fromPng`; `width`/`height`, `getPixel`/`setPixel`/`fill`, `copy`/`crop`, `toRgba`/`toRgb24`/`toPng`/`savePng`) are available. Limits: no typed model/JIT runtime, `socket`/`input`/`canvas`, debugger objects, generic file/slot APIs (only `image:savePng`), image sequences, `C.WATCHPOINT_TYPE` or `script.dir`; no bucket deletion; `saveStateBuffer` cannot strip extdata.

## C ABI and libretro

**C ABI v1 (phase 1 + phase 2).** `include/miyu.h` is the contract for the opaque `miyu_core` handle: lifecycle, ROM/BIOS loading, frames, keys, PCM audio, save kinds, battery/save images, RTC, `MIYU` v1 snapshots, e-Reader/host devices and logging. C ABI libraries install as shared `miyu` and static `miyu_static`; they use `ReleaseSafe` when the rest of the build is Debug. Handles are single-threaded; failed loads/saves/snapshot loads keep the previous machine/state; last-error text is per-handle. Snapshot size queries (`out=NULL` or a small buffer) return `BUFFER_TOO_SMALL` with the required size. Logging: `miyu_set_log_callback`/`miyu_set_log_level`; ERROR records match `miyu_last_error`, INFO covers successful ROM/BIOS loads and snapshot restores, callbacks run synchronously on the caller thread with borrowed context/message, the default level is INFO, no callback means silence, and invalid levels return appended `MIYU_ERROR_INVALID_LOG_LEVEL` (26). New statuses/functions are appended; existing signatures and `MIYU_ABI_VERSION` remain 1. `tests/c_abi_smoke.c` runs in `zig build test`; `tools/test_c_abi.py` loads the installed library via ctypes in CI.

**libretro adapter.** See [frontend.md](frontend.md) for installation, options, the ABI subset, memory semantics and limits. `zig build test-libretro` covers pad mapping and pixel conversion; `tools/test_libretro.py` runs the headless fake frontend in CI. Mature-host validation is recorded in the status table above.

**Desktop frontend.** [desktop/README.md](../desktop/README.md) documents the GPUI app: run instructions, shortcuts, data locations, architecture, screenshots and its own test commands. Validation is recorded in the status table above.

## Compatibility and known limitations

### Systems

| System | Implemented | Still missing |
| --- | --- | --- |
| GB / GBC / SGB | SM83; MBC1/2/3/5/30, MBC1M, MMM01, MBC6, M161, HuC1, HuC3, TAMA5, MBC7 and selected unlicensed boards; header-CRC overrides; CGB double speed and DMG compatibility; per-dot FIFO; OAM/HDMA bus-class blocking; open-bus latch/decay; PSG noise averaging and shared high-pass; STAT edges; MBC3 RTC; Camera, Printer and Super Game Boy ICD2 (palettes, border, SOUND/SOU_TRN, per-scanline capture, two-voice + wavetable PCM); 48 presets; GBX reader; revision models; GB cheats; MBC1/2/5 RAM-enable | Full SPC700/DSP-level S-APU execution (currently an envelope + wavetable synth); bit-exact PSG amplitude; sub-M-cycle timing; RTC/residual edges |
| GBA | ARM7TDMI/Thumb; WAITCNT; HALTCNT/POSTFLG BIOS-only gating; EXWAITCNT EWRAM waits; DMA, timers, IRQ; HLE and real BIOS; PSG/FIFO/Direct Sound on a SOUNDBIAS DAC grid (8,000–192,000 Hz, 48 kHz default); SRAM/EEPROM/Flash saves with detection; GPIO, RTC, sensors and tilt; modes 0–5, sprites, windows, mosaic, blending, brightness, GREENSWAP; Battle Chip Gate, Game Boy Player, VFame, multicarts, Matrix Memory, AGB Print; e-Reader cards/scanning; 16-byte RTC trailer and host clock; polling-aware idle skip; debug console; SIO dummy completion; GBP key pattern | SOUNDBIAS sweep/transition modulation; HBlank/Misc and SIO timing edges; no GameCube JoyBus TCP; no wireless |

### Host features

| Feature / format | Status and limits |
| --- | --- |
| Lua scripting | Lua 5.4.8 subset with `image` userdata and `emu:screenshot()`; no typed model/JIT runtime, `socket`/`input`/`canvas`/debugger objects, generic file/slot APIs (only `image:savePng`) or image sequences. |
| Debugger / GDB | In-process debugger and TCP GDB server; no interactive CLI debugger or reverse execution; CPU-only watchpoints, heuristic stacks, client-side GDB conditions. |
| Cheats | `.cheats`, libretro `.cht`, EZ Flash CHT; GBA/GB code families (GameShark, CodeBreaker, Action Replay, PARv3, Game Genie, raw `addr:value`) with conditionals, pointers, fills, PARv3 static IO writes, static ROM patches, native PC-hit hooks and sidecar autoload. Runtime-only conditional bodies are skipped. |
| Search, rewind, slots, input movies | Search/rewind/slots are library-only; `--input` provides input movies; search lacks strings/guess/alignment/blocks; rewind included; 10 in-memory `MSL1` slots. |
| Logging / config | `Logger` levels/categories/callbacks; CLI `--log-level`, `--debug`, `--frameskip`, `--version`; `Paths` portable/user directories (`MIYU_HOME`, `MIYU_*_DIR`) and auto-discovered `miyu.ini`; `[miyu]` `log_level`/`frameskip`; INI keys above; no arbitrary key remapping. |
| Link / transport | Local GB/GBC and GBA link, UART/JoyBus hooks, Battle Chip Gate and Game Boy Player; no GameCube JoyBus TCP; bit-level GB serial link with a deterministic clock owner; fixed ports. |
| Integration API | Zig + CLI + C ABI v1 (phase 1 plus BIOS/battery/snapshot/RTC/e-Reader/device/log-callback APIs; shared/static libs) + libretro core adapter (headless-frontend CI validation and RetroArch 1.22.2 Windows validation with GBA content) + GPUI desktop frontend in `desktop/` (Windows-only, x86_64, separate Cargo crate); no Python bindings; no event callbacks/AV stream or memory/register/layer/channel enumeration. |

### Format and interoperability boundaries

| Data | Interoperability |
| --- | --- |
| Save states | Miyu **v1** private `MIYU` format (independent of the C ABI version); no foreign `.ss*`/PNG states or reverse import; v1 rejects other versions; BLAKE3 checks integrity, not authenticity. |
| Battery saves | Raw SRAM/Flash/EEPROM byte-compatible at standard sizes. RTC saves are raw bytes plus the standard trailer (GBA 16 B; GB MBC3 48 B); HuC3/TAMA5 keep 136/40 B (timestamps unverified). Legacy `RTC1`/`MB1` trailers gone. |
| Save exchange | SPS/GSV only; no XPS (`.xps` export writes SPS). |
| Cheat files | `.cheats`, libretro `.cht`, EZ Flash CHT; GB forms auto-detect; GBK names convert; static patches, native PC-hit hooks, sidecar `.cheats`. |
| ROM patches | IPS, UPS (reversible), BPS via `--patch` or sidecar; GBA static patches via `--cheats`; no runtime-only conditional patches. |
| Archives / screenshots / video | No archives, PNG states or `.mvl`; CLI outputs PPM/PNG (final frame), WAV/AVI and optional MP4/WebM via an external H.264/AAC or VP9/Opus encoder. |
| e-Reader | Raw cards (`--card`, eight sizes), PNG card scans (`--card` or `queueEreaderPng`; rectified 992x40 grid, optional host `region`), luminance `queueEreaderScan`/`EReaderScan`, PNG packaging (`EReaderScan.encodePng`/`--card-out`; `--card-scale`/`--card-margin`, optional region rescan), and the `Png` codec; no automatic perspective/rotation correction. |
| GBX | v1.0 footer reader (mapper id, flags, big-endian ROM/RAM sizes, mapper variables); CLI strips and applies overrides; no writer; unknown ids fall back. |

**Policy.** Miyu-native: `MIYU` v1, `MSL1`, `MYM1`. Shared: raw battery saves, 16/48-byte RTC trailers, `.cheats`/`.cht`/EZ Flash CHT, override INI, Lua subset. Everything else listed as unsupported is out of scope. Mid-line raster is not modelled; wireless/RFU has no transport; MP4/WebM need an external H.264/AAC or VP9/Opus encoder (no bundled codec), while WAV/AVI stay dependency-free.

- **GB/GBC/SGB:** PSG amplitude stays on Miyu's normalised bipolar scale (PCM not bit-exact); sub-M-cycle timing and APU edge details remain; full SPC700/DSP S-APU execution is not implemented. Serial shifts SB at each divider-aligned bit edge (512 T normal, 16 T CGB fast, doubled in CGB double speed), applies mid-transfer SB reads/writes, SC restart/abort/external-clock waits, and drives a two-instance local cable from the first internal-clock writer. EI's delayed IME applies before the following instruction; HALT checks live IF/IE after its fetch and, with IME enabled and an interrupt pending, leaves PC on HALT. There is no CLI or networked link transport. Revision models, 48 presets, SGB border/per-scanline capture, GBX parsing, MBC1/2/5 RAM-enable, MBC6 flash, HuC3 IR/buzzer and GB cheats are implemented; numeric MBC1M stays detection-only.
- **GBA:** idle detection is conservative (register-changing loops and IO other than VCOUNT/KEYINPUT are not skipped; `idleLoop` forces one); HBlank/Misc/SIO timing edges and SOUNDBIAS sweep residual remain approximate; tilt source scaling differs for host integrators (defaults match); no GameCube JoyBus TCP or wireless; RTC defaults to UTC from emulated cycles with opt-in host clock/offset. HALTCNT/POSTFLG and EXWAITCNT are implemented.
- **Host/tooling:** C ABI v1 phase 1 + phase 2 (including log callbacks), the libretro adapter and the Windows-only (x86_64) GPUI desktop frontend in `desktop/` are implemented; no Python bindings; no event callbacks/AV stream, memory-block/register/layer/channel enumeration, PNG states, `.mvl` logs or archives; no interactive CLI debugger, reverse execution or DWARF/CFI. The desktop app is not part of `zig build` (only its `cargo fmt --check` runs in CI), has keyboard-only game input (no gamepad), ships ten UI languages (English, Simplified Chinese, Traditional Chinese, Japanese, Spanish, French, German, Italian, Portuguese, Russian); Korean and RTL languages are not supported yet; the app is not validated on macOS/Linux. Rewind/slots are library-only; input movies also use CLI `--input`; `--gdb` is GBA-only; `--cheats` covers GBA and GB/GBC/SGB.
