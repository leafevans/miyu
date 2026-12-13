# Miyu

English · [简体中文](README.zh-CN.md)

A headless Game Boy, Game Boy Color and Game Boy Advance emulator core written in Zig. Run a ROM for a fixed number of frames or embed the core in your own application.

## Quick start

Use **Zig 0.17.1**. Tests need no external ROMs. Replace `game.gbc` with your own ROM to export the 30th frame.

```sh
zig build test
zig build run -Doptimize=ReleaseFast -- gbc game.gbc 30 frame.ppm
```

`miyu [--bios FILE] gb|gbc|gba ROM [frames] [output.ppm]` · Defaults to one frame and skips BIOS startup.

## Native boot

```sh
zig build run -Doptimize=ReleaseFast -- --bios .zig-cache/bios/gba_bios.bin gba game.gba 30 frame.ppm
```

Optional `--bios` loads a local image: GB 256 bytes, GBC 2304 bytes, GBA 16384 bytes. MD5 identifies known versions only; other matching sizes are labeled `custom`. The CLI starts at reset and advances the requested frames after cartridge entry. Boot is limited to about 10 emulated seconds; execution failures report PC and cycles without falling back to HLE.

`Core.initWithBios(model, rom, firmware)` borrows both images and returns at reset. GB/GBC unmap firmware via FF50; GBA uses firmware SWI and IRQ vectors. `Core.init` still skips boot.

## Compatibility

Early development. No audio or persistent saves yet.

| System | Implemented | Still missing |
| --- | --- | --- |
| GB / GBC | SM83, MBC1/2/3/5, timers, DMA, backgrounds, window and sprites | Double speed, pixel FIFO, DMA bus contention |
| GBA | ARM/Thumb subset, DMA, timers, IRQ, modes 0–5, regular and affine sprites, windows, mosaic, blending and brightness | Dot-level timing, exact IRQ timing and most BIOS calls |

GBA BIOS emulation supports `Halt`, `IntrWait` and `VBlankIntrWait`. For the latter two, the game’s IRQ handler must record acknowledged interrupts at `0x03007FF8`. Clearing IF alone does not complete the wait.

`Div`, `DivArm` and `Sqrt` provide integer math. `CpuSet` copies or fills halfwords or words. `CpuFastSet` rounds up to groups of eight words. A `step()` can advance one transfer batch; timings are approximate.

The ARM core supports banked registers for all seven ARM7TDMI modes, user-bank `LDM`/`STM` and exception return via `LDM` with PC. Register banking does not imply full exception delivery.

CPU and DMA accesses use WAITCNT. DMA pauses the CPU, flushes ROM prefetch and arbitrates priority after each halfword or word. Timers and video keep running. Startup uses a fixed two-cycle delay; bus contention and pipeline refills are approximate. FIFO requests are available internally, without audio output.

## Core API

- `Core.init(model, rom)` borrows the ROM for the lifetime of the core. Prefer heap allocation for `Core`.
- `step()` advances one instruction or wait step. `runFrame()` advances to the next nominal frame boundary.
- `Frame.pixels` borrows BGR555 pixels (red in bits 0–4) until the next step. `rgb24(out)` writes three bytes per pixel.
- `setKeys(mask)` uses active-high bits from low to high: A, B, Select, Start, Right, Left, Up, Down, R, L.

## Verification

```sh
zig build bench -Doptimize=ReleaseFast
zig build regress -Doptimize=ReleaseFast -- .zig-cache/mgba/cinema/gb/acid
```

`bench` reports median time per frame over five 60-frame batches after ten warm-up frames. These synthetic workloads do not measure game performance. `regress` checks SHA-256 digests of the external dmg-acid2 and cgb-acid2 ROMs and their frame 30 RGB24 output against mGBA Cinema references.

### GBA frame comparison

The optional Python tool requires Pillow. It reads external Cinema `.gba` tests, input scripts and PNG baselines, reporting the first differing frame, coordinates, colors and pixel count per case. RGB24 is exact by default; `--bgr555` compares only the upper five bits per channel.

```sh
zig build -Doptimize=ReleaseFast
python tools/cinema.py .zig-cache/mgba/cinema/gba --bgr555
```

Rendering is per scanline; mid-line register changes are not modeled. `2d-wrap` matches, and `disabled-bg-semitrans-blend` matches at five bits per channel but differs by one RGB24 level. `keyirq` still reports a chord detection mismatch.

Miyu references [mGBA](https://github.com/mgba-emu/mgba) but does not link it or distribute BIOS files or ROMs.

[Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md) · [Third-party notices](THIRD_PARTY_NOTICES.md) · [MPL-2.0](LICENSE)
