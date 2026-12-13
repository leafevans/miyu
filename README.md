# Miyu

English · [简体中文](README.zh-CN.md)

A headless Game Boy, Game Boy Color and Game Boy Advance emulator core written in Zig. Run a ROM for a fixed number of frames or embed the core in your own application.

## Quick start

Use **Zig 0.17.1**. Tests need no external ROMs. Replace `game.gbc` with your own ROM to export the 30th frame.

```sh
zig build test
zig build run -Doptimize=ReleaseFast -- gbc game.gbc 30 frame.ppm
```

`miyu [--bios FILE] [--state-in FILE] [--state-out FILE] [--save FILE] [--save-kind TYPE] gb|gbc|gba ROM [frames] [output.ppm]` · Defaults to one frame and skips BIOS startup.

## Native boot

```sh
zig build run -Doptimize=ReleaseFast -- --bios .zig-cache/bios/gba_bios.bin gba game.gba 30 frame.ppm
```

Optional `--bios` loads a local image: GB 256 bytes, GBC 2304 bytes, GBA 16384 bytes. MD5 identifies known versions only; other matching sizes are labeled `custom`. The CLI starts at reset and advances the requested frames after cartridge entry. Boot is limited to about 10 emulated seconds; execution failures report PC and cycles without falling back to HLE.

`Core.initWithBios(model, rom, firmware)` borrows both images and returns at reset. GB/GBC unmap firmware via FF50; GBA uses firmware SWI and IRQ vectors. `Core.init` still skips boot.

## Compatibility

Early development. The CLI supports battery saves. Audio is available through the core API, not a playback device.

### Saves and audio

```sh
zig build run -Doptimize=ReleaseFast -- --save game.sav gba game.gba 600
python tools/test_save.py
```

`--save` loads at startup and atomically replaces the save on normal exit. Use a separate path per game and back up imports. Omitting it disables file access for saves. GBA detects Flash and EEPROM and defaults to SRAM. Override with `--save-kind` (`none`, `sram`, `flash64`, `flash128`, `eeprom512`, `eeprom8k`).

Plain saves contain raw RAM. MBC3 RTC and SIIRTC cartridges append a Miyu-specific 20- or 24-byte clock trailer respectively. These are not save states. Use `saveSize`, `loadSave` and `writeSave` with caller-owned buffers and Unix seconds. Flash and EEPROM writes omit busy delays.

`Core.drainAudio` emits 48 kHz stereo i16, with a 4096-frame ring. High-pass filtering, GBA wave bank rotation and PWM amplitude quantization are modeled, not the independent PWM clock.

| System | Implemented | Still missing |
| --- | --- | --- |
| GB / GBC | SM83, MBC1/2/3/5/30, HuC1, CGB double speed, pixel FIFO, OAM DMA and HDMA | Some bus contention and LCD timing edge cases |
| GBA | ARM/Thumb subset, DMA, timers, IRQ, modes 0–5, regular and affine sprites, windows, mosaic, blending and brightness | Dot-level timing, exact IRQ timing and most BIOS calls |

GBA BIOS emulation supports `Halt`, `IntrWait` and `VBlankIntrWait`. For the latter two, the game’s IRQ handler must record acknowledged interrupts at `0x03007FF8`. Clearing IF alone does not complete the wait.

`Div`, `DivArm` and `Sqrt` provide integer math. `CpuSet` copies or fills halfwords or words. `CpuFastSet` rounds up to groups of eight words. A `step()` can advance one transfer batch; timings are approximate.

HLE includes affine transforms, BitUnPack, LZ77, Huffman, RLE, differential filters, RegisterRamReset, SoundBias and MidiKey2Freq. Synchronous decompression is capped at 256 KiB; timings are approximate.

The ARM core supports banked registers for all seven ARM7TDMI modes, user-bank `LDM`/`STM` and exception return via `LDM` with PC. Register banking does not imply full exception delivery.

CPU and DMA share WAITCNT. HALT advances to timer or LCD events. DMA startup uses three cycles and IRQ delivery a seven-cycle delay. Pipeline and bus arbitration timing remain approximate.

## Core API

- `Core.init(model, rom)` borrows the ROM for the lifetime of the core. Prefer heap allocation for `Core`.
- `step()` advances one instruction or wait step. `runFrame()` advances to the next nominal frame boundary.
- `Frame.pixels` borrows BGR555 pixels (red in bits 0–4) until the next step. `rgb24(out)` writes three bytes per pixel.
- `setKeys(mask)` uses active-high bits from low to high: A, B, Select, Start, Right, Left, Up, Down, R, L.

## Save states and replay

```sh
zig build run -Doptimize=ReleaseFast -- --state-out demo.state gba game.gba 10
zig build run -Doptimize=ReleaseFast -- --state-in demo.state gba game.gba 20 replay.ppm
```

`Core.saveState` returns a caller-owned buffer. `Core.loadState` validates a temporary machine before replacing the live one. Version 4 stores little-endian fields and queued audio, not ROM or firmware. Match the model, ROM, firmware and version. Only load trusted files: BLAKE3 checks integrity, not authenticity. Do not combine `--state-in` with `--save`.

## Verification

```sh
python tools/suite.py .zig-cache/mgba/cinema/gb/blargg/cpu_instrs --output report.json
python tools/stability.py
python tools/compatibility.py --frames 3600 game.gba
python tools/test_battery.py
python tools/mgba_compare.py --core /path/to/mgba_libretro.dll
```

`stability.py` compares 3600 frames against a restart at frame 1800 using audio, video and final state. `test_battery.py` checks save protection. `mgba_compare.py` requires Pillow and an external libretro mGBA core. It checks selected frames at five bits per channel, not overall compatibility.

Local Mooneye acceptance: 66 passed, 9 unsupported. Standalone mGBA Suite r94: 6,660/6,998 excluding manual video tests. State v4 cannot load older snapshots; battery saves are unchanged.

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

Affine references and object budgets are updated per scanline, not mid-line. `2d-wrap` and `keyirq` match exactly; the blend test matches at five bits per channel but differs by one RGB24 level.

Miyu references [mGBA](https://github.com/mgba-emu/mgba) but does not link it or distribute BIOS files or ROMs.

[Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md) · [Third-party notices](THIRD_PARTY_NOTICES.md) · [MPL-2.0](LICENSE)
