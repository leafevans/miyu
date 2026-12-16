# Performance anchors

[Miyu](../README.md)

This page records reproducible Miyu-internal workload anchors for the emulation core. The former cross-emulator comparison baselines and their scripts were removed in the Phase 1 cleanup; only Miyu-internal anchors remain here. Run benchmarks with `-Doptimize=ReleaseFast`; a debug build is only useful for correctness. The headline table below is a historical snapshot from before snapshot v14–v29; re-run the benchmarks for current numbers rather than quoting its byte sizes or timings as present-day results.

```sh
zig build bench -Doptimize=ReleaseFast

### Current post-v35 anchors (2026-12-16)

`zig build bench -Doptimize=ReleaseFast` on x86_64-windows, Zig 0.17.1 fast mode, single run on the shared host. These numbers include all GB model/S-APU/SGB/RTC/sub-cycle work through snapshot v35; the historical tables below are kept only for context.

- Serialized sizes: `Core` 727,760 B, `GB/C` 466,584 B, `GBA` 727,752 B, GB snapshot 452,223 B, GBA snapshot 621,521 B.
- Synthetic frames (median ns/frame): auto 545,206; gb 543,623; gbc 534,586; gbc_auto 545,635; sgb 628,881; sgb2 626,890; gba 545,455; mgb 530,770; agb 548,881; scgb 622,278; dmg0 536,350; cgb0 531,535; cgbe 540,248.
- Audio: GBA frame + drain 544,413; GB APU 4ch + drain 474,805; GBA PSG+FIFO + drain 1,571,156; gba DMA3 VBlank repeat 48,563.
- HALT: scalar 439,275; batched 98,625.
- Snapshot: GB save 397,975 / load 301,787; GBA save 382,625 / load 357,450.

Host has shared background load; treat single-run numbers as order-of-magnitude anchors, not a speedup claim. Re-run the command for fresh comparison.
zig build measure -Doptimize=ReleaseFast -- gba game.gba 60 600
```

## Host and noise

Measured on `x86_64-windows` with Zig 0.17.1 `fast` mode, 60 frames per sample and 5 samples per anchor. The host has shared background load; earlier 7-run baselines showed CV of 6–27% and min–max nearly 2×. Treat single-run numbers as order-of-magnitude anchors. For optimization claims use alternating base/optimized binaries, report medians and ranges, and keep the same bench program on both sides.

## Current anchors (2026-12-16, snapshot v30, post-refactor)

Measured with `zig build bench -Doptimize=ReleaseFast` on x86_64-windows (Zig 0.17.1, fast mode), three runs on a shared host before/after the register-map/naming/branch-hint cleanup. The host showed large run-to-run noise (one run was roughly 1.4× slower across unrelated anchors), so the median is shown with the full min–max range and no speedup is claimed from the cleanup itself. Serialized sizes are deterministic: `Core` 727,752 B, GBA machine 727,744 B, GB/C machine 443,496 B, GB snapshot 429,152 B, GBA snapshot 621,521 B.

| Anchor | Median (ns) | Min–max (ns) |
| --- | ---: | ---: |
| `auto` synthetic frame | 475,840 | 465,310–680,776 |
| `gb` synthetic frame | 474,405 | 467,748–758,395 |
| `gbc` synthetic frame | 691,778 | 493,371–962,826 |
| `gbc_auto` synthetic frame | 756,135 | 472,701–910,235 |
| `sgb` synthetic frame | 683,016 | 573,196–794,663 |
| `sgb2` synthetic frame | 603,315 | 552,643–607,580 |
| `gba` synthetic frame | 602,301 | 589,418–730,501 |
| `gba` frame + audio drain | 607,355 | 594,380–643,348 |
| `gb` APU 4ch + audio drain | 416,305 | 416,135–421,020 |
| `gba` PSG+FIFO + audio drain | 1,693,613 | 1,562,678–1,735,656 |
| `gba` DMA3 VBlank repeat | 50,625 | 48,833–53,145 |
| `gb HALT` scalar | 398,460 | 393,526–399,928 |
| `gb HALT` batched | 98,803 | 96,670–101,316 |
| `gb` snapshot save | 387,125 | 375,987–428,912 |
| `gb` snapshot load | 313,400 | 308,425–331,812 |
| `gba` snapshot save | 390,712 | 387,112–450,850 |
| `gba` snapshot load | 374,462 | 359,887–537,337 |

These supersede the pre-v14 table below as the current reference. The structural cleanup (named register offsets/geometry in `gba/register_map.zig`, module aliases, helper rename `features/cheat_crypto.zig`) was behavior-preserving; the new `@branchHint(.unlikely)` sites on GB OAM-DMA blocking and GBA DMA-completion are code-generation intent only and are not presented as a measured win.

## Historical anchors (pre-v14 tree, not re-measured)

These anchors were recorded on an earlier tree after the audio fast paths, SGB and the VRAM halfword merge, before snapshot v14–v29 added VFame, multicart, Battle Chip, Game Boy Player, SGB2, the sample-rate/high-pass audio state, and the save auto/vbaBugCompat state. Treat them as order-of-magnitude history, not as current measurements: in particular the snapshot and structure sizes from that run are stale and are not quoted here. Re-run `zig build bench -Doptimize=ReleaseFast` to measure the present tree.

| Anchor | Typical time |
| --- | ---: |
| `gb` synthetic frame | 444,436 ns/frame |
| `gbc` synthetic frame | 453,056 ns/frame |
| `gbc_auto` synthetic frame | 456,415 ns/frame |
| `sgb` synthetic frame (256×224 border output) | 527,510 ns/frame |
| `gba` synthetic mode-3 frame | 440,903 ns/frame |
| `gba` frame + audio drain | 438,373 ns/frame |
| `gb` APU 4 channels + audio drain | 402,920 ns/frame |
| `gba` PSG + FIFO active + audio drain | 1,408,980 ns/frame |
| `gba` DMA3 VBlank repeat | 241,380 ns/frame |
| `gb HALT` scalar stepping | 404,486 ns/frame |
| `gb HALT` batched `runFrame` | 93,313 ns/frame |
| `gb` snapshot save | 372,125 ns (historical; serialized size not current, re-measure) |
| `gb` snapshot load | 461,262 ns |
| `gba` snapshot save | 388,962 ns (historical; serialized size not current, re-measure) |
| `gba` snapshot load | 599,225 ns |

Structure and snapshot sizes have changed since snapshot v14–v29 (VFame, multicart, Battle Chip, Game Boy Player, SGB2, the sample-rate/high-pass fields and the save auto/vbaBugCompat fields), so the earlier byte counts and the inline-size comparison with the v12 baseline are deliberately omitted; re-run `zig build bench` to measure them. The design tradeoff is unchanged: SGB state lives inline in the GB video block (256×224 frame, CHR/map/palette RAM, attribute files and SGB sound state), so it is part of every Game Boy value even though SGB is opt-in via `Model.sgb`. A future size optimization could move the SGB-only buffers behind a bounded pool or an SGB-specific state overlay; that would require another snapshot version.

Snapshot save timing includes the caller-owned buffer allocation and BLAKE3; load includes the temporary core allocation and validation. Loads are slower than saves; the 0.7–1.0 ms pair figure comes from the historical run above and has not been re-measured since.

## What the anchors cover

- synthetic GB/GBC instruction loop (CPU + timer + video + audio clock)
- synthetic SGB frame (same loop with SGB border/palette output enabled)
- synthetic GBA ARM loop with a mode-3 VRAM halfword store
- GBA frame plus stereo PCM drain at the configured sample rate (48 kHz default)
- GB APU with all four channels active plus drain
- GBA PSG and both Direct Sound FIFOs active via timers plus drain
- GBA DMA3 VBlank repeat transfer (1 KiB per VBlank)
- GB HALT stepping through `step` versus batched `runFrame`
- GB/GBA snapshot save/load latency and serialized size
- core/machine byte sizes and build mode

`zig build measure -Doptimize=ReleaseFast -- <model> <rom> <warmup> <frames>` additionally reports per-ROM frame time, PCM RMS/peak and an RGB555 digest for external ROMs; see [verification](verification.md) and the tool index in [tools/README.md](../tools/README.md).

## Controlled A/B: audio fast paths

Base and optimized sources differed only in `src/audio.zig` and `src/gba/audio.zig`; both ran the same frozen bench program and were alternated AB/BA for 15 rounds. Median ns/frame:

| Anchor | Base | Optimized | Change | Optimized wins |
| --- | ---: | ---: | ---: | ---: |
| `gb` synthetic | 550,113 | 441,630 | **−19.7%** | 15/15 |
| `gbc` synthetic | 539,045 | 453,381 | **−15.9%** | 15/15 |
| `gbc_auto` synthetic | 544,118 | 451,311 | **−17.1%** | 15/15 |
| `gb` APU 4ch + drain | 478,421 | 396,578 | **−17.1%** | 12/15 |
| `gb HALT` scalar | 468,096 | 383,473 | **−18.1%** | 14/15 |
| `gba` synthetic | 495,581 | 485,928 | −2.0% | 10/15 |
| `gba` frame + audio drain | 496,820 | 481,658 | −3.1% | 9/15 |
| `gba` PSG+FIFO + drain | 1,502,278 | 1,492,073 | −0.7% | 7/15 |
| `gba` DMA3 VBlank repeat | 266,406 | 260,166 | −2.3% | 8/15 |
| `gb HALT` batched | 95,798 | 95,493 | −0.3% | 9/15 |

The GB/GBC wins are robust (non-overlapping ranges, 14–15/15 rounds): short bus ticks that stay inside a sample/period only accumulate `now/sample_phase/frame_cycles`, and inactive voices with no square wrap pending skip the settling loop. GBA disabled-audio and silent paths are within noise (≈−1–3%); audio-heavy GBA workloads are neutral because the full PSG/FIFO work dominates. Correctness: 45/45 GBA audio differential probe outputs byte-identical between base and new; Blargg sound remains 23/24 (`dmg_sound/10` known xfail); audio unit tests pass in Debug and ReleaseFast.

## Controlled A/B: GBA VRAM halfword cache

`Gba.write16` previously split a normal VRAM halfword into two byte stores, invalidating the cache page twice. The merged path (`VideoCache.vramWriteHalf`) writes both bytes and invalidates the shared 1 KiB page once. Seven alternating rounds:

| GBA synthetic frame | Median | Range |
| --- | ---: | ---: |
| base | 484,345 ns | 476,733–496,315 ns |
| optimized | 444,641 ns | 441,940–450,805 ns |

That is an ~8.2% median improvement for a loop with one VRAM halfword store per iteration. Correctness at the time of this A/B: unit tests, GBA BGR555 image regression 3/3 and GBA suite 6,986/6,998; the latest GBA suite result available at the time of writing is 6,990/6,998, see [verification](verification.md).

## Idle-loop skip anchor (2026-12-15)

Targeted synthetic workload: a Thumb loop that polls `VCOUNT` (`0x04000006`) continuously; 120 frames, ReleaseFast x86_64-windows build. Without an override: 0.264 s. With `[override.P0TS] idleLoop = 0x0800000A` forcing the loop start: 0.041 s (about 6.4× faster on this workload; single run, not a general game benchmark). The 3-frame PPM outputs with and without the override were byte-identical. That anchor predates polling-aware auto-detection; the current detector skips a register-stable VCOUNT polling loop by waking it at scanline boundaries (see the A/B below), while an explicit `idleLoop` still forces an arbitrary address.

## ROM workload anchors (2026-12-15)

Pre-pass baseline (2026-12-15), measured with `zig build measure -Doptimize=ReleaseFast -- <model> <rom> <warmup> <frames>` on x86_64-windows (ReleaseFast, shared background load). Warm-up 60 frames then 600 measured frames (r94: 30 then 360); values are mean per-frame time, median of five alternating-order runs. These are public test ROMs and synthetic audio fixtures, not a commercial-game benchmark. The next step is profiling the largest gaps while keeping these anchors as regression targets.

| Workload | Model | Mean ns/frame | Approx. frames/s |
| --- | --- | ---: | ---: |
| GBA `irq/keyirq` | gba | 33,213 | 30,109 |
| GBA `obj/2d-wrap` | gba | 31,417 | 31,830 |
| GBA `blend/disabled-bg-semitrans-blend` | gba | 1,343,459 | 744 |
| GBA r94 startup (360 frames) | gba | 681,836 | 1,467 |
| GBA square audio fixture | gba | 42,269 | 23,658 |
| GBA FIFO audio fixture | gba | 51,427 | 19,445 |
| GB `dmg-acid2` | gb | 443,143 | 2,257 |
| GBC `cgb-acid2` | gbc | 444,295 | 2,251 |

All are well above real-time; the pass targets headroom and throughput rather than playability. The blend, GB/GBC acid2 and r94-text workloads are the first profiling targets; 2D-wrap and audio already lead the internal comparison and are not scheduled for optimization.
## Polling-idle and HALT-batching pass (2026-12-15)

Controlled A/B on the same ROM workloads (ReleaseFast, x86_64-windows; five alternating-order runs; mean per-frame time, median reported). Baseline is the pre-pass tree; current is the polling-idle/HALT-batching change.

| Workload | Before ns/frame | After ns/frame | Change |
| --- | ---: | ---: | ---: |
| GBA `blend/disabled-bg-semitrans-blend` | 1,354,347 | 63,269 | ~21× faster |
| GB `dmg-acid2` | 447,194 | 150,039 | ~3.0× faster |
| GBC `cgb-acid2` | 435,846 | 149,955 | ~2.9× faster |
| GBA r94 startup (360 frames) | 677,323 | 703,067 | ~4% slower (follow-up) |
| GBA `irq/keyirq` | 33,445 | 28,537 | ~15% faster |
| GBA `obj/2d-wrap` | 31,675 | 26,582 | ~16% faster |

The GBA blend visual fixture is dominated by a VCOUNT polling wait after the initial draw; the win comes from recognizing the polling loops and waking them at scanline boundaries (or on keypad input), not from changing PPU output. The GB acid2 win comes from allowing VBlank-only HALT batching when IE bit1 (STAT) is set but no STAT source is enabled in STAT. r94 startup is the one measured regression: its hot code is ordinary clear/copy loops and test timing loops. Replacing the linear failed-target cache scan with an O(1) direct-mapped cache helped, moving the idle state to the end of the GBA bus restored the hot field layout, and auto-probing now quiesces after 16 failed candidates before the first hit (reset/reconfigure restores it). `keyirq` is now ~15% faster and `2d-wrap` ~16% faster than the pre-pass tree; r94 is ~4% slower (down from ~5–7%), and further probe/CPU reduction remains the next target. Correctness in this tree: full core/aggregate tests, GBA suite 6,990/6,998, GBA cinema 3/3, GB suites unchanged and 3600-frame stability pass.
## Interpreting changes

- Do not compare a single run under different background load; alternate base/optimized binaries and report medians and ranges.
- Keep correctness checks in the same change: full unit tests, GBA BGR555 cinema and GBA Suite for core changes; Blargg sound for APU changes.
- Cold-path `@branchHint(.unlikely)` annotations mark cartridge/E-Reader device branches; they are code-generation intent, not a measured win.
- The SGB inline state tradeoff is intentional for now: it keeps `Core` allocation-free and snapshots self-contained. Revisit it together with a snapshot version bump if Game Boy memory footprint becomes a frontend concern.
