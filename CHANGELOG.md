# Changelog

Changes follow [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). Released versions follow [SemVer](https://semver.org/).

## [Unreleased]

### Added

- Add Super Game Boy (`Model.sgb`, CLI `sgb`): DMG hardware with ICD2 JOYP P14/P15 packet protocol, MLT_REQ controllers, PAL/ATTR/CHR/PCT/MASK/MLT/SOUND/SOU_TRN/DATA_SND/DATA_TRN/JUMP command handling, SGB palette and per-tile attribute rendering, default 256×224 border, SOUND/SOU_TRN envelope state, 256×224 frames, `--model sgb` suite support and snapshot v13 (model tag 4). SGB2/S-APU PCM mixing is not modelled.
- Expose host peripheral APIs: `Core.setTilt`, `setGyro`, `setSolar`, `setRtcTime` and `rumble`; the CLI adds `--rtc-time`, `--tilt`, `--gyro` and `--solar`. RTC battery trailers now take an explicit host `now` for persistence/fast-forward; host sensor values are included in snapshots.
- Expose `miyu-core` for embedding without session features. Keep the existing `miyu` API and CLI.
- Add special GB mappers, e-Reader, local four-player transfers, UART, JoyBus, expanded cheats and SPS/XPS/GSV exchange. Snapshot v13 replaces v7.
- Add session controls, rewind, movies, slots, ROM patches, cheats, debugging, local link and cartridge devices. Snapshot v6 adds peripheral state.
- Add Blargg and Mooneye test runners, ARM edge cases and GBA BIOS affine and decompression services.
- Add versioned save states with cartridge and firmware identity checks and deterministic replay tests.
- Refactor structure and performance anchors: GBA bus tests moved to `src/gba/tests.zig`, CLI parsing to `src/cli/options.zig`, GPIO sensor fields renamed for clarity, cold cartridge branches hinted, and `bench` now reports synthetic frames, audio drain and HALT schedule anchors. A merged VRAM halfword cache path improves the synthetic GBA mode-3 anchor by about 8% in alternating A/B runs.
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

### Fixed

- Avoid copying the ~700 KiB `Core` union by value in snapshot decode; use an explicit byte copy so Debug tests (notably `features.rewind` on macOS arm64) do not spill a large temporary onto the test stack.
- EEPROM save protection: a narrow 6-bit DMA command now re-identifies a provisional 512-byte part, so an invalid 8 KiB battery image for a 512-byte chip is rejected with `InvalidSaveSize` instead of being rewritten; `tools/test_battery.py` passes for Flash, EEPROM and MBC3.

### Changed

- Finish the GB core P0: add `Model.gbc_auto` CGB hardware with DMG-compatibility boot state, early VBlank OAM STAT, unused CGB I/O masks and an 8 KiB fallback for RAM-capable boards with a zero RAM-size byte. Mooneye reaches 99 passed/14 unsupported; Blargg reaches 40 passed/1 failed/0 timeouts.
- Breaking API cleanup (early project, no compatibility aliases): `Session.tick` → `refresh`, `Slots.exportSlot`/`importSlot` → `exportData`/`importData`, `Gba.store` → `writeByte`, `Gba.pollInterrupt` → `servicePending`, and CLI suite helpers `runGameBoy`/`runAdvance`/`mgbaRow`/`mgbaScore`.
- Organize the Python tools: share executable/core paths in `tools/common.py`, use platform-aware CLI defaults, add SGB 256×224 support to `compatibility.py` and explicit `--model sgb` to `suite.py`, index every script and its dependencies in `tools/README.md`, and add a `python -m compileall -q tools` CI syntax step. All CI battery/save/exchange scripts and optional Cinema, stability, compatibility and mGBA comparison tools were smoke-tested.
- Refactor the project layout: the GB bus is a small `src/gb.zig` facade over `src/gb/{timer,serial,dma,rtc,io,tests}.zig`; GBA e-Reader and dot code live under `src/gba/`, and ROM patch/save-exchange formats under `src/format/`. Snapshot v13 stores the nested GB peripheral state, SGB state, the GBA Direct Sound FIFO ring, DMA3 video-capture latch and EEPROM address width, and uses the v9 model tags for DMG hardware, CGB mode and CGB DMG compatibility plus tag 4 for SGB.
- Align GBA audio with the mGBA reference: unipolar PSG levels with the 768-per-unit gain/volume scaling, SOUNDBIAS DAC clamp and ×48 output, 8×32-bit Direct Sound FIFO rings with internal-word prefetch, empty-FIFO silence, full-ring overwrite, DMA request threshold and byte/halfword writes through the IO latch. A 45-case differential probe matches mGBA steady-state values.
- Optimize audio tick paths: GB/GBC sample/GB-bus fast paths skip division and voice settling when the span stays inside a sample/frame boundary, and GBA skips voice/mixer work while SOUNDCNT_X is off or all voices are idle. Controlled 15-round A/B: GB/GBC synthetic frames −16–20%, GB APU 4-channel −17%; GBA audio-heavy workloads within noise. Extend `bench` with APU, PSG+FIFO, DMA3 and snapshot anchors.
- Add DMA3 video capture: VCOUNT 162 frame latch, per-scanline requests on VCOUNT 2..161 after the three-cycle startup, normal DMA source/destination/count modes, and auto-clear at VCOUNT 162 after one frame. EEPROM commands now derive their 6/14-bit address width from the DMA transfer length, and high-block reads or writes upgrade a provisional 512-byte part to 8 KiB while preserving the existing bytes.
- Expose the last DMA data-bus value on open bus for the instruction following a takeover, matching mGBA's `dmaPC`/`gba->bus` rule; GBA Suite Misc rises to 5/12 and the total to 6,986/6,998.
- Rework the GB/GBC APU around half-dot timestamps: lazy channel settlement, a DIV-driven frame sequencer, NRx2 zombie and sweep rules, wave-RAM windows, DMG wave corruption and CGB PCM readback. Blargg sound reaches 23/24.
- Model the ARM7TDMI Booth carry for S multiplies, GBA DMA overlap with IWRAM execution, DMA count latching and timer enable phase. GBA Suite reaches 6,985/6,998 (NanoBoyAdvance reference: 6,915/7,002).
- Match GBA HLE BIOS behavior more closely: unknown, SoundDriver and MusicPlayer SWIs are safe stubs, RegisterRamReset clears both wave banks, CpuSet/FastSet clobber r3, BitUnPack and Huffman accept the full depth and width ranges, and SOUND1-4 reads gate on SOUNDCNT_X.
- Add per-title GBA cartridge overrides for save type and RTC/solar/gyro/tilt/rumble/e-Reader hardware, with tilt register-window and rumble GPIO models.
- Model GBA PPU `STEREOCNT` green swap, video-register readback masks and clamps, and the scanline layer-enable pipeline. Cinema BGR555 stays 3/3 and the GREENSWAP/mid-frame probes pass.
- Add CGB HDMA block/active reporting and address masking, VBlank OAM STAT entry, post-boot CGB I/O/DIV/HRAM state and MBC3 RTC latch release.
- Classify SameSuite ROMs by their CGB header flag and raise the suite runner's default frame budget to 3,600 so slow Blargg cases are not reported as timeouts.
- Document module roles, ownership, error conditions and hardware notes across the Zig sources.
- Reduce stack pressure during initialization and rewind on Windows.
- Model protected GBA BIOS reads, SWI dispatch and DMA bus handoff. Snapshot v6 includes the BIOS prefetch latch.
- Refine ARM prefetch, timer IRQs, BIOS transfers, audio triggers and GB rendering. Add standalone SIO and replay smoke tests. Snapshot v3 replaces v2.
- Improve DMG boot, DMA, LCD, GBA interrupt timing, BIOS services and audio. Add HuC1, MBC30 and rumble state.
- Snapshot version 2 replaces version 1. Battery files are unaffected.
- Correct timer reload and interrupt stack timing, protect existing EEPROM sizes, and add hardware and replay probes.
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
