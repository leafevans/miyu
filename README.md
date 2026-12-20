# Miyu

English · [简体中文](README.zh-CN.md)

A Game Boy, Game Boy Color and Game Boy Advance emulator written in Zig 0.17.1. Its emulation core is headless, and it ships as a Zig library, a CLI, a versioned C ABI, a headless libretro core and a native GPUI desktop app; no ROMs or firmware are bundled.

## Quick start

Requires Zig 0.17.1.

```sh
zig build
zig build test
zig build run -Doptimize=ReleaseFast -- gbc game.gbc 30 frame.ppm
```

`zig build` installs the CLI and the integrations below under `zig-out/`. Tests need no external ROM. The last command exports frame 30 (the CLI runs one frame and skips BIOS startup by default).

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
| `--state-in FILE` | Resume a trusted MIYU snapshot (v3, or legacy v1/v2). |
| `--state-out FILE` | Save a MIYU v3 snapshot on exit. |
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
| `--frameskip N` | Advance N emulated warmup frames before input, capture and script frame callbacks start (default 0; skipped frames are not captured or delivered to script callbacks, but `emu:frameCounter()` advances through them). |
| `--version` | Print `miyu <version>` to stdout and exit; standalone, no ROM required. |

GBA-only: `--card`, `--card-out`, `--card-scale`, `--card-margin`, `--import-save`, `--export-save`, `--save-kind`, `--rtc-time`, `--tilt`, `--gyro`, `--solar`, `--gdb`. `--cheats` accepts GBA and GB/GBC/SGB; `--config` applies to both; `--palette` is rejected on GBA. `--state-in`, `--save` and `--import-save` are mutually exclusive save sources; no output path may reuse an input or another output. `--mp4` and `--webm` each carry audio and are mutually exclusive with each other and with `--wav`/`--avi`; the `--mp4-*`/`--webm-*` tuning flags require their container flag. WAV/AVI remain the zero-dependency paths. Snapshots need the same ROM, firmware and model.

Sidecars load when the matching flag is absent: same-stem `.ips`/`.ups`/`.bps`, `.sav`/`.srm`, `.cheats`, `.state`, `.sym`/`.elf` (explicit flags win; first existing per category; missing ignored). There is one RTC save layout; the legacy `--save-format` switch is gone.

## Desktop app

`desktop/` is a native GPUI 0.3 frontend for Windows rebuilt as **Pocket Library**: a warm-paper daylight and warm-ink night interface with an 84 px ink spine, burnt-vermilion accent and Instrument Serif game titles. The home screen is a game poster plus a quiet shelf; the player is an always-dark theater with the frame as the hero and, by default, **fills the whole client area edge to edge** with a floating auto-hiding title bar and control dock (`Fit`/`Cover`/`Stretch`, pixel-perfect integer scaling), a slide-over drawer for live stats, three save slots and the control map. It also offers a cover-shelf ROM library, pause/reset/click-to-toggle fast-forward 2×–10×, audio that follows 1× and fast-forward rates (0.25×–12× windowed-sinc resampling), PNG screenshots, an in-app file-browser sheet and remappable keys. Build the Zig core first, then run `cargo run --release` from `desktop/`. UI copy ships in ten languages (English, 简体中文, 繁體中文, 日本語, Español, Français, Deutsch, Italiano, Português, Русский), follows the Windows display language by default and can be switched in Settings. HarmonyOS Sans SC, Maple Mono NF CN and Instrument Serif are bundled in the executable; icons come from Lucide plus Miyu's own star mark. Setup, shortcuts, data locations, architecture and screenshots are in [desktop/README.md](desktop/README.md).

## Integrations

### C ABI

`zig build` installs the versioned C ABI v1 (phase 1 plus additive phase-2 APIs): `zig-out/include/miyu.h`, shared `miyu` (`miyu.dll` under `zig-out/bin/` on Windows; `libmiyu.so` or `libmiyu.dylib` under `zig-out/lib/` elsewhere) and static `miyu_static` (`miyu_static.lib` or `libmiyu_static.a` under `zig-out/lib/`). The opaque `miyu_core` handle covers lifecycle, ROM/BIOS loading, frames, keys, PCM audio, save kinds, battery/save images, RTC, `MIYU` snapshots (v3; v1/v2 remain readable), e-Reader and host device input, and logging callbacks. Handles are single-threaded; failed loads, saves and snapshot loads keep the previous machine/state. Ownership, buffer-size and error contracts are in [include/miyu.h](include/miyu.h).

```c
#include "miyu.h"
miyu_core *core = miyu_create();
if (core && miyu_load_rom(core, rom, rom_len, MIYU_MODEL_GB, MIYU_MAPPER_AUTO) == MIYU_OK) {
    miyu_run_frame(core);
    /* read frame dimensions, RGB24 pixels, keys, audio, ... */
}
miyu_destroy(core);
```

`tests/c_abi_smoke.c` and `tools/test_c_abi.py` exercise the C side; the [desktop app](desktop/README.md) is built on this ABI. There is no Python binding.

### libretro core

`zig build` installs the headless libretro core (`miyu_libretro.dll` on Windows; `libmiyu_libretro.so`/`libmiyu_libretro.dylib` elsewhere) and `zig-out/share/retroarch/info/miyu_libretro.info`. It covers lifecycle and ROM loading, XRGB8888/RGB565 video, 48 kHz stereo audio, port-0 joypad with rumble, battery/RTC memory, `MIYU` snapshots (v3; v1/v2 remain readable), geometry and legacy core options. See [Frontend adapter](docs/frontend.md) for RetroArch setup, the ABI subset, option table, memory semantics and limits. The core has been validated in RetroArch 1.22.2 on Windows with GBA content; GB/GBC content and other hosts are covered by the headless frontend.

### Zig library

`miyu-core` provides emulation and snapshots; `miyu` adds sessions, cheats, debugging, link play and Lua. Both are Zig modules; `src/root.zig` is the public re-export surface, and [docs/architecture.md](docs/architecture.md) maps the modules and records the main API contracts. Main capabilities:

- **Core:** GB/GBC/SGB and GBA execution, frame stepping, audio draining, save/RTC access, snapshots, e-Reader, camera/printer and serial accessories.
- **Audio and video:** 48 kHz stereo output, the `Png` codec, `WavRecorder`/`AviRecorder` and the external-encoder `MovieRecorder`.
- **Tooling:** `CheatFiles`/`Cheats` with execution hooks, `Debugger` plus loopback GDB server, `Search`, session slots/rewind/input movies, local link, `Config`/`Paths`/`Logger`, and the Lua 5.4 `Script` host.

## Compatibility

Miyu models the hardware it needs for playable, deterministic emulation, not every analog detail. In short:

- **GB / GBC / SGB:** SM83, the common mappers and save chips, SGB border/palettes/audio, camera and printer, RTC, DMG colour presets and revision models. Missing: full SPC700/DSP-level S-APU, bit-exact PSG amplitude, sub-M-cycle timing and some APU/RTC edges.
- **GBA:** ARM7TDMI/Thumb, HLE and real BIOS, modes 0–5, DMA/timers/IRQ, saves, RTC, sensors and tilt, GPIO/accessories, e-Reader. Missing: SOUNDBIAS sweep/transition detail, some HBlank/Misc/SIO timing edges, GameCube JoyBus TCP and wireless.
- **Host/tooling:** Zig API, CLI, C ABI v1, libretro core and the GPUI desktop app (Windows-only, x86_64); Lua 5.4 subset; debugger/GDB; cheats and hooks; PNG/WAV/AVI and optional MP4/WebM through an external encoder. Not present: Python bindings, interactive CLI debugger, reverse execution, event/AV-stream callbacks or memory/register/layer enumeration.

The full capability table, format contracts, test commands and known limitations are in [Verification and formats](docs/verification.md).

[Architecture](docs/architecture.md) · [Verification and formats](docs/verification.md) · [Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md) · [Notices](THIRD_PARTY_NOTICES.md) · [MPL-2.0](LICENSE)
