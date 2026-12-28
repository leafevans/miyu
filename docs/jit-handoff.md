# Miyu GBA JIT 续作交接（2026-12-27）

> **阶段 11 结果（2026-12-27）**：已把 JIT 扩展为整块 IWRAM ARM（DP、MUL/MLA/长乘、单字/半字 RAM 传输、MRS/MSR、B/BL），并在 `runArmSpace` 顶部直接命中，`jit.active = true` 在 ReleaseFast/Windows x86-64 默认启用；WAITCNT 未开 prefetch 时 `runArm` 走 comptime 无 JIT 版本（Balatro 等不受影响）。负缓存、32B 4096 项缓存、4 行 generation、inline hit + out-of-line `compileBlock`；条件码改为直接 `bt`/`jcc` 跳过。FireRed 21 对配对中位 **0.8835（−11.6%）**、几何 **0.8733（−12.7%）**；相对参考核心 15 对中位 **1.255×**、min **1.568×**（阶段 6 基线 1.478×/1.757×），min ≤1.5× 仍差约 5–15%。五窗口 trace、FireRed/Mercury 1800 verify、Balatro 0–2499 音视频、244/244 语料、Debug/ReleaseFast 全量测试与 Ruff/fmt 均通过，详见 `docs/verification.md` 的 Stage 11 行。下一步优先 Thumb JIT（FireRed 采样约 37% 在 `runThumb`）与 ARM 块间分派/代码生成余量。

> **阶段 12 结果（2026-12-27）**：已实现并验证 ROM Thumb JIT 实验（差分测试、负缓存、跨 32 MiB bank 访存保护、SMC 回退、统一代码池回收），但 9 对 FireRed 配对中位 0.5382 vs 阶段 11 的 0.5208 ms CPU/frame（B/A **+3.3%**，9/9 对更慢），未达到收益门槛，已按失败实验约定移除；当前树只保留 ARM JIT 的 per-cache 代码池释放/回收、发射缓冲溢出保护与 prologue/epilogue 去重。最终 ReleaseFast 15 对 B/A 中位 **1.000**，FireRed 1800 帧与 Balatro 300 帧 `--verify` PASS。下一步做 Thumb JIT 需先解决块入口/代码生成开销（对齐 interpreter 的短块与 credit 状态），不要在未配对测量前合入。

> **阶段 12 最终（2026-12-28）**：在清理后的 ARM JIT 上保留三项改动：放宽 `steady` 入口（IWRAM 取指两种状态均为 0 周期，非 steady 取指清零 credit 并恢复 steady）；JIT 直接读 Game Pak ROM（非末尾 load 指令，支持字/半字/字节/有符号与 ARM 未对齐旋转、编译期 bank wait、`rom_len` 边界和 GPIO/AgbPrint 窗口，越界仍回退）；内存访问运行时预算检查（静态块界只含非访存指令，访存前用 `Env.remaining` 检查实际成本+剩余静态上界）。同时修正 ARM/Thumb 快速路径与 JIT 的 AgbPrint 窗口判断为地址低 24 位（与总线一致），消除 32 MiB ROM 镜像读取的大批保守回退：FireRed 零周期 JIT bail 由 183 万降至 1.8 万、快速路径解释 ROM 读由 246 万降至 4（1920 帧）。门禁：五窗口 trace 计数一致（FireRed `15557737591343626601`/`1227020`、`827453314931428452`/`5837393`；Mercury `7771628958178535617`/`2024770`；ARM/Thumb 微基准哈希不变；FireRed/Mercury 新哈希由同树 CPU/定时器准确性修复引起，Windows 与 WSL Linux 完全一致）；FireRed/Mercury 1800 帧 `--verify` PASS；Balatro 0–2499 音视频与 stage8 基线一致；244/244 语料对同树基线 `.cache/miyu-s12-cur.dll` PASS；Windows/WSL 的 Debug/ReleaseFast `test`、`test-core`、`test-libretro`、8 个 Python 测试、Ruff、compileall、`zig fmt --check`、`bench` 全部通过。性能：FireRed 21 对 vs `.cache/miyu-s11-final6.dll` 配对中位 **0.9002**、几何 **0.8874**；同期 A/A 中位 1.000、几何 0.9974；同树隔离 vs `.cache/miyu-s12-cur.dll` 21 对中位 **0.9016**、几何 **0.9003**（0.5295→0.4774 ms）；Balatro 9 对 vs 同树基线中位 1.000（prefetch 关闭时中性）；对缓存参考核心（0.11-199）15 对 Miyu/reference 中位 **1.170×**、几何 1.190×、min **1.082×**（max 1.528×），FireRed min ≤1.5× 目标达成（阶段 11 为 1.255×/1.568×）。

> **阶段 13 结果（2026-12-28）**：基线 `7f99ea2`。只改 `src/gba/fast.zig`：(1) IWRAM ARM 在 prefetch 关闭时也走 JIT 特化（`runArm` 固定 `allow_jit=true`，`jit_ready` 不再要求 prefetch）；Balatro 9 对中位 0.978/几何 0.9771（9/9 更快），FireRed 中性（几何 1.0039）。(2) `runThumb` ALU 信用路径按 ROM limit 段缓存 `seq_wait`/上限/bank 边界并简化信用算术（FireRed 9 对中位 0.9814/几何 0.9791；Balatro 中位 0.9892/几何 0.9825）。(3) `thumbFetch` 同样简化（FireRed 几何 0.9914、Balatro 几何 0.9939、微基准中性）。回退实验：Thumb 稳态/零信用循环拆分（FireRed 几何 1.018）、ROM 取指去边界检查（FireRed 11 对几何 1.034）、last-block JIT hint（FireRed 几何 1.025）、JIT prologue/epilogue liveness（FireRed 几何 1.011）；均记录在 `docs/verification.md` Stage 13 行。最终：FireRed 21 对 vs `s13-base` 配对中位 **0.9811**、几何 **0.9937**（A/A 中位 1.000、几何 0.9971）；Balatro 9 对中位 **0.9782**、几何 **0.9819**；对参考核心 15 对 Miyu/reference 中位 **1.1401×**、min **1.0784×**（max 1.3571×）。目标（FireRed/Balatro ≥5%）未达到（各约 −2%），但改动全部门禁通过：五窗口 trace 哈希/计数与阶段 12 完全一致（Windows 与 WSL）、FireRed/Mercury 1800 帧 verify PASS、Balatro 0–2499 音视频一致、244/244 语料（对 `s13-base`）、Windows/WSL Debug/ReleaseFast `test`/`test-core`、`test-libretro`、8 个 Python 测试、Ruff/compileall/fmt、`zig build bench`。Balatro 剩余 JIT 负查找 47% 为 DP 写 PC、43% 为 LDM/STM，约 20% 时间在 `single=true` 通用解释器（420 帧 82 万次 single 调用）；这些是后续阶段方向。

> **阶段 14 结果（2026-12-28，无代码保留）**：基线 `1c77618`。复测 Balatro（420 帧）：负 JIT 查找 942,735 中 LDM/STM 406,417、BX/其他 rd=15 441,678（DP 写 PC 为 0）、其他 94,640；`single=true` 2,289,648 次调度由 IRQ 窗口主导（irqDelay 813,727、irqPending 820,782、irq_inflight 150,836；dma.ready=0、multicart=0）。尝试在 JIT 支持 BX：Balatro 9 对中位 1.1285/几何 1.1312（慢 13%）；仅允许 BX 作块终结指令（BX 起始 PC 保持负缓存）仍中位 1.0843/几何 1.0888（慢 8.8%）；测试/verify/音视频均正确但性能负收益，已全部回退，代码树保持 `1c77618`，阶段 13 的性能与门禁继续有效。后续 Balatro 需要 LDM/STM（含 `pop {pc}` PC 列表）JIT 支持、Thumb interworking BX 处理，或让 fast lane 安全覆盖 IRQ `single` 窗口。
> **阶段 15 结果（2026-12-28，已回退）**：基线 `e19644b`（代码树 = `1c77618`）。针对阶段 14 量化的 `single=true` IRQ 窗口做单变量实验：(1) 将 `single` 收窄为仅可交付 IRQ（pending 且 CPSR.I=0、IME≠0）或 `irq_inflight`/`irq_unmasked`/DMA/multicart 时单步，Balatro 9 对中位 1.0169/几何 1.0207（慢 2.3%，因 fast lane 入口仍拒绝 `irq_delay != 7`）；(2) 进一步把 `fast.zig` 两处入口守卫（`runArmSpaceImpl` 约 542 行、`thumbEntryOk` 约 1422 行）改为 `bus.irq_delay != 7 and bus.irqDeliverable(cpu)`（新增 `irqDeliverable` 辅助）：Balatro 15 对中位 0.9832/几何 0.9859（−1.5%），FireRed 21 对中位 1.000/几何 1.0063（A/A 几何 1.0062，中性），对参考核心 15 对 Miyu/ref 中位 1.1277×、min 1.0614×。五窗口 Debug trace 哈希/计数与基线完全一致，FireRed/Mercury 1800 帧 verify、Balatro 0–2499 音视频一致、Windows 测试全部通过；但 244 语料对 `s14-base` 仅 238/244，6 个 IRQ/DMA 周期敏感 ROM 失败（`Internal_Cycle_DMA_IRQ_Br_pre`、`_nop_IWRAM`、`_ST_p3`、`alyosha/irq/IRQ_sub`、`IRQ_sub_slow`、`png183/irq/IRQ_sub`）。说明放宽 IRQ 调度会改变可观测的 IRQ 投递时序（五窗口 trace、verify 与音视频对比均不足以捕获），已全部回退，代码树保持 `e19644b`；后续不要再仅凭五窗口 trace/verify 判断 IRQ 语义，必须跑满 244 语料（尤其 IRQ/DMA 子指令测试）。
> **阶段 16 结果（2026-12-28）**：基线 `fa4e336`（代码树 `e19644b`）。起始剖面：FireRed `runThumb` 41.7%、`runArmSpaceImpl` 12.9%、`runCachedStraight` 9.8%、JIT 8.5%、`tick` 5.7%；Balatro `runThumb` 12.8%、`runArmSpaceImpl` 12.6%、`runCachedStraight` 10.8%、`tick` 9.7%、视频 16.2%（`background.sample` 8.6% + `video.draw` 7.6%）、`runInstructions` 7.8%、`runStraight` 8.0%。保留三项：(1) `background.affineRow` 把 mode 1 的 BG2 affine 层按行光栅化为带标签行，`video.compose` 复用 `row_ptrs`/`layerColor` 路径；计数显示 Balatro 300 帧中 66,080/67,200 行为 mode 1、BG2 逐像素采样 15,821,040 次、行缓存仅复用 1,119 行——Balatro 9 对中位 0.9326/几何 0.9349（−6.5%，9/9 更快），FireRed 中性；(2) `nextEventWide`/`tickTimers` 增加 `timers_enabled==3`（timer0+timer1，控制字均 0x80，prescaler1 无级联无 IRQ）与 `==2`（仅 timer1）快路径，timer9 分支条件改为 `enabled_now==9`——计数显示 Balatro 420 帧 4,013,289 次 `tick`、6,917,413 次 `nextEventWide` 落入定时器通用循环（timers=3 6,827,406、=2 90,007）——Balatro 9 对中位 0.976/几何 0.9761（−2.4%）；(3) `effects.maskRow` 整行解析窗口 mask（垂直范围与 inside/outside 提升到行级）替代逐像素 `effects.mask`——Balatro 21 对中位 0.9822/几何 0.9802（−1.8%），FireRed 中性。回退实验：把效果启用路径的 compose 循环特化为全行图层（`rasters` 快路径），Balatro 15 对中位 1.0179/几何 1.0142（慢 1.2%），已回退。cached Thumb 解释器收集了 op/kind 计数（Balatro 150 帧：`ldr_lit` 188,164、`mem_imm` 522,631、`block` 274,747、`bx` 101,423；访存类型 `str` 128,534、`strh` 146,478、`ldr` 86,332、`ldrh` 162,493、`ldrsh` 45,544；FireRed `mem_imm` 396,284、`strb` 174,119、`ldrb` 180,456、`strh` 31,086），但本阶段未保留该方向改动。新增 `affineRow`/`maskRow` 与逐像素路径的对拍单测。门禁：五窗口 Debug trace 哈希/计数与基线完全一致；FireRed/Mercury 1800 帧 verify PASS；Balatro 0–2500、FireRed 0–900 音视频逐帧一致；244 语料对 `s16-base` 244/244 PASS；Windows 与 WSL 的 Debug/ReleaseFast `test`/`test-core`、`test-libretro`、8 个 Python 测试、Ruff、compileall、`zig fmt --check`、`zig build bench` 全部通过。最终性能：FireRed 21 对 vs `s16-base` 中位 1.000/几何 0.9987（中性；测量时宿主有后台负载，A/A 有噪声）；Balatro 15 对中位 0.8823/几何 0.8932（约 −10.7%）。对参考核心：FireRed 15 对 Miyu/ref 中位 1.1225×/几何 1.1303×（min 0.9853×、max 1.4224×）；Balatro 9 对中位 2.9078×/几何 2.9228×（原 3.2959×/3.3194×）。测量宿主受后台应用干扰，绝对耗时偏高、A/A 几何在 0.986–1.012 之间；结果均为交替配对的中位/几何。
本文件供新会话接手 JIT 重写使用。仓库根：`C:\Users\31866\Code\miyu`（Windows，Zig 0.17.1，权威基准固定 CPU 14）。阶段 11 之前的基线为 `652ec1b`（阶段 10 代码状态 `88eee71`）；阶段 11（2026-12-27）已把 JIT 扩展到整块 ARM 并默认启用（`src/gba/jit.zig` 中 `active = true`，仅 Windows x86-64 ReleaseFast；文首为阶段 11 结果摘要，下文第 2 节保留阶段 10 历史状态）。

## 1. 当前性能与关键事实

- 唯一一对主基准 FireRed（`.cache/debug-222.gba`）与 Mercury（`.zig-cache/team/lead/mercury.gba`）是**同一个 ROM 镜像**（SHA-256 `9801866280284A8AC12650666B8526FF3D07AA455F8DC623C2C56C0537313EC4`）。阶段 6 权威 15 对结果：FireRed 中位 0.5903 ms vs 参考 0.3993 ms = 1.478×，min 0.5642 vs 0.3212 = 1.757×；Mercury 1.447× / 1.737×。**min 仍高于 1.5×**。
- 第二款真实游戏 Balatro（`.zig-cache/Game/balatro-gba-v0.3.1.gba`）：阶段 8 后约 **3.0×**（原 3.64×）。参考核心 DLL：`.zig-cache/reference/mgba_libretro.dll`（libretro 0.11-199），参考源码 `.zig-cache/reference/mgba-src`。
- 主机计时噪声很大（其他桌面应用占 CPU）：同一对比较在不同时间可摆动 ±2–4%。**判定必须用多对（至少 15、最好 21 对）原始数据计算 paired ratio 中位数与几何均值，并做 A/A 校准；不要只信一次 7–9 对的 mean/median。**
- 阶段 8 保留的改动：`f951eeb`（IntrWait/VBlankIntrWait 处理期间放行 ARM/Thumb/cached 快路径，Balatro −6~8%，FireRed 中性）；`d24a032`（窗口掩码行合并向量化 `maskedMergeRows`，FireRed compose 8.6%→3.1%，Balatro −2.6%）。W2 Thumb region 复用（`4872d92`）因 FireRed +3–4% 已用 `0370065` 回退。
- 阶段 9 已试过并回退：ARM DP 预译码块执行器（4 种实现，FireRed +5.4~9%）、cached-Thumb 作为 Thumb 主路径（FireRed +9.9%）。细节见 `docs/verification.md` 的 Stage 9 行。**不要重复这些方向**；结论是短块/二次分发/函数调用开销超过省下的外层检查。

## 2. 阶段 10 JIT 原型现状（已提交、已验证、默认关闭）

提交：`9354db8`（JIT 实现）、`88eee71`（关闭启用开关 `active = false`）、`652ec1b`（文档）。

- 文件：
  - `src/gba/jit.zig`：x86-64 JIT 全部实现 + 测试（可执行内存池、最小编码器、预译码、ARM DP 代码生成、差分测试）。
  - `src/gba/block_cache.zig`：`bcache.Cache` 增加 `JitEntry` 与 `jit_entries: [1024]JitEntry`（缓存随 block cache 一起分配/释放/置零；行 generation 做 SMC 失效）。
  - `src/gba/fast.zig`：`runArmSpace` 中的接入点（`if (comptime jit.supported and jit.active and !trace.supported)`），以及 `isArmDpRaw`。
- 当前支持与限制：
  - 仅 `x86_64` + `windows` + **ReleaseFast**（`!trace.supported`）；Debug/ReleaseSafe 走解释器 trace。
  - 仅 **IWRAM ARM 连续 DP 段**（`space == .iwram`、`queue_n == 0 && steady && credit == 0`、块不超过事件预算），并且接入点要求当前指令及下三条原始指令都是合法 DP（即块长 ≥4；FireRed 上有效只命中长度 7 的段）。每块最多 16 条；每指令固定 1 周期（IWRAM ARM DP 的 `armFetch` 为 0）；条件失败也计 1 周期。
  - 覆盖：FireRed 稳态 12,022 条 ARM 指令/帧中约 3,130 条（约 26% ARM；ARM 本身约占 41% 帧时间）。
  - 语义：ARM DP 的 k=0..15、立即数/寄存器立即移位、S=0/1、条件码 EQ..LE/NV、全部 N/Z/C/V 与 shifter carry；`rd != 15`；rd 为 15 的指令交给解释器。已用 20,000 条随机 DP 编码与 `ArmOps` 参考做逐位差分测试（测试内含 `refDp`）。
- 测量结论（21 对，`perf_compare.py`，1800 帧 + 120 预热，CPU 14）：相对阶段 8 基线，FireRed paired ratio 中位 1.013、几何均值 1.002；Balatro 中位 0.991、几何均值 0.996——**中性**。所以默认关闭。
- 正确性门禁全部通过：五窗口 Debug trace 哈希/计数不变；FireRed/Mercury 1800 `--verify` PASS；Balatro 0–2499 帧视频/音频与 stage8 基线逐字节一致；244 ROM 语料 244/244；Debug/ReleaseFast `test`、`test-core`、`test-libretro`、8 个 Python 测试、Ruff、`zig fmt` 全过。

## 3. 下一步 JIT 里程碑（建议顺序）

目标：让 JIT 块跨越完整基本块甚至循环，使覆盖率 >60–70% 的 ARM（长期再加 Thumb），并且 JIT 生成代码每指令接近/超过解释器，目标稳定获得 FireRed **≥5–10%**、最好接近 min ≤1.5× 所需的 ~15%。

1. **块内纳入 MUL/MLA**：FireRed MUL 约 1,574 条/帧（13% ARM）。难点：`mulCycles` 依赖乘数；建议 JIT 函数返回额外周期或在 `Cpu` 侧传 `*JitState { extra_cycles, pc, ... }`，解释器把额外周期计入 `cycles`/`pending` 并做 guard 校验。需精确实现 `mulCycles`、C 标志、有符号/长乘。
2. **块内纳入 ARM 内存传输（LDR/STR 等）**：FireRed transfer 2,724 条/帧（23% ARM）。建议 JIT→Zig helper 调用（注意 Windows x64 ABI：第一参数 RCX；当前 JIT 使用 volatile 寄存器 RAX/RCX/RDX/R8-R11，不碰 callee-saved；调用 helper 前需保存/恢复计算所需状态，或把状态放在 JIT 栈/`JitState` 中）。Helper 必须复现 `runArmSpace` 的数据周期、`Timing` 状态（next_fetch/prefetch_credit/steady）、`batch` barrier、`cpu_fallthrough`、debug hook、SMC/code-write 与 IO 退出语义；普通 RAM/ROM 读写可先做快路径，IO/外围/异常一律退出回解释器。
3. **分支/调用（B/BL/BX/条件分支）**：FireRed branch 约 672 条/帧（5.6%）。建议将分支作为块终结：JIT 计算 target 并通过 `JitState.pc` 返回；refill 周期按 `timing.refillFast` 规则由解释器处理（或先在 JIT 内只处理确定区 Wait 的情况）。条件分支也需精确的条件码评估。
4. **Thumb JIT（FireRed 约 27.5% 帧时间 + cached 4.9%）**：`runThumb` 只处理 ROM Thumb，时序依赖 prefetch credit/seq wait/first wait；建议先 JIT **IWRAM/EWRAM Thumb**（若存在）或只在 `steady && credit == 0` 等规范状态生成固定成本块，其余退出解释器；用五窗口 trace（Debug 下 JIT 关闭）和真实 ROM 音频/视频对比验证。
5. **代码生成质量**：当前每个 S=1 指令用 4×SETcc + movzx/shift/or 组装标志（约 20 条宿主指令），且所有 guest 寄存器都在内存；可以考虑：用 host 寄存器缓存 r0–r12（长块），用 `lahf`/`seto` 降低标志物化成本，直接以 cpsr 位做 Jcc 条件跳过避免物化 r8d，减少 prologue/epilogue 与间接调用开销。先用微基准（`measures`/perf_compare）确认，再上真实 ROM。
6. **接入与阈值**：`fast.zig` 的接入点应支持在块起始处直接命中 JIT（目前只从 class DP 分支进入，第一个指令的外层取指/条件/查表成本已付出）。可考虑在循环顶部用 1–2 项 PC hint 或更便宜的缓存标签检查；阈值/策略必须由 21 对测量决定，不要凭单次 7 对结果。

## 4. 必跑门禁（每个保留候选）

1. 五窗口 Debug trace（哈希/计数完全一致）：
   - 构建：`zig build measure -Doptimize=Debug -- gba .cache/debug-222.gba 1 1`，取最新 `.zig-cache/o/*/measure.exe` 直接运行 `exe gba <rom> <warmup> <frames>`，看 JSON 的 `trace`。
   - FireRed `.cache/debug-222.gba` 5+30 → `hash=6842642636890126697 count=1227020`；300+10 → `hash=10623314293354204260 count=5837393`。
   - Mercury `.zig-cache/team/lead/mercury.gba` 60+120 → `hash=1881968775438198977 count=2024770`。
   - ARM `.cache/micro-arm-alu.gba` 0+10 → `hash=17221670260393785472 count=446017`；Thumb `.cache/micro-thumb-alu.gba` 0+10 → `hash=6838161609053560305 count=894460`。
2. FireRed/Mercury 1800 帧 `--verify`（vs golden `.cache/miyu-fastromprefetch.dll`）：`python tools/perf_compare.py --a .cache/miyu-fastromprefetch.dll --b <dll> --rom .cache/debug-222.gba --frames 1800 --warmup 120 --verify --model gba` → PASS（digest `c8b57f3a…`, video_calls=1920, audio_frames=1543007）。
3. Balatro 逐帧对比：`python .cache/cmp_av.py <base.dll> <cand.dll> .zig-cache/Game/balatro-gba-v0.3.1.gba 0 2500` → `first_video_diff=None first_audio_diff=None`（相对 stage8 基线 `.cache/miyu-stage8b.dll` 或自己重新构建的基线）。注意：golden 相对当前在 Balatro 音频帧 638 有既有差异，golden 只适合做视频对比；音频对比请用 stage8 基线。
4. 244 ROM 语料：改 `.cache/corpus_verify.py` 的两个参数（A=基线 DLL，B=候选 DLL）运行，期望 `DONE passed 244 failed 0`（约 5–8 分钟）。
5. 全量测试：`zig build test -Doptimize=Debug`、`zig build test -Doptimize=ReleaseFast`、`zig build test-core -Doptimize=ReleaseFast`（Debug 也跑，确保 jit 单测/差分测试通过）、`zig build test-libretro`；`python tools/test_c_abi.py`、`test_libretro.py`、`test_save.py`、`test_battery.py`、`test_exchange.py`、`test_cli_cheats.py`、`test_png.py`、`test_cli_flags.py`；`zig fmt --check build.zig build.zig.zon src`、`python -m ruff check tools`、`python -m ruff format --check tools`、`python -m compileall -q tools`。
6. 性能（安静时）：筛选 7–9 对，最终至少 15–21 对；记录 paired ratio 中位数与几何均值；做 A/A 校准；A=基线 DLL、B=候选 DLL。权威基线：`.cache/miyu-stage8b.dll`（当前默认代码 0370065/5531625 的构建，未启用 JIT）；启用 JIT 的参考构建：`.cache/miyu-jit3.dll`（打开 active、阈值≥4 的版本）。

## 5. 约束与易踩坑

- 代码或注释中不得出现参考项目名（仅 `src/cli/suite.zig`、`tools/suite.py` 例外）；交流用简体中文。
- 不留调试 print/计数器；代码简洁、注释短、风格现代；JIT 实验开关/平台守卫必须保持（非 Windows/x86_64 和非 ReleaseFast 不进入 JIT）。
- 快照 wire 不变；`bcache.Cache` 是 host-transient（快照/重置会释放），新增字段必须仍可被 `@memset(...,0)` 零初始化。
- 测量与构建/测试不要并发；其他桌面应用会造成 ±2–4% 噪声，务必 21 对 + paired 几何均值/A/A 校准。
- 保留的 JIT 代码需要在 `zig build test-core -Doptimize=Debug` 下跑 jit.zig 的随机差分测试；如果修改 `Cpu` 布局，`jit.zig` 顶部有 `@offsetOf(Cpu, "cpsr")` 的 comptime 断言（当前 `r` 偏移 0、`cpsr` 偏移 64）。
- 失败的实验要回退并在 `docs/verification.md` / `CHANGELOG.md` 记录（格式参考阶段 9/10 行）。

## 6. 常用文件与临时产物

- 基线/候选 DLL：`.cache/miyu-stage8b.dll`（默认基线）、`.cache/miyu-jit3.dll`（JIT 阈值4，active 前版本）、`.cache/miyu-fastromprefetch.dll`（golden，stage6 验证用）、`.cache/miyu-base.dll`（阶段 8 前基线 cc2f25a）。
- 测量脚本：`.cache/cmp_av.py`（逐帧视频/音频独立对比）、`.cache/corpus_verify.py`（244 ROM，参数 A B）、`.cache/compare_frames.py`（首个差异帧，注意它遇到首个音频差异会停）、`.cache/measure-base.exe`/`measure-debug-stage8.exe` 等旧工具可选。
- 源文档：`docs/verification.md`（Stage 8/9/10 行记录了全部保留/回退实验、验证与噪声说明）、`CHANGELOG.md`（Unreleased → Changed 里有 JIT 原型条目）。
- 性能参考行：阶段 6 权威 15 对（FireRed/ Mercury 同 ROM）1.478×/1.447× 中位、min 1.757×/1.737×；阶段 8 后 Balatro ≈3.0×（原 3.64×）。
