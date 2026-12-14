# Miyu

English · [简体中文](README.zh-CN.md)

A headless GB, GBC and GBA emulator core for Zig 0.17.1. Run a ROM from the command line or embed `miyu` in a Zig application.

## Quick start

Tests need no ROMs. The second command exports frame 30 of your cartridge.

```sh
zig build test
zig build run -Doptimize=ReleaseFast -- gbc game.gbc 30 frame.ppm
```

`miyu [options] gb|gbc|gba ROM [frames] [output.ppm]`

Defaults to one frame and skips boot. Use `--bios FILE` for native boot (GB: 256 B, GBC: 2304 B, GBA: 16 KiB). Frames count from cartridge entry.

## Saves

Use `--save` for in-game progress. Miyu loads the file on startup and replaces it atomically on normal exit. Back up imported saves and use a separate path for each game.

```sh
zig build run -Doptimize=ReleaseFast -- --save game.sav gba game.gba 600
```

Use `--state-out` and `--state-in` to resume the entire machine. Use trusted v6 snapshots with the same model, ROM and firmware. Do not combine `--state-in` with `--save`.

```sh
zig build run -Doptimize=ReleaseFast -- --state-out demo.state gba game.gba 10
zig build run -Doptimize=ReleaseFast -- --state-in demo.state gba game.gba 20 replay.ppm
```

## Core API

- `Core.init(model, rom)` borrows the ROM for the lifetime of the core. Prefer heap allocation for `Core`.
- `step()` advances one instruction or wait step. `runFrame()` advances to the next nominal frame boundary.
- `Frame.pixels` borrows BGR555 pixels (red in bits 0–4) until the next step. `rgb24(out)` writes three bytes per pixel.
- `setKeys(mask)` uses active-high bits from low to high: A, B, Select, Start, Right, Left, Up, Down, R, L.
- `drainAudio(out)` returns 48 kHz stereo `i16` frames. Drain every frame. The CLI does not play audio.

## Runtime controls

`Session.init(allocator, core, budget)` borrows the core. Set a rewind budget in bytes or zero to disable. Use `tick(keys)`, `paused`, `step(keys)` and `back()` to play, pause, step or rewind. Speed ranges from 0.25x to 4x.

`--patch FILE` applies IPS, UPS or BPS in memory. The original ROM is unchanged. See [feature notes](docs/verification.md).

## Compatibility

| System | Implemented | Still missing |
| --- | --- | --- |
| GB / GBC | SM83, MBC1/2/3/5/30, HuC1, CGB double speed, pixel FIFO, OAM DMA and HDMA | Some bus contention and LCD timing edge cases |
| GBA | ARM/Thumb subset, DMA, timers, IRQ, modes 0–5, regular and affine sprites, windows, mosaic, blending and brightness | Dot-level timing, exact IRQ timing and most BIOS calls |

[Verification and format notes](docs/verification.md) · [Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md)

Miyu references [mGBA](https://github.com/mgba-emu/mgba) without linking it. No ROMs or firmware are bundled. [MPL-2.0](LICENSE) · [Notices](THIRD_PARTY_NOTICES.md)
