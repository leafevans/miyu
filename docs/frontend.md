# Frontend adapter (libretro)

[Miyu](../README.md) · [Architecture](architecture.md) · [Verification and formats](verification.md)

`zig build` installs a headless libretro core built over the C ABI:

- Windows: `zig-out/bin/miyu_libretro.dll`
- Linux: `zig-out/lib/libmiyu_libretro.so`
- macOS: `zig-out/lib/libmiyu_libretro.dylib`

`zig build` also installs `zig-out/share/retroarch/info/miyu_libretro.info` (supported extensions `gb|gbc|gba`). Point a libretro frontend's core loader at the core file. It supports one game instance at a time and does not bundle a frontend. The core uses HLE startup (no BIOS file lookup); gameplay, saves and RTC work through the callbacks below.

## Installing in RetroArch

1. Copy the core (or load it by file) from `zig-out/bin/miyu_libretro.dll` (Windows) or `zig-out/lib/libmiyu_libretro.so` / `libmiyu_libretro.dylib` into the RetroArch `cores/` directory and restart.
2. Copy `zig-out/share/retroarch/info/miyu_libretro.info` into the RetroArch `info/` directory (next to `cores/`), then restart RetroArch so it rescans core info.
3. Load the Miyu core and then content. On Windows the RetroArch 1.22 default keyboard bindings are arrows for the D-pad, `X` = A, `Z` = B, `Q` = L, `W` = R, `Enter` = Start, right `Shift` = Select; `F1` opens the menu, `F2` saves a state, `F4` loads a state, `P` pauses and `H` resets.

RetroArch enables **Filter Unknown Extensions** by default (`menu_navigation_browser_filter_supported_extensions_enable = true`). Without the matching `.info` metadata, its Load Content browser can hide `.gb`/`.gbc`/`.gba` files so only directories are shown even though the core itself loads and runs. Installing `miyu_libretro.info` as above fixes the filter; alternatively disable **Settings → User Interface → File Browser → Filter Unknown Extensions** or drag ROMs onto the RetroArch window.

Note: RetroArch stores our RTC memory buffer as a `.rtc` file (the full MIYU save image for RTC carts); the raw battery is exposed as SAVE_RAM and may be written as `.srm` when the frontend saves SRAM.

## Exported ABI

`retro_api_version` (returns 1), `retro_init`, `retro_deinit`, `retro_get_system_info`, `retro_get_system_av_info`, `retro_set_environment`, `retro_set_video_refresh`, `retro_set_audio_sample`, `retro_set_audio_sample_batch`, `retro_set_input_poll`, `retro_set_input_state`, `retro_set_controller_port_device`, `retro_reset`, `retro_run`, `retro_serialize_size`, `retro_serialize`, `retro_unserialize`, `retro_cheat_reset`, `retro_cheat_set`, `retro_load_game`, `retro_load_game_special`, `retro_unload_game`, `retro_get_region`, `retro_get_memory_data`, `retro_get_memory_size`.

`retro_get_system_info` reports `Miyu`, the package version, `gb|gbc|gba`, `need_fullpath = false` and `block_extract = false`. `retro_load_game` copies `game.data` synchronously. With `miyu_model=auto`, a `.gba` suffix on the optional `game.path` or the GBA header Nintendo logo selects GBA regardless of whether a path is supplied; without those hints, auto follows the GB header rules (GB/GBC/SGB).

## Core options

Options are published with legacy `RETRO_ENVIRONMENT_SET_VARIABLES` during `retro_init` and read with `RETRO_ENVIRONMENT_GET_VARIABLE` during `retro_load_game`. The core does not poll `GET_VARIABLE_UPDATE`; change an option and reload the game for it to take effect. The frontend owns persistence of option values.

| Key | Default | Values / effect |
| --- | --- | --- |
| `miyu_model` | `auto` | `auto`, `gb`, `gbc`, `sgb`, `sgb2`, `gba`; explicit model forces hardware, invalid values fail the load |
| `miyu_save_kind` | `auto` | `auto`, `none`, `sram`, `sram64`, `flash64`, `flash128`, `eeprom512`, `eeprom8k`; GBA only, before the first frame (non-auto values are ignored on GB) |
| `miyu_rtc_mode` | `emulated` | `emulated` (tick from the machine/RTC state) or `host` (host wall clock callback for GBA SIIRTC and MBC3 RTC) |
| `miyu_rtc_utc_offset` | `0` | integer minutes east of UTC, `-720..840`; out-of-range or non-numeric values are ignored; applied when the cart has an RTC, otherwise ignored |
| `miyu_pixel_format` | `xrgb8888` | `xrgb8888` or `rgb565`; if the frontend rejects RGB565 the core falls back to XRGB8888 and reports it via `SET_MESSAGE` |
| `miyu_sgb_border` | `enabled` | `enabled` or `disabled`; SGB-family models only, selects 256x224 border output vs 160x144 |

## Video

- Fixed timing: `59.72750056960583` fps, 48,000 Hz stereo. `retro_get_system_av_info` reports the current base geometry, max `256x224`, base width/height aspect ratio and those timing values.
- Geometries: GB/GBC `160x144`, SGB `256x224` (border enabled; disabled `160x144`), GBA `240x160`. `SET_GEOMETRY` is called if the frame size changes while running; geometry changes on load are visible through `retro_get_system_av_info`.
- Every `retro_run` delivers one frame through `retro_video_refresh`. XRGB8888 uses `0xFFRRGGBB` (alpha 0xFF, RGB expanded from BGR555 5-bit channels); RGB565 uses `(r5 << 11) | (g6 << 5) | b5` with `g6 = (g5 << 1) | (g5 >> 4)`.
- Pitch is `width * 4` for XRGB8888 and `width * 2` for RGB565. Every emitted frame has a valid buffer; the core never passes NULL for a duplicate frame.

## Audio and input

- Audio is interleaved stereo `int16_t` at 48,000 Hz. The core prefers `retro_audio_sample_batch` when registered, otherwise calls `retro_audio_sample` per stereo frame; all queued audio is drained after each frame. With neither callback, audio is still drained internally.
- Port 0 joypad only. Mapping (libretro id -> Miyu active-high bit): A(8)->A0, B(0)->B1, Select(2)->Select2, Start(3)->Start3, Right(7)->Right4, Left(6)->Left5, Up(4)->Up6, Down(5)->Down7, R(11)->R8, L(10)->L9. Input descriptors are published; `input_poll` is called once per `retro_run`, and `input_state` is called once per mapped button (10 queries per run).
- Rumble uses `RETRO_ENVIRONMENT_GET_RUMBLE_INTERFACE` when offered, driving the strong channel from the core's motor state.
- Analog sticks, tilt/gyro/solar sensors, camera, e-Reader injection and keyboard input are not mapped by the libretro adapter (the C ABI exposes them to custom hosts).

## Memory

- `RETRO_MEMORY_SAVE_RAM` (id 0): raw battery bytes, `miyu_battery_size` long; zero/NULL for ROMs without battery-backed RAM. Buffers are sized for the largest save image (MBC6 1 MiB flash + 32 KiB RAM = 0x108000 bytes, plus RTC trailer headroom). It is the standard `.srm` payload. Carts whose raw battery is contiguous (all GBA save kinds and GB carts except MBC6) expose the core's live battery memory (`miyu_battery_ptr`), so frontend writes take effect immediately and SAVE_RAM needs no per-frame copy or write-back. GB MBC6 carts keep the shadow copy path (`miyu_read_battery`/`miyu_write_battery`) because SRAM and the 1 MiB flash buffer are separate; writes made there are applied to the core before `retro_run`, `retro_reset` and `retro_serialize`. The buffer is current after each frame and after reset/unserialize. Unloading or replacing a game destroys the core, so a frontend must persist its memory views before `retro_unload_game` / the next `retro_load_game`; pending edits are not flushed by unload.
- `RETRO_MEMORY_RTC` (id 1): only for carts whose save image includes an RTC trailer (`miyu_save_size > miyu_battery_size`, GBA 16-byte or GB MBC3 48-byte trailers). The buffer is the **full MIYU save image** (raw battery followed by the trailer), not just the trailer. The core writes it with the current host time after each frame. If the frontend modifies it, the full image is validated and loaded before the next run (`miyu_load_save`); the battery shadow is only re-read on the non-direct MBC6 path, while the live SAVE_RAM pointer already reflects the core. Otherwise SAVE_RAM changes are committed with `miyu_write_battery` only on the non-direct path (live writes are already in core memory). When both buffers changed, the RTC image wins for the battery bytes.
- `RETRO_MEMORY_SYSTEM_RAM` and `RETRO_MEMORY_VIDEO_RAM` are not exposed (NULL/0).

## Serialization

`retro_serialize_size`, `retro_serialize` and `retro_unserialize` wrap `miyu_save_state`/`miyu_load_state` and therefore use **MIYU snapshot format v3** (v1/v2 snapshots remain loadable; saving always writes v3), independent of the C ABI version. v3 includes the GB MBC6 external flash payload when attached, so `retro_serialize_size` grows by 1 MiB for those carts. Snapshots are a private Miyu format (not compatible with other cores or old pre-reset snapshots); a failed `retro_unserialize` leaves the previous state intact. `retro_serialize` returns false when the caller buffer is smaller than the current snapshot. Use `retro_serialize_size` immediately before `retro_serialize` as usual.

## Environment support

Environment commands used by the core: `SET_MESSAGE`, `SET_PIXEL_FORMAT`, `SET_INPUT_DESCRIPTORS`, `GET_VARIABLE`, `SET_VARIABLES`, `GET_RUMBLE_INTERFACE` and `SET_GEOMETRY`. No other commands are sent. There is no hardware renderer, disk control, keyboard callback, file I/O or system-directory lookup; errors and option warnings are delivered with `SET_MESSAGE`.

## Limitations and validation

- Legacy v1 core options only (no v2 option metadata); one game instance; the frontend must serialize on its own thread; no cheats (stubs), no BIOS file lookup, no rewind (use frontend snapshots) and no analog/sensor input.
- `zig build test-libretro` unit-tests pad mapping and both pixel conversions; `tools/test_libretro.py` (CI) is a headless fake frontend that exercises lifecycle, options, GB/GBA loading, XRGB8888/RGB565 output, input polling, audio batch/sample paths, SAVE_RAM/RTC memory, serialization, geometry and failure messages against the installed core.
- The headless test runs on a 16 MiB thread because Debug library builds have much larger stack frames than release cores; ReleaseFast cores run on ordinary frontend threads. Mature-host validation: RetroArch 1.22.2 on Windows with GBA content (the `.info` metadata exposes `.gba` files; title/menu/naming screens render, input works, RTC save updates). GB/GBC content and other hosts rely on the headless frontend; project-wide status is in [verification.md](verification.md).
