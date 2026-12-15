# Miyu

English · [简体中文](README.zh-CN.md)

A headless Game Boy, Game Boy Color and Game Boy Advance emulator written in Zig 0.17.1.

## Quick start

```sh
zig build test
zig build run -Doptimize=ReleaseFast -- gbc game.gbc 30 frame.ppm
```

Tests need no external ROM. The second command exports frame 30. By default Miyu runs one frame and skips BIOS startup.

`miyu [options] gb|gbc|gbc_auto|sgb|gba ROM [frames] [output.ppm]`

`gb` selects DMG hardware, `gbc` forces CGB mode even on a DMG-only header, `gbc_auto` selects CGB or DMG compatibility from the cartridge header, `sgb` is DMG hardware with the Super Game Boy ICD2 (SGB palettes/attributes/border and 256×224 frames), and `gba` selects Game Boy Advance.

| Option | Purpose |
| --- | --- |
| `--bios FILE` | Boot local firmware before counting frames. |
| `--patch FILE` | Apply IPS, UPS or BPS in memory. |
| `--save FILE` | Load battery data and replace it atomically on normal exit. |
| `--state-out FILE` / `--state-in FILE` | Save or resume a trusted v13 machine snapshot. |
| `--rtc-time UNIX` | Set the host wall clock used for GBA RTC initialisation and battery fast-forward. |
| `--tilt X,Y` | Feed raw GBA tilt-sensor readings (12-bit, centred around `0x3a0`). |
| `--gyro RATE` | Feed the GBA gyro angular-velocity count. |
| `--solar LEVEL` | Feed the GBA solar level: `0` brightest to `255` darkest. |

Use a separate save per cartridge. A snapshot requires the same ROM, firmware and model. Do not combine `--state-in` with `--save`.

## Embedding

Choose one package module: `miyu-core` for emulation and snapshots, or `miyu` for the same API plus sessions, rewind, debugging and link play.

- `Core.init(model, rom)` borrows the ROM for the lifetime of the core. Prefer heap allocation for `Core`.
- `step()` advances one instruction or wait step. `runFrame()` advances to the next nominal frame boundary.
- `Frame.pixels` borrows BGR555 pixels (red in bits 0–4) until the next step. `rgb24(out)` writes three bytes per pixel. GB/GBC frames are 160×144, GBA frames are 240×160 and `.sgb` frames are 256×224 with the 160×144 Game Boy window centered at (48, 40) inside the border.
- `setKeys(mask)` uses active-high bits from low to high: A, B, Select, Start, Right, Left, Up, Down, R, L.
- `drainAudio(out)` returns 48 kHz stereo `i16` frames. Drain every frame. The CLI does not play audio.
- `setTilt(x, y)`, `setGyro(rate)` and `setSolar(level)` feed live GBA cartridge sensors; `rumble()` returns the current motor level for GBA or GB. `setRtcTime(unix)` loads the GBA RTC; pass the host clock to `writeSave(out, now)` and `loadSave(data, now)` to persist and fast-forward it while the game is closed.

## Compatibility

| System | Implemented | Still missing |
| --- | --- | --- |
| GB / GBC / SGB | SM83, MBC1/2/3/5/30, MBC1M, MMM01, MBC6, M161, HuC1, HuC3, TAMA5, MBC7, Game Boy Camera, selected unlicensed boards, CGB double speed, DMG compatibility on CGB hardware, pixel FIFO, OAM/HDMA, VBlank STAT edges, MBC3 RTC; Super Game Boy ICD2 (JOYP packet protocol, MLT_REQ, PAL/ATTR/MASK, CHR/PCT/ATTR transfers, 256×224 default border, SOUND/SOU_TRN command state) | SGB2; SNES S-APU playback (SOUND/SOU_TRN state and envelope are tracked but not mixed into PCM); a few bus-contention and LCD/APU timing edges |
| GBA | ARM7TDMI/Thumb, WAITCNT timing, DMA with DMA3 video capture and takeover open-bus reads, timers, IRQ, HLE BIOS and real BIOS boot, PSG and Direct Sound audio aligned with mGBA (unipolar mix, FIFO rings, SOUNDBIAS), EEPROM 512 B/8 KiB size discovery, modes 0–5, regular and affine sprites, windows, mosaic, blending, brightness, GREENSWAP, title overrides and tilt/rumble/solar/gyro devices with host APIs | mid-line raster effects, some HBlank-flag/SIO/Misc timing edges, fixed 48 kHz / SOUNDBIAS transition approximation, wireless and Battle Chip Gate |

[Verification and format notes](docs/verification.md) · [Performance anchors](docs/performance.md) · [Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md)

No ROMs or firmware are bundled. [MPL-2.0](LICENSE) · [Notices](THIRD_PARTY_NOTICES.md)
