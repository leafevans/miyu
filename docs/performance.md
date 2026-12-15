# Performance anchors

[Miyu](../README.md)

This page records reproducible workload anchors for the emulation core. Run benchmarks with `-Doptimize=ReleaseFast`; a debug build is only useful for correctness.

```sh
zig build bench -Doptimize=ReleaseFast
zig build measure -Doptimize=ReleaseFast -- gba game.gba 60 600
```

## Host and baseline

Measured on `x86_64-windows` with Zig 0.17.1 `fast` mode, 60 frames per sample and 5 samples per anchor. The host was shared and its load varied (6–34%), so CV was 14–26% and min–max nearly 2×. Treat the numbers as order-of-magnitude anchors and use alternating A/B runs for regression decisions.

| Anchor | Median ns/frame | Range (7 independent runs) |
| --- | ---: | ---: |
| `gb` synthetic loop | 954,013 | 554,666–1,064,868 |
| `gbc` synthetic loop | 928,236 | 623,318–1,026,805 |
| `gbc_auto` synthetic loop | 855,953 | 618,420–1,122,760 |
| `gba` synthetic mode-3 loop | 643,233 | 495,423–823,785 |
| `gb HALT` scalar stepping | 678,918 | 606,768–910,060 |
| `gb HALT` batched `runFrame` | 103,373 | 86,620–173,190 |

Structure sizes: `GB/GBC=270568`, `GBA=726984`, `Core=726992` bytes.

The benchmark now also reports `gba frame + audio drain` so the cost of draining the 48 kHz ring can be compared with raw frame execution. `gb HALT batched` versus `scalar` measures scheduler/run-frame overhead when the CPU is idle.

## What the anchors cover

- synthetic GB/GBC instruction loop (CPU + timer + video + audio clock)
- synthetic GBA ARM loop with a mode-3 VRAM halfword store (CPU + PPU + video-cache invalidation)
- GBA frame plus stereo PCM drain
- GB HALT stepping through `step` versus batched `runFrame`
- core/machine byte sizes and build mode

External anchors such as `tools/measure` additionally report per-ROM frame time, PCM RMS/peak and an RGB555 digest; see [verification](verification.md). Planned anchors: GB/GBA APU-heavy ROMs, DMA/timer/cascade workloads, snapshot encode/decode latency and fixed real-ROM hashes.

## A/B example: GBA VRAM halfword write cache

`Gba.write16` previously split a normal VRAM halfword into two byte stores, so each write ran cache-page invalidation twice. The merged path (`VideoCache.vramWriteHalf`) writes both bytes and invalidates the shared 1 KiB page once. Base and optimized bench binaries were run alternately for 7 rounds on the same host; both used the current anchor program.

| GBA synthetic frame | Median | Range |
| --- | ---: | ---: |
| base | 484,345 ns | 476,733–496,315 ns |
| optimized | 444,641 ns | 441,940–450,805 ns |

That is an ~8.2% median improvement for a workload with one VRAM halfword store per loop iteration. Correctness was checked with `zig build test-core`, `zig build test -Doptimize=ReleaseFast`, the GBA BGR555 cinema set (3/3) and GBA Suite (6,986/6,998).

## Interpreting changes

- Do not compare a single run under different background load; alternate base/optimized binaries and report medians and ranges.
- Keep correctness checks in the same change: full unit tests, GBA BGR555 cinema and GBA Suite for core changes.
- Cold-path `@branchHint(.unlikely)` annotations were added for cartridge/E-Reader device branches; they are not expected to move the synthetic anchors measurably and serve as code-generation intent.
