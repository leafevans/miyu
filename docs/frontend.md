# Frontend adapter (libretro)

[Miyu](../README.md) · [Architecture](architecture.md) · [Verification and formats](verification.md)

`zig build` installs a headless libretro core built over the C ABI:

- Windows: `zig-out/bin/miyu_libretro.dll`
- Linux: `zig-out/lib/libmiyu_libretro.so`
- macOS: `zig-out/lib/libmiyu_libretro.dylib`

`zig build` also installs `zig-out/share/retroarch/info/miyu_libretro.info` (supported extensions `gb|gbc|gba`). Point a libretro frontend's core loader at the core file. It supports one game instance at a time and does not bundle a frontend. By default (`miyu_use_bios=enabled`) the core looks for a known BIOS image in the frontend's system directory and boots from it; when none is found it falls back to HLE startup. Gameplay, saves and RTC work through the callbacks below.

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

Options are published with core options v2 (`SET_CORE_OPTIONS_V2`, categories `system`/`video`/`audio`/`input`/`performance`) when the frontend reports `GET_CORE_OPTIONS_VERSION >= 2`, and always with the legacy `SET_VARIABLES` flat table for older frontends. Values are read with `GET_VARIABLE` at load time, and the hot-switchable subset is re-read when `GET_VARIABLE_UPDATE` reports a change during `retro_run`. Options whose label ends in `(Restart)` are read only at `retro_load_game`; the others take effect immediately. The frontend owns persistence of option values.

| Key | Default | Values / effect |
| --- | --- | --- |
| `miyu_model` | `auto` | `auto`, `gb`, `gbc`, `gbc_auto`, `sgb`, `sgb2`, `scgb`, `agb`, `mgb`, `dmg0`, `cgb0`, `cgbe`, `gba`; explicit model forces hardware, invalid values fail the load. `scgb` is Super Game Boy Color and `agb` is Game Boy Advance running GB content |
| `miyu_save_kind` | `auto` | `auto`, `none`, `sram`, `sram64`, `flash64`, `flash128`, `eeprom512`, `eeprom8k`; GBA only, before the first frame (non-auto values are ignored on GB) |
| `miyu_rtc_mode` | `emulated` | `emulated` (tick from the machine/RTC state) or `host` (host wall clock callback for GBA SIIRTC and MBC3 RTC) |
| `miyu_rtc_utc_offset` | `0` | integer minutes east of UTC, `-720..840`; out-of-range or non-numeric values are ignored; applied when the cart has an RTC, otherwise ignored |
| `miyu_pixel_format` | `xrgb8888` | `xrgb8888` or `rgb565`; if the frontend rejects RGB565 the core falls back to XRGB8888 and reports it via `SET_MESSAGE` |
| `miyu_sgb_border` | `enabled` | `enabled` or `disabled`; SGB-family models only, selects 256x224 border output vs 160x144 |
| `miyu_use_bios` | `enabled` | `enabled` or `disabled`; look for a known BIOS in `GET_SYSTEM_DIRECTORY` and boot from it. Candidates by resolved model: GBA `gba_bios.bin`; GB/MGB/DMG0 `gb_bios.bin`, `dmg_bios.bin`, `mgb_bios.bin`; SGB `sgb_bios.bin`; SGB2 `sgb2_bios.bin`; GBC/CGB0/CGBE `gbc_bios.bin`, `cgb_bios.bin`; AGB/SCGB `gbc_agb_bios.bin`, `gbc_bios.bin`, `cgb_bios.bin`. Missing or size-mismatched files fall back to HLE boot with a `SET_MESSAGE` notice |
| `miyu_skip_bios` | `disabled` | `disabled` or `enabled`; only when booting from a BIOS, run the firmware until the cartridge entry point (`miyu_boot_to_entry`) instead of showing the boot logo; on timeout the boot continues from its current state |
| `miyu_gb_colors` | `Grayscale` | one of the 48 built-in GB palette presets (4 DMG tints plus 44 CGB/SGB presets); applied to GB-family content, ignored on GBA |
| `miyu_audio_low_pass_filter` | `disabled` | `disabled` or `enabled`; single-pole low-pass filter applied to output PCM (same 16.16 fixed-point formula as mGBA) |
| `miyu_audio_low_pass_range` | `60` | `5`..`95` percent; filter strength (higher attenuates more high frequencies) |
| `miyu_allow_opposing_directions` | `no` | `no` cancels held Left+Right / Up+Down pairs before the key matrix; `yes` passes them through |
| `miyu_solar_sensor_level` | `0` | `sensor` reads the frontend illuminance sensor, or `0`..`10` sets a fixed level converted through the mGBA luminance table; R3/L3 (when not in `sensor` mode) step the level up/down |
| `miyu_force_gbp` | `OFF` | `OFF` or `ON`; enable Game Boy Player detection/rumble for compatible titles |
| `miyu_idle_optimization` | `Remove Known` | `Remove Known` uses the per-game known idle-loop address (no auto-detection when absent); `Detect and Remove` uses auto-detection; `Don't Remove` disables idle parking |
| `miyu_frameskip` | `0` | `0`..`10`; number of frames to omit after a rendered frame (0 = 60fps, 1 = 30fps, ...). Skipped frames still run emulation/input/audio and call `retro_video_refresh(NULL, ...)` |

`miyu_gb_colors_preset` (mGBA's hardware-preset source selector) is not implemented yet; the chosen `miyu_gb_colors` palette applies to DMG output while CGB/SGB palette data stays authoritative.

## Video

- Fixed timing: `59.72750056960583` fps, 48,000 Hz stereo. `retro_get_system_av_info` reports the current base geometry, max `256x224`, base width/height aspect ratio and those timing values.
- Geometries: GB/GBC `160x144`, SGB `256x224` (border enabled; disabled `160x144`), GBA `240x160`. `SET_GEOMETRY` is called if the frame size changes while running; geometry changes on load are visible through `retro_get_system_av_info`.
- Every `retro_run` calls `retro_video_refresh` once. XRGB8888 uses `0xFFRRGGBB` (alpha 0xFF, RGB expanded from BGR555 5-bit channels); RGB565 uses `(r5 << 11) | (g6 << 5) | b5` with `g6 = (g5 << 1) | (g5 >> 4)`.
- Pitch is `width * 4` for XRGB8888 and `width * 2` for RGB565. Rendered frames carry a valid buffer; with `miyu_frameskip > 0`, skipped frames pass `NULL` to keep the previous image.

## Audio and input

- Audio is interleaved stereo `int16_t` at 48,000 Hz. The core prefers `retro_audio_sample_batch` when registered, otherwise calls `retro_audio_sample` per stereo frame; all queued audio is drained after each frame. With neither callback, audio is still drained internally. When `miyu_audio_low_pass_filter` is enabled, the filter runs on the PCM before it reaches the callback.
- Port 0 joypad only. Mapping (libretro id -> Miyu active-high bit): A(8)->A0, B(0)->B1, Select(2)->Select2, Start(3)->Start3, Right(7)->Right4, Left(6)->Left5, Up(4)->Up6, Down(5)->Down7, R(11)->R8, L(10)->L9. Input descriptors are published (including R3=15 `Brighten Solar Sensor` and L3=14 `Darken Solar Sensor`). `input_poll` is called once per `retro_run`. When the frontend supports `GET_INPUT_BITMASKS`, the core uses one `input_state(0, JOYPAD, 0, 256)` mask query per run; otherwise it queries each mapped id separately.
- Rumble uses `RETRO_ENVIRONMENT_GET_RUMBLE_INTERFACE` when offered, driving the strong channel from the core's motor state.
- Sensors: when `GET_SENSOR_INTERFACE` is offered, accelerometer, gyroscope and illuminance are enabled at 60 Hz. Tilt and gyro values are converted with mGBA's scaling into `miyu_set_tilt`/`miyu_set_gyro`; illuminance is used only when `miyu_solar_sensor_level=sensor`. Interfaces are disabled on unload/deinit. Analog sticks, GB Camera/Printer input, e-Reader injection and keyboard input are not mapped by the libretro adapter (the C ABI exposes them to custom hosts).

## Memory

- `RETRO_MEMORY_SAVE_RAM` (id 0): raw battery bytes, `miyu_battery_size` long; zero/NULL for ROMs without battery-backed RAM. Buffers are sized for the largest save image (MBC6 1 MiB flash + 32 KiB RAM = 0x108000 bytes, plus RTC trailer headroom). It is the standard `.srm` payload. Carts whose raw battery is contiguous (all GBA save kinds and GB carts except MBC6) expose the core's live battery memory (`miyu_battery_ptr`), so frontend writes take effect immediately and SAVE_RAM needs no per-frame copy or write-back. GB MBC6 carts keep the shadow copy path (`miyu_read_battery`/`miyu_write_battery`) because SRAM and the 1 MiB flash buffer are separate; writes made there are applied to the core before `retro_run`, `retro_reset` and `retro_serialize`. The buffer is current after each frame and after reset/unserialize. Unloading or replacing a game destroys the core, so a frontend must persist its memory views before `retro_unload_game` / the next `retro_load_game`; pending edits are not flushed by unload.
- `RETRO_MEMORY_RTC` (id 1): only for carts whose save image includes an RTC trailer (`miyu_save_size > miyu_battery_size`, GBA 16-byte or GB MBC3 48-byte trailers). The buffer is the **full MIYU save image** (raw battery followed by the trailer), not just the trailer. The core writes it with the current host time after each frame. If the frontend modifies it, the full image is validated and loaded before the next run (`miyu_load_save`); the battery shadow is only re-read on the non-direct MBC6 path, while the live SAVE_RAM pointer already reflects the core. Otherwise SAVE_RAM changes are committed with `miyu_write_battery` only on the non-direct path (live writes are already in core memory). When both buffers changed, the RTC image wins for the battery bytes.
- `RETRO_MEMORY_SYSTEM_RAM` and `RETRO_MEMORY_VIDEO_RAM` are not exposed through `retro_get_memory_data` (NULL/0); memory is published through `SET_MEMORY_MAPS` instead.
- Memory maps/achievements: after `retro_load_game` and `retro_reset`, the adapter enumerates `miyu_memory_block_count` blocks into `SET_MEMORY_MAPS` (up to 16 descriptors) and submits `SET_SUPPORT_ACHIEVEMENTS = true`. GBA maps IWRAM, EWRAM, VRAM, palette, OAM, IO, the three ROM mirrors, a real BIOS when attached and the battery window; GB maps ROM bank 0/1, VRAM, WRAM (plus the CGB high WRAM virtual window), OAM, IO, HRAM and cart SRAM when present. GB MBC6 flash and mapper-switched windows are not described.

## Cheats

`retro_cheat_reset` clears the runtime cheat set. `retro_cheat_set(index, enabled, code)` normalizes libretro code strings (`XXXXXXXX XXXXXXXX`/`XXXXXXXX XXXX`/VBA/GB forms, multiple codes split on `+` or newlines) and adds them through the C ABI; malformed or mixed-platform codes are rejected atomically and reported with `SET_MESSAGE`. Only runtime codes are accepted after load: static ROM-patch codes must be applied before load (CLI/sidecar path), so `retro_cheat_set` rejects them with a message. Cheats persist across `retro_reset` and are cleared when a new game loads.

## Serialization

`retro_serialize_size`, `retro_serialize` and `retro_unserialize` wrap `miyu_save_state`/`miyu_load_state` and therefore use **MIYU snapshot format v3** (v1/v2 snapshots remain loadable; saving always writes v3), independent of the C ABI version. v3 includes the GB MBC6 external flash payload when attached, so `retro_serialize_size` grows by 1 MiB for those carts. Snapshots are a private Miyu format (not compatible with other cores or old pre-reset snapshots); a failed `retro_unserialize` leaves the previous state intact. `retro_serialize` returns false when the caller buffer is smaller than the current snapshot. Use `retro_serialize_size` immediately before `retro_serialize` as usual. Runtime cheats and host options are not part of the snapshot.

## Environment support

Environment commands used by the core: `SET_MESSAGE`, `SET_PIXEL_FORMAT`, `SET_INPUT_DESCRIPTORS`, `GET_VARIABLE`, `SET_VARIABLES`, `GET_VARIABLE_UPDATE`, `GET_RUMBLE_INTERFACE`, `GET_SENSOR_INTERFACE`, `GET_SYSTEM_DIRECTORY`, `GET_INPUT_BITMASKS`, `GET_CORE_OPTIONS_VERSION`, `SET_CORE_OPTIONS_V2`, `SET_MEMORY_MAPS`, `SET_SUPPORT_ACHIEVEMENTS` and `SET_GEOMETRY`. No other commands are sent. There is no hardware renderer, disk control, keyboard callback or general file I/O beyond reading candidate BIOS files from the system directory; errors and option warnings are delivered with `SET_MESSAGE`.

## Limitations and validation

- One game instance; the frontend must serialize on its own thread; no rewind (use frontend snapshots); no analog-stick/keyboard/GB-camera/printer/e-Reader input mapping; `miyu_gb_colors_preset` is not implemented; static ROM-patch cheats are rejected after load.
- `zig build test-libretro` unit-tests pad/bitmask mapping, pixel conversions, the low-pass filter, sensor/cheat helpers and option parsing; `tools/test_libretro.py` (CI) is a headless fake frontend that exercises lifecycle, v2 and legacy options, dynamic option updates, GB/GBA loading, XRGB8888/RGB565 output, input polling/bitmasks, audio batch/sample and low-pass paths, cheats, memory maps/achievements, sensors, SAVE_RAM/RTC memory, serialization, BIOS lookup/skip, frameskip, geometry and failure messages against the installed core.
- The headless test runs on a 16 MiB thread because Debug library builds have much larger stack frames than release cores; ReleaseFast cores run on ordinary frontend threads. Mature-host validation: RetroArch 1.22.2 on Windows with GBA content (the `.info` metadata exposes `.gba` files; title/menu/naming screens render, input works, RTC save updates) for the pre-2027-01-03 adapter. The core options v2, BIOS lookup/skip, cheats, memory maps, sensors, low-pass filter and frameskip additions are validated by the headless fake frontend only; a RetroArch 1.22.2 manual re-run was not available in this environment. GB/GBC content and other hosts rely on the headless frontend; project-wide status is in [verification.md](verification.md).