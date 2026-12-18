# GBA performance roadmap (next session)

[Miyu](../README.md) · [Roadmap](roadmap.md) · [Verification](verification.md) · [Architecture](architecture.md)

**Baseline:** `main` at `3c9041a` (clean; includes the `fee0514` Debug stack fix and the `3c9041a` action bump; performance behaviour matches `e131019`). Accuracy work is paused. Work **directly on `main`**, commit small verified steps, and leave no extra worktrees or branches when done (the user works in Zed on the main checkout).

**Goal:** close part of the remaining gap to the reference emulator on the GBA workload without regressing the existing suites. Two candidate structural tracks are deliberately separated so either can be dropped independently if its benchmark gate fails.

> **2026-12-18 session outcome.** Track A's 1024-slice Thumb dispatch prototype was implemented, verified and **rejected on the benchmark gate** (+8.2% slower paired on Mercury; reverted). Fresh profiling on the `3c9041a` baseline puts the remaining per-frame cost in per-event `tick`/`advance` and DMA/HALT `servicePending` work plus mode-0 text composition and audio, not in Thumb dispatch or fetch bookkeeping; Track B's coalesced-fetch premise was therefore not pursued. Detailed A/B numbers, call counts and ablations are in [verification.md](verification.md); the original plan below is kept as the experiment log. Next levers: multi-layer `composeText`, `tick`/`advance`/DMA/HALT event overhead, then the GB phase.

## Current numbers and environment

- Quiet-host anchor: Miyu **~1.13–1.25 ms/frame** (`宝可梦水银.gba`, HLE boot, 48 kHz audio drained, CPU time, 1200–1500 frames); reference libretro core **~0.41 ms/frame** on the same quiet-host conditions (shared-host-load runs have been much noisier: Miyu ~3.3 ms vs the reference core ~0.9 ms; always use paired A/B on the same run).
- Miyu executes roughly **46k instructions/frame** (about 27k ARM + 19k Thumb before recent fast paths). Earlier region/profile split: CPU/interpreter ~75%, audio+PPU tick ~20%, `servicePending` ~5%; treat these as starting hypotheses, re-profile on the new baseline.
- ROMs now live under **`.zig-cache/Game/`**: `宝可梦水银.gba` (32 MiB benchmark ROM), `balatro-gba-v0.3.1.gba`, `koro.gbc`. Benchmark scripts are in the ignored `.cache/root-notes/` (`ab_dll.py`, `bench_dll.py`, `bench_mercury.py`); pass `--rom '.zig-cache\Game\宝可梦水银.gba'` (or update their local default; do not commit scripts unless useful as a documented tool).
- Useful baseline DLLs in `.cache/root-notes/`: `miyu-3c9041a.dll` (current main; built after `fee0514`), `miyu-e131019.dll` (pre-fix anchor), `miyu-a930e06.dll` (before the straight-line refactor), `miyu-before-iwramfetch.dll`/`miyu-with-iwram.dll` (earlier anchors), plus the rejected Track A build (`miyu-A1-v2.dll`). All are ignored and local; rebuild one if missing.
- The cached reference emulator source is under `.zig-cache/` (read it to understand the design; implement independently, do not copy code). Start with `src/arm/arm.c` (`ThumbStep`), `src/arm/isa-thumb.c` (`_thumbTable[0x400]`), `src/arm/decoder-thumb.c`, and `src/gba/memory.c`/`gba.c`.

## Invariants and gates (both tracks)

1. **No accuracy changes.** Accuracy work is paused; preserve all observable timing/IRQ/DMA/prefetch behavior. Snapshot v1 wire layout must not change; new state is transient and excluded (update the GBA field-count compile check in `src/snapshot.zig` only for transient Gba fields, never serialized fields).
2. **Test gate before every commit:**
   - `zig build test-core --summary all` → **401/401**
   - `zig build test --summary all` → **1077/1077** (Debug)
   - `zig build test -Doptimize=ReleaseFast --summary all` → **1077/1077**
   - `zig build test-libretro`, `zig build c-abi-smoke`
   - `zig fmt --check build.zig build.zig.zon src`, `python tools/format_c.py --check`, `ruff check tools`, `ruff format --check tools`, `git diff --check`
   - Keep tests green at each commit; do not merge a track with failing tests even if faster.
3. **Benchmark gate:** paired A/B against the previous main DLL using `.cache/root-notes/ab_dll.py` (CPU time, alternating A/B, 1200–1500 frames, ≥5–6 repeats; report median and direction counts, not a single point). Host load varies sharply; require consistent direction plus median gain. Target for either track: **≥5% overall** vs `e131019`; a clean structural win of ≥3% can be kept if tests are green and the code is simpler, otherwise revert.
4. **Revert discipline:** commit or discard experiments promptly. Do not leave abandoned worktrees/branches; the user's Zed checkout is `main`. If a worktree is unavoidable, merge/delete it before handoff and tell the user.
5. **No new user questions/approvals.** Make the call from measurements; final report in Chinese with commit IDs, tests, benchmark medians and what was reverted.

## Track A — true Thumb table-driven handler prototype (do first)

### Why

Miyu's `thumb()` in `src/cpu/arm7tdmi.zig` is a large `switch (group)` (`group = opcode >> 11`) plus inner switches. The reference emulator uses `_thumbTable[opcode >> 6]` (1024 entries) with one generated handler per high-10-bit slice; each handler receives the raw opcode and decodes only the low 6 bits/fields it needs, avoiding a common decode prologue and the big switch. Previous attempts that added a **per-PC decoded-field cache** (operands cached in a direct-mapped array) did not show a repeatable gain and were reverted: cache lookup/TLS/memory traffic cancelled the saved bit extraction, and the ARM ALU fast path is already lean. Do **not** retry that operand cache; implement real dispatch/handler specialization instead.

### Current code map

- `src/cpu/arm7tdmi.zig`: `thumb()` (~line 750), `arm()`, `stepMode()`; `inline fn thumb/arm`; timing wrappers at the bottom of `src/gba/timing.zig` (`Timing.View.fetch`, `beginFetch`, `executeMode`/`finishInstruction`).
- `src/gba.zig`: `runInstructions` and `runStraight` (straight-line ARM/Thumb batching, manual ARM fetch exists in the current refactor; Thumb currently goes through `executeCpu`).
- `src/gba/timing.zig`: `fastIwramArm`, `fetch`, `beginFetch`, `beginPipe`, `access`, RAM fast helpers.

### Design options to prototype (in order)

**A1. Comptime-generated 1024-way dispatch in the generic `thumb()` (lowest integration risk).**

- Test what Zig 0.17 supports for `inline` switch prongs / comptime-generated prongs. If `switch (o >> 6) { inline 0...1023 => |i| ... }`-style dispatch compiles, generate one inlined specialized handler body per high-10-bit slice via a comptime function. If not, check in a generated Zig file from a small local generator (or hand-group ranges by top bits but ensure dispatch is on 1024 entries) and wire a build step or a documented regeneration command.
- Keep `Timing.View` calls unchanged: handler receives `s: *Cpu, bus: anytype, o: u32, pc: u32` and returns the same `!u8` cycle count as the current `thumb`. Fetch/refill/execute post-processing remains in `Timing.View`.
- Start with a **dispatch-only** prototype that routes every entry to the existing per-group logic (or a faithful copy of it): measure code-size/compile-time and make sure the baseline is not regressed. Then move hot formats one by one.
- Hot Thumb formats from the earlier histogram (600 frames, approximate counts): shifts groups 0–2 ~2.34M; ALU group 8 ~1.8M; immediate load/store 12–17 ~1.55M; add/sub group 3 ~1.68M; branches 26–28 ~1.6M; misc 4–7 ~0.4M; push/pop 22–23 ~0.41M. Low 6 bits and operand fields differ per format; specialize handlers so they load only the needed registers and emit the same cycles.

**A2. Per-bus function-pointer table** (only if A1's switch is not enough or code size is problematic).

- `Bus` is a generic type (`Timing.View(Self)`); function pointers cannot be generic. Options: instantiate a table per bus type (`Table(comptime Bus: type)`), with non-generic handler functions specialized for `*Cpu` and the concrete View type, or a small erased interface. Avoid per-instruction indirect-call overhead that cancels the gain; benchmark both.
- Avoid circular imports: `arm7tdmi.zig` currently imports only `std`; a concrete GBA View table may need a small adapter in `gba.zig`/`timing.zig` or a `comptime Bus` template in `arm7tdmi.zig`.

**A3. 1024-entry format table with compact handler classes** (fallback if full codegen bloats i-cache/compile time).

- Table maps `opcode >> 6` to a compact format/class; a switch over classes dispatches to ~15–25 comptime handlers that decode the low bits. This keeps the 1024-entry lookup while sharing handler bodies where formats are identical; measure code size.

### Execution checklist

1. Copy current `zig-out/bin/miyu.dll` to `.cache/root-notes/miyu-e131019.dll` if missing; verify `main` clean and `zig build test-core` green.
2. Add a temporary (ignored/uncommitted) opcode histogram or use the existing profile notes to confirm which Thumb high-10-bit entries dominate on Mercury; do not spend time optimizing cold formats.
3. Build A1 dispatch skeleton behind a comptime switch (e.g. `const use_thumb_table = true`) so it can be toggled off for A/B and bisect; keep old `thumb()` fallback intact until all hot formats are covered and tested.
4. Move groups in this order, running `test-core` after each: shifts 0–2 → ALU 8 → immediate load/store 12–17 → add/sub 3 → branches 26–28 → miscellaneous 4–7/22–23. Preserve exact PC (`pc` argument = instruction + 4), `ldm_glitch`, flag/carry and internal-cycle behavior.
5. Benchmark each meaningful step vs the previous committed DLL; keep only steps that are neutral-or-better and commit at green checkpoints. Final benchmark vs `e131019`; if <3% or tests fail, revert the track (or keep only the cleanest sub-step that passes the gate).
6. Update `CHANGELOG.md` and `docs/verification.md` with measured paired medians and what was tried/reverted.

### Files/risks

- Touch: `src/cpu/arm7tdmi.zig`, optionally new `src/cpu/thumb_handlers.zig` (generated or hand-written), `src/gba/timing.zig`/`src/gba.zig` only if dispatch integration requires it, `build.zig` if a generation step is added, docs.
- Risks: Zig comptime/codegen blow-up; instruction-cache pressure from 1024 duplicated bodies; incorrect handling of PC-relative loads, `BL`/`BX`/`BLX` register forms, high-register ALU, push/pop, undefined/glitch encodings; forgetting internal cycles in handlers; snapshot unchanged.

## Track B — move per-instruction fetch/timing bookkeeping toward event boundaries

### Why and what is already done

Miyu's `Timing.View` charges exact fetch/data timing per instruction (pipeline/prefetch credit/WAITCNT/access/internal cycles). That precision is the main structural difference from the reference emulator's fixed handler cycles plus coarse event scheduling. Already landed optimizations on `main`: IWRAM/EWRAM combined billing RAM helpers; IWRAM sequential ARM fetch fast path (direct pipe advance, ~3–5%); straight-line ARM/Thumb batch keeping cycles/pending local and skipping idle gates; inline idle/service gates; RAM fetch timing; ARM AL/S=0 fast paths. Do not redo these.

### Candidate approaches (profile first; keep exact semantics)

**B1. Coalesce sequential instruction fetch timing inside straight-line batches.**

- In straight-line segments with only sequential Game Pak IMEM fetches (no IO/data barriers, prefetch credit in steady state), the per-instruction fetch timing/credit update may be computable in aggregate at segment end (or in small chunks between data accesses) while preserving every observable cycle and prefetch-credit boundary. Model: `Timing.fetch`/`cost`/`idle` in `src/gba/timing.zig`; `runStraight` in `src/gba.zig`; branch/refill boundaries remain exact.
- Must preserve: WAITCNT first/sequential waits, 128 KiB bank boundary, prefetch credit limit (`8 * seq_wait`), crossing 32 MiB region, DMA takeover, timer/IRQ/edge deadlines (`deadline` may split); any data access/IO/barrier flushes the batch. Fall back to current per-instruction path whenever the state is not the simple sequential case.
- Tests likely affected: prefetch/branch/DMA/IRQ timing integration tests and core ARM/Thumb timing probes. Keep a toggle for bisecting and a fallback; compare against reference hardware-test corpus if time allows (accuracy not actively targeted, but no known pass may regress; at minimum local suite green).

**B2. Fetch fast path for Thumb ROM (carefully, not the naive attempt).**

- Previous `fastRomThumb` attempt (inline in `View.fetch`, roughly copying `timing.fetch` arithmetic) measured **~+5.5% slower** in all pairs and was reverted. Do not repeat it blindly. First measure why (code bloat from inlining into `executeMode`/runStraight, branch-predictor layout, or timing mismatch changing instruction mix). If retried: keep the fast path small/noinline-outside-hot-code, or integrate it with the new handler dispatch in Track A; A/B against baseline and check instruction-count parity with a counter to catch timing changes.

**B3. Reduce non-fetch per-instruction overhead in the normal loop.**

- The straight-line loop already skips idle before/after gates when quiescent; the remaining normal loop (branches, loop entries, probe active) still pays `idle.beforeFast/afterFast`, `commitIrqGather`, `span/deadline` checks. Profile whether normal-loop instructions are a meaningful share after Track A; if yes, consider a smaller fast tail path (not another duplicate loop) with the same exact semantics.

**B4. Event-granularity experiments (optional, higher risk).**

- Only if B1/B2 show the fetch layer is still dominant: prototype moving timer/scanline/audio/PPU tick work to event boundaries (`Gba.tick`/`nextEvent`/`advance` in `src/gba.zig`) or reducing `nextEvent` work for common timer states. Accuracy is paused; preserve existing tests and snapshot. Timebox this; do not change timing model semantics without measured evidence.

### Profiling first (required)

1. Build a scratch instrumentation copy (ignored worktree is fine, remove before handoff) using QPC or counters around: `runStraight` vs normal `runInstructions`; `Timing.View.fetch`/`beginFetch`/`access`; `Gba.tick` (`advance`, audio tick, `Video.draw`, timers); `servicePending`. Record instruction counts (ARM vs Thumb, straight vs normal) on Mercury at `e131019`.
2. Confirm where the remaining ~1.2 ms/frame goes before changing timing. If fetch bookkeeping is <10–15% of total, Track B is unlikely to reach the 5% gate; stop and keep the accurate model.
3. Commit only measured wins; keep the fallback path and snapshot/ABI invariants.

### Files/risks

- Touch: `src/gba/timing.zig`, `src/gba.zig` (`runStraight`, `tick`, `advance`, `nextEvent`, `access`), `src/cpu/arm7tdmi.zig` if fetch API changes; docs.
- Risks: subtle timing regressions in WAITCNT/prefetch/DMA/IRQ/serial/timer edge cases; snapshot and ABI must stay unchanged; timing tests are the safety net. The straight-line batches currently split at `deadline` and barriers — preserve that boundary exactly.

## Recommended order for the new session

1. **Setup & baseline** (15 min): verify clean `main` at `e131019`, ROM path `.zig-cache/Game/宝可梦水银.gba`, build/copy baseline DLL, run `test-core`, `ab_dll` smoke.
2. **Track A prototype** (timebox ~2–3 hours): A1 dispatch skeleton → hot formats; benchmark vs baseline at each checkpoint; keep/revert per gate. If A yields ≥3–5%, commit; if not, record negative result and revert.
3. **Profile & decide Track B** (timebox ~1–2 hours): QPC/counter profile; if fetch/timing share supports it, prototype B1 (coalesced sequential fetch timing) or B2 (careful Thumb fetch); otherwise stop GBA performance and move to GB suites.
4. **Docs & handoff**: update CHANGELOG/verification, commit/push, confirm only `main`, no leftover worktrees/branches; Chinese summary with commit IDs, tests, A/B medians, and rejected ideas.

## Later: GB test suite and performance (after GBA)

The user explicitly wants the GB test suite and GB performance work next, after GBA:

- Inventory local GB/GBC tests and ROMs in `.cache/` and `.zig-cache/Game/` (`koro.gbc` is present); record a fresh **pass/fail baseline** and runner command before any changes (existing roadmap baseline: 153 pass / 61 fail / 22 unsupported across GB suites; do not assume it is current). Use core/CLI suite harness and preserve per-ROM config/model routing; run headless and record exact commands.
- Build a paired GB performance benchmark (CPU time/frame, audio drained, same host conditions) using the same A/B methodology (`ab_dll.py --rom ...` or a GB-specific harness). Compare against the same reference libretro DLL if it exposes GB core; otherwise record baseline numbers and ratios later. Profile GB CPU/PPU/audio shares before optimizing; apply only structural changes that keep the GB baseline and tests green. Accuracy remains paused unless a concrete regression/compat issue is chosen.

## Quick reference

- Build: `zig build -Doptimize=ReleaseFast` (installs `zig-out/bin/miyu.dll`).
- Paired benchmark: `python .cache/root-notes/ab_dll.py --a .cache/root-notes/miyu-e131019.dll --b zig-out/bin/miyu.dll --rom '.zig-cache\Game\宝可梦水银.gba' --frames 1200 --warmup 120 --repeats 6`.
- Tests: `zig build test-core --summary all`; `zig build test --summary all`; `zig build test -Doptimize=ReleaseFast --summary all`; `zig build test-libretro`.
- Current key commit history: `e131019` straight-line ARM/Thumb refactor; `a930e06` straight-line ARM + RAM data fast path; `6f42d49` IWRAM fetch fast path; `c3f690d` audio/PPU/fetch cleanup; `b4ff747` Thumb load/store specialization; `d1c675a` interpreter/idle/audio batch; `2ee1fd7` RAM/pipe fast paths.
