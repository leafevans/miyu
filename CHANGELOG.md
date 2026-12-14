# Changelog

Changes follow [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). Released versions follow [SemVer](https://semver.org/).

## [Unreleased]

### Added

- Expose `miyu-core` for embedding without session features. Keep the existing `miyu` API and CLI.
- Add special GB mappers, e-Reader, local four-player transfers, UART, JoyBus, expanded cheats and SPS/XPS/GSV exchange. Snapshot v7 replaces v6.
- Add session controls, rewind, movies, slots, ROM patches, cheats, debugging, local link and cartridge devices. Snapshot v6 adds peripheral state.
- Add Blargg, Mooneye and mGBA test runners, ARM edge cases and GBA BIOS affine and decompression services.
- Add versioned save states with cartridge and firmware identity checks and deterministic replay tests.
- Add Windows ROM workload comparisons with the mGBA libretro core.
- GB/GBC battery RAM, GBA SRAM, Flash, EEPROM and cartridge clocks with opt-in atomic CLI saves.
- 48 kHz stereo PCM from GB and GBA PSG channels and GBA timer-driven Direct Sound FIFOs.
- GBA text and affine backgrounds, regular and transformed sprites, windows, mosaic, alpha blending and brightness effects.
- Multi-frame HBlank scrolling tests and an optional Cinema PNG comparison tool with input replay.
- Optional native GB, GBC and GBA boot with `--bios` and `Core.initWithBios`, including GBA SWI and IRQ vectors.
- GBA CPU bus timing for WAITCNT, sequential Game Pak access and ROM prefetch.
- ARM7TDMI banked registers for FIQ, Abort and Undefined modes, user-bank transfers and LDM exception return.
- Headless GB, GBC and GBA core with instruction stepping, frame output and input.
- CLI for running a fixed number of frames and exporting PPM images.
- GBA timers with shared prescalers, cascaded overflows and interrupt flags.
- GBA HALT wake-up, IRQ dispatch through the IWRAM handler and ARM/Thumb exception return.
- ARM and Thumb BIOS calls for Halt, IntrWait and VBlankIntrWait.
- GBA BIOS integer arithmetic: Div, DivArm and Sqrt.
- Batched CpuSet and CpuFastSet copies and fills through the GBA bus.
- Acid2 ROM and RGB checksums, shared RGB24 conversion and synthetic frame benchmarks.

### Changed

- Document module roles, ownership, error conditions and hardware notes across the Zig sources.
- Reduce stack pressure during initialization and rewind on Windows.
- Model protected GBA BIOS reads, SWI dispatch and DMA bus handoff. Snapshot v6 includes the BIOS prefetch latch.
- Refine ARM prefetch, timer IRQs, BIOS transfers, audio triggers and GB rendering. Add standalone SIO and replay smoke tests. Snapshot v3 replaces v2.
- Improve DMG boot, DMA, LCD, GBA interrupt timing, BIOS services and audio. Add HuC1, MBC30 and rumble state.
- Snapshot version 2 replaces version 1. Battery files are unaffected.
- Correct timer reload and interrupt stack timing, protect existing EEPROM sizes, and add hardware, replay and mGBA comparison probes.
- Model CGB double speed, staged LCD and DMA transfers, GBA event-driven HALT, IRQ delay and pipeline refill.
- GBA DMA now stalls CPU execution and advances one transfer unit at a time, with channel preemption, blanking repeats and completion interrupts.
- Streamline hot paths: lazy SM83 interrupt checks, fewer ARM status writes, hoisted timer and pixel work, and smaller lookup tables.
- Speed up GBA rendering with text-layer scanline rows, uniform window masks and a full-screen no-effect compositor. Add an ARM condition table, active-timer loops and a no-sample audio fast path.
- Streamline GBA CPU and bus timing: group dispatch, deferred register loads, reused per-instruction state, and specialized wait/access fast paths.
- Speed up GBA PPU scanlines with tagged palette tables, packed tile-row reads, fused text-layer compositing and cached full-line composition.
- Optimize GBA audio, timer and DMA hot paths: unrolled PSG voices, inlined sampling and scheduling helpers, a no-sample tick fast path, and DMA startup aging over ready channels only.
- Enable the CLI suite tests in `zig build test`.

### Fixed

- Re-arm keypad IRQs when KEYCNT adds held keys. Latch affine updates per scanline and budget object rendering.
