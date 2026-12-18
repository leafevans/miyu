# Roadmap

[Miyu](../README.md) · [Verification and formats](verification.md) · [Architecture](architecture.md)

**Focus (2026-12-18):** Accuracy work is paused with the GBA and GB baselines below recorded; per-pass evidence lives in [verification.md](verification.md). The active workstream is structural GBA performance; GB performance and the desktop app (M4) follow. External suites are diagnostic, not a full-pass target. **Baseline also lacks / not compared** marks items that are not capability gaps.

## Milestones

| # | Milestone | Scope | State |
| --- | --- | --- | --- |
| P1 | GBA performance | Per-event overhead, then interpreter/event architecture; GB performance | Active (2026-12-18) |
| M1 | Accuracy polish | GBA/GB hardware-test passes; full SPC700/DSP S-APU; optional hook/surface work | Paused (2026-12-17) |
| M4 | Desktop app | Native app on the C ABI; not compared | Planned |
| M5 | Developer workflow | Interactive CLI debugger, richer conditions | In progress |
| M6 | Ecosystem | Lua, cheats/search, formats, Python bindings, GameCube JoyBus | Backlog |

## GBA performance (active)

**Baseline and method:** `宝可梦水银.gba` (HLE boot, 48 kHz audio drained, CPU time) is the primary workload; `balatro-gba-v0.3.1.gba` is the second workload (title motion cadence and frame-hash parity). Quiet-host references: Miyu ~**1.26 ms/frame** at `a16fa63`, reference libretro core ~**0.41 ms/frame**. Host load is noisy; only paired A/B on the same run is trusted. `tools/benchmark.py` measures one or two installed C ABI libraries (`--a`, optional `--b`, `--rom`); local ROMs live under `.zig-cache/Game/`.

**Landed 2026-12-18 — per-event pass:**

- `0360730` **DMA middle-beat burst** for plain RAM/VRAM/OAM/palette endpoints (first/final beats, IO/ROM/glitch endpoints stay on the exact `Dma.step` path) plus **quiet-HALT/idle wide tick** to the next event (u16 `nextEventWide`/`tick`/`advance`, audio/timers/RTC widened): paired Mercury A/B **−5.0%** vs `a16fa63` (1.260 → 1.198 ms/frame); DMA service rounds 1033 → ~150 per frame.
- On top: `runUntil` deadlines and the DMA burst limit widened from 255 cycles to the next event (`Batch.pending`, `Dma.tick`, `deadline` u16): **−2.6%** for deadlines (1.219 → 1.188), wider burst within noise; absolute **~1.18 ms/frame**, cumulative **~−6–7%**.
- Accuracy unchanged: `balatro-gba-v0.3.1.gba` title motion median **0.699** vs reference **0.708**, frame 720 SHA-256 unchanged; `test-core` **402/402**, full Debug/ReleaseFast **1079/1079**.
- Evaluated and rejected (dispatch shape): 1024-slice comptime Thumb handler dispatch **+8.2% slower** (6/6 pairs); its out-of-line variant +8.8%; the reference-style 1024-entry function-pointer table **+1.1% slower** (14 pairs, core 402/402, reverted). The existing switch decoder is inlined into straight-line execution, so indirect calls lose more than the decode switch saves. Fetch/coalesced-fetch bookkeeping is not the main lever either.
- **Block-loop continuation (kept, 2026-12-18):** `runStraight` now runs through safe branches/calls/returns without returning to the regular loop (still calling `idle.afterFast` and falling back when the idle probe is active or the target is a loop entry): paired Mercury A/B vs `e883652` **−4.4%** (1.293→1.237 ms/frame), core 402/402, full Debug/ReleaseFast 1079/1079, Balatro frame 720 hash unchanged. This is the first block-executor step.
- **Predecoded block cache v1 (kept, 2026-12-18):** Thumb basic blocks are predecoded to 8-byte ops and executed as chained blocks (fetch/timing modelled inline, per-64-byte-line SMC generations, lazy heap cache, snapshot wire unchanged, Lua WRAM writes invalidate): paired Mercury A/B vs `4c871dd` **−5.2%** (1.203→1.141 ms/frame, 7/8 pairs), `test-core` 403/403, full Debug 1081/1081, ReleaseFast all steps pass, Balatro frame 720 hash and motion unchanged. ARM, push/pop, LDM/STM, BX, SWI remain baseline; block-level deadline settlement included (barrier inline-settlement trial reverted).
- **ARM block-cache extension (evaluated, rejected 2026-12-18):** covered ARM DP/memory/multiply/halfword transfers and nearly eliminated fallbacks, but was net slower (all-ARM **+5.2%**, Thumb+ROM-ARM +0.4%, Thumb-only +1.4% vs fdefae0) because baseline ARM is fully inlined with `fastIwramArm` fetch while cached ARM pays generic fetch/bookkeeping. Reverted; fdefae0 remains kept. Hit/miss data in verification.md.
- **Current next action:** block-cache interpreters are near their ceiling (Thumb-only −5.2%, ARM extension negative). The remaining ~2.8× gap needs native code generation / dynarec (x64 first, interpreter + Thumb cache as fallback) or a specialized inlined ARM fast path; dispatch-only handler tables and generic ARM caching are closed.

**Where the remaining time is:** after batching, interpreter + straight-line execution is **~60–70%**, `tick`/`advance` ~20% (including real audio/timer work), `servicePending` ~4%, `runUntil` loop ~10%. Per-event batching is near its ceiling: call counts roughly halved, wall gain ~6–7%. The next workstream is the execution model itself.

**Next architecture workstream (in order of scope):**

1. **Fixed-cycle handler table + coarse event scheduling.** Replace per-instruction fetch/decode and per-instruction timing accounting with **decoded blocks + a handler table**; handle events only at **HBlank / VBlank / timer / DMA boundaries**. Dispatch-only table variants were rejected; revisit the fixed-cycle idea only as part of whole-block execution.
2. **Block cache / pre-decoded block execution.** Cache basic blocks as compact **operation sequences / function pointers** to cut decode and switch overhead.
3. **Native JIT / dynarec (x64 code generation).** Highest performance ceiling, largest engineering effort and the hardest to keep cross-platform; only after the two steps above are measured.

<details><summary>原始方向（用户原文，2026-12-18）</summary>

> 固定周期 handler 表 + 粗粒度事件调度：把逐指令 fetch/decode 和每指令 timing 记账换成“解码块 + handler 表”，事件只在 HBlank/VBlank/timer/DMA 边界处理；或者 块缓存 / 预解码块执行：基本块缓存成紧凑操作序列/函数指针，减少 decode 和 switch；再往上才是 native JIT / dynarec（x64 代码生成），收益上限最高但工程量最大、跨平台最难。

</details>

**Invariants and gates:** preserve all observable timing/IRQ/DMA/prefetch behaviour and the snapshot v1 wire layout; paired A/B on Mercury (plus Balatro parity) before keeping a structural change; `zig build test-core`, full Debug/ReleaseFast, `zig build test-libretro`, `zig build c-abi-smoke`, `zig fmt --check`, `python tools/format_c.py --check`, Python tools checks; work directly on `main`, small verified commits, no extra worktrees or branches. The cached reference source under `.zig-cache/` is for understanding the design only; implement independently, do not copy code.

## M1 — accuracy queue (paused 2026-12-17)

Baselines and open items only; per-pass OCR totals, pixel residuals and harness notes are in [verification.md](verification.md). No further accuracy work is scheduled before M4.

- **GBA external hardware-test corpus (local, not CI):** after pass 3, OCR `All tests passed` totals are jsmolka **8/13**, alyosha **66/136**, png183 **29/60**; `mgba-suite` r94 remains a separate diagnostic baseline. Remaining priorities: prefetch/DMA/IRQ/internal-cycle timing family (DMA HBlank pause phase and start-delay, `haltcnt`/`irq-delay`, mode-2 HBlank re-trigger, PPU VRAM/OAM access stalls); AGBEEG Cartridge/DMA rows; undefined/predictable ARM branch quirks are not hard gates. Do not tune to failures the reference itself exhibits; validate save kinds/RTC before trusting marginal deltas.
- **GB external baseline (local, 2026-12-18 pass 4):** blargg **41/41**, mooneye-gb **99 pass**, SameSuite non-APU **6/6**, SameSuite APU **59/70**; total **205 pass / 9 fail / 22 unsupported** of 236, with every remaining fail in APU advanced cycle-alignment cases (4 winnable: `sweep`, `sweep_restart`, `sweep_restart_2`, channel-4 `freq_change`; 5 revision-specific fixtures the CGB-E reference build also fails); both acid2 image regressions are RGB-exact. Reference comparison on SameSuite APU: cached prebuilt reference libretro core 6/70, local reference-source build (CGB-E) 63/70. Next APU priorities: finish the CGB-E sweep state machine without regressing blargg cgb_sound sweep/overflow tests (sweep test passes on originals with the prototype; restart cases remain 22/9 mismatches) and channel-4 NR43-write/counter-selector glitches.
- **Other remaining work:** full SPC700/DSP-level S-APU (current PCM is envelope + wavetable; no SGB sound CPU); optional hook-active performance; optional surface work (hook lists beyond eight, zip archives, frontends).

## M4 — desktop app

Native UI on the C ABI owning video/audio/pacing/input/menus/states/rewind; not compared. Follows the GBA performance/accuracy work.

## Python bindings / host backlog (real gaps)

Thin `ctypes` layer; event callbacks/AV stream; public memory-block, register-metadata, layer and audio-channel enumeration; asynchronous stepping.

## M5 — developer workflow (debugger)

Interactive CLI debugger (**real gap**), access-log export, more condition operators/GDB-side conditions, targeted DMA/PPU watchpoints, optional desktop panels. Reverse execution and DWARF/CFI are baseline-absent.

## M6 — ecosystem and other queues

- **Lua (M6):** file/slot state, `C.WATCHPOINT_TYPE`, `script.dir`/`script.path`, `load` name, lifecycle events; typed model/LuaJIT, `socket`/`input`/`canvas`, debugger objects; memory metadata; extdata-preserving state buffers (**real gaps**); JSON-ish storage limits are not compared.
- **Cheats/search (M6):** runtime-only conditional ROM patches via the hook path (**real gap**); strings/guess/alignment/block search plus CLI/Lua.
- **Config/logging:** broader INI key coverage beyond the currently documented keys.
- **Formats/tooling (M6):** optional native video/replay log, archives (zip is a real gap), GBX writer, PNG state output, CI reports and more fixtures, headless frontend smoke harness.
- **Link (M6):** GameCube JoyBus TCP transport (**real gap**); configurable ports; UART/JoyBus/printer hooks on `Core`; GBA link remains instruction-interleaved.

## Gates and boundaries

Keep `test-core`; full Debug/ReleaseFast runs (totals from the latest run); `zig build regress` (both GB image-regression digests); the GBA suite baseline; GBA cinema regression; GB timing/audio/CGB sets at recorded baselines; 3600-frame stability; `zig fmt --check`; link/name checks; CI on macOS, Ubuntu and Windows; differential probes. `tools/test_cli_cheats.py` covers CLI patching/hooks. Performance changes follow the paired A/B gate above and record results in [verification.md](verification.md).

**Boundaries:** mid-line raster and wireless/RFU are not modelled (baseline likewise); foreign savestates/PNG state/extdata/`.mvl`/frontend config, XPS, archives and full typed Lua models are out of scope; one RTC layout.
