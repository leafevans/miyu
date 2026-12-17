# Miyu

English · [简体中文](README.zh-CN.md)

A headless Game Boy, Game Boy Color and Game Boy Advance emulator written in Zig 0.17.1, with a Zig library, a CLI and a headless libretro core adapter (no bundled desktop frontend). No ROMs or firmware are bundled.

## Quick start

```sh
zig build test
zig build run -Doptimize=ReleaseFast -- gbc game.gbc 30 frame.ppm
```

Tests need no external ROM. The second command exports frame 30 (the CLI runs one frame and skips BIOS startup by default).

## CLI

`miyu [options] auto|gb|gbc|gbc_auto|sgb|sgb2|gba ROM [frames] [output.ppm|output.png]`

`auto` picks the Game Boy family from the cartridge header or a known boot BIOS; `gb`/`gbc` force those modes, `gbc_auto` picks CGB or DMG compatibility, `sgb`/`sgb2` enable the Super Game Boy ICD2 (256×224), and `gba` selects Game Boy Advance. Revision models `mgb`, `agb`, `scgb`, `dmg0`, `cgb0`, `cgbe` are accepted too. `auto` never selects GBA (use `gba` explicitly without firmware) or SGB through `gbc_auto`.

The CLI has **38 options**:

| Option | Purpose |
| --- | --- |
| `--bios FILE` | Boot local firmware before counting frames. |
| `--patch FILE` | Apply IPS, UPS or BPS in memory (explicit beats sidecar). |
| `--card FILE` | Queue an e-Reader card: raw pre-decoded bytes (GBA only, ≤5457 bytes) or a rectified PNG card image (992x40 dots or an integer upscale). |
| `--card-out FILE` | Render the queued `--card` as a black-on-white PNG (GBA e-Reader only; requires `--card`). |
| `--card-scale N` | e-Reader PNG export dot upscale, 1–16 (default 1; requires `--card-out`). |
| `--card-margin N` | e-Reader PNG export white border in pixels, 0–4096 (default 0; requires `--card-out`). |
| `--mapper TYPE` | Force a GB unlicensed-board mapper kind (`MapperKind`). |
| `--import-save FILE` | Import GBA battery bytes from SPS/GSV (no RTC/CPU state). |
| `--export-save FILE` | Export GBA battery bytes as SPS/GSV; `.xps` names write SPS (no XPS codec). |
| `--input FRAME:KEYS,...` | Scripted keys: comma-separated `frame:hexmask` (`setKeys` order), held until the next event. |
| `--save FILE` | Load battery data; atomically replace it on normal exit. |
| `--state-in FILE` | Resume a trusted MIYU v1 snapshot. |
| `--state-out FILE` | Save a MIYU v1 snapshot on exit. |
| `--save-kind TYPE` | Force GBA save: `none`, `sram`, `sram64`, `flash64`, `flash128`, `eeprom512`, `eeprom8k` or `auto`. |
| `--rtc-time UNIX` | Seed a fresh GBA RTC and use it as save/load host clock (default: wall clock). |
| `--tilt X,Y` | Raw GBA tilt readings (12-bit, centre `0x3a0`). |
| `--gyro RATE` | GBA gyro angular-velocity count. |
| `--solar LEVEL` | GBA solar level: `0` brightest to `255` darkest. |
| `--palette NAME` | DMG tint: `Grayscale`, `DMG Green`, `GB Pocket` or `GB Light` (GB/GBC/SGB). |
| `--wav FILE` | Record the emulated 48 kHz stereo PCM as 16-bit WAV. |
| `--avi FILE` | Record completed frames as uncompressed 24-bit BGR AVI at 60 fps. |
| `--mp4 FILE` | Record H.264/AAC MP4 with audio through an external encoder (`ffmpeg` on PATH or `MIYU_ENCODER`); cannot be combined with `--wav`/`--avi`. |
| `--mp4-preset NAME` | x264 speed preset for `--mp4` (default `veryfast`; `ultrafast`…`placebo`). |
| `--mp4-crf N` | H.264 quality for `--mp4`, 0–51 (default `18`, lower is better). |
| `--mp4-audio-bitrate KBPS` | AAC bitrate for `--mp4`, 8–512 kbps (default `192`). |
| `--webm FILE` | Record VP9/Opus WebM with audio through an external encoder (`ffmpeg` on PATH or `MIYU_ENCODER`); cannot be combined with `--mp4`, `--wav` or `--avi`. |
| `--webm-crf N` | VP9 quality for `--webm`, 0–63 (default `32`, lower is better). |
| `--webm-cpu-used N` | VP9 speed for `--webm`, 0–5 (default `2`, higher is faster). |
| `--webm-audio-bitrate KBPS` | Opus bitrate for `--webm`, 8–512 kbps (default `128`). |
| `--script FILE` | Run a Lua 5.4 script; `on_frame` runs after every completed frame. |
| `--cheats FILE` | Load `.cheats`, libretro `.cht` or EZ Flash CHT; merge enabled sets for GBA and GB/GBC/SGB (ROM patches before init). |
| `--symbols FILE` | Attach a text or ELF symbol map to the GDB debugger (beats sidecar). |
| `--gdb PORT` | GDB RSP on `127.0.0.1:PORT`, waiting for one client before running (GBA only). |
| `--config FILE` | Override INI: GBA `[override.XXXX]` (`savetype`, `hardware`, `idleLoop`), GB `[gb.override.CRC32]` (`model`, `pal[0..11]`, `mbc`) and `[miyu]` global `log_level`/`frameskip`; when absent, `miyu.ini` is auto-loaded from the config directory if present; explicit flags win. |
| `--log-level LEVEL` | stderr log severity: `error`, `warn`, `info` (default), `debug` or `trace`; `err`/`warning` aliases accepted. |
| `--debug` | Shorthand for `--log-level debug`; cannot be combined with `--log-level`. |
| `--frameskip N` | Advance N emulated warmup frames before input, capture and script frame callbacks start (default 0; skipped frames are not recorded, scripted or counted). |
| `--version` | Print `miyu <version>` to stdout and exit; standalone, no ROM required. |

GBA-only: `--card`, `--card-out`, `--card-scale`, `--card-margin`, `--import-save`, `--export-save`, `--save-kind`, `--rtc-time`, `--tilt`, `--gyro`, `--solar`, `--gdb`. `--cheats` accepts GBA and GB/GBC/SGB; `--config` applies to both; `--palette` is rejected on GBA. `--state-in`, `--save` and `--import-save` are mutually exclusive save sources; no output path may reuse an input or another output. `--mp4` and `--webm` each carry audio and are mutually exclusive with each other and with `--wav`/`--avi`; the `--mp4-*`/`--webm-*` tuning flags require their container flag. WAV/AVI remain the zero-dependency paths. Snapshots need the same ROM, firmware and model.

Sidecars load when the matching flag is absent: same-stem `.ips`/`.ups`/`.bps`, `.sav`/`.srm`, `.cheats`, `.state`, `.sym`/`.elf` (explicit flags win; first existing per category; missing ignored). There is one RTC save layout; the legacy `--save-format` switch is gone.

## C ABI

`zig build` also installs a versioned C ABI (v1; phase 1 plus additive phase-2 APIs) for non-Zig hosts: `zig-out/include/miyu.h`, shared library `miyu` (`zig-out/bin/miyu.dll` on Windows; `libmiyu.so`/`libmiyu.dylib` under `zig-out/lib` elsewhere) and static library `miyu_static` (`zig-out/lib/miyu_static.lib` or `libmiyu_static.a`). `miyu_create`/`miyu_destroy` own an opaque handle; `miyu_load_rom` copies the ROM and accepts a model plus an optional GB `miyu_mapper`; `miyu_reset`, `miyu_run_frame`, `miyu_frame_width`/`height`, borrowed `miyu_frame_bgr555`, `miyu_frame_rgb24`, `miyu_set_keys`/`miyu_get_keys`, `miyu_audio_sample_rate`/`miyu_set_audio_sample_rate`/`miyu_drain_audio` (interleaved stereo `int16_t`), `miyu_last_error`, `miyu_status_string` and `miyu_abi_version`/`miyu_version_string` complete phase 1. Additive phase-2 persistence/clock APIs: `miyu_boot_rom` (copies a model BIOS and boots from it), `miyu_set_save_kind` (GBA, before the first step), `miyu_battery_size`/`miyu_save_size`, `miyu_read_battery`/`miyu_write_battery`, `miyu_write_save`/`miyu_load_save` (standard RTC trailers), `miyu_save_state`/`miyu_load_state` (`MIYU` snapshot format v1, independent of the ABI version; pass `out=NULL` or a small buffer to query the required size and receive `BUFFER_TOO_SMALL`), and RTC `miyu_set_rtc_time`/`miyu_set_rtc_utc_offset_minutes`/`miyu_set_rtc_host_clock` (host callback covers GBA and MBC3 RTC). Host/e-Reader APIs: `miyu_queue_ereader_card`, `miyu_queue_ereader_png` (optional `miyu_ereader_scan_options` for a rectified region/threshold/ink), `miyu_set_tilt`, `miyu_set_gyro`, `miyu_set_solar`, `miyu_rumble`, `miyu_set_sgb_border` and `miyu_set_dmg_palette`. Logging: `miyu_set_log_callback` and `miyu_set_log_level` (`miyu_log_level`/`miyu_log_category` mirror the Zig Logger; ERROR failures match `miyu_last_error`, INFO records cover ROM/BIOS loads and snapshot restores; silent without a callback; callbacks run synchronously on the caller thread). See `include/miyu.h` for ownership, single-thread-per-handle, exact-buffer-size and error contracts. M2 C ABI is complete. `zig build` also installs a headless libretro core adapter (`miyu_libretro`; see [Frontend adapter](docs/frontend.md)); no desktop frontend or Python binding yet.

```c
#include "miyu.h"
miyu_core *core = miyu_create();
if (core && miyu_load_rom(core, rom, rom_len, MIYU_MODEL_GB, MIYU_MAPPER_AUTO) == MIYU_OK) {
    miyu_run_frame(core);
    /* read miyu_frame_width/height, frame RGB24, keys, audio ... */
}
miyu_destroy(core);
```

## Frontend adapter

`zig build` installs a headless libretro core over the C ABI: `zig-out/bin/miyu_libretro.dll` on Windows, `zig-out/lib/libmiyu_libretro.so` on Linux and `zig-out/lib/libmiyu_libretro.dylib` on macOS. It covers lifecycle and ROM loading, XRGB8888/RGB565 video at 59.7275 fps, 48 kHz stereo audio, port-0 joypad input with rumble, battery/RTC memory and `MIYU` v1 serialize snapshots. Options select model (including SGB geometry), GBA save kind, RTC host clock/UTC offset, pixel format and SGB border. Copy `zig-out/share/retroarch/info/miyu_libretro.info` into the RetroArch `info/` directory (and the core into `cores/`) so its file browser filter recognises `.gb/.gbc/.gba`; otherwise disable File Browser → Filter Unknown Extensions. See [Frontend adapter](docs/frontend.md) for installation, keyboard bindings, the ABI subset, option table, input mapping, memory semantics and limitations. `zig build test-libretro` tests pad mapping and pixel conversion; `tools/test_libretro.py` is the headless CI frontend. Validated in RetroArch 1.22.2 on Windows with GBA content (title/menu/naming screens, input and RTC save); GB/GBC content and other mature hosts remain covered only by the headless frontend.

## Embedding

`miyu-core` exposes emulation and snapshots; `miyu` adds sessions, cheats, debugging and link play. Both are Zig modules, plus the C ABI above; [verification](docs/verification.md) covers formats and detailed limits.

- **Core.** `Core.init(model, rom)` borrows the ROM; `step()` advances one instruction/wait step, `runFrame()` to the next frame boundary. `Frame.pixels` borrows BGR555 (`rgb24(out)` expands it); frames are 160×144 (GB/GBC), 240×160 (GBA) or 256×224 (SGB, window at 48, 40). `setKeys(mask)` is active-high A/B/Select/Start/Right/Left/Up/Down/R/L. `Core.reset(allocator, now)` keeps ROM, battery/RTC, accessories and host-provided GB device state.
- **Audio and recording.** `drainAudio(out)` returns stereo `i16` at the configured rate (48 kHz default; `setAudioSampleRate` accepts 8,000–192,000 Hz). GBA PSG/FIFO mixing uses a SOUNDBIAS-dependent DAC grid (32.768–262.144 kHz) resampled to the host rate. `WavRecorder`/`AviRecorder` write WAV and uncompressed 24-bit BGR 60 fps AVI; `MovieRecorder` streams RGB24/PCM to temp raw files and delegates encoding to an external encoder (`ffmpeg` or `MIYU_ENCODER`) without linking a codec into the core: `--mp4` uses H.264/AAC (defaults `veryfast`/CRF `18`/192 kbps), `--webm` uses VP9/Opus (defaults CRF `32`/`cpu-used 2`/128 kbps). CLI `--wav`/`--avi`/`--mp4`/`--webm` drive them; `--mp4` and `--webm` cannot be combined with each other or with `--wav`/`--avi`.
- **Images and screenshots.** Root `Png` decodes non-interlaced 8-bit grayscale/RGB/palette/grayscale+alpha/RGBA PNGs to RGBA8 (16 Mi pixel cap) and encodes RGB/RGBA with zlib IDAT. CLI positional output ending `.png` writes a lossless RGB screenshot; `.ppm` stays P6. Lua `image.new`/`fromRgba`/`fromRgb24`/`fromPng` returns host-owned RGBA images with `width`/`height`, `getPixel`/`setPixel`/`fill`, `copy`/`crop`, `toRgba`/`toRgb24`/`toPng`/`savePng`; `emu:screenshot()` snapshots the current frame. `EReaderScan.encodePng(strip, {scale, margin})` renders black-on-white e-Reader card PNGs (scale 1–16, margin 0–4096); CLI `--card-out` writes one for `--card` with `--card-scale`/`--card-margin`. Only final-frame RGB/RGBA PNG is supported (no PNG states or image sequences).
- **Sensors, RTC and saves.** `setTilt(x, y)`/`setTiltNormalized(x, y)` drive GBA 12-bit tilt or GB/MBC7 16-bit readings; `setGyro(rate)`/`setSolar(level)` are GBA-only; `rumble()` reports the motor. `setRtcTime(unix)` and `setRtcUtcOffsetMinutes` control the GBA RTC; `setRtcHostClock` optionally samples a host wall clock for GBA or MBC3 RTC carts (host-local; MBC3 folds elapsed host seconds on latch, register write and save, respecting halt; null resumes deterministic ticking). MBC3 reads expose the latched visible register file while the live counter keeps running; register writes update both. `Core.init` leaves 2000-01-01 while the CLI seeds the GBA RTC from the wall clock. `saveSize()`/`writeSave(out, now)`/`loadSave(data, now)` use raw battery bytes plus the standard 16-byte GBA or 48-byte GB MBC3 trailer; `batterySize()`/`readBattery()`/`writeBattery()` cover raw battery bytes; `setSaveKind` selects a chip.
- **Peripherals and colour.** `attachBattleChipGate`/`detachBattleChipGate` and `attachGameBoyPlayer`/`detachGameBoyPlayer` cover GBA serial devices (`setGbpDetection`/hardware `0x40` enable logo detection; `0x20` forces attach). e-Reader uses `queueEreaderCard`/`queueEreaderScan`/`queueEreaderPng`; `Png` decodes non-interlaced 8-bit grayscale/RGB/palette/GA/RGBA PNGs to RGBA8 and encodes RGB/RGBA with zlib-compressed IDAT (root export). GB camera, MBC7 tilt and printer use `setCameraImage`, `setTilt`, `setPrinterEnabled`/`printerPages`/`printerPixel`. `setDmgPalette`/`setDmgColors`, 48 presets (`GbColorPresets`) and `Core.setSgbBorder(bool)` control presentation.
- **Cheats and hooks.** `CheatFiles` parses `.cheats`, libretro `.cht` and EZ Flash CHT into a named `Library` (`.text`/`.libretro`/`.ezflash`); `Cheats` is the engine. `--cheats` merges enabled sets for GBA and GB/GBC/SGB, applies static ROM patches (GBA; GB Game Genie-style) to a ROM copy before `Core.init`, and skips runtime-dependent conditional bodies. Native PC-hit codes (CodeBreaker type 1, GameShark `0xF`, PARv3 `0xC4`) and `!hook START[-END]`/`.cht` `cheatN_hook` feed the host step hook (`Core.StepHook`/`setStepHook`; up to eight merged ranges) and apply only at a matching PC. EZ Flash CHT names convert GBK/CP936 to UTF-8. Runtime-only conditional ROM patches remain a follow-up.
- **Config and portable directories.** `Paths.resolve(allocator, env)` resolves `config_dir`/`data_dir`/`cache_dir` from `MIYU_CONFIG_DIR`/`MIYU_DATA_DIR`/`MIYU_CACHE_DIR`, then `MIYU_HOME/{config,data,cache}`, then platform defaults (`APPDATA`/`LOCALAPPDATA`, macOS Application Support/Caches, XDG/HOME) or `./.miyu/*`. CLI auto-loads `<config_dir>/miyu.ini` when `--config` is absent (a missing default is ignored); `Config` also accepts `[miyu]` (or top-level) `log_level` and `frameskip`, while explicit CLI flags win.
- **Logging.** Root `Logger` provides severity levels (`error`..`trace`), categories, per-category masks and an optional callback; the default sink writes `level: category: message` to stderr. CLI `--log-level LEVEL`, `--debug` (shorthand for `debug`; conflicts with explicit `--log-level`), `--frameskip N` (advance N warmup frames before input, capture and script frame callbacks; skipped frames are not recorded or counted) and standalone `--version` (stdout `miyu <version>`).
- **Config, debugger, search, Lua.** `Config.parse`/`applyGba`/`applyGb` backs `--config` (GB revision models accepted, only `hgb` unsupported; GBA `hardware` accepts RTC/RUMBLE/LIGHT_SENSOR/GYRO/TILT/EREADER plus `0x20`/`0x40`; numeric `MBC1M` detection-only). `Debugger`: 32 breakpoints, 16 CPU watchpoints, conditions, access log, `next`/`finish`, heuristic stacks, ARM/Thumb/SM83 disassembly, ELF32/ELF64/`.sym` symbols; `Gdb.Server` (`--gdb`) adds loopback RSP with target XML, binary `X`, `Z0`–`Z4`, `watch`/`rwatch`/`awatch`, `vCont`, memory map, no-ack and Ctrl-C. `Search` handles byte/halfword/word values and change/increase/decrease refinement (library-only; GB scans the bus). `Script` hosts Lua 5.4.8 (`-Dlua=false` stub): `emu` memory/state/save APIs, `emu:screenshot()` and the `image` API (`image.new`/`fromRgba`/`fromRgb24`/`fromPng`; `width`/`height`, `getPixel`/`setPixel`/`fill`, `copy`/`crop`, `toRgba`/`toRgb24`/`toPng`/`savePng`), and flags (`saveStateBuffer` defaults `ALL`; `loadStateBuffer` defaults `29`, preserving battery/save kind/RTC), callbacks (`start` → `keysRead` → `rumble` → `savedataUpdated` → `frame`/`on_frame`; `reset`), `storage` buckets and sibling `require`.

## Compatibility

| System | Implemented | Still missing |
| --- | --- | --- |
| GB / GBC / SGB | SM83; MBC1/2/3/5/30, MBC1M, MMM01, MBC6, M161, HuC1, HuC3, TAMA5, MBC7, selected unlicensed boards; header-CRC overrides; CGB double speed and DMG compatibility; per-dot FIFO; OAM/HDMA bus-class blocking; open-bus latch/decay; PSG noise averaging and shared high-pass; STAT edges; MBC3 RTC; Camera, Printer and Super Game Boy ICD2 (palettes, border, SOUND/SOU_TRN, per-scanline capture, two-voice + wavetable PCM); 48 presets; GBX reader; revision models; GB cheats; MBC1/2/5 RAM-enable | Full SPC700/DSP-level S-APU execution (currently an envelope + wavetable synth); bit-exact PSG amplitude; sub-M-cycle timing; RTC/residual edges |
| GBA | ARM7TDMI/Thumb; WAITCNT; HALTCNT/POSTFLG BIOS-only gating; EXWAITCNT EWRAM waits; DMA, timers, IRQ; HLE and real BIOS; PSG/FIFO/Direct Sound on a SOUNDBIAS DAC grid (8,000–192,000 Hz, 48 kHz default); SRAM/EEPROM/Flash saves with detection; GPIO, RTC, sensors and tilt; modes 0–5, sprites, windows, mosaic, blending, brightness, GREENSWAP; Battle Chip Gate, Game Boy Player, VFame, multicarts, Matrix Memory, AGB Print; e-Reader cards/scanning; 16-byte RTC trailer and host clock; polling-aware idle skip; debug console; SIO dummy completion; GBP key pattern | SOUNDBIAS sweep/transition modulation; HBlank/Misc and SIO timing edges; no GameCube JoyBus TCP; no wireless |

| Host feature / format | Status and limits |
| --- | --- |
| Lua scripting | P0 Lua 5.4.8 subset with `image` userdata and `emu:screenshot()`; no typed model/JIT runtime, `socket`/`input`/`canvas`/debugger objects, generic file/slot APIs (only `image:savePng`) or image sequences. |
| Debugger / GDB | In-process debugger and TCP GDB server; no interactive CLI debugger or reverse execution; CPU-only watchpoints, heuristic stacks, client-side GDB conditions. |
| Cheats | `.cheats`, libretro `.cht`, EZ Flash CHT; GBA/GB code families (GameShark, CodeBreaker, Action Replay, PARv3, Game Genie, raw `addr:value`) with conditionals, pointers, fills, PARv3 static IO writes, static ROM patches, native PC-hit hooks and sidecar autoload. Runtime-only conditional bodies are skipped. |
| Search, rewind, slots, input movies | Search/rewind/slots are library-only; `--input` movies; search lacks strings/guess/alignment/blocks; rewind included; 10 in-memory `MSL1` slots. |
| Logging / config | `Logger` levels/categories/callbacks; CLI `--log-level`, `--debug`, `--frameskip`, `--version`; `Paths` portable/user directories (`MIYU_HOME`, `MIYU_*_DIR`) and auto-discovered `miyu.ini`; `[miyu]` `log_level`/`frameskip`; INI keys above; no arbitrary key remapping. |
| Link / transport | Local GB/GBC and GBA link, UART/JoyBus hooks, Battle Chip Gate and Game Boy Player; no GameCube JoyBus TCP; bit-level GB serial link with a deterministic clock owner; fixed ports. |
| Integration API | Zig + CLI + C ABI v1 complete (phase 1 plus BIOS/battery/snapshot/RTC/e-Reader/device/log-callback APIs; shared/static libs) + libretro core adapter (headless-frontend CI validation and RetroArch 1.22.2 Windows validation with GBA content); no desktop frontend or Python bindings; no event callbacks/AV stream or memory/register/layer/channel enumeration. |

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

**Policy:** Miyu-native: `MIYU` v1, `MSL1`, `MYM1`. Shared: raw battery saves, 16/48-byte RTC trailers, `.cheats`/`.cht`/EZ Flash CHT, override INI, Lua subset. Everything else listed as unsupported above is out of scope. Mid-line raster is not modelled; wireless/RFU has no transport.

[Architecture](docs/architecture.md) · [Verification and formats](docs/verification.md) · [Roadmap](docs/roadmap.md) · [Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md) · [Notices](THIRD_PARTY_NOTICES.md) · [MPL-2.0](LICENSE)
